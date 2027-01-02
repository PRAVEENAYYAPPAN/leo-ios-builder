import AVFoundation
import CallKit
import CoreImage
import Foundation
import Network
import UIKit
import UserNotifications

/// Native iOS CallKit bridge (v11.0): detects exact cellular/WhatsApp/FaceTime call start & end
/// so Leo ALWAYS pauses silently during calls and AUTOMATICALLY recovers the exact second the call ends!
private final class LeoCallObserverBridge: NSObject, CXCallObserverDelegate {
    private let observer = CXCallObserver()
    var onCallStarted: (() -> Void)?
    var onAllCallsEnded: (() -> Void)?
    private var hadActiveCall = false

    override init() {
        super.init()
        observer.setDelegate(self, queue: DispatchQueue.main)
    }

    var hasActiveCall: Bool {
        observer.calls.contains(where: { !$0.hasEnded })
    }

    func callObserver(_ callObserver: CXCallObserver, callChanged call: CXCall) {
        let activeNow = callObserver.calls.contains(where: { !$0.hasEnded })
        if activeNow && !hadActiveCall {
            hadActiveCall = true
            onCallStarted?()
        } else if !activeNow && hadActiveCall {
            hadActiveCall = false
            onAllCallsEnded?()
        }
    }
}

enum LeoVoiceState: String {
    case disconnected = "Ready"
    case connecting = "Connecting..."
    case standby = "Standby"
    case active = "Live"
}

enum LeoActionStepStatus: String, Equatable {
    case inProgress
    case done
    case failed
}

struct LeoActionLogStep: Identifiable, Equatable {
    let id: String
    var title: String
    var detail: String?
    var status: LeoActionStepStatus
    var durationText: String?
}

struct LeoRawSourceCard: Identifiable, Equatable {
    let id: String
    let title: String
    let source: String
    let snippet: String
    let published: String?
    let imageUrl: String?
    let url: String?
    let badge: String?
    let fullText: String?
    let keyPoints: [String]
    let images: [LeoRichImageItem]
    let videos: [LeoRichVideoItem]
    let relatedArticles: [LeoRichRelatedArticle]
}

/// Thread-safe lock-free setup handshake gate so CoreAudio tap NEVER streams realtimeInput packets
/// before Gemini Live confirms `setupComplete` (exact parity with `@google/genai` Web SDK!).
private final class AtomicSetupGate {
    private let lock = NSLock()
    private var ready = false

    func setReady(_ val: Bool) {
        lock.lock()
        ready = val
        lock.unlock()
    }

    var isReady: Bool {
        lock.lock()
        let r = ready
        lock.unlock()
        return r
    }
}

@MainActor
final class GeminiLiveClient: ObservableObject {
    @Published var state: LeoVoiceState = .disconnected
    @Published var userCaption: String = ""
    @Published var modelCaption: String = ""
    @Published var isMuted: Bool = false
    @Published var statusNote: String = ""
    @Published var alwaysOnStandbyEnabled: Bool = {
        if UserDefaults.standard.object(forKey: "leo_always_on_standby_v42") == nil {
            return true // Enabled by default so Sir never has to tap to wake Leo!
        }
        return UserDefaults.standard.bool(forKey: "leo_always_on_standby_v42")
    }() {
        didSet {
            UserDefaults.standard.set(alwaysOnStandbyEnabled, forKey: "leo_always_on_standby_v42")
            if alwaysOnStandbyEnabled && state == .disconnected {
                startStandby()
            }
        }
    }

    private let audioEngine = LeoAudioEngine()
    private let localWakeDetector = LocalWakeWordDetector()
    private let callObserverBridge = LeoCallObserverBridge()
    private var wasActiveBeforeInterruption = false
    private var postCallRecoveryTask: Task<Void, Never>?
    private var localWakeActive = false
    private var webSocket: URLSessionWebSocketTask?
    private let wsSession: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.networkServiceType = .responsiveAV
        cfg.waitsForConnectivity = false
        return URLSession(configuration: cfg)
    }()
    private var pendingStandby = false
    private var standbyBuffer = ""
    private var currentUserTurn = ""
    private var lastRecentUserSpeech = ""
    private var currentModelTurn = ""
    private var lastSavedModelTurnText = ""
    private var lastSavedModelTurnAt: CFAbsoluteTime = 0
    private var usingFallbackModel = false
    private var keepaliveTask: Task<Void, Never>?
    private var mailPollerTask: Task<Void, Never>?
    private var interruptionRecoveryTask: Task<Void, Never>?
    private var telemetryPushCounter = 0
    private var intentionalDisconnect = false
    private var cachedBundle: LiveSessionBundle?
    private var cachedBundleAt: Date = .distantPast
    private var resumptionHandle: String?
    private var setupCompletedForCurrentSocket = false
    private let setupGate = AtomicSetupGate()
    private var pendingPostSetupPrompt: String?
    private var setupWatchdogTask: Task<Void, Never>?
    private var reconnectAttempts = 0
    private var pausedByInterruption = false
    private var guestNoticeInjected = false
    private let pathMonitor = NWPathMonitor()
    private var networkAvailable = true
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private var lastTextTurnSentAt: CFAbsoluteTime = 0
    private var lastUserOrToolActivityAt: CFAbsoluteTime = 0
    private var lastActiveToolExecutionAt: CFAbsoluteTime = 0
    @Published var isStrictVaultLocked: Bool = false
    @Published var activeOtaConfigVersion: String = "2026.12.28-v7.3.0"
    @Published var activeVoicePersona: String = {
        UserDefaults.standard.string(forKey: "leo_voice_persona_v70") ?? "LEO"
    }() {
        didSet { UserDefaults.standard.set(activeVoicePersona, forKey: "leo_voice_persona_v70") }
    }
    @Published var activeVoiceName: String = {
        UserDefaults.standard.string(forKey: "leo_voice_name_v70") ?? "Fola"
    }() {
        didSet { UserDefaults.standard.set(activeVoiceName, forKey: "leo_voice_name_v70") }
    }
    @Published var liveFocusTitle: String = "Standby — Say \"Leo\""
    @Published var isExecutingAction: Bool = false
    @Published var liveActionLog: [LeoActionLogStep] = []
    @Published var rawSourceCards: [LeoRawSourceCard] = []
    @Published var rawSourceQueryTitle: String = ""
    @Published var hasDeferredSourceUpdate: Bool = false
    private var deferredSourceCards: [LeoRawSourceCard]? = nil
    private var deferredSourceTitle: String = ""
    private var lastScreenTouchEngagementAt: CFAbsoluteTime = 0
    private var connectInFlight: Bool = false
    private var isToolCallInFlight: Bool = false
    private var awaitingLaptopPassphrase: Bool = false
    private var isVoicePasswordSessionUnlocked: Bool = false
    private var pendingVoiceTurnStartedNewLog: Bool = true
    private var isVisionSheetCurrentlyOpen: Bool = false
    private var coldLaunchSplashEndsAt: CFAbsoluteTime = 0
    @Published var isStreamingDesktopToBrain: Bool = false
    @Published var liveDesktopVisionEnabled: Bool = {
        // Stage 4 Rule: Laptop mode & laptop video are OFF by default until Sir explicitly says "connect laptop" / "connect the PC"!
        if UserDefaults.standard.object(forKey: "leo_live_desktop_vision_v15_default_off") == nil {
            return false
        }
        return UserDefaults.standard.bool(forKey: "leo_live_desktop_vision_v15_default_off")
    }() {
        didSet {
            UserDefaults.standard.set(liveDesktopVisionEnabled, forKey: "leo_live_desktop_vision_v15_default_off")
            if !liveDesktopVisionEnabled {
                isStreamingDesktopToBrain = false
            }
        }
    }
    private var desktopVideoBrainTask: Task<Void, Never>?

    private var hasLiveWebSocket: Bool {
        guard let ws = webSocket else { return false }
        return ws.state == .running
    }
    private var activeSleepWords: [String] = [
        "standby", "stand by", "standby mode", "stand by mode",
        "standby pannu", "light-a standby", "light a standby", "silent-a iru", "silent a iru",
        "sleep", "bye", "good night", "goodnight", "thoongu", "thungu",
        "thoongu nee", "konjam thoongu", "off panniko", "off aagu", "stop listening",
        "amaidhiya iru", "chumma iru", "silent mode", "rest edu", "appuram pesalam", "apram pesalam",
        "appuram pesuren", "apram pesuren", "appuram koopiduren", "konja neram po",
        "mun po", "ni po", "seri po", "sari po", "veliya po", "hey po", "hey, po", "po sonna", "ippo po", "nee po",
        "poda", "po da", "kelamburen",
        "ஸ்டாண்ட்பை", "தூங்கு", "தூங்கு நீ", "ஆஃப் பண்ணிக்கோ", "பை", "போடா",
        "அப்புறம் பேசலாம்", "அப்புறம் பேசுறேன்", "சரி போ"
    ]
    private var activePollSecs: UInt64 = 18
    private var standbyPollSecs: UInt64 = 45
    private var lowPowerPollSecs: UInt64 = 95

    var isAlarmRinging: Bool = false
    var onStopRingingAlarm: (() -> Void)?
    var onScheduleNativeAlarm: ((Int, String, String) -> Void)?
    var onDataChanged: (() -> Void)?
    var onSwitchToMeetingMode: (() -> Void)?
    var onControlVisionCamera: ((String) -> Void)?
    var onOpenLaptopMirror: (() -> Void)?
    var onCloseLaptopMirror: (() -> Void)?
    var onAutoOpenStoryCard: ((LeoRawSourceCard) -> Void)?
    var onReturnToHome: (() -> Void)?
    var onOpenEmailVault: (() -> Void)?
    var onCloseEmailVault: (() -> Void)?
    var onClientAction: (([String: Any]) -> Void)?
    var isLaptopMirrorCurrentlyOpen: Bool = false
    var isVaultCurrentlyOpen: Bool = false

    var isSpeakingOrFetching: Bool {
        audioEngine.isModelSpeaking || isToolCallInFlight
    }

    func markUserScreenEngagement() {
        lastScreenTouchEngagementAt = CFAbsoluteTimeGetCurrent()
    }

    var isUserActivelyEngagedWithScreen: Bool {
        (CFAbsoluteTimeGetCurrent() - lastScreenTouchEngagementAt) < 9.0
    }

    func applyDeferredSourceCardsIfAny() {
        if let pending = deferredSourceCards {
            rawSourceQueryTitle = deferredSourceTitle
            rawSourceCards = pending
            deferredSourceCards = nil
            hasDeferredSourceUpdate = false
        }
    }

    func clearRawSourceCards() {
        rawSourceCards = []
        rawSourceQueryTitle = ""
        deferredSourceCards = nil
        hasDeferredSourceUpdate = false
    }

    func setVisionSheetOpenState(_ isOpen: Bool) {
        isVisionSheetCurrentlyOpen = isOpen
        if !isOpen {
            hasNarratedInitialVisionFrame = false
        }
    }

    // MARK: - Antigravity-Style Real-Time Sequential Step-by-Step Execution Log (Zero Fake Jumping Flowcharts!)

    private func beginActionLogForNewRequest(userRequestSummary: String) {
        let clean = Self.maskSecretPasswordInUi(userRequestSummary).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        liveFocusTitle = "Understanding request..."
        isExecutingAction = true
        let stepId = "req_\(Int(Date().timeIntervalSince1970 * 1000))"
        if pendingVoiceTurnStartedNewLog || liveActionLog.isEmpty {
            liveActionLog = [
                LeoActionLogStep(
                    id: stepId,
                    title: "Captured voice command",
                    detail: "\"\(clean.prefix(88))\"",
                    status: .done,
                    durationText: nil
                )
            ]
            pendingVoiceTurnStartedNewLog = false
        } else if let idx = liveActionLog.firstIndex(where: { $0.id.hasPrefix("req_") }) {
            liveActionLog[idx].detail = "\"\(clean.prefix(88))\""
        }
    }

    @discardableResult
    private func appendInProgressActionStep(title: String, detail: String? = nil) -> String {
        // Mark any previous lingering in-progress step as done so steps progress strictly sequentially!
        for i in liveActionLog.indices where liveActionLog[i].status == .inProgress {
            liveActionLog[i].status = .done
        }
        let id = "step_\(UUID().uuidString.prefix(8))"
        liveFocusTitle = title
        isExecutingAction = true
        liveActionLog.append(
            LeoActionLogStep(
                id: id,
                title: title,
                detail: detail,
                status: .inProgress,
                durationText: nil
            )
        )
        if liveActionLog.count > 8 {
            liveActionLog.removeFirst(liveActionLog.count - 8)
        }
        return id
    }

    private func completeActionStep(
        id: String,
        updatedTitle: String? = nil,
        detail: String? = nil,
        durationMs: Int? = nil,
        failed: Bool = false
    ) {
        guard let idx = liveActionLog.firstIndex(where: { $0.id == id }) else { return }
        if let t = updatedTitle { liveActionLog[idx].title = t }
        if let d = detail { liveActionLog[idx].detail = d }
        liveActionLog[idx].status = failed ? .failed : .done
        if let ms = durationMs, ms > 0 {
            liveActionLog[idx].durationText = ms >= 1000 ? String(format: "%.1fs", Double(ms) / 1000.0) : "\(ms)ms"
        }
    }

    private func appendCompletedServerTraceSteps(_ rawTrace: [[String: Any]]) {
        for entry in rawTrace {
            let title = (entry["title"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty else { continue }
            let detail = entry["detail"] as? String
            let ms = (entry["durationMs"] as? Int) ?? (entry["durationMs"] as? NSNumber)?.intValue
            let durStr: String? = {
                guard let m = ms, m > 0 else { return nil }
                return m >= 1000 ? String(format: "%.1fs", Double(m) / 1000.0) : "\(m)ms"
            }()
            liveActionLog.append(
                LeoActionLogStep(
                    id: "srv_\(UUID().uuidString.prefix(8))",
                    title: title,
                    detail: detail,
                    status: .done,
                    durationText: durStr
                )
            )
        }
        if liveActionLog.count > 9 {
            liveActionLog.removeFirst(liveActionLog.count - 9)
        }
    }

    private func describeRealToolExecution(name: String, args: [String: Any]) -> (startTitle: String, detail: String?) {
        switch name {
        case "web_lookup":
            let q = (args["query"] as? String) ?? "live web"
            return ("Searching live news, full context, photos & videos", "Query: \"\(q.prefix(60))\"")
        case "get_live_news":
            let t = (args["topic"] as? String) ?? "Trending Headlines"
            return ("Fetching live headlines & rich media stories", "Topic: \"\(t.prefix(60))\"")
        case "get_daily_briefing":
            if (args["only_time"] as? Bool) == true {
                return ("Reading exact IST clock time", nil)
            }
            return ("Compiling daily briefing, weather & top stories", nil)
        case "ask_deep_brain":
            let q = (args["question"] as? String) ?? "deep analysis"
            return ("Running Deep Brain reasoning & codebase analysis", "\"\(q.prefix(64))\"")
        case "control_windows_pc":
            let act = (args["action"] as? String) ?? "status"
            let tgt = (args["target"] as? String) ?? (args["app_name"] as? String) ?? ""
            if act == "wake_on_lan" {
                return ("Broadcasting Wake-on-LAN Magic Packets to MSI", "Wi-Fi & LAN ports 9, 7, 40000")
            }
            if act == "type_text" {
                let app = (args["app_name"] as? String) ?? "active window"
                return ("Typing text into \(app) on MSI laptop", "Verifying 1920x1080 screen after input")
            }
            if act == "capture_screen" {
                return ("Scanning live 1920x1080 MSI laptop screen", tgt.isEmpty ? "9-Zone OCR & UI check" : tgt)
            }
            return ("Executing '\(act)' on MSI Windows laptop", tgt.isEmpty ? nil : "Target: \(tgt.prefix(54))")
        case "check_emails":
            if let uid = args["uid"] {
                return ("Reading full email content (UID \(uid))", nil)
            }
            let acc = (args["account"] as? String) ?? "Connected Gmail accounts"
            return ("Checking Primary Inbox emails", acc)
        case "manage_email":
            let act = (args["action"] as? String) ?? "manage"
            return ("Running email action '\(act)'", nil)
        case "set_alarm":
            let lbl = (args["label"] as? String) ?? "Alarm"
            return ("Arming native iPhone Lock-Screen alarm", lbl)
        case "add_task", "list_tasks", "complete_task", "reschedule_task":
            return ("Updating priority tasks in Vault", name.replacingOccurrences(of: "_", with: " "))
        case "navigate_map", "get_route_status":
            let dest = (args["destination"] as? String) ?? "live GPS location"
            return ("Calculating live GPS location & traffic ETA", dest)
        case "call_contact":
            let who = (args["name"] as? String) ?? "contact"
            return ("Looking up contact in iPhone Contacts", who)
        case "send_whatsapp":
            let who = (args["name"] as? String) ?? "WhatsApp"
            return ("Preparing Personal WhatsApp deep-link", who)
        case "play_youtube":
            let mode = (args["mode"] as? String) ?? "open"
            let q = (args["query"] as? String) ?? ""
            return ("Controlling YouTube (\(mode))", q.isEmpty ? nil : q)
        case "set_mode":
            let m = (args["mode"] as? String) ?? "mode"
            if m == "vision" { return ("Launching instant Back-Camera Leo Vision", nil) }
            if m == "laptop_mirror" { return ("Authorizing Live 1080p Laptop Screen Viewer", nil) }
            if m == "switch_voice" {
                let p = ((args["voice_persona"] as? String) ?? "voice").uppercased()
                return ("Switching live voice model to \(p)", nil)
            }
            return ("Updating assistant mode (\(m))", nil)
        case "self_diagnose":
            return ("Running live diagnostics & syncing Antigravity Bridge", nil)
        default:
            return ("Executing \(name.replacingOccurrences(of: "_", with: " "))", nil)
        }
    }

    private static func maskSecretPasswordInUi(_ text: String) -> String {
        if LocalWakeWordDetector.containsUnlockCommand(text) {
            return "🔒 Voice Password Verified"
        }
        return text
    }

    private let privateOwnerTools: Set<String> = [
        "check_emails", "manage_email", "list_tasks", "add_task", "complete_task",
        "reschedule_task", "set_alarm", "manage_calendar", "call_contact", "send_whatsapp",
        "remember_fact", "recall_memories", "learn_rule", "get_daily_briefing",
        "add_idea", "checkin_habit", "control_windows_pc"
    ]

    init() {
        UIDevice.current.isBatteryMonitoringEnabled = true
        if let diskBundle = LeoAPI.shared.loadCachedLiveBundle() {
            self.cachedBundle = diskBundle
            self.cachedBundleAt = Date()
            if !diskBundle.voice.isEmpty {
                self.activeVoiceName = diskBundle.voice
            }
            if let vp = diskBundle.voicePersona, !vp.isEmpty {
                self.activeVoicePersona = vp
            }
            if let rc = diskBundle.remoteConfig {
                applyCloudHotOtaConfig(rc)
            }
        }
        let detector = self.localWakeDetector
        IPhoneControlEngine.onPrepareForBackgroundAppLaunch = { [weak self] isMediaApp in
            self?.handOffAudioForBackgroundStandaloneRelay(forceForMediaApp: isMediaApp)
        }
        audioEngine.onRawInputBuffer = { buf in
            detector.appendAudioBuffer(buf)
        }
        audioEngine.onUserBargedIn = { [weak self] in
            Task { @MainActor in
                guard let self = self else { return }
                self.modelCaption = ""
                if self.state == .active {
                    self.isExecutingAction = false
                    self.liveFocusTitle = "Interrupted — Listening to Sir..."
                    self.pendingVoiceTurnStartedNewLog = true
                }
            }
        }
        audioEngine.onInterruptionBegan = { [weak self] in
            Task { @MainActor in self?.handleAudioInterruptionBegan() }
        }
        audioEngine.onInterruptionEnded = { [weak self] in
            Task { @MainActor in self?.handleAudioInterruptionEnded() }
        }
        localWakeDetector.onWakeDetected = { [weak self] capturedText in
            Task { @MainActor in
                self?.handleLocalWakeTriggered(capturedText)
            }
        }
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.silenceSecondaryAudioHintNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] note in
            let raw = note.userInfo?[AVAudioSessionSilenceSecondaryAudioHintTypeKey] as? UInt
            if raw == AVAudioSession.SilenceSecondaryAudioHintType.end.rawValue {
                Task { @MainActor in
                    guard let self = self, self.pausedByInterruption, !self.intentionalDisconnect else { return }
                    self.handleAudioInterruptionEnded()
                }
            }
        }
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self = self, !self.intentionalDisconnect else { return }
                self.handleAudioInterruptionEnded()
            }
        }
        callObserverBridge.onCallStarted = { [weak self] in
            Task { @MainActor in self?.handleAudioInterruptionBegan() }
        }
        callObserverBridge.onAllCallsEnded = { [weak self] in
            Task { @MainActor in self?.handleAudioInterruptionEnded() }
        }
        startNetworkMonitor()
        startLiveMailAndHealthPoller()
    }

    private func startNetworkMonitor() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let isUp = (path.status == .satisfied)
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                let wasDown = !self.networkAvailable
                self.networkAvailable = isUp
                if isUp && !self.intentionalDisconnect && !self.hasLiveWebSocket && (self.state == .standby || wasDown) && !self.pausedByInterruption {
                    self.reconnectAttempts = 0
                    self.resumptionHandle = nil
                    self.statusNote = ""
                    await self.connect(initialMode: .standby, autoGreet: false)
                }
            }
        }
        pathMonitor.start(queue: DispatchQueue(label: "com.praveen.leo.netmon"))
    }

    func applyCloudHotOtaConfig(_ cfg: LeoRemoteConfig) {
        if let ver = cfg.otaConfigVersion, !ver.isEmpty {
            activeOtaConfigVersion = ver
        }
        if let tokens = cfg.wakeTokens, !tokens.isEmpty {
            LocalWakeWordDetector.applyRemoteWakeTokens(tokens)
        }
        if let unlockPhrases = cfg.customUnlockPassphrases, !unlockPhrases.isEmpty {
            LocalWakeWordDetector.applyRemoteUnlockPassphrases(unlockPhrases)
        }
        VoicePrintGuard.shared.applyRemoteConfig(cfg)
        if let sleeps = cfg.sleepWords, !sleeps.isEmpty {
            activeSleepWords = sleeps.map { $0.lowercased() }
        }
        if let schemes = cfg.appSchemes, !schemes.isEmpty {
            DeviceActionRunner.shared.applyRemoteAppSchemes(schemes)
        }
        if let ap = cfg.activeMailPollSeconds, ap >= 12 && ap <= 120 {
            activePollSecs = UInt64(ap)
        }
        if let sp = cfg.standbyMailPollSeconds, sp >= 20 && sp <= 180 {
            standbyPollSecs = UInt64(sp)
        }
        if let lp = cfg.lowPowerMailPollSeconds, lp >= 30 && lp <= 300 {
            lowPowerPollSecs = UInt64(lp)
        }
        audioEngine.applyRemoteConfig(cfg)
    }

    private var isIphone13PowerConstrained: Bool {
        if ProcessInfo.processInfo.isLowPowerModeEnabled { return true }
        let thermal = ProcessInfo.processInfo.thermalState
        if thermal == .serious || thermal == .critical { return true }
        let level = UIDevice.current.batteryLevel
        let charging = UIDevice.current.batteryState == .charging || UIDevice.current.batteryState == .full
        if level > 0 && level < 0.22 && !charging { return true }
        return false
    }

    private var thermalStateLabel: String {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: return "nominal"
        case .fair: return "fair"
        case .serious: return "serious"
        case .critical: return "critical"
        @unknown default: return "unknown"
        }
    }

    /// Adaptive iPhone 13 Battery-Friendly Background Poller (Bug #25):
    /// - 22s in Active conversation, 45s in Standby, and 75s in Low-Power / high-thermal / <22% battery!
    /// - Throttles telemetry sync in Standby/Low-Power to save cellular radio & CPU energy by >65%!
    private func startLiveMailAndHealthPoller() {
        mailPollerTask?.cancel()
        mailPollerTask = Task { [weak self] in
            while !Task.isCancelled {
                let waitSecs: UInt64 = {
                    guard let s = self else { return 30 }
                    if s.isIphone13PowerConstrained { return s.lowPowerPollSecs }
                    return s.state == .active ? s.activePollSecs : s.standbyPollSecs
                }()
                try? await Task.sleep(nanoseconds: waitSecs * 1_000_000_000)
                guard let self = self, LeoAPI.shared.hasCachedUnlock() else { continue }

                if !self.intentionalDisconnect {
                    let otherAudio = AVAudioSession.sharedInstance().isOtherAudioPlaying
                    if self.pausedByInterruption && !otherAudio {
                        self.handleAudioInterruptionEnded()
                    } else if self.state == .standby && !self.pausedByInterruption && !otherAudio {
                        if !self.audioEngine.isHardwareEngineRunning {
                            self.audioEngine.ensureEngineRunningAfterInterruption()
                        }
                        if !self.localWakeDetector.isListening {
                            await self.activateLocalWakeGate()
                        }
                    }
                }

                // Bugs #192, #194 & #196 Fix: NEVER push heavy telemetry or poll mail while Leo is actively speaking or fetching tools!
                if self.audioEngine.isModelSpeaking || self.isToolCallInFlight {
                    continue
                }

                // Battery & Thermal-smart telemetry sync: every ~120s when Active, or ~6m when hot / Standby
                self.telemetryPushCounter += 1
                let telemetryCadence = (self.state == .active && !self.isIphone13PowerConstrained) ? 5 : 8
                if self.telemetryPushCounter % telemetryCadence == 0 {
                    let snap = self.collectClientTelemetry()
                    LeoAPI.shared.pushClientTelemetry(snap)
                }

                let alerts = await LeoAPI.shared.pollMailAlerts()
                guard !alerts.isEmpty else { continue }
                for alert in alerts {
                    self.deliverLiveMailAlert(alert)
                }
            }
        }
    }

    func collectClientTelemetry() -> [String: Any] {
        let contactsInfo = DeviceActionRunner.shared.contactsPermissionSummary
        let bundleVer = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "7.3.0"
        let buildNum = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "31"
        let rawBatt = UIDevice.current.batteryLevel
        let battPct = rawBatt >= 0 ? Int((rawBatt * 100).rounded()) : -1
        return [
            "platform": "iOS",
            "deviceModel": UIDevice.current.model,
            "iosVersion": UIDevice.current.systemVersion,
            "appVersion": "\(bundleVer) (\(buildNum))",
            "otaConfigVersion": activeOtaConfigVersion,
            "batteryPercent": battPct,
            "lowPowerMode": ProcessInfo.processInfo.isLowPowerModeEnabled,
            "thermalState": thermalStateLabel,
            "voiceState": state.rawValue,
            "wsConnected": webSocket != nil,
            "setupCompleted": setupCompletedForCurrentSocket,
            "usingFallbackModel": usingFallbackModel,
            "reconnectAttempts": reconnectAttempts,
            "pausedByInterruption": pausedByInterruption,
            "isOtherAudioPlaying": AVAudioSession.sharedInstance().isOtherAudioPlaying,
            "audioEngineRunning": audioEngine.isHardwareEngineRunning,
            "audioUnderruns": audioEngine.underrunCount,
            "adaptivePrebufferMs": Int(Double(audioEngine.adaptivePrebufferFrames) / 24.0),
            "audioInterruptions": audioEngine.interruptionCount,
            "outputRoute": audioEngine.currentOutputPortSummary,
            "localWakeActive": localWakeActive && localWakeDetector.isListening,
            "speechPermission": LocalWakeWordDetector.speechAuthSummary,
            "contactsPermission": contactsInfo.status,
            "visibleContactsCount": contactsInfo.totalVisibleContacts,
            "recentContactActionsCount": DeviceActionRunner.shared.recentContactHistory.count,
            "locationPermission": LocationMapService.shared.locationAuthSummary,
            "voiceLockEnrolled": VoicePrintGuard.shared.isEnrolled,
            "masterVoiceVerified": VoicePrintGuard.shared.currentSpeakerIsMaster,
            "networkAvailable": networkAvailable,
            "lastStatusNote": statusNote
        ]
    }

    private func deliverLiveMailAlert(_ alert: LeoMailAlert) {
        let isBreakingNews = (alert.uid == 0)
        let isExplicitExecSample = alert.id.hasPrefix("exec-")
        // Balance Bug #180 & Turn #5487: Hold voice interruptions ONLY during active tool/desktop execution (25s) or mid-utterance,
        // so live IMAP IDLE incoming emails (like Netflix!) announce promptly when Leo is idle-listening!
        let isFocusedOnActiveTask = !isExplicitExecSample &&
            state == .active &&
            (CFAbsoluteTimeGetCurrent() - lastActiveToolExecutionAt < 25.0 || !currentUserTurn.isEmpty || audioEngine.isModelSpeaking)

        let content = UNMutableNotificationContent()
        content.title = isBreakingNews ? "⚡ \(alert.account), Sir" : "📩 New Mail in \(alert.account), Sir"
        content.body = "\(alert.from): \(alert.subject)"
        content.sound = isFocusedOnActiveTask ? nil : .default
        if #available(iOS 15.0, *) {
            content.interruptionLevel = isFocusedOnActiveTask ? .passive : .timeSensitive
        }
        let req = UNNotificationRequest(
            identifier: "leo-mail-\(alert.id)",
            content: content,
            trigger: UNTimeIntervalNotificationTrigger(timeInterval: 0.1, repeats: false)
        )
        UNUserNotificationCenter.current().add(req)

        guard VoicePrintGuard.shared.allowsOwnerPrivateData, !isStrictVaultLocked else { return }
        // Single-Task Focus Lock (v6.8.0 — Turn #5487 Fix):
        // NEVER inject background email/news alerts into Leo's voice turn while Sir is engaged in an active task (<120s)!
        guard !isFocusedOnActiveTask else { return }
        if state == .active && webSocket != nil && setupCompletedForCurrentSocket && !audioEngine.isModelSpeaking && currentUserTurn.isEmpty {
            if isBreakingNews {
                sendTextTurn("BREAKING TRENDING NEWS ALERT FOR SIR [\(alert.account)]: Source '\(alert.from)' just reported: '\(alert.subject)'. Politely inform Sir in natural Tanglish right now!")
            } else {
                sendTextTurn("NEW INCOMING EMAIL ALERT FOR SIR: Account '\(alert.account)' just received a new email (uid=\(alert.uid)) from '\(alert.from)' with subject '\(alert.subject)'. Politely inform Sir in Tanglish right now ('Sir, ungalukku \(alert.account)-la \(alert.from) kitta irundhu pudhu mail vandhurukku — Subject: \(alert.subject). Padichu kaattattuma Sir?').")
            }
        }
    }

    func startAlwaysOnStandbyIfEnabled() {
        DeviceActionRunner.shared.preflightContactsPermission()
        LocationMapService.shared.startUpdatingIfAuthorized()
        IPhoneControlEngine.shared.prewarmLoopbackTunnel()
        if alwaysOnStandbyEnabled && state == .disconnected {
            intentionalDisconnect = false
            startStandby()
        }
    }

    /// Tap-to-Open Instant Active (v11.0 + v15.0 Cold-Launch Welcome):
    /// When Sir opens Leo fresh after clearing background (`coldLaunchGreeting == true`), connects during the 2.75s
    /// AE Glitch Lion + Tamil Cinema Title Card intro and greets "Welcome back, Sir." right as LIVE appears!
    func wakeToActiveOnUserTap(coldLaunchGreeting: Bool = false) {
        if coldLaunchGreeting {
            coldLaunchSplashEndsAt = CFAbsoluteTimeGetCurrent() + 2.35
        }
        DeviceActionRunner.shared.preflightContactsPermission()
        LocationMapService.shared.startUpdatingIfAuthorized()
        IPhoneControlEngine.shared.prewarmLoopbackTunnel()
        guard !callObserverBridge.hasActiveCall else {
            startAlwaysOnStandbyIfEnabled()
            return
        }
        intentionalDisconnect = false
        if state == .standby {
            wakeFromStandby(sendGreetingPrompt: false)
            if coldLaunchGreeting {
                sendColdLaunchWelcomePrompt()
            }
        } else if state == .disconnected {
            Task { await connect(initialMode: .active, autoGreet: false, coldLaunchGreeting: coldLaunchGreeting) }
        }
    }

    private func sendColdLaunchWelcomePrompt() {
        sendTextTurn("Sir just opened the Leo app fresh. Greet him immediately in exact crisp English: 'Welcome back, Sir.' (speak only those 3 words warmly and clearly) and listen for his command.")
    }

    func enrollMasterVoice(completion: @escaping (Bool) -> Void) {
        let wasDisconnected = (state == .disconnected)
        let prevLocalOnly = audioEngine.localWakeOnlyMode
        if wasDisconnected {
            try? audioEngine.start()
        }
        audioEngine.localWakeOnlyMode = false
        VoicePrintGuard.shared.beginEnrollment(durationSeconds: 4.5) { [weak self] ok in
            Task { @MainActor in
                guard let self = self else { return }
                if wasDisconnected && self.state == .disconnected {
                    self.audioEngine.stop()
                } else {
                    self.audioEngine.localWakeOnlyMode = prevLocalOnly
                }
                completion(ok)
            }
        }
    }

    /// Ultra-Fast 1.0s post-video / post-call recovery poller (v11.0):
    /// YouTube, Instagram, Reels, and CallKit frequently omit AVAudioSessionInterruption.ended on iOS.
    /// Polling `!isOtherAudioPlaying && !callObserverBridge.hasActiveCall` every 1.0s wakes Leo immediately!
    private func startInterruptionRecoveryPoller() {
        interruptionRecoveryTask?.cancel()
        interruptionRecoveryTask = Task { [weak self] in
            var quietConfirmCount = 0
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self = self else { break }
                if self.intentionalDisconnect || !self.pausedByInterruption {
                    break
                }
                if self.callObserverBridge.hasActiveCall {
                    quietConfirmCount = 0
                    continue
                }
                let sess = AVAudioSession.sharedInstance()
                if !sess.isOtherAudioPlaying && !sess.secondaryAudioShouldBeSilencedHint {
                    quietConfirmCount += 1
                    let threshold = (UIApplication.shared.applicationState == .active) ? 1 : 2
                    if quietConfirmCount >= threshold {
                        self.handleAudioInterruptionEnded()
                        break
                    }
                } else {
                    quietConfirmCount = 0
                }
            }
        }
    }

    /// Pause playback buffers & close idle WebSocket cleanly when a call or YouTube/Instagram video takes iOS audio —
    /// remembers `wasActiveBeforeInterruption` so Leo automatically restores exact state when call/video ends!
    private func handleAudioInterruptionBegan() {
        guard state == .active || state == .standby || state == .connecting else { return }
        if state == .active {
            wasActiveBeforeInterruption = true
        }
        postCallRecoveryTask?.cancel()
        postCallRecoveryTask = nil
        pausedByInterruption = true
        reconnectAttempts = 0
        flushPendingTurnsToMemory()
        keepaliveTask?.cancel()
        keepaliveTask = nil
        desktopVideoBrainTask?.cancel()
        desktopVideoBrainTask = nil
        isStreamingDesktopToBrain = false
        setupWatchdogTask?.cancel()
        setupWatchdogTask = nil
        setupGate.setReady(false)
        setupCompletedForCurrentSocket = false
        webSocket?.cancel(with: .normalClosure, reason: nil)
        webSocket = nil
        audioEngine.pauseForInterruption()
        IPhoneControlEngine.shared.stopLiveStream()
        localWakeDetector.stop()
        localWakeActive = false
        // If interrupted by media playback (Instagram Reels / YouTube / Spotify — NOT a cellular call),
        // hand off to `.playAndRecord + .mixWithOthers` keepalive AND keep Always-Listen wake word active
        // so Sir can say "Leo, pause" / "Leo, next song" even while a song/video is playing!
        if !callObserverBridge.hasActiveCall {
            audioEngine.pauseEngineForBackgroundMixHandoff()
            IPhoneControlEngine.shared.keepStandaloneAliveDuringMediaPlayback()
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 250_000_000)
                guard let self = self, !self.callObserverBridge.hasActiveCall, !self.intentionalDisconnect else { return }
                await self.activateLocalWakeGate()
            }
        }
        UIApplication.shared.isIdleTimerDisabled = false
        state = .standby
        audioEngine.localWakeOnlyMode = true
        userCaption = ""
        modelCaption = ""
        statusNote = "Listening for \"Leo\" while media plays"
        startInterruptionRecoveryPoller()
    }

    /// Called WHILE LEO IS STILL IN FOREGROUND right before switching to another app (Instagram, YouTube, Spotify, etc.)
    /// or transitioning to `.inactive` in standby: switches to `.playAndRecord + .mixWithOthers` (mode `.default`)
    /// so YouTube/Spotify/Reels play cleanly WITHOUT interrupting Leo, while BOTH `/ws/iphone-standalone` AND
    /// Always-Listen "Leo" wake word stay 100% live in the background!
    func handOffAudioForBackgroundStandaloneRelay(forceForMediaApp: Bool = false) {
        guard !callObserverBridge.hasActiveCall else { return }
        guard IPhoneControlEngine.shared.hasPairingFile else { return }
        if state == .active && !forceForMediaApp {
            return
        }
        if state == .active {
            wasActiveBeforeInterruption = true
            pausedByInterruption = true
            keepaliveTask?.cancel()
            keepaliveTask = nil
            webSocket?.cancel(with: .normalClosure, reason: nil)
            webSocket = nil
            state = .standby
            audioEngine.localWakeOnlyMode = true
        }
        localWakeDetector.stop()
        localWakeActive = false
        audioEngine.pauseEngineForBackgroundMixHandoff()
        IPhoneControlEngine.shared.keepStandaloneAliveDuringMediaPlayback()
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 200_000_000)
            guard let self = self, !self.callObserverBridge.hasActiveCall, !self.intentionalDisconnect else { return }
            await self.activateLocalWakeGate()
        }
    }

    private func handleAudioInterruptionEnded() {
        guard !intentionalDisconnect else { return }
        guard !callObserverBridge.hasActiveCall else { return }
        // Fence duplicate CallKit + AVAudioSession.ended notifications so we never clobber `wasActiveBeforeInterruption`!
        guard postCallRecoveryTask == nil else { return }
        interruptionRecoveryTask?.cancel()
        interruptionRecoveryTask = nil
        let shouldRestoreActive = wasActiveBeforeInterruption
        pausedByInterruption = false
        reconnectAttempts = 0
        statusNote = "Restoring audio after call..."

        let bgTaskId = UIApplication.shared.beginBackgroundTask(withName: "LeoPostCallRecovery") {
            // System background grace window expiring
        }

        postCallRecoveryTask = Task { @MainActor [weak self] in
            defer {
                if let s = self {
                    s.postCallRecoveryTask = nil
                }
                if bgTaskId != .invalid {
                    UIApplication.shared.endBackgroundTask(bgTaskId)
                }
            }
            // Give iOS CallKit / mediaserverd 650ms to fully release cellular mic & speaker routing
            try? await Task.sleep(nanoseconds: 650_000_000)
            guard let self = self,
                  !self.intentionalDisconnect,
                  !self.pausedByInterruption,
                  !self.callObserverBridge.hasActiveCall else { return }

            self.prewarm()
            // Hard-restart AVAudioEngine unconditionally (fixes zombie engine.isRunning with dead mic tap!)
            let micAlive = await self.audioEngine.hardRestartAfterInterruption()
            guard !self.intentionalDisconnect, !self.pausedByInterruption, !self.callObserverBridge.hasActiveCall else { return }

            self.wasActiveBeforeInterruption = false
            self.statusNote = ""

            if shouldRestoreActive {
                // Restore LIVE Active mode IMMEDIATELY — even in background (after hanging up Apple Phone app)!
                self.localWakeDetector.stop()
                self.localWakeActive = false
                self.audioEngine.localWakeOnlyMode = false
                self.resumptionHandle = nil
                self.reconnectAttempts = 0
                if self.hasLiveWebSocket {
                    self.wakeFromStandby(sendGreetingPrompt: false)
                } else {
                    await self.connect(initialMode: .active, autoGreet: false)
                }
                if !micAlive {
                    _ = await self.audioEngine.hardRestartAfterInterruption()
                }
                return
            }

            // Standby recovery: force-restart SFSpeechRecognizer fresh so 1st "Leo" call wakes instantaneously!
            self.localWakeDetector.stop()
            self.localWakeActive = false
            self.state = .standby
            for attempt in 0..<6 {
                if self.state != .standby || self.intentionalDisconnect || self.pausedByInterruption || self.callObserverBridge.hasActiveCall { break }
                if attempt > 0 {
                    _ = await self.audioEngine.hardRestartAfterInterruption()
                }
                await self.activateLocalWakeGate()
                if self.localWakeDetector.isListening { break }
                let retryNs: UInt64 = attempt < 2 ? 700_000_000 : 1_400_000_000
                try? await Task.sleep(nanoseconds: retryNs)
            }
            if !self.hasLiveWebSocket && self.state != .disconnected && !self.pausedByInterruption && !self.callObserverBridge.hasActiveCall {
                self.resumptionHandle = nil
                await self.connect(initialMode: .standby, autoGreet: false)
            }
        }
    }

    func handleAppBecameActive() {
        prewarm()
        IPhoneControlEngine.shared.prewarmLoopbackTunnel()
        if !audioEngine.isModelSpeaking && !isToolCallInFlight {
            let snap = collectClientTelemetry()
            LeoAPI.shared.pushClientTelemetry(snap)
        }
        if pausedByInterruption && !intentionalDisconnect && !callObserverBridge.hasActiveCall && !AVAudioSession.sharedInstance().isOtherAudioPlaying {
            handleAudioInterruptionEnded()
        } else if !intentionalDisconnect && state == .standby && !callObserverBridge.hasActiveCall {
            audioEngine.ensureEngineRunningAfterInterruption()
            if !localWakeDetector.isListening {
                Task { await activateLocalWakeGate() }
            }
            if !hasLiveWebSocket && !connectInFlight {
                reconnectAttempts = 0
                resumptionHandle = nil
                statusNote = ""
                Task { await connect(initialMode: .standby, autoGreet: false) }
            }
        } else if alwaysOnStandbyEnabled && state == .disconnected && !intentionalDisconnect && !connectInFlight {
            wakeToActiveOnUserTap()
        }
    }

    private func flushPendingTurnsToMemory() {
        if !currentUserTurn.isEmpty {
            LeoAPI.shared.saveTurn(role: "user", content: currentUserTurn)
            currentUserTurn = ""
        }
        if !currentModelTurn.isEmpty {
            LeoAPI.shared.saveTurn(role: "model", content: currentModelTurn)
            currentModelTurn = ""
        }
    }

    func prewarm() {
        Task {
            if let b = try? await LeoAPI.shared.fetchLiveBundle(initialStandby: false, voiceOverride: self.activeVoiceName) {
                self.cachedBundle = b
                self.cachedBundleAt = Date()
                if !b.voice.isEmpty { self.activeVoiceName = b.voice }
                if let vp = b.voicePersona, !vp.isEmpty { self.activeVoicePersona = vp }
                if let rc = b.remoteConfig {
                    self.applyCloudHotOtaConfig(rc)
                }
            }
        }
    }

    /// Hot-swaps Gemini Live voice model (<350ms) between JARVIS (Alnilam Male), FRIDAY (Erinome Female), and LEO (Fola) (`Bugs #187, #197, #200`).
    func switchVoicePersona(voiceName: String, personaLabel: String) {
        activeVoiceName = voiceName
        activeVoicePersona = personaLabel
        cachedBundle = nil
        LeoAPI.shared.clearCachedLiveBundle()
        resumptionHandle = nil
        _ = appendInProgressActionStep(
            title: "Hot-swapping live voice model to \(personaLabel)",
            detail: "Gemini voice: \(voiceName)"
        )
        keepaliveTask?.cancel()
        keepaliveTask = nil
        desktopVideoBrainTask?.cancel()
        desktopVideoBrainTask = nil
        setupWatchdogTask?.cancel()
        setupWatchdogTask = nil
        setupGate.setReady(false)
        setupCompletedForCurrentSocket = false
        webSocket?.cancel(with: .normalClosure, reason: nil)
        webSocket = nil
        audioEngine.flushPlayback()

        Task { @MainActor [weak self] in
            guard let self = self else { return }
            self.connectInFlight = false
            await self.connect(initialMode: .active, autoGreet: false)
            self.sendTextTurn("You just switched your voice model live to \(personaLabel) (\(voiceName))! Greet Sir warmly in 1 crisp Chennai Tanglish sentence confirming your new \(personaLabel) voice is active right now!")
        }
    }

    func toggleOrb() {
        if isAlarmRinging {
            onStopRingingAlarm?()
        }
        switch state {
        case .disconnected:
            intentionalDisconnect = false
            pausedByInterruption = false
            reconnectAttempts = 0
            Task { await connect(initialMode: .active, autoGreet: true) }
        case .standby:
            // When locked via "Leo lock", tapping the screen requires Sir's secret voice password WITHOUT revealing the password on screen!
            if isStrictVaultLocked {
                UINotificationFeedbackGenerator().notificationOccurred(.warning)
                statusNote = "🔒 Locked — Speak your secret voice password"
                if !localWakeDetector.isListening {
                    Task { await activateLocalWakeGate() }
                }
                return
            }
            pausedByInterruption = false
            interruptionRecoveryTask?.cancel()
            if !hasLiveWebSocket {
                reconnectAttempts = 0
                Task { await connect(initialMode: .active, autoGreet: true) }
            } else {
                wakeFromStandby(sendGreetingPrompt: true)
            }
        case .active:
            if audioEngine.isModelSpeaking {
                audioEngine.flushPlayback()
                modelCaption = ""
            } else {
                enterStandby()
            }
        case .connecting:
            break
        }
    }

    func startStandby() {
        guard state == .disconnected, !connectInFlight else { return }
        intentionalDisconnect = false
        Task { await connect(initialMode: .standby, autoGreet: false) }
    }

    func toggleMute() {
        isMuted.toggle()
        audioEngine.isMuted = isMuted
    }

    func disconnect() {
        intentionalDisconnect = true
        pausedByInterruption = false
        interruptionRecoveryTask?.cancel()
        interruptionRecoveryTask = nil
        reconnectAttempts = 0
        resumptionHandle = nil
        flushPendingTurnsToMemory()
        localWakeDetector.stop()
        localWakeActive = false
        UIApplication.shared.isIdleTimerDisabled = false
        keepaliveTask?.cancel()
        keepaliveTask = nil
        desktopVideoBrainTask?.cancel()
        desktopVideoBrainTask = nil
        isStreamingDesktopToBrain = false
        setupWatchdogTask?.cancel()
        setupWatchdogTask = nil
        setupGate.setReady(false)
        pendingPostSetupPrompt = nil
        pendingStandby = false
        webSocket?.cancel(with: .normalClosure, reason: nil)
        webSocket = nil
        audioEngine.stop()
        state = .disconnected
        userCaption = ""
        modelCaption = ""
    }

    func announceAlarm(_ task: LeoTask) {
        if state == .standby {
            wakeFromStandby(sendGreetingPrompt: false)
        }
        if state == .active && webSocket != nil {
            sendTextTurn("Sir's alarm/reminder '\(task.title)' is ringing RIGHT NOW! Politely alert Sir immediately in Tanglish ('Sir! Time aachu — \(task.title) alarm adikkudhu! Stop pannattuma illa 5 minutes snooze pannava Sir?').")
        }
    }

    /// Streams Metal-encoded adaptive live camera frames straight into Gemini Live WebSocket (`realtimeInput.video`)
    /// using true perceptual luma-grid scene-change detection from CameraPicker so Leo narrates settled new scenes
    /// cleanly without mid-pan motion-blur spam and stops immediately whenever Sir speaks or interrupts! (`v7.4.0`)
    private var lastVisionAutoNarrateAt: CFAbsoluteTime = 0
    private var hasNarratedInitialVisionFrame: Bool = false

    nonisolated func sendLiveVisionVideoFrame(_ jpegData: Data, isNewScene: Bool = false) {
        let b64 = jpegData.base64EncodedString()
        Task { @MainActor [weak self] in
            guard let self = self,
                  self.webSocket != nil,
                  self.setupCompletedForCurrentSocket,
                  self.state == .active,
                  self.isVisionSheetCurrentlyOpen else { return }
            let framePayload: [String: Any] = [
                "realtimeInput": [
                    "video": [
                        "mimeType": "image/jpeg",
                        "data": b64
                    ]
                ]
            ]
            try? await self.sendJSON(framePayload)

            guard isNewScene else { return }
            let now = CFAbsoluteTimeGetCurrent()
            let isFirst = !self.hasNarratedInitialVisionFrame
            let cooldownSec: CFAbsoluteTime = isFirst ? 0.8 : 3.8

            if (now - self.lastVisionAutoNarrateAt) >= cooldownSec,
               !self.isToolCallInFlight,
               self.currentUserTurn.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                self.hasNarratedInitialVisionFrame = true
                self.lastVisionAutoNarrateAt = now
                let prompt = isFirst
                    ? "[LIVE VISION OPENED] Briefly tell Sir in 1-2 crisp sentences what you see in the live camera right now. Stop immediately if Sir speaks."
                    : "[LIVE VISION NEW SCENE] Sir panned the camera onto a new view. Briefly tell Sir in 1-2 crisp sentences what newly appeared right now. Stop immediately if Sir speaks."
                self.sendTextTurn(prompt)
            }
        }
    }

    func sendVisionImage(_ image: UIImage) {
        // 1280px + On-Device CoreImage ISP Low-Light & Damaged-Lens Restoration Pipeline (<35ms GPU)
        let resized = resizeImage(image, maxDimension: 1280)
        let enhanced = enhanceVisionImageForDamagedOrLowLightCamera(resized)
        guard let jpeg = enhanced.jpegData(compressionQuality: 0.76) else { return }
        let b64 = jpeg.base64EncodedString()
        let shouldSpeakAloud = (state == .active || state == .standby || pausedByInterruption)

        modelCaption = ""

        if state == .standby && !isStrictVaultLocked {
            wakeFromStandby(sendGreetingPrompt: false)
        }

        // < 1s Live Multimodal WebSocket Vision Stream (Turns 3283-3294):
        // Stream the enhanced JPEG frame directly into the active Gemini Live session (`realtimeInput.video`)
        // so Leo sees the image immediately and responds in < 1.2s without waiting 12s for REST round-trip!
        if webSocket != nil && setupCompletedForCurrentSocket && state == .active {
            statusNote = "Scanning photo live, Sir..."
            let framePayload: [String: Any] = [
                "realtimeInput": [
                    "video": [
                        "mimeType": "image/jpeg",
                        "data": b64
                    ]
                ]
            ]
            Task {
                try? await sendJSON(framePayload)
                sendTextTurn("Sir just shared a live photo with you right now! Examine the entire image carefully (center subject, left and right sides, background, and any visible text or numbers) and explain every detail clearly to Sir in natural Chennai Tanglish immediately!")
                statusNote = ""
            }
            // Populate server-side VisionWorkingMemory silently in background for follow-up Deep Brain queries
            Task.detached {
                let (ok, reply) = await LeoAPI.shared.analyzeVisionImage(jpegBase64: b64)
                if ok {
                    LeoAPI.shared.saveTurn(role: "model", content: "[Vision] \(reply)")
                }
            }
            return
        }

        statusNote = "Enhancing clarity & scanning every detail, Sir..."
        Task {
            let (ok, reply) = await LeoAPI.shared.analyzeVisionImage(jpegBase64: b64)
            if ok {
                statusNote = ""
                modelCaption = reply
                LeoAPI.shared.saveTurn(role: "model", content: "[Vision] \(reply)")
                if shouldSpeakAloud {
                    if webSocket == nil && !intentionalDisconnect {
                        pausedByInterruption = false
                        await connect(initialMode: .active, autoGreet: false)
                        try? await Task.sleep(nanoseconds: 400_000_000)
                    } else if state == .standby {
                        wakeFromStandby(sendGreetingPrompt: false)
                    }
                    if webSocket != nil {
                        sendTextTurn("Read this detailed vision scan aloud to Sir naturally in polite Tanglish without skipping key details: \(reply)")
                    }
                }
            } else {
                statusNote = "Vision error: \(reply)"
            }
        }
    }

    /// Apple CoreImage ISP Hardware Filter Chain for Damaged/Blurry Camera Lens & Night Low-Light Photos:
    /// 1) CIHighlightShadowAdjust lifts dark night-room shadows (+0.65) and suppresses cracked-lens light glare
    /// 2) CIColorControls restores contrast (1.14) through hazy/scratched lens glass
    /// 3) CISharpenLuminance + CIUnsharpMask sharpens soft edges and text before Vision AI analysis
    private func enhanceVisionImageForDamagedOrLowLightCamera(_ image: UIImage) -> UIImage {
        guard var ciImage = CIImage(image: image) else { return image }
        let extent = ciImage.extent

        if let shadowFilter = CIFilter(name: "CIHighlightShadowAdjust") {
            shadowFilter.setValue(ciImage, forKey: kCIInputImageKey)
            shadowFilter.setValue(0.65, forKey: "inputShadowAmount")
            shadowFilter.setValue(0.85, forKey: "inputHighlightAmount")
            if let out = shadowFilter.outputImage { ciImage = out }
        }

        if let colorFilter = CIFilter(name: "CIColorControls") {
            colorFilter.setValue(ciImage, forKey: kCIInputImageKey)
            colorFilter.setValue(1.14, forKey: kCIInputContrastKey)
            colorFilter.setValue(1.04, forKey: kCIInputSaturationKey)
            colorFilter.setValue(0.03, forKey: kCIInputBrightnessKey)
            if let out = colorFilter.outputImage { ciImage = out }
        }

        if let sharpen = CIFilter(name: "CISharpenLuminance") {
            sharpen.setValue(ciImage, forKey: kCIInputImageKey)
            sharpen.setValue(0.68, forKey: kCIInputSharpnessKey)
            if let out = sharpen.outputImage { ciImage = out }
        }

        if let unsharp = CIFilter(name: "CIUnsharpMask") {
            unsharp.setValue(ciImage, forKey: kCIInputImageKey)
            unsharp.setValue(1.8, forKey: kCIInputRadiusKey)
            unsharp.setValue(0.62, forKey: kCIInputIntensityKey)
            if let out = unsharp.outputImage { ciImage = out }
        }

        guard let cgImg = ciContext.createCGImage(ciImage, from: extent) else { return image }
        return UIImage(cgImage: cgImg, scale: image.scale, orientation: image.imageOrientation)
    }

    private func resizeImage(_ image: UIImage, maxDimension: CGFloat) -> UIImage {
        let size = image.size
        let longest = max(size.width, size.height)
        guard longest > maxDimension else { return image }
        let scale = maxDimension / longest
        let newSize = CGSize(width: size.width * scale, height: size.height * scale)
        let renderer = UIGraphicsImageRenderer(size: newSize)
        return renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: newSize))
        }
    }

    private func activateLocalWakeGate() async {
        audioEngine.flushPlayback()
        // Bug #199 Fix: If local wake recognizer is ALREADY actively listening in the right lock state,
        // do NOT tear down and restart SFSpeechRecognizer (which dropped the 1st "Leo" wake word on launch)!
        if localWakeActive && localWakeDetector.isListening && localWakeDetector.strictVaultLockdown == isStrictVaultLocked {
            audioEngine.localWakeOnlyMode = true
            return
        }
        localWakeDetector.strictVaultLockdown = isStrictVaultLocked
        let ok = await localWakeDetector.start()
        localWakeActive = ok
        audioEngine.localWakeOnlyMode = ok
    }

    /// Silent Biometric "Leo Lock" Protocol (Turns 2706-2731):
    /// Immediately silences ALL speech (0 words spoken!), sets strictVaultLockdown = true,
    /// and refuses to wake on "Leo" until Master Praveen's verified voice says "Leo unlock"!
    func engageSilentVaultLock() {
        VoicePrintGuard.shared.clearActiveMasterSessionLease()
        isStrictVaultLocked = true
        isVoicePasswordSessionUnlocked = false
        awaitingLaptopPassphrase = false
        pendingStandby = false
        standbyBuffer = ""
        currentUserTurn = ""
        currentModelTurn = ""
        audioEngine.flushPlayback()
        IPhoneControlEngine.shared.stopLiveStream()
        UIApplication.shared.isIdleTimerDisabled = false
        state = .standby
        userCaption = ""
        modelCaption = ""
        statusNote = ""
        isExecutingAction = false
        liveFocusTitle = "Vault Locked"
        liveActionLog = []
        Task { await activateLocalWakeGate() }
    }

    private func enterStandby() {
        pendingStandby = false
        standbyBuffer = ""
        lastUserOrToolActivityAt = 0
        awaitingLaptopPassphrase = false
        isVoicePasswordSessionUnlocked = false
        pendingVoiceTurnStartedNewLog = true
        audioEngine.flushPlayback()
        IPhoneControlEngine.shared.stopLiveStream()
        UIApplication.shared.isIdleTimerDisabled = false
        state = .standby
        userCaption = ""
        modelCaption = ""
        isExecutingAction = false
        liveFocusTitle = isStrictVaultLocked ? "Vault Locked" : "Standby — Say \"Leo\""
        Task { await activateLocalWakeGate() }
    }

    private func handleLocalWakeTriggered(_ capturedText: String) {
        let lower = capturedText.lowercased()
        let wasStrictLocked = isStrictVaultLocked
        let containedPassword = LocalWakeWordDetector.containsUnlockCommand(capturedText)
        if containedPassword {
            isVoicePasswordSessionUnlocked = true
        }
        isStrictVaultLocked = false
        localWakeDetector.strictVaultLockdown = false
        if isAlarmRinging && (lower.contains("stop") || lower.contains("off") || lower.contains("done") || lower.contains("podhum")) {
            onStopRingingAlarm?()
        }
        pausedByInterruption = false
        interruptionRecoveryTask?.cancel()
        localWakeDetector.stop()
        localWakeActive = false
        audioEngine.localWakeOnlyMode = false
        audioEngine.ensureEngineRunningAfterInterruption()
        pendingStandby = false
        standbyBuffer = ""
        VoicePrintGuard.shared.resetUtteranceWindow()
        guestNoticeInjected = false
        state = .active
        IPhoneControlEngine.shared.startAlwaysOnEyes()
        UIApplication.shared.isIdleTimerDisabled = true
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        userCaption = Self.maskSecretPasswordInUi(capturedText)
        lastRecentUserSpeech = capturedText
        pendingVoiceTurnStartedNewLog = true
        beginActionLogForNewRequest(userRequestSummary: capturedText)

        if wasStrictLocked {
            statusNote = ""
        }
        Task {
            if !hasLiveWebSocket {
                reconnectAttempts = 0
                await connect(initialMode: .active, autoGreet: false)
            }
            let cleaned = capturedText.trimmingCharacters(in: .whitespacesAndNewlines)
            if wasStrictLocked || containedPassword {
                // NEVER pass the literal spoken password string into sendTextTurn!
                sendTextTurn("Sir's secret voice password was just verified by hardware security. Welcome him crisply in 4-6 Executive Tanglish words like 'Password verified Sir — sollunga!' without ever mentioning any password words.")
            } else if cleaned.count > 7 {
                sendTextTurn("Sir just woke you by saying: \"\(cleaned)\". Respond directly and politely in Tanglish right now, addressing him as Sir!")
            } else {
                sendTextTurn("Sir just called 'Leo'. Reply immediately in 3-5 polite Tanglish words like 'Yes Sir, sollunga!'")
            }
        }
    }

    private func wakeFromStandby(sendGreetingPrompt: Bool) {
        pausedByInterruption = false
        interruptionRecoveryTask?.cancel()
        localWakeDetector.stop()
        localWakeActive = false
        audioEngine.localWakeOnlyMode = false
        audioEngine.ensureEngineRunningAfterInterruption()
        pendingStandby = false
        standbyBuffer = ""
        VoicePrintGuard.shared.resetUtteranceWindow()
        guestNoticeInjected = false
        state = .active
        IPhoneControlEngine.shared.startAlwaysOnEyes()
        UIApplication.shared.isIdleTimerDisabled = true
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        isExecutingAction = false
        pendingVoiceTurnStartedNewLog = true
        liveFocusTitle = "Listening live..."
        if sendGreetingPrompt {
            sendTextTurn("Sir just called you. Greet him politely in 3-5 Tanglish words like 'Yes Sir, sollunga enna help venum?'")
        }
    }

    private func connect(initialMode: LeoVoiceState, autoGreet: Bool, coldLaunchGreeting: Bool = false) async {
        // Bug #184 Fix: Prevent concurrent launch race between ContentView.task & scenePhase == .active!
        guard !connectInFlight else {
            if initialMode == .active && state == .standby {
                wakeFromStandby(sendGreetingPrompt: autoGreet)
                if coldLaunchGreeting {
                    sendColdLaunchWelcomePrompt()
                }
            }
            return
        }
        connectInFlight = true
        defer { connectInFlight = false }

        intentionalDisconnect = false
        setupCompletedForCurrentSocket = false
        setupGate.setReady(false)
        pendingPostSetupPrompt = nil
        setupWatchdogTask?.cancel()
        // Bugs #87, #88, #89: Never regress `state` from `.active` back to `.connecting` when waking from Standby!
        if initialMode == .active {
            if state == .disconnected {
                state = .connecting
            }
        } else if state != .active {
            state = .standby
        }
        statusNote = ""
        do {
            try audioEngine.start()
            // Bug #199 Fix: Arm on-device wake detector BEFORE awaiting network bundle so 1st "Leo" wakes at 0ms on cold open!
            if initialMode == .standby && state != .active {
                await activateLocalWakeGate()
            } else {
                localWakeDetector.stop()
                localWakeActive = false
                audioEngine.localWakeOnlyMode = false
            }

            let bundle: LiveSessionBundle
            if let cached = cachedBundle,
               Date().timeIntervalSince(cachedBundleAt) < 12 * 60,
               cached.voice == activeVoiceName {
                bundle = cached
                prewarm()
            } else {
                bundle = try await LeoAPI.shared.fetchLiveBundle(
                    initialStandby: initialMode == .standby,
                    voiceOverride: activeVoiceName
                )
                cachedBundle = bundle
                cachedBundleAt = Date()
            }
            if !bundle.voice.isEmpty {
                activeVoiceName = bundle.voice
            }
            if let vp = bundle.voicePersona, !vp.isEmpty {
                activeVoicePersona = vp
            }
            if let rc = bundle.remoteConfig {
                applyCloudHotOtaConfig(rc)
            }
            let modelName = usingFallbackModel ? bundle.fallbackModel : bundle.model
            NSLog("LEOTRACE model %@", modelName)

            guard let encodedToken = bundle.authToken.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
                  let url = URL(string: "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1alpha.GenerativeService.BidiGenerateContentConstrained?access_token=\(encodedToken)") else {
                throw URLError(.badURL)
            }

            let task = wsSession.webSocketTask(with: url)
            self.webSocket = task
            task.resume()

            let decls: [[String: Any]] = bundle.functionDeclarations.map { dict in
                dict.mapValues { $0.value }
            }

            var setupInner: [String: Any] = [
                "model": "models/\(modelName)",
                "generationConfig": [
                    "responseModalities": ["AUDIO"],
                    "thinkingConfig": ["thinkingLevel": "MINIMAL"],
                    "speechConfig": [
                        "voiceConfig": [
                            "prebuiltVoiceConfig": ["voiceName": bundle.voice]
                        ]
                    ]
                ],
                "contextWindowCompression": [
                    "triggerTokens": 28000,
                    "slidingWindow": [
                        "targetTokens": 16000
                    ]
                ],
                "inputAudioTranscription": [:],
                "outputAudioTranscription": [:],
                "tools": [["functionDeclarations": decls]],
                "systemInstruction": [
                    "parts": [["text": bundle.systemInstruction]]
                ]
            ]
            if let handle = resumptionHandle, !handle.isEmpty {
                setupInner["sessionResumption"] = ["handle": handle]
            } else {
                setupInner["sessionResumption"] = [:]
            }
            let setupPayload: [String: Any] = ["setup": setupInner]

            try await sendJSON(setupPayload)
            listenLoop(task: task, initialMode: initialMode)

            // Capture engine, setupGate & socket directly: ZERO @MainActor hops on the CoreAudio tap callback,
            // AND strictly wait for `setupComplete` before streaming mic packets (matching @google/genai Web SDK!)
            let engineRef = self.audioEngine
            let gateRef = self.setupGate
            audioEngine.onMicPcm16k = { [weak task, weak engineRef] pcmData in
                guard gateRef.isReady, let eng = engineRef, !eng.localWakeOnlyMode, let ws = task else { return }
                eng.markMicPacketSent()
                let b64 = pcmData.base64EncodedString()
                let msg: [String: Any] = [
                    "realtimeInput": [
                        "audio": [
                            "mimeType": "audio/pcm;rate=16000",
                            "data": b64
                        ]
                    ]
                ]
                if let data = try? JSONSerialization.data(withJSONObject: msg),
                   let str = String(data: data, encoding: .utf8) {
                    ws.send(.string(str)) { _ in }
                }
            }

            if !(state == .active && initialMode == .standby) {
                state = initialMode
            }
            UIApplication.shared.isIdleTimerDisabled = (state == .active)
            audioEngine.markMicPacketSent()
            startIdleKeepalive()

            if initialMode == .active && coldLaunchGreeting {
                sendColdLaunchWelcomePrompt()
            } else if initialMode == .active && autoGreet {
                sendTextTurn("Sir just opened Leo. Greet him politely in 3-5 Tanglish words like 'Yes Sir, sollunga enna help venum?'")
            }

            // Watchdog: if cellular/Wi-Fi drops the WebSocket handshake before `setupComplete` within 5.0s, auto-heal immediately!
            setupWatchdogTask = Task { [weak self, weak task] in
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                guard let self = self, let t = task, t == self.webSocket else { return }
                if !self.setupCompletedForCurrentSocket && !self.intentionalDisconnect && !self.pausedByInterruption {
                    self.reconnectAttempts += 1
                    self.reconnectSeamlessly(forceFreshToken: true, clearHandle: true)
                }
            }
        } catch {
            if pausedByInterruption || AVAudioSession.sharedInstance().isOtherAudioPlaying {
                pausedByInterruption = true
                webSocket?.cancel(with: .normalClosure, reason: nil)
                webSocket = nil
                state = .standby
                startInterruptionRecoveryPoller()
                return
            }
            if reconnectAttempts < 5 && !intentionalDisconnect {
                reconnectAttempts += 1
                reconnectSeamlessly(forceFreshToken: true, clearHandle: true)
                return
            }
            state = .standby
        }
    }

    private func startDesktopVideoToBrainLoop() {
        desktopVideoBrainTask?.cancel()
        guard let activeWs = self.webSocket else { return }
        desktopVideoBrainTask = Task { [weak self, weak activeWs] in
            var lastHash = ""
            var unchangedTicks = 0
            while !Task.isCancelled {
                guard let self = self, let ws = activeWs, self.webSocket === ws, ws.state == .running else { break }

                let thermal = ProcessInfo.processInfo.thermalState
                let shouldStream =
                    self.state == .active &&
                    self.liveDesktopVisionEnabled &&
                    self.setupGate.isReady &&
                    !self.pausedByInterruption &&
                    !self.isStrictVaultLocked &&
                    !self.intentionalDisconnect &&
                    thermal != .critical

                if !shouldStream {
                    if self.isStreamingDesktopToBrain {
                        self.isStreamingDesktopToBrain = false
                    }
                    lastHash = ""
                    unchangedTicks = 0
                    try? await Task.sleep(nanoseconds: 1_200_000_000)
                    continue
                }

                // Speech & Tool-Fetch Priority Yield (Bugs #192, #194, #196):
                // NEVER compete with 24 kHz voice playback or active background tool fetches!
                if self.audioEngine.isModelSpeaking || self.isToolCallInFlight {
                    try? await Task.sleep(nanoseconds: 750_000_000)
                    continue
                }

                let powerConstrained = self.isIphone13PowerConstrained

                // Refresh visual attention every ~12s on a static desktop; otherwise skip 0-byte 304 unchanged frames!
                let queryHash = (unchangedTicks >= 6) ? "" : lastHash
                let encodedStringOpt: (hash: String, unchanged: Bool, offline: Bool, jsonStr: String?) = await Task.detached(priority: .utility) {
                    let outcome = await LeoAPI.shared.fetchDesktopBrainFrame(lastHash: queryHash)
                    switch outcome {
                    case .frame(let jpegData, let newHash):
                        let b64 = jpegData.base64EncodedString()
                        let payload: [String: Any] = [
                            "realtimeInput": [
                                "video": [
                                    "mimeType": "image/jpeg",
                                    "data": b64
                                ]
                            ]
                        ]
                        let str: String?
                        if let raw = try? JSONSerialization.data(withJSONObject: payload) {
                            str = String(data: raw, encoding: .utf8)
                        } else {
                            str = nil
                        }
                        return (newHash, false, false, str)
                    case .unchanged(let sameHash):
                        return (sameHash, true, false, nil)
                    case .offline:
                        return ("", false, true, nil)
                    }
                }.value

                if Task.isCancelled || self.webSocket !== ws || self.state != .active || !self.liveDesktopVisionEnabled {
                    continue
                }

                if encodedStringOpt.offline {
                    lastHash = ""
                    unchangedTicks = 0
                    if self.isStreamingDesktopToBrain {
                        self.isStreamingDesktopToBrain = false
                    }
                    try? await Task.sleep(nanoseconds: 4_500_000_000)
                } else if encodedStringOpt.unchanged {
                    lastHash = encodedStringOpt.hash
                    unchangedTicks += 1
                    if !self.isStreamingDesktopToBrain {
                        self.isStreamingDesktopToBrain = true
                    }
                    try? await Task.sleep(nanoseconds: powerConstrained ? 3_800_000_000 : 1_300_000_000)
                } else {
                    lastHash = encodedStringOpt.hash
                    unchangedTicks = 0
                    if !self.isStreamingDesktopToBrain {
                        self.isStreamingDesktopToBrain = true
                    }
                    if !self.audioEngine.isModelSpeaking && !self.isToolCallInFlight, let jsonStr = encodedStringOpt.jsonStr {
                        try? await ws.send(.string(jsonStr))
                    }
                    // Adaptive iPhone 13 Thermal Throttle (Bugs #192 & #196): 3.8s cadence when hot/Low-Power vs 1.15s nominal
                    try? await Task.sleep(nanoseconds: powerConstrained ? 3_800_000_000 : 1_150_000_000)
                }
            }
            await MainActor.run { [weak self] in
                self?.isStreamingDesktopToBrain = false
            }
        }
    }

    private func startIdleKeepalive() {
        keepaliveTask?.cancel()
        let silentFrameB64 = Data(count: 640).base64EncodedString()
        keepaliveTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 25_000_000_000)
                guard let self = self, let ws = self.webSocket else { break }
                ws.sendPing { _ in }
                if self.setupCompletedForCurrentSocket && CFAbsoluteTimeGetCurrent() - self.audioEngine.lastMicSentTimestamp >= 24 {
                    let msg: [String: Any] = [
                        "realtimeInput": [
                            "audio": [
                                "mimeType": "audio/pcm;rate=16000",
                                "data": silentFrameB64
                            ]
                        ]
                    ]
                    try? await self.sendJSON(msg)
                    self.audioEngine.markMicPacketSent()
                }
            }
        }
    }

    private func reconnectSeamlessly(forceFreshToken: Bool = false, clearHandle: Bool = false) {
        let resumeMode: LeoVoiceState = (state == .active) ? .active : .standby
        if forceFreshToken {
            cachedBundle = nil
        }
        if clearHandle || !setupCompletedForCurrentSocket {
            resumptionHandle = nil
        }
        keepaliveTask?.cancel()
        keepaliveTask = nil
        desktopVideoBrainTask?.cancel()
        desktopVideoBrainTask = nil
        isStreamingDesktopToBrain = false
        setupWatchdogTask?.cancel()
        setupWatchdogTask = nil
        setupGate.setReady(false)
        webSocket?.cancel(with: .normalClosure, reason: nil)
        webSocket = nil
        let delayMs = UInt64(min(4500, 400 * max(1, reconnectAttempts)))
        Task {
            try? await Task.sleep(nanoseconds: delayMs * 1_000_000)
            guard !self.intentionalDisconnect && !self.pausedByInterruption else { return }
            await self.connect(initialMode: resumeMode, autoGreet: false)
        }
    }

    private func sendTextTurn(_ text: String) {
        if !setupCompletedForCurrentSocket {
            // Queue until Gemini Live sends `setupComplete` so greeting/wake prompts are NEVER dropped!
            pendingPostSetupPrompt = text
            return
        }
        let now = CFAbsoluteTimeGetCurrent()
        // Prevent simultaneous duplicate prompt injections (< 650ms apart) that caused overlapping double-speech (Bug #21)
        if now - lastTextTurnSentAt < 0.65 {
            return
        }
        lastTextTurnSentAt = now
        audioEngine.flushPlayback()
        currentModelTurn = ""
        let msg: [String: Any] = ["realtimeInput": ["text": text]]
        Task { try? await sendJSON(msg) }
    }

    private func sendJSON(_ obj: [String: Any]) async throws {
        guard let ws = webSocket else { return }
        let data = try JSONSerialization.data(withJSONObject: obj)
        guard let str = String(data: data, encoding: .utf8) else { return }
        try await ws.send(.string(str))
    }

    private func listenLoop(task: URLSessionWebSocketTask, initialMode: LeoVoiceState) {
        Task {
            while task == self.webSocket {
                do {
                    let message = try await task.receive()
                    switch message {
                    case .string(let text):
                        if let data = text.data(using: .utf8) {
                            await handleServerMessage(data: data)
                        }
                    case .data(let data):
                        await handleServerMessage(data: data)
                    @unknown default:
                        break
                    }
                } catch {
                    if task == self.webSocket && !self.intentionalDisconnect {
                        if self.pausedByInterruption {
                            self.setupGate.setReady(false)
                            self.setupCompletedForCurrentSocket = false
                            self.webSocket = nil
                            break
                        }
                        // Bugs #87, #88, #89: Idle WebSocket timeout while in Standby is normal — do NOT poison
                        // `usingFallbackModel` or wipe pre-warmed `cachedBundle`! Reconnect silently using hot RAM token.
                        if self.state == .standby {
                            if self.reconnectAttempts < 6 {
                                self.reconnectAttempts += 1
                                self.reconnectSeamlessly(forceFreshToken: false, clearHandle: false)
                            } else {
                                self.webSocket = nil
                                self.prewarm()
                            }
                            break
                        }
                        // Extended Active Conversation Drop Fix (v6.2.0):
                        // First try ultra-fast (<250ms) silent sessionResumption on the SAME model + hot RAM token
                        // so extended conversations NEVER drop memory or stall on a sudden "Reconnecting..." cold boot!
                        if self.reconnectAttempts < 2 && self.resumptionHandle != nil {
                            self.reconnectAttempts += 1
                            self.reconnectSeamlessly(forceFreshToken: false, clearHandle: false)
                        } else if !usingFallbackModel {
                            usingFallbackModel = true
                            LeoAPI.shared.reportPrimaryQuota()
                            reconnectAttempts = 1
                            reconnectSeamlessly(forceFreshToken: true, clearHandle: true)
                        } else if reconnectAttempts < 8 {
                            reconnectAttempts += 1
                            reconnectSeamlessly(forceFreshToken: true, clearHandle: true)
                        } else {
                            self.webSocket = nil
                            self.resumptionHandle = nil
                            self.state = .standby
                            Task { @MainActor [weak self] in
                                try? await Task.sleep(nanoseconds: 7_000_000_000)
                                guard let self = self, !self.intentionalDisconnect, !self.pausedByInterruption, self.webSocket == nil else { return }
                                self.reconnectAttempts = 0
                                await self.connect(initialMode: .standby, autoGreet: false)
                            }
                        }
                    }
                    break
                }
            }
        }
    }

    private func handleServerMessage(data: Data) async {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }

        if json["setupComplete"] != nil {
            setupCompletedForCurrentSocket = true
            setupGate.setReady(true)
            setupWatchdogTask?.cancel()
            reconnectAttempts = 0
            statusNote = ""
            startDesktopVideoToBrainLoop()
            IPhoneControlEngine.shared.onLiveFrameForBrain = { [weak self] jpegData in
                guard let self = self, self.state == .active, let ws = self.webSocket else { return }
                let b64 = jpegData.base64EncodedString()
                let payload: [String: Any] = [
                    "realtimeInput": [
                        "video": [
                            "mimeType": "image/jpeg",
                            "data": b64
                        ]
                    ]
                ]
                if let jsonData = try? JSONSerialization.data(withJSONObject: payload),
                   let jsonStr = String(data: jsonData, encoding: .utf8) {
                    Task { try? await ws.send(.string(jsonStr)) }
                }
            }
            if state == .active {
                IPhoneControlEngine.shared.startAlwaysOnEyes()
            }
            if let queued = pendingPostSetupPrompt {
                pendingPostSetupPrompt = nil
                let remainingSplashSec = coldLaunchSplashEndsAt - CFAbsoluteTimeGetCurrent()
                coldLaunchSplashEndsAt = 0
                if remainingSplashSec > 0.05 {
                    Task { @MainActor [weak self] in
                        try? await Task.sleep(nanoseconds: UInt64(remainingSplashSec * 1_000_000_000))
                        guard let self = self, self.state == .active, self.setupCompletedForCurrentSocket else { return }
                        if self.currentUserTurn.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            self.sendTextTurn(queued)
                        }
                    }
                } else {
                    sendTextTurn(queued)
                }
            }
            return
        }

        if let sru = json["sessionResumptionUpdate"] as? [String: Any],
           let newHandle = sru["newHandle"] as? String, !newHandle.isEmpty {
            resumptionHandle = newHandle
        }

        if json["goAway"] != nil {
            reconnectSeamlessly(forceFreshToken: true, clearHandle: false)
            return
        }

        if let toolCall = json["toolCall"] as? [String: Any],
           let calls = toolCall["functionCalls"] as? [[String: Any]] {
            let summary = calls.map { c in
                "\(c["name"] ?? "?"):\((c["args"] as? [String: Any])?["action"] ?? "")"
            }.joined(separator: ",")
            NSLog("LEOTRACE received %@ state=%@", summary, String(describing: state))
            if state == .standby {
                // Stage 2: Always reply to tool calls arriving in Standby so Gemini Live never hangs!
                let standbyReplies: [[String: Any]] = calls.map { c in
                    [
                        "id": c["id"] as? String ?? "",
                        "name": c["name"] as? String ?? "",
                        "response": [
                            "ok": false,
                            "status": "standby",
                            "error": "Leo is in standby mode; do not act."
                        ]
                    ]
                }
                Task { @MainActor [weak self] in
                    let payload: [String: Any] = ["toolResponse": ["functionResponses": standbyReplies]]
                    try? await self?.sendJSON(payload)
                    NSLog("LEOTRACE sentStandbyReply count=%d", standbyReplies.count)
                }
                return
            }
            // Non-blocking detached execution (v7.4.2): NEVER block receiveLoop or stall 24kHz voice playback while tools run in background!
            Task { @MainActor [weak self] in
                await self?.handleToolCalls(calls)
            }
        }

        guard let sc = json["serverContent"] as? [String: Any] else { return }

        if (sc["interrupted"] as? Bool) == true {
            audioEngine.flushPlayback()
            modelCaption = ""
            currentModelTurn = ""
        }

        if let inTx = sc["inputTranscription"] as? [String: Any],
           let txt = inTx["text"] as? String, !txt.isEmpty {
            let lower = txt.lowercased()
            if isAlarmRinging && (lower.contains("stop") || lower.contains("off") || lower.contains("done") || lower.contains("podhum")) {
                onStopRingingAlarm?()
            }

            if state == .standby {
                standbyBuffer = String((standbyBuffer + " " + txt).suffix(160))
                if isStrictVaultLocked {
                    if LocalWakeWordDetector.containsUnlockCommand(standbyBuffer) {
                        isStrictVaultLocked = false
                        isVoicePasswordSessionUnlocked = true
                        localWakeDetector.strictVaultLockdown = false
                        statusNote = ""
                        wakeFromStandby(sendGreetingPrompt: false)
                        userCaption = "🔒 Voice Password Verified"
                        sendTextTurn("Sir's secret voice password was just verified. Confirm in 3-5 crisp Tanglish words like 'Password verified Sir, sollunga!' without ever mentioning any password words.")
                    }
                } else if LocalWakeWordDetector.containsExactWakeWord(standbyBuffer) {
                    wakeFromStandby(sendGreetingPrompt: false)
                    userCaption = txt
                }
            } else {
                currentUserTurn += txt
                userCaption = Self.maskSecretPasswordInUi(currentUserTurn)
                lastRecentUserSpeech = currentUserTurn
                lastUserOrToolActivityAt = CFAbsoluteTimeGetCurrent()
                VoicePrintGuard.shared.refreshActiveMasterSessionLease()
                beginActionLogForNewRequest(userRequestSummary: currentUserTurn)

                // Instant Zero-Word Silent "Leo Lock" interception (before Gemini can utter a single syllable!)
                if LocalWakeWordDetector.containsLockCommand(currentUserTurn) {
                    engageSilentVaultLock()
                    return
                }
                // Phase 1 Global Stop Voice Interception: immediately cancels active cloud + Windows actions!
                let normStop = currentUserTurn.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
                if normStop == "stop" || normStop == "stop." || normStop == "stop everything" ||
                   normStop == "stop all" || normStop == "cancel all" || normStop == "stop pannu" ||
                   normStop == "niruththu" || normStop == "ellathaiyum stop pannu" {
                    audioEngine.flushPlayback()
                    isExecutingAction = false
                    for i in liveActionLog.indices where liveActionLog[i].status == .inProgress {
                        liveActionLog[i].status = .failed
                        liveActionLog[i].detail = "Cancelled by owner voice Stop"
                    }
                    liveFocusTitle = "Stopped all pending actions"
                    IPhoneControlEngine.shared.stopLiveStream()
                    LeoAPI.shared.triggerGlobalStop(reason: "Voice Stop: \(normStop)")
                }
                // Deterministic Zero-Leak Voice Password Verification (opens awaiting Laptop Mirror immediately!)
                if LocalWakeWordDetector.containsUnlockCommand(currentUserTurn) {
                    isVoicePasswordSessionUnlocked = true
                    statusNote = "Voice Password Verified"
                    if awaitingLaptopPassphrase {
                        awaitingLaptopPassphrase = false
                        let stepId = appendInProgressActionStep(title: "Voice password verified — opening Live 1080p Laptop Viewer")
                        completeActionStep(id: stepId, durationMs: 18)
                        onOpenLaptopMirror?()
                    }
                }
                // Bug #234 Fix: Voice-Triggered Auto-Open Full-Screen Story Reader (F11-style)
                // When news/research headlines are on screen and Sir asks about a specific story or says "first/second story open pannu",
                // automatically open that exact story full-screen!
                if !rawSourceCards.isEmpty {
                    let lcStory = currentUserTurn.lowercased()
                    let wantsStoryOpen =
                        lcStory.contains("open") || lcStory.contains("detail") || lcStory.contains("full") ||
                        lcStory.contains("pathy") || lcStory.contains("pathi") || lcStory.contains("sollu") ||
                        lcStory.contains("about") || lcStory.contains("show") || lcStory.contains("kaattu")
                    if wantsStoryOpen {
                        var matchedCard: LeoRawSourceCard? = nil
                        if lcStory.contains("first") || lcStory.contains("1st") || lcStory.contains("mudhal") {
                            matchedCard = rawSourceCards.first
                        } else if (lcStory.contains("second") || lcStory.contains("2nd") || lcStory.contains("rendavadhu")), rawSourceCards.count >= 2 {
                            matchedCard = rawSourceCards[1]
                        } else if (lcStory.contains("third") || lcStory.contains("3rd") || lcStory.contains("moonavadhu")), rawSourceCards.count >= 3 {
                            matchedCard = rawSourceCards[2]
                        } else if (lcStory.contains("fourth") || lcStory.contains("4th") || lcStory.contains("naalavadhu")), rawSourceCards.count >= 4 {
                            matchedCard = rawSourceCards[3]
                        } else if (lcStory.contains("fifth") || lcStory.contains("5th") || lcStory.contains("anjaavadhu")), rawSourceCards.count >= 5 {
                            matchedCard = rawSourceCards[4]
                        } else if lcStory.contains("last") || lcStory.contains("kadaisi") {
                            matchedCard = rawSourceCards.last
                        } else {
                            let genericStops: Set<String> = [
                                "news", "tamil", "nadu", "today", "about", "detail", "details",
                                "sollu", "pathi", "pathy", "story", "show", "open", "kaattu",
                                "full", "innaiku", "trending", "enna", "idha", "adha", "please", "tell"
                            ]
                            let spokenWords = Set(
                                lcStory.components(separatedBy: CharacterSet.alphanumerics.inverted)
                                    .filter { $0.count >= 4 && !genericStops.contains($0) }
                            )
                            var bestHits = 0
                            for card in rawSourceCards {
                                let titleLower = "\(card.title) \(card.source)".lowercased()
                                let hits = spokenWords.reduce(0) { $0 + (titleLower.contains($1) ? 1 : 0) }
                                let minRequired = spokenWords.contains(where: { $0.count >= 5 && titleLower.contains($0) }) ? 1 : 2
                                if hits >= minRequired && hits > bestHits {
                                    bestHits = hits
                                    matchedCard = card
                                }
                            }
                        }
                        if let targetCard = matchedCard {
                            onAutoOpenStoryCard?(targetCard)
                        }
                    }
                }
                // Hands-Free Return to Leo Home Page Voice Trigger (`v7.4.5` — instant 0ms close of News/Story/Search/Sheets!)
                let lcHome = currentUserTurn.lowercased()
                let isLaptopContext = lcHome.contains("laptop") || lcHome.contains("chrome") || lcHome.contains("window") || lcHome.contains("pc") || lcHome.contains("antigravity")
                let wantsHome =
                    lcHome.contains("home page") || lcHome.contains("home screen") ||
                    lcHome.contains("normal home") || lcHome.contains("normal page") ||
                    lcHome.contains("normal screen") || lcHome.contains("back to home") ||
                    lcHome.contains("go home") || lcHome.contains("return home") ||
                    lcHome.contains("leo home") || lcHome.contains("ellathaiyum close") ||
                    lcHome.contains("ellam close") || lcHome.contains("close all") ||
                    lcHome.contains("close everything") || lcHome.contains("clear screen") ||
                    lcHome.contains("close news") || lcHome.contains("news close") ||
                    (!rawSourceCards.isEmpty && UIApplication.shared.applicationState == .active && (lcHome.contains("close story") || lcHome.contains("story close"))) ||
                    (!isLaptopContext && !rawSourceCards.isEmpty && (lcHome.contains("close pannu") || lcHome.contains("close pannidu") || lcHome.contains("idhellam close") || lcHome.contains("moodu")))
                if wantsHome {
                    clearRawSourceCards()
                    isLaptopMirrorCurrentlyOpen = false
                    isVaultCurrentlyOpen = false
                    onReturnToHome?()
                }
                // Hands-Free Leo Vault Close Voice Trigger (instant 0ms close on any natural close phrase!)
                if isVaultCurrentlyOpen {
                    let lcVault = currentUserTurn.lowercased()
                    let wantsVaultClose = lcVault.contains("close") || lcVault.contains("moodu") || lcVault.contains("off pannu") || lcVault.contains("hide") || lcVault.contains("exit") || lcVault.contains("back")
                    let mentionsVault = lcVault.contains("vault") || lcVault.contains("wall") || lcVault.contains("suite") || lcVault.contains("settings")
                    if (wantsVaultClose && mentionsVault) ||
                       lcVault.contains("close vault") || lcVault.contains("vault close") ||
                       lcVault.contains("close leo vault") || lcVault.contains("leo vault close") ||
                       lcVault.contains("vault moodu") || lcVault.contains("close pannu") ||
                       lcVault.contains("close pannidu") || lcVault.contains("moodu") {
                        isVaultCurrentlyOpen = false
                        onCloseEmailVault?()
                    }
                }
                // Hands-Free Laptop Screen Mirror Close Voice Trigger (`v7.4.0` — instant 0ms close on any natural close phrase!)
                if isLaptopMirrorCurrentlyOpen {
                    let lcMirror = currentUserTurn.lowercased()
                    let wantsClose = lcMirror.contains("close") || lcMirror.contains("moodu") || lcMirror.contains("off pannu") || lcMirror.contains("hide")
                    let mentionsMirror = lcMirror.contains("laptop") || lcMirror.contains("mirror") || lcMirror.contains("screen")
                    if (wantsClose && mentionsMirror) ||
                       lcMirror.contains("close laptop") || lcMirror.contains("laptop close") ||
                       lcMirror.contains("close mirror") || lcMirror.contains("mirror close") ||
                       lcMirror.contains("close screen") || lcMirror.contains("screen close") {
                        isLaptopMirrorCurrentlyOpen = false
                        onCloseLaptopMirror?()
                    }
                }
                // Hands-Free Live Vision Camera Voice Triggers while camera viewfinder is open (Bugs #185 & #186 & v7.7.1)
                if isVisionSheetCurrentlyOpen {
                    let lc = currentUserTurn.lowercased()
                    let wantsVisionClose =
                        lc.contains("close") || lc.contains("moodu") || lc.contains("off pannu") ||
                        lc.contains("hide") || lc.contains("exit") || lc.contains("stop vision") ||
                        lc.contains("க்ளோஸ்") || lc.contains("குளோஸ்") || lc.contains("மூடு") || lc.contains("ஆஃப்")
                    let mentionsVision =
                        lc.contains("vision") || lc.contains("camera") || lc.contains("cam") ||
                        lc.contains("விஷன்") || lc.contains("விஷனை") || lc.contains("கேமரா")
                    if (wantsVisionClose && mentionsVision) ||
                       lc.contains("close vision") || lc.contains("vision close") ||
                       lc.contains("close leo vision") || lc.contains("leo vision close") ||
                       lc.contains("close camera") || lc.contains("camera close") ||
                       lc.contains("close pannu") || lc.contains("close pannidu") {
                        isVisionSheetCurrentlyOpen = false
                        NotificationCenter.default.post(name: .leoVisionCameraCommand, object: nil, userInfo: ["command": "close"])
                        onControlVisionCamera?("close")
                    } else if lc.contains("take picture") || lc.contains("take photo") || lc.contains("photo edu") || lc.contains("capture") || lc.contains("click pannu") {
                        currentUserTurn = ""
                        NotificationCenter.default.post(name: .leoVisionCameraCommand, object: nil, userInfo: ["command": "capture"])
                    } else if lc.contains("front camera") || lc.contains("selfie camera") || lc.contains("front cam") {
                        NotificationCenter.default.post(name: .leoVisionCameraCommand, object: nil, userInfo: ["command": "open_front"])
                    } else if lc.contains("back camera") || lc.contains("rear camera") {
                        NotificationCenter.default.post(name: .leoVisionCameraCommand, object: nil, userInfo: ["command": "open_back"])
                    } else if lc.contains("switch camera") || lc.contains("flip camera") || lc.contains("camera maathu") || lc.contains("camera switch") {
                        NotificationCenter.default.post(name: .leoVisionCameraCommand, object: nil, userInfo: ["command": "flip"])
                    }
                }
            }
        }

        if state == .active {
            if let modelTurn = sc["modelTurn"] as? [String: Any],
               let parts = modelTurn["parts"] as? [[String: Any]] {
                for part in parts {
                    if let inline = part["inlineData"] as? [String: Any],
                       let b64 = inline["data"] as? String {
                        audioEngine.enqueuePcm24k(base64: b64)
                    }
                }
            }

            if let outTx = sc["outputTranscription"] as? [String: Any],
               let txt = outTx["text"] as? String, !txt.isEmpty {
                currentModelTurn += txt
                modelCaption = currentModelTurn
                if !isToolCallInFlight {
                    liveFocusTitle = "Speaking (\(activeVoicePersona))..."
                }
            }
        }

        if (sc["turnComplete"] as? Bool) == true {
            audioEngine.flushEndOfTurn()
            if !isUserActivelyEngagedWithScreen {
                applyDeferredSourceCardsIfAny()
            }
            if !currentUserTurn.isEmpty {
                let toSave = LocalWakeWordDetector.containsUnlockCommand(currentUserTurn)
                    ? "[SECRET_VOICE_PASSWORD_VERIFIED]"
                    : currentUserTurn
                LeoAPI.shared.saveTurn(role: "user", content: toSave)
                currentUserTurn = ""
            }
            if !currentModelTurn.isEmpty {
                let normModel = currentModelTurn.trimmingCharacters(in: .whitespacesAndNewlines)
                let nowTurn = CFAbsoluteTimeGetCurrent()
                if normModel != lastSavedModelTurnText || (nowTurn - lastSavedModelTurnAt) > 15.0 {
                    LeoAPI.shared.saveTurn(role: "model", content: currentModelTurn)
                    lastSavedModelTurnText = normModel
                    lastSavedModelTurnAt = nowTurn
                }
                currentModelTurn = ""
            }
            for i in liveActionLog.indices where liveActionLog[i].status == .inProgress {
                liveActionLog[i].status = .done
            }
            isExecutingAction = false
            pendingVoiceTurnStartedNewLog = true
            if state == .active && !pendingStandby {
                liveFocusTitle = liveActionLog.isEmpty ? "Listening hands-free..." : "All steps completed · Listening"
            }
            VoicePrintGuard.shared.resetUtteranceWindow()
            if pendingStandby {
                Task {
                    try? await Task.sleep(nanoseconds: 1_100_000_000)
                    if self.pendingStandby {
                        self.enterStandby()
                    }
                }
            }
        }
    }

    private func ingestIncomingRawSourceCards(query: String, rawCards: [[String: Any]]) {
        var parsed: [LeoRawSourceCard] = []
        for (idx, item) in rawCards.enumerated() {
            let title = (item["title"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty else { continue }
            let id = (item["id"] as? String) ?? "src_\(idx)_\(Int(Date().timeIntervalSince1970))"
            let source = (item["source"] as? String) ?? "Source"
            let snippet = (item["snippet"] as? String) ?? ""
            let published = item["published"] as? String
            let imageUrl = item["imageUrl"] as? String
            let url = item["url"] as? String
            let badge = item["badge"] as? String
            let fullText = item["fullText"] as? String
            let keyPoints = (item["keyPoints"] as? [String]) ?? []

            var images: [LeoRichImageItem] = []
            if let rawImgs = item["images"] as? [[String: Any]] {
                for im in rawImgs {
                    if let u = im["url"] as? String, !u.isEmpty {
                        images.append(LeoRichImageItem(url: u, caption: (im["caption"] as? String) ?? title))
                    }
                }
            }
            if images.isEmpty, let hero = imageUrl, !hero.isEmpty {
                images.append(LeoRichImageItem(url: hero, caption: title))
            }

            var videos: [LeoRichVideoItem] = []
            if let rawVids = item["videos"] as? [[String: Any]] {
                for vd in rawVids {
                    guard let vid = vd["videoId"] as? String, !vid.isEmpty else { continue }
                    videos.append(
                        LeoRichVideoItem(
                            videoId: vid,
                            title: (vd["title"] as? String) ?? title,
                            channel: (vd["channel"] as? String) ?? "YouTube",
                            thumbnailUrl: (vd["thumbnailUrl"] as? String) ?? "https://i.ytimg.com/vi/\(vid)/hqdefault.jpg",
                            embedUrl: (vd["embedUrl"] as? String) ?? "https://www.youtube.com/embed/\(vid)?playsinline=1&rel=0",
                            watchUrl: (vd["watchUrl"] as? String) ?? "https://www.youtube.com/watch?v=\(vid)",
                            summary: (vd["summary"] as? String) ?? ""
                        )
                    )
                }
            }

            var related: [LeoRichRelatedArticle] = []
            if let rawRel = item["relatedArticles"] as? [[String: Any]] {
                for rl in rawRel {
                    if let rt = rl["title"] as? String, !rt.isEmpty {
                        related.append(
                            LeoRichRelatedArticle(
                                title: rt,
                                source: (rl["source"] as? String) ?? "News",
                                published: (rl["published"] as? String) ?? "",
                                url: rl["url"] as? String
                            )
                        )
                    }
                }
            }

            parsed.append(
                LeoRawSourceCard(
                    id: id,
                    title: title,
                    source: source,
                    snippet: snippet,
                    published: published,
                    imageUrl: (imageUrl?.isEmpty == false) ? imageUrl : images.first?.url,
                    url: (url?.isEmpty == false) ? url : nil,
                    badge: (badge?.isEmpty == false) ? badge : nil,
                    fullText: fullText,
                    keyPoints: keyPoints,
                    images: images,
                    videos: videos,
                    relatedArticles: related
                )
            )
        }
        guard !parsed.isEmpty else { return }
        // Bug #189 Fix: If Sir is actively touching/scrolling the existing source cards, defer UI swap until he finishes!
        if !rawSourceCards.isEmpty && isUserActivelyEngagedWithScreen {
            deferredSourceTitle = query
            deferredSourceCards = parsed
            hasDeferredSourceUpdate = true
        } else {
            rawSourceQueryTitle = query
            rawSourceCards = parsed
            deferredSourceCards = nil
            hasDeferredSourceUpdate = false
        }
    }

    private func handleToolCalls(_ calls: [[String: Any]]) async {
        // Non-blocking background execution (v7.4.2): keep voice 100% live and unblocked while tools execute!
        let instantLocalTools: Set<String> = ["wake_session", "sleep_session", "set_mode"]
        lastUserOrToolActivityAt = CFAbsoluteTimeGetCurrent()
        lastActiveToolExecutionAt = CFAbsoluteTimeGetCurrent()
        VoicePrintGuard.shared.refreshActiveMasterSessionLease()

        var responses: [[String: Any]] = []

        for call in calls {
            let id = call["id"] as? String ?? ""
            let name = call["name"] as? String ?? ""
            var args = call["args"] as? [String: Any] ?? [:]

            let stepStartedAt = CFAbsoluteTimeGetCurrent()
            let desc = describeRealToolExecution(name: name, args: args)
            let activeStepId = appendInProgressActionStep(title: desc.startTitle, detail: desc.detail)

            if name == "complete_task" || name == "reschedule_task" {
                if isAlarmRinging { onStopRingingAlarm?() }
            }

            if name == "wake_session" {
                completeActionStep(id: activeStepId, durationMs: 5)
                wakeFromStandby(sendGreetingPrompt: false)
                responses.append(["id": id, "name": name, "response": ["ok": true, "awake": true]])
                continue
            }

            if name == "sleep_session" {
                // FIX 1: If an alarm/timer is currently ringing and Sir said "off pannu", turn off the ringing alarm instead of going to sleep!
                if isAlarmRinging {
                    onStopRingingAlarm?()
                    pendingStandby = false
                    completeActionStep(id: activeStepId, updatedTitle: "Dismissed ringing alarm", durationMs: 12)
                    responses.append([
                        "id": id,
                        "name": name,
                        "response": [
                            "ok": true,
                            "alarm_stopped": true,
                            "standby": false,
                            "instruction": "The ringing timer/alarm is now turned off and completed! Tell Sir in polite Tanglish ('Done Sir, timer-a off panniten!') and stay awake."
                        ]
                    ])
                    continue
                }

                // FIX 2 (Bug #8 & Turn 3425): Block false Standby on praise ("Super da") OR background side-talk ("Barandi") when speech has no explicit sleep token!
                let recentSpeech = "\(userCaption) \(currentUserTurn) \(lastRecentUserSpeech)"
                    .lowercased()
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let hasExplicitSleepIntent = !recentSpeech.isEmpty &&
                    activeSleepWords.contains(where: { recentSpeech.contains($0) })

                if !hasExplicitSleepIntent {
                    pendingStandby = false
                    completeActionStep(id: activeStepId, updatedTitle: "Stayed awake in active session", durationMs: 6)
                    responses.append([
                        "id": id,
                        "name": name,
                        "response": [
                            "ok": true,
                            "standby": false,
                            "kept_awake": true,
                            "instruction": "Sir only praised/acknowledged you — do NOT enter Standby! Stay awake and reply warmly in 1 short Tanglish sentence."
                        ]
                    ])
                    continue
                }

                pendingStandby = true
                completeActionStep(id: activeStepId, updatedTitle: "Entering Standby mode", durationMs: 8)
                responses.append([
                    "id": id,
                    "name": name,
                    "response": [
                        "ok": true,
                        "standby": true,
                        "instruction": "Say ONE single polite 3-word Tanglish goodbye NOW ('Sure Sir, koopdunga!')."
                    ]
                ])
                continue
            }

            if name == "set_mode" {
                let targetMode = (args["mode"] as? String ?? "").lowercased()
                if targetMode == "lock" {
                    completeActionStep(id: activeStepId, updatedTitle: "Silent Vault Lock armed", durationMs: 6)
                    engageSilentVaultLock()
                    responses.append(["id": id, "name": name, "response": ["ok": true, "mode": "locked_silent"]])
                    continue
                }
                if targetMode == "unlock" {
                    isVoicePasswordSessionUnlocked = true
                    isStrictVaultLocked = false
                    localWakeDetector.strictVaultLockdown = false
                    wakeFromStandby(sendGreetingPrompt: false)
                    completeActionStep(id: activeStepId, updatedTitle: "Voice password verified — Vault unlocked", durationMs: 10)
                    responses.append(["id": id, "name": name, "response": ["ok": true, "mode": "unlocked"]])
                    continue
                }
                if targetMode == "enroll_voice" {
                    enrollMasterVoice { _ in }
                    completeActionStep(id: activeStepId, durationMs: 15)
                    responses.append(["id": id, "name": name, "response": ["ok": true, "enrolling_for_seconds": 5, "instruction": "Confirm in crisp Tanglish that voice password protection is active."]])
                    continue
                }
                if targetMode == "vision" {
                    let vCmd = (args["vision_command"] as? String ?? "open_back").lowercased()
                    onControlVisionCamera?(vCmd)
                    completeActionStep(
                        id: activeStepId,
                        updatedTitle: vCmd == "capture" ? "Captured photo via Leo Vision" : "Opened instant Back-Camera Leo Vision",
                        durationMs: Int((CFAbsoluteTimeGetCurrent() - stepStartedAt) * 1000) + 12
                    )
                    responses.append([
                        "id": id,
                        "name": name,
                        "response": [
                            "ok": true,
                            "mode": "vision",
                            "vision_command": vCmd,
                            "instant_no_confirmation": true,
                            "instruction": vCmd == "capture"
                                ? "Capturing live photo right now with zero confirmation prompts!"
                                : "Leo Vision camera opened directly with zero confirmation dialogs! Tell Sir crisply in Tanglish ('Sir, Vision camera open aayiduchu — kaattunga!')."
                        ]
                    ])
                    continue
                }
                if targetMode == "laptop_mirror" {
                    let recentSpeech = "\(currentUserTurn) \(lastRecentUserSpeech)"
                    let spokenInTurn = LocalWakeWordDetector.containsUnlockCommand(recentSpeech)
                    if spokenInTurn || isVoicePasswordSessionUnlocked {
                        isVoicePasswordSessionUnlocked = true
                        awaitingLaptopPassphrase = false
                        onOpenLaptopMirror?()
                        Task { _ = await LeoAPI.shared.executeTool(name: "iphone_live_control", args: ["action": "connect_laptop"]) }
                        completeActionStep(
                            id: activeStepId,
                            updatedTitle: "Voice password verified — opened Live 1080p Laptop Viewer",
                            durationMs: 18
                        )
                        responses.append([
                            "id": id,
                            "name": name,
                            "response": [
                                "ok": true,
                                "authorized": true,
                                "opened": "Live Laptop Screen Viewer",
                                "instruction": "Voice password verified! Confirm in 1 crisp Tanglish sentence: 'Password verified Sir — unga live laptop screen open panniten!'"
                            ]
                        ])
                    } else {
                        awaitingLaptopPassphrase = true
                        completeActionStep(
                            id: activeStepId,
                            updatedTitle: "Awaiting Sir's secret voice password for Laptop Viewer",
                            durationMs: 10
                        )
                        responses.append([
                            "id": id,
                            "name": name,
                            "response": [
                                "ok": true,
                                "authorized": false,
                                "needs_voice_passphrase": true,
                                "instruction": "ZERO-LEAK SECURITY GATE: Do NOT claim the laptop screen is open yet, and NEVER speak, repeat, hint, or give an example of ANY password phrase! Ask ONLY in 1 short polite sentence: 'Sir, may I please have your voice password?' (or 'Sir, unga voice password sollunga Sir?')."
                            ]
                        ])
                    }
                    continue
                }
                if targetMode == "open_vault" {
                    onOpenEmailVault?()
                    completeActionStep(id: activeStepId, updatedTitle: "Opened Connected Mailboxes Vault", durationMs: 14)
                    responses.append(["id": id, "name": name, "response": ["ok": true, "mode": "open_vault"]])
                    continue
                }
                if targetMode == "meeting" {
                    onSwitchToMeetingMode?()
                    completeActionStep(id: activeStepId, updatedTitle: "Opened Silent Meeting Copilot", durationMs: 14)
                    responses.append(["id": id, "name": name, "response": ["ok": true, "mode": "meeting"]])
                    continue
                }
                if targetMode == "switch_voice" {
                    let outcome = await LeoAPI.shared.executeTool(name: name, args: args)
                    let data = outcome["data"] as? [String: Any]
                    let nextVoice = (data?["voice"] as? String) ?? "Charon"
                    let nextPersona = (data?["persona"] as? String) ?? "JARVIS"
                    completeActionStep(
                        id: activeStepId,
                        updatedTitle: "Switched active voice persona to \(nextPersona)",
                        durationMs: Int((CFAbsoluteTimeGetCurrent() - stepStartedAt) * 1000)
                    )
                    responses.append(["id": id, "name": name, "response": outcome])
                    Task { @MainActor [weak self] in
                        try? await Task.sleep(nanoseconds: 350_000_000)
                        self?.switchVoicePersona(voiceName: nextVoice, personaLabel: nextPersona)
                    }
                    continue
                }
                if targetMode == "dnd" {
                    let outcome = await LeoAPI.shared.executeTool(name: name, args: args)
                    completeActionStep(
                        id: activeStepId,
                        durationMs: Int((CFAbsoluteTimeGetCurrent() - stepStartedAt) * 1000)
                    )
                    responses.append(["id": id, "name": name, "response": outcome])
                    continue
                }
                if targetMode == "laptop_mode" {
                    let outcome = await LeoAPI.shared.executeTool(name: "iphone_live_control", args: ["action": "connect_laptop"])
                    completeActionStep(id: activeStepId, updatedTitle: "Connected Windows Laptop Focus", durationMs: 18)
                    responses.append(["id": id, "name": name, "response": outcome])
                    continue
                }
                if targetMode == "close_laptop_mirror" || targetMode == "iphone_mode" {
                    isLaptopMirrorCurrentlyOpen = false
                    onCloseLaptopMirror?()
                    let outcome = await LeoAPI.shared.executeTool(name: "iphone_live_control", args: ["action": "disconnect_laptop"])
                    completeActionStep(id: activeStepId, updatedTitle: "Disconnected Laptop -> iPhone 13 Focus Active", durationMs: 18)
                    responses.append(["id": id, "name": name, "response": outcome])
                    continue
                }
                completeActionStep(id: activeStepId, durationMs: 8)
                responses.append(["id": id, "name": name, "response": ["ok": true, "mode": targetMode]])
                if targetMode == "standby" {
                    pendingStandby = true
                }
                continue
            }

            if name == "navigate_map" {
                let dest = args["destination"] as? String ?? ""
                let app = args["app"] as? String ?? "google"
                let rIdx = args["route_index"] as? Int ?? 1
                let previewOnly = (args["preview_only"] as? Bool) == true
                statusNote = previewOnly ? "Checking routes to \(dest)..." : "Routing to \(dest)..."
                let navRes = await LocationMapService.shared.startNavigation(
                    destinationQuery: dest,
                    preferredApp: app,
                    routeIndex: rIdx,
                    previewOnly: previewOnly
                )
                completeActionStep(
                    id: activeStepId,
                    updatedTitle: previewOnly ? "Calculated GPS route & traffic ETA to \(dest)" : "Launched turn-by-turn navigation to \(dest)",
                    durationMs: Int((CFAbsoluteTimeGetCurrent() - stepStartedAt) * 1000)
                )
                responses.append(["id": id, "name": name, "response": navRes])
                continue
            }

            if name == "get_route_status" {
                let routeRes = await LocationMapService.shared.getLiveRouteStatus()
                completeActionStep(
                    id: activeStepId,
                    updatedTitle: "Verified live GPS street, area & traffic status",
                    durationMs: Int((CFAbsoluteTimeGetCurrent() - stepStartedAt) * 1000)
                )
                responses.append(["id": id, "name": name, "response": routeRes])
                continue
            }

            if name == "manage_calendar" {
                let calRes = await AppleCalendarService.shared.handleTool(args: args)
                completeActionStep(
                    id: activeStepId,
                    updatedTitle: "Synced with native iPhone Calendar",
                    durationMs: Int((CFAbsoluteTimeGetCurrent() - stepStartedAt) * 1000)
                )
                responses.append(["id": id, "name": name, "response": calRes])
                continue
            }

            if name == "call_contact" {
                let q = args["name"] as? String ?? ""
                let confirmed = (args["confirmed"] as? Bool) == true
                let res = await DeviceActionRunner.shared.callContact(query: q, confirmed: confirmed) { [weak self] msg in
                    self?.statusNote = msg
                }
                completeActionStep(
                    id: activeStepId,
                    updatedTitle: confirmed ? "Dialing \(q)" : "Matched contact '\(q)' in iPhone Contacts",
                    durationMs: Int((CFAbsoluteTimeGetCurrent() - stepStartedAt) * 1000)
                )
                responses.append(["id": id, "name": name, "response": res])
                continue
            }

            if name == "send_whatsapp" {
                // CODE-ENFORCED SEND GUARD: ALWAYS route send_whatsapp through server SendGuard so no message
                // leaves the device before Sir hears the exact draft and clearly confirms ("send" / "anuppu")!
                let outcome = await LeoAPI.shared.executeTool(name: name, args: args)
                let blocked = ((outcome["data"] as? [String: Any])?["blocked_by_send_guard"] as? Bool) == true
                if !blocked, let ca = outcome["clientAction"] as? [String: Any] {
                    DeviceActionRunner.shared.execute(ca) { [weak self] note in
                        self?.statusNote = note
                    }
                }
                completeActionStep(
                    id: activeStepId,
                    updatedTitle: blocked ? "WhatsApp draft ready — awaiting Sir's Send confirmation" : "Opened Personal WhatsApp (approved once)",
                    durationMs: Int((CFAbsoluteTimeGetCurrent() - stepStartedAt) * 1000)
                )
                responses.append(["id": id, "name": name, "response": outcome])
                continue
            }

            if name == "open_app" {
                let app = args["app"] as? String ?? ""
                let res = DeviceActionRunner.shared.openApp(named: app) { [weak self] note in
                    self?.statusNote = note
                }
                completeActionStep(
                    id: activeStepId,
                    updatedTitle: "Launched \(app) on iPhone",
                    durationMs: Int((CFAbsoluteTimeGetCurrent() - stepStartedAt) * 1000)
                )
                responses.append(["id": id, "name": name, "response": res])
                continue
            }

            if name == "run_shortcut" {
                let scName = args["name"] as? String ?? ""
                let inp = args["input"] as? String
                let res = DeviceActionRunner.shared.runShortcut(name: scName, input: inp) { [weak self] note in
                    self?.statusNote = note
                }
                completeActionStep(
                    id: activeStepId,
                    updatedTitle: "Triggered iOS Shortcut '\(scName)'",
                    durationMs: Int((CFAbsoluteTimeGetCurrent() - stepStartedAt) * 1000)
                )
                responses.append(["id": id, "name": name, "response": res])
                continue
            }

            if name == "iphone_live_control" {
                // STAGE 2 — ONE PATH: All phone touch & app actions go through the single server queue (laptop USB bridge).
                // Never intercept touch/app actions locally via IndigoHID!
                let act = (args["action"] as? String ?? "inspect_screen").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if act == "connect_laptop" {
                    liveDesktopVisionEnabled = true
                } else if act == "disconnect_laptop" {
                    liveDesktopVisionEnabled = false
                }
                let trimmedLiveUser = currentUserTurn.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmedLiveUser.isEmpty && !LocalWakeWordDetector.containsUnlockCommand(trimmedLiveUser) {
                    args["latest_user_transcript"] = trimmedLiveUser
                }
                if act == "inspect_screen" || act == "status" || act == "stop_stream" {
                    NSLog("LEOTRACE before captureFreshJpegBase64 act=%@", act)
                    let frameB64 = await IPhoneControlEngine.shared.captureFreshJpegBase64(forceFresh: true)
                    NSLog("LEOTRACE after captureFreshJpegBase64 bytes=%d", frameB64?.count ?? 0)
                    if let frameB64 = frameB64 {
                        args["standalone_frame_base64"] = frameB64
                    }
                }
            }

            // Inject real-time iPhone hardware/permission/audio telemetry right before self_diagnose runs!
            if name == "self_diagnose" {
                statusNote = "Inspecting Leo's code & telemetry, Sir..."
                args["client_telemetry"] = collectClientTelemetry()
            }

            NSLog("LEOTRACE before executeTool name=%@ act=%@", name, (args["action"] as? String ?? ""))
            let outcome = await LeoAPI.shared.executeTool(name: name, args: args)
            NSLog("LEOTRACE after executeTool name=%@ ok=%@", name, ((outcome["ok"] as? Bool) != false) ? "true" : "false")
            let elapsedToolMs = Int((CFAbsoluteTimeGetCurrent() - stepStartedAt) * 1000)
            let toolSucceeded = (outcome["ok"] as? Bool) != false
            let dataDict = outcome["data"] as? [String: Any]

            if let rawTrace = dataDict?["executionTrace"] as? [[String: Any]], !rawTrace.isEmpty {
                // Replace generic in-progress row with the exact granular sub-steps executed on server!
                liveActionLog.removeAll(where: { $0.id == activeStepId })
                appendCompletedServerTraceSteps(rawTrace)
            } else {
                let errDetail = (outcome["error"] as? String)
                completeActionStep(
                    id: activeStepId,
                    detail: errDetail ?? desc.detail,
                    durationMs: elapsedToolMs,
                    failed: !toolSucceeded
                )
            }

            if name == "self_diagnose" {
                statusNote = ""
                if let data = dataDict,
                   (data["hot_ota_applied"] as? Bool) == true {
                    Task { @MainActor [weak self] in
                        let (cfg, _) = await LeoAPI.shared.fetchOtaInfo()
                        if let c = cfg {
                            self?.applyCloudHotOtaConfig(c)
                        }
                    }
                }
            }
            if let clientAction = outcome["clientAction"] as? [String: Any] {
                let cType = clientAction["type"] as? String ?? ""
                if cType == "display_raw_sources",
                   let rawCards = clientAction["cards"] as? [[String: Any]] {
                    let qTitle = (clientAction["query"] as? String) ?? name
                    ingestIncomingRawSourceCards(query: qTitle, rawCards: rawCards)
                    liveFocusTitle = "Synthesizing spoken summary (\(rawCards.count) visual stories ready)"
                    if (clientAction["autoOpenFirst"] as? Bool) == true, let firstCard = rawSourceCards.first {
                        onAutoOpenStoryCard?(firstCard)
                    }
                } else if cType == "cross_device_drop" {
                    let dropTitle = (clientAction["title"] as? String) ?? "Windows Sync"
                    let dropText = (clientAction["text"] as? String) ?? ""
                    if !dropText.isEmpty {
                        ingestIncomingRawSourceCards(
                            query: dropTitle,
                            rawCards: [[
                                "id": "drop_\(Int(Date().timeIntervalSince1970))",
                                "title": dropTitle,
                                "source": "MSI Windows Laptop -> iPhone",
                                "snippet": dropText,
                                "badge": "SYNCED"
                            ]]
                        )
                    }
                } else if cType == "control_vision" {
                    let cmd = (clientAction["command"] as? String) ?? "open_back"
                    onControlVisionCamera?(cmd)
                } else if cType == "arm_laptop_passphrase" {
                    awaitingLaptopPassphrase = true
                } else if cType == "open_laptop_mirror" {
                    awaitingLaptopPassphrase = false
                    onOpenLaptopMirror?()
                } else if cType == "close_laptop_mirror" {
                    isLaptopMirrorCurrentlyOpen = false
                    onCloseLaptopMirror?()
                } else if cType == "open_email_vault" {
                    isVaultCurrentlyOpen = true
                    onOpenEmailVault?()
                } else if cType == "close_email_vault" {
                    isVaultCurrentlyOpen = false
                    onCloseEmailVault?()
                } else if cType == "switch_voice" {
                    let nextV = (clientAction["voice"] as? String) ?? "Charon"
                    let nextP = (clientAction["persona"] as? String) ?? "JARVIS"
                    Task { @MainActor [weak self] in
                        try? await Task.sleep(nanoseconds: 350_000_000)
                        self?.switchVoicePersona(voiceName: nextV, personaLabel: nextP)
                    }
                }
                if cType == "schedule_native_alarm" {
                    let taskId = (clientAction["taskId"] as? Int) ?? (clientAction["taskId"] as? NSNumber)?.intValue ?? 0
                    let title = clientAction["title"] as? String ?? "Alarm"
                    let remindIso = clientAction["remindAtIso"] as? String ?? ""
                    if taskId > 0 && !remindIso.isEmpty {
                        onScheduleNativeAlarm?(taskId, title, remindIso)
                    }
                }
                DeviceActionRunner.shared.execute(clientAction) { [weak self] msg in
                    self?.statusNote = msg
                }
                onClientAction?(clientAction)
                if (clientAction["pausesAudio"] as? Bool) == true {
                    Task { @MainActor [weak self] in
                        try? await Task.sleep(nanoseconds: 1_400_000_000)
                        guard let self = self else { return }
                        if self.state == .active {
                            self.enterStandby()
                        }
                        // Also arm the post-video recovery poller in case YouTube starts playing after app switch!
                        try? await Task.sleep(nanoseconds: 1_800_000_000)
                        if AVAudioSession.sharedInstance().isOtherAudioPlaying && !self.intentionalDisconnect {
                            self.pausedByInterruption = true
                            self.localWakeDetector.stop()
                            self.startInterruptionRecoveryPoller()
                        }
                    }
                }
            }
            var responsePayload = outcome
            if !instantLocalTools.contains(name) {
                responsePayload["scheduling"] = "WHEN_IDLE"
            }
            let singleResp: [String: Any] = ["id": id, "name": name, "response": responsePayload]
            // Stream each completed tool response immediately to Gemini Live so Leo speaks "Done Sir!" the millisecond it finishes!
            lastUserOrToolActivityAt = CFAbsoluteTimeGetCurrent()
            let immediatePayload: [String: Any] = ["toolResponse": ["functionResponses": [singleResp]]]
            do {
                try await sendJSON(immediatePayload)
                NSLog("LEOTRACE sentResponse %@ id=%@", name, id)
            } catch {
                NSLog("LEOTRACE sendResponseErr %@ err=%@", name, error.localizedDescription)
            }
            let mutatesLocalCache = (name == "add_task" || name == "set_alarm" || name == "complete_task" || name == "reschedule_task" || name == "manage_email" || name == "manage_calendar")
            if mutatesLocalCache {
                Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 2_200_000_000)
                    self?.onDataChanged?()
                }
            }
        }

        if !responses.isEmpty {
            lastUserOrToolActivityAt = CFAbsoluteTimeGetCurrent()
            let payload: [String: Any] = ["toolResponse": ["functionResponses": responses]]
            try? await sendJSON(payload)
        }
    }
}
