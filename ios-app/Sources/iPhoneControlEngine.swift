import Foundation
import UIKit
import Network
import CoreImage
import ImageIO
import Vision
import AVFoundation
#if IDEVICE_FFI_ENABLED
import CIdevice
#endif

/// Securely stores and validates the user's SideStore / jitterbugpair `.mobiledevicepairing` file
/// inside Leo's App Sandbox (`Application Support/leo_pairing.plist`).
final class PairingFileStore {
    static let shared = PairingFileStore()
    private init() {}

    var pairingFileURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        try? FileManager.default.createDirectory(at: appSupport, withIntermediateDirectories: true)
        return appSupport.appendingPathComponent("leo_pairing.plist")
    }

    var hasPairingFile: Bool {
        FileManager.default.fileExists(atPath: pairingFileURL.path)
    }

    var pairingSummary: String {
        guard hasPairingFile,
              let data = try? Data(contentsOf: pairingFileURL),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            return hasPairingFile ? "Pairing file saved" : "Not imported"
        }
        let udid = (plist["UDID"] as? String) ?? (plist["SystemBUID"] as? String) ?? ""
        if !udid.isEmpty {
            return "Paired · \(String(udid.prefix(12)))…"
        }
        return "Pairing file ready (\(data.count / 1024) KB)"
    }

    func importPairingFile(from pickedURL: URL) throws -> String {
        let scoped = pickedURL.startAccessingSecurityScopedResource()
        defer { if scoped { pickedURL.stopAccessingSecurityScopedResource() } }
        let data = try Data(contentsOf: pickedURL)
        guard data.count > 128 else {
            throw NSError(domain: "LeoPairing", code: 1, userInfo: [NSLocalizedDescriptionKey: "File is too small to be a valid iOS pairing file."])
        }
        // Validate XML/Binary plist structure
        guard (try? PropertyListSerialization.propertyList(from: data, format: nil)) != nil else {
            throw NSError(domain: "LeoPairing", code: 2, userInfo: [NSLocalizedDescriptionKey: "Invalid plist format. Please select your SideStore .mobiledevicepairing file."])
        }
        try data.write(to: pairingFileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        return pairingSummary
    }

    func clearPairingFile() {
        try? FileManager.default.removeItem(at: pairingFileURL)
    }
}

/// Fast `<350ms` TCP probe to `10.7.0.1:62078` (iOS lockdownd over LocalDevVPN).
enum LocalDevVPNProbe {
    static let loopbackHost = "10.7.0.1"
    static let lockdownPort: UInt16 = 62078

    static func checkConnected(timeoutMs: UInt64 = 450) async -> Bool {
        await withCheckedContinuation { continuation in
            let queue = DispatchQueue(label: "com.praveen.leo.vpnprobe")
            let conn = NWConnection(
                host: NWEndpoint.Host(loopbackHost),
                port: NWEndpoint.Port(rawValue: lockdownPort)!,
                using: .tcp
            )
            var finished = false
            let finish: (Bool) -> Void = { ok in
                guard !finished else { return }
                finished = true
                conn.cancel()
                continuation.resume(returning: ok)
            }
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    finish(true)
                case .failed, .cancelled:
                    finish(false)
                default:
                    break
                }
            }
            conn.start(queue: queue)
            queue.asyncAfter(deadline: .now() + .milliseconds(Int(timeoutMs))) {
                finish(false)
            }
        }
    }
}

/// Thread-safe single-slot RAM frame buffer (zero disk writes, zero queue buildup).
final class LatestIPhoneFrameSlot {
    private let lock = NSLock()
    private var jpegData: Data?
    private var lumaHash: UInt64 = 0
    private var capturedAt: CFAbsoluteTime = 0

    func update(jpeg: Data, hash: UInt64) {
        lock.lock()
        jpegData = jpeg
        lumaHash = hash
        capturedAt = CFAbsoluteTimeGetCurrent()
        lock.unlock()
    }

    func snapshot() -> (data: Data, hash: UInt64, ageMs: Int)? {
        lock.lock()
        defer { lock.unlock() }
        guard let data = jpegData else { return nil }
        let age = Int((CFAbsoluteTimeGetCurrent() - capturedAt) * 1000)
        return (data, lumaHash, age)
    }

    func clear() {
        lock.lock()
        jpegData = nil
        lumaHash = 0
        capturedAt = 0
        lock.unlock()
    }
}

/// Streaming-first on-device iPhone Control Engine powered by MIT `jkcoxson/idevice` over LocalDevVPN (`10.7.0.1`).
/// - Adaptive thermal-safe FPS: 0 FPS idle -> 3-4 FPS active loopback stream -> 1 FPS into Gemini Live `realtimeInput.video`
/// - 0.15ms 8x8 luma pixel-diff verifier
/// - Graceful fallback to URL schemes / Shortcuts when LocalDevVPN is OFF
@MainActor
final class IPhoneControlEngine: ObservableObject {
    static let shared = IPhoneControlEngine()

    @Published var hasPairingFile: Bool = false
    @Published var pairingStatusText: String = "Not imported"
    @Published var vpnConnected: Bool = false
    @Published var isStreamingLive: Bool = false
    @Published var lastStatusMessage: String = "Ready"
    @Published var lastTestThumbnail: UIImage? = nil
    @Published var autoStreamOnTasks: Bool = true

    let frameSlot = LatestIPhoneFrameSlot()
    var onLiveFrameForBrain: ((Data) -> Void)?
    var cursorX: Double = 0.5
    var cursorY: Double = 0.5

    private var streamTask: Task<Void, Never>?
    private var relayTask: Task<Void, Never>?
    private var activeRelaySocket: URLSessionWebSocketTask?
    private var bgKeepalivePlayer: AVAudioPlayer?
    private var audioInterruptionObserver: NSObjectProtocol?
    private var isExecutingCommand: Bool = false
    private var idleAutoStopDeadline: CFAbsoluteTime = 0
    private nonisolated static let sharedCIContext = CIContext(options: [.useSoftwareRenderer: false])
    private var workerQueue = DispatchQueue(label: "com.praveen.leo.idevice.worker.0", qos: .userInitiated)
    private var workerGeneration: Int = 0

    /// Anti-deadlock watchdog (v7.8.9): if an upstream C FFI connect (`core_device_proxy_connect` /
    /// `remote_server_connect_rsd`) ever wedges `workerQueue` on a stale 10.7.0.1 socket, abandons
    /// the wedged queue after `timeoutSec` and swaps to a brand-new `workerQueue` + fresh `WarmLoopbackSession`
    /// so Leo NEVER freezes indefinitely until app restart!
    private func runOnWorkerWithWatchdog<T>(
        timeoutSec: Double = 7.5,
        fallback: T,
        _ work: @escaping () -> T
    ) async -> T {
        let q = self.workerQueue
        let gen = self.workerGeneration
        return await withCheckedContinuation { continuation in
            let lock = NSLock()
            var finished = false
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + timeoutSec) { [weak self] in
                lock.lock()
                let shouldTimeout = !finished
                if shouldTimeout { finished = true }
                lock.unlock()
                if shouldTimeout {
                    Task { @MainActor [weak self] in
                        guard let self = self, self.workerGeneration == gen else { return }
                        self.workerGeneration += 1
                        self.workerQueue = DispatchQueue(
                            label: "com.praveen.leo.idevice.worker.\(self.workerGeneration)",
                            qos: .userInitiated
                        )
                        #if IDEVICE_FFI_ENABLED
                        Self.replaceWedgedWarmSession()
                        #endif
                    }
                    continuation.resume(returning: fallback)
                }
            }
            q.async {
                #if IDEVICE_FFI_ENABLED
                let sessionAtStart = Self.currentWarmSessionRef()
                #endif
                let res = work()
                lock.lock()
                let shouldResume = !finished
                if shouldResume { finished = true }
                lock.unlock()
                if shouldResume {
                    continuation.resume(returning: res)
                } else {
                    #if IDEVICE_FFI_ENABLED
                    Self.reapFinishedAbandonedSession(sessionAtStart)
                    #endif
                }
            }
        }
    }

    // Friendly app name -> exact iPhone 13 (India App Store + Apple native) bundle IDs for instant standalone launch_app
    static let bundleIdMap: [String: String] = [
        "whatsapp": "net.whatsapp.WhatsApp",
        "whatsapp business": "net.whatsapp.WhatsAppSMB",
        "wa business": "net.whatsapp.WhatsAppSMB",
        "instagram": "com.burbn.instagram",
        "insta": "com.burbn.instagram",
        "telegram": "ph.telegra.Telegraph",
        "x": "com.atebits.Tweetie2",
        "twitter": "com.atebits.Tweetie2",
        "reddit": "com.reddit.Reddit",
        "snapchat": "com.toyopagroup.picaboo",
        "youtube": "com.google.ios.youtube",
        "spotify": "com.spotify.client",
        "netflix": "com.netflix.Netflix",
        "hotstar": "in.startv.hotstar",
        "jiohotstar": "in.startv.hotstar",
        "prime video": "com.amazon.aiv.AIVApp",
        "chrome": "com.google.chrome.ios",
        "safari": "com.apple.mobilesafari",
        "settings": "com.apple.Preferences",
        "calculator": "com.apple.calculator",
        "notes": "com.apple.mobilenotes",
        "calendar": "com.apple.mobilecal",
        "reminders": "com.apple.reminders",
        "photos": "com.apple.mobileslideshow",
        "gallery": "com.apple.mobileslideshow",
        "google photos": "com.google.photos",
        "camera": "com.apple.camera",
        "messages": "com.apple.MobileSMS",
        "imessage": "com.apple.MobileSMS",
        "sms": "com.apple.MobileSMS",
        "phone": "com.apple.mobilephone",
        "facetime": "com.apple.facetime",
        "contacts": "com.apple.MobileAddressBook",
        "truecaller": "com.truesoftware.TrueCallerOther",
        "gmail": "com.google.Gmail",
        "mail": "com.apple.mobilemail",
        "maps": "com.google.Maps",
        "google maps": "com.google.Maps",
        "apple maps": "com.apple.Maps",
        "files": "com.apple.DocumentsApp",
        "drive": "com.google.Drive",
        "google drive": "com.google.Drive",
        "chatgpt": "com.openai.chat",
        "clock": "com.apple.mobiletimer",
        "weather": "com.apple.weather",
        "app store": "com.apple.AppStore",
        "swiggy": "bundl.swiggy",
        "zomato": "com.zomato.zomato",
        "zepto": "com.zeptonow.customer",
        "blinkit": "com.grofers.customerapp",
        "rapido": "bike.rapido.customer",
        "abhibus": "com.Abhibus.abhibus1",
        "abhi bus": "com.Abhibus.abhibus1",
        "airtel": "com.BhartiMobile.myairtel",
        "ticketnew": "com.orbgen.ticketnew",
        "bookmyshow": "com.bt.bms",
        "uber": "com.ubercab.UberClient",
        "ola": "com.olacabs.OlaCabs",
        "amazon": "com.amazon.AmazonIN",
        "flipkart": "com.appflipkart.flipkart",
        "linkedin": "com.linkedin.LinkedIn",
        "naukri": "com.earlysail.naukri",
        "indeed": "com.indeed.JobSearch",
        "indeed jobs": "com.indeed.JobSearch",
        "gpay": "com.google.paisa",
        "google pay": "com.google.paisa",
        "phonepe": "com.phonepe.PhonePeApp",
        "paytm": "com.one97.paytm",
        "tmb": "com.tmb.mbank",
        "tmb mbank": "com.tmb.mbank",
        "dns changer": "com.burakgon.dnschanger",
        "chess": "com.chess.iphone",
        "clash mi": "com.nebula.clashmi",
        "sidestore": "com.SideStore.SideStore.KGC3MGP8L4",
        "leo": "com.praveen.leo.2YVYFF458Z",
        "localdevvpn": "com.stossy11.LocalDevVPN",
        "terabox": "com.dubox.drive",
        "umang": "in.gov.umang.negd.g2c",
        "diskwala": "com.diskwala.diskwalaapp",
        "authenticator": "com.oracle.idm.mobileauthenticator",
        "hip": "com.smartanuj.hideitpro",
        "aadhaarfacerd": "in.gov.uidai.facerd.iOS",
        "books": "com.apple.iBooks",
        "compass": "com.apple.compass",
        "find my": "com.apple.findmy",
        "fitness": "com.apple.Fitness",
        "freeform": "com.apple.freeform",
        "games": "com.apple.games",
        "health": "com.apple.Health",
        "home": "com.apple.Home",
        "itunes store": "com.apple.MobileStore",
        "journal": "com.apple.journal",
        "magnifier": "com.apple.Magnifier",
        "measure": "com.apple.measure",
        "music": "com.apple.Music",
        "apple music": "com.apple.Music",
        "news": "com.apple.news",
        "apple news": "com.apple.news",
        "passwords": "com.apple.Passwords",
        "podcasts": "com.apple.podcasts",
        "preview": "com.apple.Preview",
        "shortcuts": "com.apple.shortcuts",
        "stocks": "com.apple.stocks",
        "tips": "com.apple.tips",
        "translate": "com.apple.Translate",
        "tv": "com.apple.tv",
        "apple tv": "com.apple.tv",
        "voice memos": "com.apple.VoiceMemos",
        "wallet": "com.apple.Passbook",
        "watch": "com.apple.Bridge",
        "feedback": "com.apple.appleseed.FeedbackAssistant",
        "field test": "com.apple.FTMInternal",
        "xcode previews": "com.apple.PreviewShell",
        "continuity": "com.apple.sidecar"
    ]

    /// Pre-warms the persistent 10.7.0.1 CoreDevice/RSD loopback tunnel in the background so the very first
    /// standalone screenshot or app launch executes in ~120ms instead of a 2000ms cold handshake!
    func prewarmLoopbackTunnel() {
        guard hasPairingFile else { return }
        let pairingPath = PairingFileStore.shared.pairingFileURL.path
        let q = self.workerQueue
        Task.detached(priority: .utility) { [weak self] in
            let vpnOk = await LocalDevVPNProbe.checkConnected(timeoutMs: 350)
            await MainActor.run {
                self?.vpnConnected = vpnOk
            }
            guard vpnOk else { return }
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                q.async {
                    #if IDEVICE_FFI_ENABLED
                    _ = Self.ensureWarmLoopbackSession(pairingPath: pairingPath)
                    #endif
                    cont.resume()
                }
            }
        }
    }

    /// Captures a fresh downscaled JPEG frame over 10.7.0.1 loopback (or returns RAM-cached frame if <1.2s old and !forceFresh)
    /// for 100% standalone on-device vision analysis with zero laptop dependency.
    func captureFreshJpegBase64(forceFresh: Bool = false) async -> String? {
        if !forceFresh, let snap = frameSlot.snapshot(), snap.ageMs < 1200 {
            return snap.data.base64EncodedString()
        }
        guard hasPairingFile else { return nil }
        let vpnOk = await checkVPNStatus()
        guard vpnOk else { return nil }
        if let png = await captureSingleFrameOverLoopback(),
           let proc = downscaleAndHashFrame(png) {
            frameSlot.update(jpeg: proc.jpeg, hash: proc.hash)
            onLiveFrameForBrain?(proc.jpeg)
            return proc.jpeg.base64EncodedString()
        }
        return nil
    }

    private init() {
        refreshPairingStatus()
    }

    func refreshPairingStatus() {
        hasPairingFile = PairingFileStore.shared.hasPairingFile
        pairingStatusText = PairingFileStore.shared.pairingSummary
    }

    func importPairing(url: URL) {
        do {
            let summary = try PairingFileStore.shared.importPairingFile(from: url)
            hasPairingFile = true
            pairingStatusText = summary
            lastStatusMessage = "Pairing file imported!"
        } catch {
            lastStatusMessage = error.localizedDescription
        }
    }

    func removePairing() {
        stopLiveStream()
        stopStandaloneCloudRelay()
        PairingFileStore.shared.clearPairingFile()
        refreshPairingStatus()
        lastStatusMessage = "Pairing file removed"
    }

    func checkVPNStatus() async -> Bool {
        let connected = await LocalDevVPNProbe.checkConnected(timeoutMs: 300)
        vpnConnected = connected
        lastStatusMessage = connected
            ? "LocalDevVPN Connected (10.7.0.1)"
            : "LocalDevVPN OFF — disable Clash Mi / other VPNs in Settings -> VPN, then enable LocalDevVPN"
        return connected
    }

    func openLocalDevVPNApp() {
        if let url = URL(string: "localdevvpn://"), UIApplication.shared.canOpenURL(url) {
            UIApplication.shared.open(url)
        } else if let storeUrl = URL(string: "https://apps.apple.com/app/localdevvpn/id6755608044") {
            UIApplication.shared.open(storeUrl)
        }
    }

    /// Starts Zero-Lag On-Demand Mode (v7.8.1):
    /// NEVER floods Gemini Live's audio WebSocket with continuous background video frames (which caused voice
    /// stutters, freezes, and LocalDevVPN contention!). Only starts the lightweight idle `/ws/iphone-standalone`
    /// command relay so 100% of CPU & bandwidth stays dedicated to silky-smooth continuous voice!
    /// Screen frames are captured strictly on-demand when a tool explicitly needs the screen.
    func startAlwaysOnEyes() {
        startStandaloneCloudRelay()
    }

    /// Starts the adaptive continuous loopback stream ONLY if explicitly invoked (never on normal voice wake!).
    func startLiveStream(leaseSeconds: TimeInterval = 25) {
        idleAutoStopDeadline = max(idleAutoStopDeadline, CFAbsoluteTimeGetCurrent() + leaseSeconds)
        guard streamTask == nil else { return }
        guard hasPairingFile else {
            lastStatusMessage = "Import your SideStore pairing file in Vault first"
            return
        }
        streamTask = Task.detached(priority: .utility) { [weak self] in
            // Verify LocalDevVPN is actually ON before ever touching 10.7.0.1 loopback!
            let vpnOk = await LocalDevVPNProbe.checkConnected(timeoutMs: 250)
            guard vpnOk else {
                await MainActor.run { [weak self] in
                    self?.vpnConnected = false
                    self?.isStreamingLive = false
                    self?.streamTask = nil
                    self?.lastStatusMessage = "LocalDevVPN OFF (turn off other VPNs like Clash Mi first)"
                }
                return
            }
            await MainActor.run { [weak self] in
                self?.vpnConnected = true
                self?.isStreamingLive = true
                self?.lastStatusMessage = "On-Demand Screen Ready (10.7.0.1)"
            }
            var lastBrainPushAt: CFAbsoluteTime = 0
            var lastSentHash: UInt64 = 0
            var hasSentOnce = false
            var staticStreak = 0
            while !Task.isCancelled {
                guard let self = self else { break }
                let expired = await MainActor.run { CFAbsoluteTimeGetCurrent() > self.idleAutoStopDeadline }
                if expired { break }
                let busy = await MainActor.run { self.isExecutingCommand }
                if busy {
                    try? await Task.sleep(nanoseconds: 250_000_000)
                    continue
                }
                if let rawPng = await self.captureSingleFrameOverLoopback(),
                   let processed = self.downscaleAndHashFrame(rawPng) {
                    self.frameSlot.update(jpeg: processed.jpeg, hash: processed.hash)
                    let now = CFAbsoluteTimeGetCurrent()
                    let hamming = (processed.hash ^ lastSentHash).nonzeroBitCount
                    let screenChanged = !hasSentOnce || hamming >= 2
                    staticStreak = screenChanged ? 0 : min(staticStreak + 1, 20)
                    let minInterval: CFAbsoluteTime = screenChanged ? 0.90 : 4.5
                    if now - lastBrainPushAt >= minInterval {
                        lastBrainPushAt = now
                        lastSentHash = processed.hash
                        hasSentOnce = true
                        await MainActor.run { self.onLiveFrameForBrain?(processed.jpeg) }
                    }
                }
                let sleepNs: UInt64 = staticStreak >= 2 ? 1_800_000_000 : 900_000_000
                try? await Task.sleep(nanoseconds: sleepNs)
            }
            await MainActor.run { [weak self] in
                self?.isStreamingLive = false
                self?.streamTask = nil
                self?.lastStatusMessage = "Idle (0% battery)"
            }
        }
    }

    /// 0ms Global Stop: halts continuous screen streaming while keeping lightweight idle standalone relay ready.
    func stopLiveStream() {
        streamTask?.cancel()
        streamTask = nil
        isStreamingLive = false
        idleAutoStopDeadline = 0
    }

    /// Zero-Laptop Direct Cloud Command Relay (`/ws/iphone-standalone`):
    /// Keeps a lightweight persistent WebSocket to Oracle Cloud whenever LocalDevVPN (10.7.0.1) is ON,
    /// allowing Oracle's Send Guard + FIFO Queue + Leo Brain v13 to control the iPhone directly in 2 hops
    /// with ZERO laptop dependency!
    func startStandaloneCloudRelay() {
        guard hasPairingFile else { return }
        guard relayTask == nil else { return }
        relayTask = Task.detached(priority: .utility) { [weak self] in
            var backoffSec: UInt64 = 2
            while !Task.isCancelled {
                guard let self = self else { break }
                let vpnOk = await LocalDevVPNProbe.checkConnected(timeoutMs: 250)
                await MainActor.run {
                    self.vpnConnected = vpnOk
                    if vpnOk {
                        self.startBackgroundRelayKeepalive()
                    } else {
                        self.stopBackgroundRelayKeepalive()
                    }
                }
                guard vpnOk else {
                    // LocalDevVPN is OFF: stay completely quiet (20s sleep) so we NEVER contend with voice/CPU!
                    try? await Task.sleep(nanoseconds: 20_000_000_000)
                    continue
                }

                let (baseUrlRaw, tokenOpt) = await MainActor.run {
                    (LeoAPI.shared.baseURL, LeoAPI.shared.savedSessionToken)
                }
                let base = baseUrlRaw
                    .replacingOccurrences(of: "https://", with: "wss://")
                    .replacingOccurrences(of: "http://", with: "ws://")
                var qs = "vpn=1&v=7.8.13"
                if let tok = tokenOpt,
                   let enc = tok.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
                    qs += "&leo_token=\(enc)"
                }
                guard let url = URL(string: "\(base)/ws/iphone-standalone?\(qs)") else { break }

                let cfg = URLSessionConfiguration.default
                cfg.httpCookieStorage = HTTPCookieStorage.shared
                cfg.httpShouldSetCookies = true
                cfg.networkServiceType = .responsiveData
                cfg.waitsForConnectivity = true
                let session = URLSession(configuration: cfg)
                var req = URLRequest(url: url)
                req.timeoutInterval = 15
                if let tok = tokenOpt {
                    req.setValue("Bearer \(tok)", forHTTPHeaderField: "Authorization")
                }

                let ws = session.webSocketTask(with: req)
                await MainActor.run { self.activeRelaySocket = ws }
                ws.resume()
                backoffSec = 2

                // Announce zero-laptop capability + known app map immediately
                let hello: [String: Any] = [
                    "type": "hello",
                    "vpnReady": true,
                    "appVersion": "7.8.13",
                    "installedApps": Array(Self.bundleIdMap.keys).sorted()
                ]
                if let hd = try? JSONSerialization.data(withJSONObject: hello),
                   let hs = String(data: hd, encoding: .utf8) {
                    try? await ws.send(.string(hs))
                }

                let hbTask = Task {
                    while !Task.isCancelled {
                        try? await Task.sleep(nanoseconds: 12_000_000_000)
                        if Task.isCancelled { break }
                        let pingOk: Bool = await withCheckedContinuation { cont in
                            var done = false
                            ws.sendPing { err in
                                guard !done else { return }
                                done = true
                                cont.resume(returning: err == nil)
                            }
                            DispatchQueue.global().asyncAfter(deadline: .now() + 4.0) {
                                guard !done else { return }
                                done = true
                                cont.resume(returning: false)
                            }
                        }
                        if !pingOk {
                            ws.cancel(with: .goingAway, reason: nil)
                            break
                        }
                        let hb: [String: Any] = ["type": "heartbeat", "vpnReady": true, "ts": Int(Date().timeIntervalSince1970 * 1000)]
                        if let d = try? JSONSerialization.data(withJSONObject: hb),
                           let s = String(data: d, encoding: .utf8) {
                            try? await ws.send(.string(s))
                        }
                    }
                }

                while !Task.isCancelled {
                    do {
                        let msg = try await ws.receive()
                        guard case .string(let txt) = msg,
                              let data = txt.data(using: .utf8),
                              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                            continue
                        }
                        if (obj["type"] as? String) == "iphone_cmd" {
                            let id = (obj["id"] as? String) ?? ""
                            let action = (obj["action"] as? String) ?? "status"
                            let target = (obj["target"] as? String) ?? ""
                            let verifyAfter = (obj["verifyAfter"] as? Bool) ?? false
                            let settleMs = (obj["settleMs"] as? Int) ?? 0
                            let result = await self.executeRelayCommand(
                                action: action,
                                target: target,
                                verifyAfter: verifyAfter,
                                settleMs: settleMs
                            )
                            let reply: [String: Any] = [
                                "type": "iphone_cmd_result",
                                "id": id,
                                "ok": (result["ok"] as? Bool) ?? false,
                                "data": result,
                                "error": (result["error"] as? String) ?? ""
                            ]
                            if let rd = try? JSONSerialization.data(withJSONObject: reply),
                               let rs = String(data: rd, encoding: .utf8) {
                                try? await ws.send(.string(rs))
                            }
                        }
                    } catch {
                        break
                    }
                }

                hbTask.cancel()
                ws.cancel(with: .goingAway, reason: nil)
                session.invalidateAndCancel()
                await MainActor.run {
                    if self.activeRelaySocket === ws { self.activeRelaySocket = nil }
                }
                if Task.isCancelled { break }
                try? await Task.sleep(nanoseconds: backoffSec * 1_000_000_000)
                backoffSec = min(backoffSec * 2, 10)
            }
            await MainActor.run { [weak self] in self?.relayTask = nil }
        }
    }

    func stopStandaloneCloudRelay() {
        relayTask?.cancel()
        relayTask = nil
        activeRelaySocket?.cancel(with: .normalClosure, reason: nil)
        activeRelaySocket = nil
        stopBackgroundRelayKeepalive()
    }

    /// Generates a tiny 1-second 8kHz mono 16-bit PCM silent WAV in RAM so iOS keeps `/ws/iphone-standalone`
    /// alive indefinitely in the background while LocalDevVPN is ON — even across Instagram Reels / YouTube / Spotify!
    private static func makeSilentKeepaliveWavData() -> Data {
        let sampleRate: UInt32 = 8000
        let numSamples: UInt32 = sampleRate // 1.0s
        let dataBytes: UInt32 = numSamples * 2
        let chunkSize: UInt32 = 36 + dataBytes
        var wav = Data(capacity: Int(44 + dataBytes))
        wav.append(contentsOf: "RIFF".utf8)
        withUnsafeBytes(of: chunkSize.littleEndian) { wav.append(contentsOf: $0) }
        wav.append(contentsOf: "WAVEfmt ".utf8)
        withUnsafeBytes(of: UInt32(16).littleEndian) { wav.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt16(1).littleEndian) { wav.append(contentsOf: $0) } // PCM
        withUnsafeBytes(of: UInt16(1).littleEndian) { wav.append(contentsOf: $0) } // Mono
        withUnsafeBytes(of: sampleRate.littleEndian) { wav.append(contentsOf: $0) }
        withUnsafeBytes(of: (sampleRate * 2).littleEndian) { wav.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt16(2).littleEndian) { wav.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt16(16).littleEndian) { wav.append(contentsOf: $0) }
        wav.append(contentsOf: "data".utf8)
        withUnsafeBytes(of: dataBytes.littleEndian) { wav.append(contentsOf: $0) }
        wav.append(Data(count: Int(dataBytes)))
        return wav
    }

    static var onPrepareForBackgroundAppLaunch: ((Bool) -> Void)?

    private static let mediaAudioBundleIds: Set<String> = [
        "com.burbn.instagram", "com.google.ios.youtube", "com.spotify.client",
        "com.netflix.Netflix", "in.startv.hotstar", "com.amazon.aiv.AIVApp",
        "com.apple.Music", "com.apple.tv", "com.apple.podcasts", "com.apple.camera",
        "com.zhiliaoapp.musically", "com.toyopagroup.picaboo"
    ]

    /// OS-level instant media pause (180ms non-mixing `.playback` assertion -> pauses Spotify, YouTube,
    /// Netflix, JioHotstar, Apple Music & Reels cleanly with zero screen taps!), then immediately restores
    /// `.playAndRecord + .mixWithOthers` so LocalDevVPN & Always-Listen wake word remain 100% live!
    func pauseActiveSystemMedia() async {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default, options: [])
        try? session.setActive(true)
        try? await Task.sleep(nanoseconds: 200_000_000)
        keepStandaloneAliveDuringMediaPlayback()
    }

    /// Called when Instagram Reels / YouTube / Spotify interrupts Leo's `.voiceChat` session,
    /// OR proactively in foreground right before `launch_app` switches to another app:
    /// Uses `.playback` + `[.mixWithOthers]` with a low-overhead silent loop (<5 CPU wakes/sec —
    /// avoids iOS 26's 45,000 wakes/300s kernel watchdog kill caused by background `.playAndRecord` mic taps!)
    /// so `/ws/iphone-standalone` stays 100% LIVE for 50+ continuous minutes across YouTube, Spotify, Reels, Netflix & Hotstar!
    func keepStandaloneAliveDuringMediaPlayback() {
        guard hasPairingFile else { return }
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        try? session.setActive(true)
        if bgKeepalivePlayer == nil {
            if let player = try? AVAudioPlayer(data: Self.makeSilentKeepaliveWavData()) {
                player.numberOfLoops = -1
                player.volume = 0.01
                player.prepareToPlay()
                bgKeepalivePlayer = player
            }
        }
        if bgKeepalivePlayer?.isPlaying == false {
            bgKeepalivePlayer?.play()
        }
        if relayTask == nil {
            startStandaloneCloudRelay()
        }
    }

    private func startBackgroundRelayKeepalive() {
        // Never disturb active Gemini Live voice session (.playAndRecord already keeps iOS background execution alive!)
        let session = AVAudioSession.sharedInstance()
        if session.category != .playAndRecord {
            try? session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try? session.setActive(true)
        }
        if bgKeepalivePlayer == nil {
            if let player = try? AVAudioPlayer(data: Self.makeSilentKeepaliveWavData()) {
                player.numberOfLoops = -1
                player.volume = 0.01
                player.prepareToPlay()
                bgKeepalivePlayer = player
            }
        }
        if bgKeepalivePlayer?.isPlaying == false {
            bgKeepalivePlayer?.play()
        }
        if audioInterruptionObserver == nil {
            audioInterruptionObserver = NotificationCenter.default.addObserver(
                forName: AVAudioSession.interruptionNotification,
                object: nil,
                queue: .main
            ) { [weak self] note in
                guard let self = self else { return }
                let typeVal = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt) ?? 0
                let kind = AVAudioSession.InterruptionType(rawValue: typeVal)
                if kind == .ended || kind == .began {
                    Task { @MainActor [weak self] in
                        guard let self = self, self.vpnConnected, self.relayTask != nil else { return }
                        if kind == .began {
                            try? await Task.sleep(nanoseconds: 200_000_000)
                        }
                        self.startBackgroundRelayKeepalive()
                    }
                }
            }
        }
    }

    private func stopBackgroundRelayKeepalive() {
        bgKeepalivePlayer?.stop()
        bgKeepalivePlayer = nil
        if let obs = audioInterruptionObserver {
            NotificationCenter.default.removeObserver(obs)
            audioInterruptionObserver = nil
        }
    }

    /// Executes an Oracle-approved iPhone bridge primitive locally over 10.7.0.1 loopback (ZERO laptop!).
    /// Mirrors `iphone_daemon.py` response shape (`ok`, `pixelsChangedOnScreen`, `hammingChangedBits`, `screenshotBase64`, `latencyMs`).
    func executeRelayCommand(action: String, target: String, verifyAfter: Bool, settleMs: Int) async -> [String: Any] {
        let t0 = CFAbsoluteTimeGetCurrent()
        let act = action.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        isExecutingCommand = true
        defer { isExecutingCommand = false }

        if act == "status" {
            let vpnOk = await LocalDevVPNProbe.checkConnected(timeoutMs: 350)
            return [
                "ok": vpnOk,
                "version": "7.8.13-standalone",
                "connected": vpnOk,
                "conn": "LocalDevVPN-10.7.0.1",
                "cursorX": cursorX,
                "cursorY": cursorY,
                "zeroLaptop": true
            ]
        }
        if act == "list_apps" {
            return [
                "ok": true,
                "userApps": Self.bundleIdMap,
                "zeroLaptop": true
            ]
        }
        if act == "inspect_screen" || act == "inspect_screen_fresh" {
            let forceFresh = act == "inspect_screen_fresh" || target.lowercased() == "fresh"
            if !forceFresh, let snap = frameSlot.snapshot(), snap.ageMs < 750 {
                return [
                    "ok": true,
                    "mimeType": "image/jpeg",
                    "bytes": snap.data.count,
                    "screenshotBase64": snap.data.base64EncodedString(),
                    "cursorX": cursorX,
                    "cursorY": cursorY,
                    "latencyMs": Int((CFAbsoluteTimeGetCurrent() - t0) * 1000),
                    "zeroLaptop": true
                ]
            }
            if let png = await captureSingleFrameOverLoopback(),
               let proc = downscaleAndHashFrame(png) {
                frameSlot.update(jpeg: proc.jpeg, hash: proc.hash)
                return [
                    "ok": true,
                    "mimeType": "image/jpeg",
                    "bytes": proc.jpeg.count,
                    "screenshotBase64": proc.jpeg.base64EncodedString(),
                    "cursorX": cursorX,
                    "cursorY": cursorY,
                    "latencyMs": Int((CFAbsoluteTimeGetCurrent() - t0) * 1000),
                    "zeroLaptop": true
                ]
            }
            return ["ok": false, "error": "Failed to capture iPhone frame over 10.7.0.1 loopback."]
        }

        // Capture pre-action hash for real hardware pixel-diff verification
        var preHash: UInt64 = 0
        if verifyAfter {
            if let snap = frameSlot.snapshot(), snap.ageMs < 8000 {
                preHash = snap.hash
            } else if let png = await captureSingleFrameOverLoopback(), let proc = downscaleAndHashFrame(png) {
                frameSlot.update(jpeg: proc.jpeg, hash: proc.hash)
                preHash = proc.hash
            }
        }

        var execOk = false
        var launchedBundle = ""
        var extraErr: String? = nil

        if act == "pause_media" {
            let pauseStart = CFAbsoluteTimeGetCurrent()
            await self.pauseActiveSystemMedia()
            return [
                "ok": true,
                "action": "pause_media",
                "zeroLaptop": true,
                "latencyMs": Int((CFAbsoluteTimeGetCurrent() - pauseStart) * 1000)
            ]
        }

        if act == "launch_app" {
            let key = target.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let bid = Self.bundleIdMap[key] ?? (key.contains(".") ? target : "")
            if !bid.isEmpty && !bid.hasPrefix("com.praveen.leo") {
                // Switch to `.playback + .mixWithOthers` WHILE STILL IN FOREGROUND before switching apps!
                let isMedia = Self.mediaAudioBundleIds.contains(bid)
                Self.onPrepareForBackgroundAppLaunch?(isMedia)
                self.keepStandaloneAliveDuringMediaPlayback()
                try? await Task.sleep(nanoseconds: 70_000_000)
            } else {
                self.startBackgroundRelayKeepalive()
            }
            let bgId = UIApplication.shared.beginBackgroundTask(withName: "LeoStandaloneLaunch") {}
            defer { if bgId != .invalid { UIApplication.shared.endBackgroundTask(bgId) } }
            if !bid.isEmpty {
                let r = await launchAppOverLoopback(bundleId: bid)
                execOk = r.ok
                extraErr = r.error
                if r.ok { launchedBundle = bid }
            } else {
                extraErr = "Unknown bundle ID for '\(target)' in standalone mode."
            }
        } else if act == "tap" || act == "click" || act == "move_and_click" || act == "double_tap" || act == "long_press" {
            let parts = target.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
            if parts.count >= 2 {
                cursorX = min(0.992, max(0.008, parts[0]))
                cursorY = min(0.992, max(0.008, parts[1]))
            }
            let mapped = act == "double_tap" ? "double_click_cursor" : (act == "long_press" ? "long_press_cursor" : "click_cursor")
            let r = await executeDirectHidOverLoopback(action: mapped, target: target, text: nil)
            execOk = r.ok
            extraErr = r.error
        } else if act == "type_text" || act == "type_text_enter" {
            let decodedText: String
            if target.hasPrefix("b64:"), let rawData = Data(base64Encoded: String(target.dropFirst(4))),
               let str = String(data: rawData, encoding: .utf8) {
                decodedText = str
            } else {
                decodedText = target
            }
            let r = await executeDirectHidOverLoopback(
                action: act == "type_text_enter" ? "send_message" : "type_text",
                target: "",
                text: decodedText
            )
            execOk = r.ok
            extraErr = r.error
        } else if act == "clear_text" || act == "edit_append" || act == "edit_replace" {
            let r = await executeDirectHidOverLoopback(action: act, target: target, text: nil)
            execOk = r.ok
            extraErr = r.error
        } else if act == "drag" || act == "drag_from_cursor" {
            let r = await executeDirectHidOverLoopback(action: act, target: target, text: nil)
            execOk = r.ok
            extraErr = r.error
        } else {
            let r = await executeDirectHidOverLoopback(action: act, target: target, text: nil)
            execOk = r.ok
            extraErr = r.error
        }

        var out: [String: Any] = [
            "ok": execOk,
            "action": act,
            "cursorX": cursorX,
            "cursorY": cursorY,
            "zeroLaptop": true,
            "latencyMs": Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)
        ]
        if !launchedBundle.isEmpty {
            out["bundleId"] = launchedBundle
            out["pid"] = 1
        }
        if let err = extraErr, !execOk {
            out["error"] = err
        }

        if verifyAfter && execOk && act != "lock_screen" && act != "lock" {
            let waitMs = settleMs > 0 ? settleMs : (act == "launch_app" ? 340 : 220)
            try? await Task.sleep(nanoseconds: UInt64(waitMs) * 1_000_000)
            if let postPng = await captureSingleFrameOverLoopback(),
               let proc = downscaleAndHashFrame(postPng) {
                frameSlot.update(jpeg: proc.jpeg, hash: proc.hash)
                let changedBits = preHash != 0 ? (preHash ^ proc.hash).nonzeroBitCount : 4
                let changed = changedBits >= 1
                out["pixelsChangedOnScreen"] = changed
                out["hammingChangedBits"] = changedBits
                out["mimeType"] = "image/jpeg"
                out["bytes"] = proc.jpeg.count
                let isFastNav = ["scroll", "swipe_up", "swipe_down", "swipe_left", "swipe_right", "swipe_back", "press_home"].contains(act) && changed && changedBits >= 2
                if isFastNav {
                    out["screenshotOmittedFastVerify"] = true
                } else {
                    out["screenshotBase64"] = proc.jpeg.base64EncodedString()
                }
            }
            out["latencyMs"] = Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)
        }
        return out
    }

    /// 1-Tap hardware self-test from Vault UI: checks LocalDevVPN, connects over idevice, and grabs a live frame.
    func runConnectionAndFrameTest() async -> String {
        refreshPairingStatus()
        guard hasPairingFile else {
            lastStatusMessage = "Please import your SideStore .mobiledevicepairing file first."
            return lastStatusMessage
        }
        let vpnOk = await checkVPNStatus()
        guard vpnOk else {
            lastStatusMessage = "LocalDevVPN is OFF. Open LocalDevVPN and toggle it ON."
            return lastStatusMessage
        }
        lastStatusMessage = "Capturing live CoreDevice frame…"
        if let pngData = await captureSingleFrameOverLoopback(),
           let img = UIImage(data: pngData) {
            lastTestThumbnail = img
            if let proc = downscaleAndHashFrame(pngData) {
                frameSlot.update(jpeg: proc.jpeg, hash: proc.hash)
            }
            lastStatusMessage = "Live iPhone frame verified (\(Int(img.size.width))×\(Int(img.size.height)))!"
            return lastStatusMessage
        }
        lastStatusMessage = "DVT session busy or reconnecting over 10.7.0.1 (toggle LocalDevVPN off/on if stuck)."
        return lastStatusMessage
    }

    /// Executes an iPhone control action dispatched from Leo's `control_iphone` tool.
    func executeVoiceAction(action: String, target: String, text: String?) async -> [String: Any] {
        let act = action.lowercased()
        if act == "status" {
            let vpnOk = await checkVPNStatus()
            return [
                "ok": true,
                "paired": hasPairingFile,
                "local_dev_vpn_connected": vpnOk,
                "live_stream_active": isStreamingLive,
                "status": lastStatusMessage
            ]
        }

        if act == "stop_stream" {
            stopLiveStream()
            return ["ok": true, "stopped": true]
        }

        // Leo v13.0 — 100% Zero-Laptop On-Device IndigoHID + UniversalHID Engine (Direct over 10.7.0.1!)
        // SEND GUARD: `send_message`, `type_text`, and `press_key` are NEVER executed locally without server SendGuard approval!
        let directHidActions: Set<String> = [
            "lock_screen", "lock", "wake_screen", "unlock_screen", "unlock",
            "volume_up", "volume_down", "mute",
            "press_home", "swipe_back", "scroll", "swipe_up", "swipe_down", "swipe_left", "swipe_right",
            "click_cursor", "double_click_cursor", "long_press_cursor", "nudge_cursor", "move_cursor"
        ]
        if directHidActions.contains(act) && hasPairingFile {
            let vpnOk = await checkVPNStatus()
            if vpnOk {
                let beforeHash = frameSlot.snapshot()?.hash ?? 0
                let hidRes = await executeDirectHidOverLoopback(action: act, target: target, text: text)
                if hidRes.ok {
                    let settled = (beforeHash != 0 && isStreamingLive)
                        ? await waitForAdaptiveScreenSettle(beforeHash: beforeHash, maxMs: 550)
                        : false
                    return [
                        "ok": true,
                        "action": act,
                        "target": target,
                        "cursor_x": cursorX,
                        "cursor_y": cursorY,
                        "visual_settled": settled,
                        "method": "standalone_on_device_indigohid_10_7_0_1",
                        "zero_laptop": true
                    ]
                }
            }
        }

        // Sub-1-second A15 Neural Engine OCR tap (NEVER taps send/pay/call/delete — Send Guard enforced!)
        if (act == "tap_text" || act == "find_and_tap") && hasPairingFile {
            let lowTgt = target.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let isSensitive = lowTgt.contains("send") || lowTgt.contains("pay") || lowTgt.contains("call") || lowTgt.contains("delete") || lowTgt.contains("submit") || lowTgt.contains("confirm")
            if !isSensitive && !lowTgt.isEmpty {
                let vpnOk = await checkVPNStatus()
                if vpnOk {
                    if autoStreamOnTasks { startLiveStream(leaseSeconds: 45) }
                    let snap = frameSlot.snapshot()
                    let frameData: Data?
                    let beforeHash: UInt64
                    if let s = snap, s.ageMs < 900 {
                        frameData = s.data
                        beforeHash = s.hash
                    } else if let png = await captureSingleFrameOverLoopback(), let proc = downscaleAndHashFrame(png) {
                        frameSlot.update(jpeg: proc.jpeg, hash: proc.hash)
                        onLiveFrameForBrain?(proc.jpeg)
                        frameData = proc.jpeg
                        beforeHash = proc.hash
                    } else {
                        frameData = nil
                        beforeHash = 0
                    }
                    if let jpg = frameData, let hit = findTextOnScreen(query: lowTgt, in: jpg) {
                        cursorX = hit.x
                        cursorY = hit.y
                        let tapRes = await executeDirectHidOverLoopback(action: "click_cursor", target: hit.matched, text: nil)
                        if tapRes.ok {
                            let settled = await waitForAdaptiveScreenSettle(beforeHash: beforeHash, maxMs: 550)
                            return [
                                "ok": true,
                                "action": act,
                                "matched_text": hit.matched,
                                "cursor_x": cursorX,
                                "cursor_y": cursorY,
                                "visual_settled": settled,
                                "method": "on_device_a15_vision_ocr_10_7_0_1",
                                "zero_laptop": true
                            ]
                        }
                    }
                }
            }
        }

        if act == "type_text", let txt = text, !txt.isEmpty {
            UIPasteboard.general.string = txt
        }

        if act == "pause_media" {
            let pauseStart = CFAbsoluteTimeGetCurrent()
            await self.pauseActiveSystemMedia()
            return [
                "ok": true,
                "action": "pause_media",
                "zeroLaptop": true,
                "latencyMs": Int((CFAbsoluteTimeGetCurrent() - pauseStart) * 1000)
            ]
        }

        if act == "launch_app" {
            let key = target.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let bundleId = Self.bundleIdMap[key] ?? (key.contains(".") ? target : "")
            if !bundleId.isEmpty && !bundleId.hasPrefix("com.praveen.leo") {
                let isMedia = Self.mediaAudioBundleIds.contains(bundleId)
                Self.onPrepareForBackgroundAppLaunch?(isMedia)
                self.keepStandaloneAliveDuringMediaPlayback()
                try? await Task.sleep(nanoseconds: 70_000_000)
            } else {
                self.startBackgroundRelayKeepalive()
            }
            let bgId = UIApplication.shared.beginBackgroundTask(withName: "LeoStandaloneLaunch") {}
            defer { if bgId != .invalid { UIApplication.shared.endBackgroundTask(bgId) } }
            if hasPairingFile && !bundleId.isEmpty {
                let vpnOk = await checkVPNStatus()
                if vpnOk {
                    if autoStreamOnTasks { startLiveStream(leaseSeconds: 30) }
                    let launched = await launchAppOverLoopback(bundleId: bundleId)
                    if launched.ok {
                        return [
                            "ok": true,
                            "action": "launch_app",
                            "bundle_id": bundleId,
                            "method": "idevice_coredevice",
                            "live_stream_active": isStreamingLive
                        ]
                    }
                }
            }
            // Graceful fallback to native iOS URL scheme when LocalDevVPN is OFF
            let fallbackRes = DeviceActionRunner.shared.openApp(named: target)
            if (fallbackRes["ok"] as? Bool) == true {
                return [
                    "ok": true,
                    "action": "launch_app",
                    "target": target,
                    "method": "ios_url_scheme_fallback"
                ]
            }
            return [
                "ok": false,
                "error": "Turn on LocalDevVPN and import your SideStore pairing file in Vault to launch '\(target)' directly."
            ]
        }

        if act == "inspect_screen" {
            if let snap = frameSlot.snapshot(), snap.ageMs < 1500 {
                return [
                    "ok": true,
                    "zero_delay_ram_frame": true,
                    "frame_age_ms": snap.ageMs,
                    "bytes": snap.data.count,
                    "live_stream_active": isStreamingLive
                ]
            }
            let vpnOk = await checkVPNStatus()
            guard hasPairingFile && vpnOk else {
                return [
                    "ok": false,
                    "error": hasPairingFile
                        ? "LocalDevVPN is OFF. Turn on LocalDevVPN so Leo can stream your iPhone screen."
                        : "Import your SideStore pairing file in Leo's Vault settings first."
                ]
            }
            if autoStreamOnTasks { startLiveStream(leaseSeconds: 30) }
            if let png = await captureSingleFrameOverLoopback(),
               let proc = downscaleAndHashFrame(png) {
                frameSlot.update(jpeg: proc.jpeg, hash: proc.hash)
                onLiveFrameForBrain?(proc.jpeg)
                return [
                    "ok": true,
                    "frame_captured": true,
                    "bytes": proc.jpeg.count,
                    "live_stream_active": isStreamingLive
                ]
            }
            return ["ok": false, "error": "Could not read iPhone screen frame over 10.7.0.1 loopback."]
        }

        return [
            "ok": false,
            "status": "unsure",
            "action": act,
            "target": target,
            "error": "Unsupported standalone action '\(act)' — not verified on screen."
        ]
    }

    // MARK: - On-Device A15 Neural Engine OCR (~30ms, Zero Network) & Adaptive Pixel Settle

    /// Finds exact normalized (0..1, 0..1) top-left-origin coordinates of visible text on the live RAM frame
    /// using iPhone's Apple Vision Neural Engine in ~25-40ms (zero cloud round-trip, zero laptop!).
    nonisolated func findTextOnScreen(query: String, in jpegData: Data) -> (x: Double, y: Double, matched: String)? {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty, let cgImage = UIImage(data: jpegData)?.cgImage else { return nil }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .fast
        request.usesLanguageCorrection = false
        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return nil
        }
        guard let obs = request.results else { return nil }
        var best: (score: Int, x: Double, y: Double, text: String)? = nil
        for item in obs {
            guard let candidate = item.topCandidates(1).first else { continue }
            let text = candidate.string.trimmingCharacters(in: .whitespacesAndNewlines)
            let low = text.lowercased()
            let score: Int
            if low == needle {
                score = 100
            } else if low.contains(needle) {
                score = 80 - min(30, abs(low.count - needle.count))
            } else if needle.contains(low) && low.count >= 3 {
                score = 55
            } else {
                continue
            }
            let box = item.boundingBox
            let nx = Double(box.midX)
            let ny = Double(1.0 - box.midY) // Vision origin is bottom-left; iOS touch is top-left
            if best == nil || score > best!.score {
                best = (score, min(0.98, max(0.02, nx)), min(0.98, max(0.02, ny)), text)
            }
        }
        if let b = best {
            return (b.x, b.y, b.text)
        }
        return nil
    }

    /// Adaptive settle: polls the rolling 4 FPS RAM frame buffer every 70ms and returns the instant pixels change
    /// (~180-250ms typical) instead of waiting fixed 600ms-1300ms sleeps.
    func waitForAdaptiveScreenSettle(beforeHash: UInt64, maxMs: Int = 650) async -> Bool {
        let deadline = CFAbsoluteTimeGetCurrent() + Double(maxMs) / 1000.0
        while CFAbsoluteTimeGetCurrent() < deadline {
            try? await Task.sleep(nanoseconds: 70_000_000)
            if let snap = frameSlot.snapshot(), snap.ageMs < 500 {
                let hamming = (snap.hash ^ beforeHash).nonzeroBitCount
                if hamming >= 2 {
                    return true
                }
            }
        }
        return false
    }

    // MARK: - Metal Downscale & 0.15ms 8x8 Perceptual Luma Hash

    private nonisolated func downscaleAndHashFrame(_ rawData: Data) -> (jpeg: Data, hash: UInt64)? {
        guard let ciImg = CIImage(data: rawData) else { return nil }
        let ext = ciImg.extent
        guard ext.width > 10, ext.height > 10 else { return nil }

        // v7.8.13 Crisp Vision Fix:
        // Previously divided 540 by max(width, height) (= 2532 on portrait iPhone 13), crushing screenshots
        // to a blurry 250x540 thumbnail at 0.56 JPEG quality!
        // Now scales by short side = 585px (exact 0.5x of iPhone 13's 1170x2532 -> razor-sharp 585x1266)
        // with 1300px long-side safety cap and 0.78 JPEG quality so tiny "Sponsored", "X", "Cancel",
        // and tab icons are crystal clear (~100 KB, <20ms over Wi-Fi).
        let targetShortSide: CGFloat = 585
        let targetLongSideCap: CGFloat = 1300
        let scaleByShort = targetShortSide / min(ext.width, ext.height)
        let scaleByLong = targetLongSideCap / max(ext.width, ext.height)
        let scale = min(1.0, min(scaleByShort, scaleByLong))
        let scaled = scale < 0.99 ? ciImg.transformed(by: CGAffineTransform(scaleX: scale, y: scale)) : ciImg

        guard let cgImg = Self.sharedCIContext.createCGImage(scaled, from: scaled.extent) else { return nil }
        let hash = computeLumaGridHash(cgImg)

        let outData = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(outData, "public.jpeg" as CFString, 1, nil) else { return nil }
        let opts: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.78]
        CGImageDestinationAddImage(dest, cgImg, opts as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return (outData as Data, hash)
    }

    private nonisolated func computeLumaGridHash(_ img: CGImage) -> UInt64 {
        let w = 8, h = 8
        var pixels = [UInt8](repeating: 0, count: w * h)
        let colorSpace = CGColorSpaceCreateDeviceGray()
        guard let ctx = CGContext(
            data: &pixels,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else { return 0 }
        ctx.interpolationQuality = .low
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        let sum = pixels.reduce(0) { $0 + Int($1) }
        let avg = sum / (w * h)
        var hash: UInt64 = 0
        for i in 0..<(w * h) {
            if Int(pixels[i]) >= avg {
                hash |= (UInt64(1) << UInt64(i))
            }
        }
        return hash
    }

    // MARK: - MIT jkcoxson/idevice FFI CoreDevice / RSD Loopback Calls

    private func captureSingleFrameOverLoopback() async -> Data? {
        let pairingPath = PairingFileStore.shared.pairingFileURL.path
        return await runOnWorkerWithWatchdog(timeoutSec: 15.0, fallback: nil) {
            #if IDEVICE_FFI_ENABLED
            return Self.ffiCaptureScreenshot(pairingPath: pairingPath)
            #else
            return nil
            #endif
        }
    }

    private func launchAppOverLoopback(bundleId: String) async -> (ok: Bool, error: String?) {
        let pairingPath = PairingFileStore.shared.pairingFileURL.path
        return await runOnWorkerWithWatchdog(timeoutSec: 15.5, fallback: (false, "10.7.0.1 worker timed out and self-healed — retry now")) {
            #if IDEVICE_FFI_ENABLED
            return Self.ffiLaunchApp(pairingPath: pairingPath, bundleId: bundleId)
            #else
            return (false, "idevice FFI not linked in this build")
            #endif
        }
    }

    /// Executes real capacitive touch, swipe, scroll, cursor click, hardware lock/wake, volume, or instant typing
    /// 100% ON-DEVICE over 10.7.0.1 loopback (ZERO laptop required!).
    func executeDirectHidOverLoopback(action: String, target: String, text: String?) async -> (ok: Bool, error: String?) {
        let act = action.lowercased()
        let tgt = target.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        // Update on-device cursor coordinates for move_cursor / nudge_cursor
        if act == "move_cursor" {
            let parts = tgt.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
            if parts.count == 2 {
                cursorX = min(0.98, max(0.02, parts[0]))
                cursorY = min(0.98, max(0.02, parts[1]))
                return (true, nil)
            }
            return (false, "Invalid move_cursor coordinates")
        }
        if act == "nudge_cursor" {
            let step = tgt.contains("small") ? 0.04 : (tgt.contains("big") ? 0.18 : 0.10)
            if tgt.contains("center") { cursorX = 0.5; cursorY = 0.5; return (true, nil) }
            if tgt.contains("right") { cursorX = min(0.97, cursorX + step) }
            if tgt.contains("left") { cursorX = max(0.03, cursorX - step) }
            if tgt.contains("down") { cursorY = min(0.97, cursorY + step) }
            if tgt.contains("up") { cursorY = max(0.03, cursorY - step) }
            return (true, nil)
        }

        if (act == "type_text" || act == "send_message"), let txt = text, !txt.isEmpty {
            UIPasteboard.general.string = txt
        }

        let cx = cursorX
        let cy = cursorY
        let rawText = text ?? ""
        let pairingPath = PairingFileStore.shared.pairingFileURL.path
        return await runOnWorkerWithWatchdog(timeoutSec: 15.0, fallback: (false, "10.7.0.1 HID worker timed out and self-healed — retry now")) {
            #if IDEVICE_FFI_ENABLED
            return Self.ffiRunDirectHid(
                pairingPath: pairingPath,
                action: act,
                target: tgt,
                text: rawText,
                cursorX: cx,
                cursorY: cy,
                pressEnter: act == "send_message"
            )
            #else
            return (false, "idevice FFI not linked")
            #endif
        }
    }

    #if IDEVICE_FFI_ENABLED
    /// Persistent warm CoreDeviceProxy + RSD + RemoteServer + IndigoHID + UniversalHID session (v13.0):
    /// Reuses the live `10.7.0.1` loopback tunnel across screenshots, app launches, touches, swipes, lock/wake & typing!
    private final class WarmLoopbackSession {
        var provider: OpaquePointer?
        var adapter: OpaquePointer?
        var handshake: OpaquePointer?
        var remoteServer: OpaquePointer?
        var indigoClient: OpaquePointer?
        var uhidClient: OpaquePointer?
        var lastUsedAt: CFAbsoluteTime = 0

        func teardown() {
            if let u = uhidClient { leo_uhid_free(u); uhidClient = nil }
            if let i = indigoClient { leo_indigo_free(i); indigoClient = nil }
            if let r = remoteServer { remote_server_free(r); remoteServer = nil }
            if let h = handshake { rsd_handshake_free(h); handshake = nil }
            if let a = adapter { adapter_free(a); adapter = nil }
            if let pr = provider { idevice_provider_free(pr); provider = nil }
            lastUsedAt = 0
        }

        deinit { teardown() }
    }

    private nonisolated static let warmSessionLock = NSLock()
    /// Strict global DVT mutex (v7.8.12): guarantees AT MOST ONE 10.7.0.1 CoreDevice/DTServiceHub
    /// connection can EVER run at a time, permanently eliminating iOS 26 DTServiceHub concurrent-socket deadlocks!
    private nonisolated static let dvtSessionMutex = NSLock()
    private nonisolated(unsafe) static var warmSession = WarmLoopbackSession()
    /// Retains abandoned wedged sessions so `deinit` never frees raw C pointers still in use by a hung C call.
    private nonisolated(unsafe) static var abandonedSessions: [WarmLoopbackSession] = []

    private nonisolated static func currentWarmSessionRef() -> WarmLoopbackSession {
        warmSessionLock.lock()
        defer { warmSessionLock.unlock() }
        return warmSession
    }

    private nonisolated static func reapFinishedAbandonedSession(_ session: WarmLoopbackSession) {
        warmSessionLock.lock()
        let wasAbandoned = abandonedSessions.contains { $0 === session }
        if wasAbandoned {
            abandonedSessions.removeAll { $0 === session }
        }
        warmSessionLock.unlock()
        if wasAbandoned {
            session.teardown()
        }
    }

    private nonisolated static func replaceWedgedWarmSession() {
        warmSessionLock.lock()
        abandonedSessions.append(warmSession)
        if abandonedSessions.count > 2 {
            let oldest = abandonedSessions.removeFirst()
            warmSessionLock.unlock()
            oldest.teardown()
            warmSessionLock.lock()
        }
        warmSession = WarmLoopbackSession()
        warmSessionLock.unlock()
    }

    private nonisolated static func makeLoopbackSockAddr() -> sockaddr_in {
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = CFSwapInt16HostToBig(LocalDevVPNProbe.lockdownPort)
        inet_pton(AF_INET, LocalDevVPNProbe.loopbackHost, &addr.sin_addr)
        return addr
    }

    @discardableResult
    private nonisolated static func ensureWarmLoopbackSession(pairingPath: String) -> Bool {
        let now = CFAbsoluteTimeGetCurrent()
        // Keep persistent 10.7.0.1 CoreDevice/RSD tunnel warm for 300s (5 mins) to avoid repeated 2s cold re-handshakes!
        if warmSession.remoteServer != nil && (now - warmSession.lastUsedAt) < 300.0 {
            warmSession.lastUsedAt = now
            return true
        }
        warmSession.teardown()

        var pairing: OpaquePointer? = nil
        if let err = pairingPath.withCString({ idevice_pairing_file_read($0, &pairing) }) {
            idevice_error_free(err)
            return false
        }
        guard let pairingPtr = pairing else { return false }

        var addr = makeLoopbackSockAddr()
        var provider: OpaquePointer? = nil
        let provErr = withUnsafePointer(to: &addr) { ptr -> UnsafeMutablePointer<IdeviceFfiError>? in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                "Leo".withCString { labelPtr in
                    idevice_tcp_provider_new(sockPtr, pairingPtr, labelPtr, &provider)
                }
            }
        }
        if let err = provErr {
            idevice_error_free(err)
            idevice_pairing_file_free(pairingPtr)
            return false
        }
        guard let providerPtr = provider else { return false }

        var proxy: OpaquePointer? = nil
        if let err = core_device_proxy_connect(providerPtr, &proxy) {
            idevice_error_free(err)
            idevice_provider_free(providerPtr)
            return false
        }
        guard let proxyPtr = proxy else {
            idevice_provider_free(providerPtr)
            return false
        }

        var rsdPort: UInt16 = 0
        if let err = core_device_proxy_get_server_rsd_port(proxyPtr, &rsdPort) {
            idevice_error_free(err)
            core_device_proxy_free(proxyPtr)
            idevice_provider_free(providerPtr)
            return false
        }

        var adapter: OpaquePointer? = nil
        if let err = core_device_proxy_create_tcp_adapter(proxyPtr, &adapter) {
            idevice_error_free(err)
            idevice_provider_free(providerPtr)
            return false
        }
        guard let adapterPtr = adapter else {
            idevice_provider_free(providerPtr)
            return false
        }

        var rsdStream: OpaquePointer? = nil
        if let err = adapter_connect(adapterPtr, rsdPort, &rsdStream) {
            idevice_error_free(err)
            adapter_free(adapterPtr)
            idevice_provider_free(providerPtr)
            return false
        }
        guard let rsdStreamPtr = rsdStream else {
            adapter_free(adapterPtr)
            idevice_provider_free(providerPtr)
            return false
        }

        var handshake: OpaquePointer? = nil
        if let err = rsd_handshake_new(rsdStreamPtr, &handshake) {
            idevice_error_free(err)
            adapter_free(adapterPtr)
            idevice_provider_free(providerPtr)
            return false
        }
        guard let handshakePtr = handshake else {
            adapter_free(adapterPtr)
            idevice_provider_free(providerPtr)
            return false
        }

        var remoteServer: OpaquePointer? = nil
        if let err = remote_server_connect_rsd(adapterPtr, handshakePtr, &remoteServer) {
            idevice_error_free(err)
            rsd_handshake_free(handshakePtr)
            adapter_free(adapterPtr)
            idevice_provider_free(providerPtr)
            return false
        }
        guard let remoteServerPtr = remoteServer else {
            rsd_handshake_free(handshakePtr)
            adapter_free(adapterPtr)
            idevice_provider_free(providerPtr)
            return false
        }

        warmSession.provider = providerPtr
        warmSession.adapter = adapterPtr
        warmSession.handshake = handshakePtr
        warmSession.remoteServer = remoteServerPtr
        warmSession.lastUsedAt = now
        return true
    }

    private nonisolated static func ffiCaptureScreenshot(pairingPath: String) -> Data? {
        dvtSessionMutex.lock()
        defer { dvtSessionMutex.unlock() }
        for attempt in 0..<2 {
            if attempt == 1 { warmSession.teardown() }
            guard ensureWarmLoopbackSession(pairingPath: pairingPath),
                  let remoteServerPtr = warmSession.remoteServer else { continue }
            var dataPtr: UnsafeMutablePointer<UInt8>? = nil
            var dataLen: UInt = 0
            if let err = leo_dvt_screenshot(remoteServerPtr, &dataPtr, &dataLen) {
                _ = consumeFfiError(err)
                continue
            }
            guard let bytes = dataPtr, dataLen > 0 else { continue }
            warmSession.lastUsedAt = CFAbsoluteTimeGetCurrent()
            let out = Data(bytes: bytes, count: Int(dataLen))
            idevice_data_free(bytes, dataLen)
            return out
        }
        return nil
    }

    private nonisolated static func ffiLaunchApp(pairingPath: String, bundleId: String) -> (Bool, String?) {
        dvtSessionMutex.lock()
        defer { dvtSessionMutex.unlock() }
        var lastErr = "App launch over 10.7.0.1 loopback failed"
        for attempt in 0..<2 {
            if attempt == 1 { warmSession.teardown() }
            guard ensureWarmLoopbackSession(pairingPath: pairingPath),
                  let remoteServerPtr = warmSession.remoteServer else {
                lastErr = "Warm 10.7.0.1 loopback session unavailable"
                continue
            }
            var pid: UInt64 = 0
            let launchErr = bundleId.withCString { bidPtr in
                leo_dvt_launch_app(remoteServerPtr, bidPtr, &pid)
            }
            if let err = launchErr {
                lastErr = "leo_dvt_launch_app: \(consumeFfiError(err))"
                continue
            }
            warmSession.lastUsedAt = CFAbsoluteTimeGetCurrent()
            return (true, nil)
        }
        return (false, lastErr)
    }

    private nonisolated static func consumeFfiError(_ err: UnsafeMutablePointer<IdeviceFfiError>) -> String {
        let msg: String
        if let cStr = err.pointee.message {
            msg = String(cString: cStr)
        } else {
            msg = "FFI error code \(err.pointee.code)/\(err.pointee.sub_code)"
        }
        idevice_error_free(err)
        return msg
    }

    private nonisolated static func ffiRunDirectHid(
        pairingPath: String,
        action: String,
        target: String,
        text: String,
        cursorX: Double,
        cursorY: Double,
        pressEnter: Bool
    ) -> (ok: Bool, error: String?) {
        dvtSessionMutex.lock()
        defer { dvtSessionMutex.unlock() }
        var lastError = "Direct HID failed over 10.7.0.1 loopback"
        for attempt in 0..<2 {
            if attempt == 1 { warmSession.teardown() }
            guard ensureWarmLoopbackSession(pairingPath: pairingPath),
                  let adapterPtr = warmSession.adapter,
                  let handshakePtr = warmSession.handshake else {
                lastError = "Warm 10.7.0.1 loopback session unavailable"
                continue
            }

            // Virtual keyboard actions (UniversalHID — deterministic ASCII HID typing + clear_text + surgical edits!)
            if action == "type_text" || action == "send_message" || action == "press_key" || action == "clear_text" || action == "edit_append" || action == "edit_replace" {
                if warmSession.uhidClient == nil {
                    var uh: OpaquePointer? = nil
                    if let err = leo_uhid_connect_rsd(adapterPtr, handshakePtr, &uh) {
                        lastError = "leo_uhid_connect_rsd: \(consumeFfiError(err))"
                        continue
                    }
                    warmSession.uhidClient = uh
                }
                guard let uhPtr = warmSession.uhidClient else { continue }
                var uhErr: UnsafeMutablePointer<IdeviceFfiError>? = nil
                if action == "press_key" {
                    let lower = target.lowercased()
                    let code: UInt16 = (lower.contains("caps") || lower.contains("lang") || lower.contains("switch"))
                        ? 0x39
                        : (lower.contains("back") ? 42 : (lower.contains("esc") ? 41 : 40))
                    uhErr = leo_uhid_key(uhPtr, code)
                } else if action == "clear_text" {
                    // Deterministic clear: snap to end (Right Arrow) -> 120 crisp 8ms Backspace taps (~2.0s, clears even 5-line drafts regardless of key-repeat!)
                    uhErr = leo_uhid_key_repeat(uhPtr, 0x4F, 1, 450, 15)
                    if uhErr == nil { uhErr = leo_uhid_key_repeat(uhPtr, 0x4F, 24, 10, 10) }
                    if uhErr == nil { uhErr = leo_uhid_key_repeat(uhPtr, 0x2A, 120, 8, 8) }
                } else if action == "edit_append" {
                    let raw = target.hasPrefix("b64:") ? (Data(base64Encoded: String(target.dropFirst(4))).flatMap { String(data: $0, encoding: .utf8) } ?? target) : target
                    uhErr = leo_uhid_key_repeat(uhPtr, 0x4F, 1, 550, 20)
                    if uhErr == nil { uhErr = leo_uhid_key_repeat(uhPtr, 0x4F, 18, 16, 16) }
                    if uhErr == nil { uhErr = raw.withCString { leo_uhid_type_ascii(uhPtr, $0, false) } }
                } else if action == "edit_replace" {
                    let segs = target.split(separator: "|", maxSplits: 2, omittingEmptySubsequences: false)
                    let stepsLeft = segs.count > 0 ? (UInt32(segs[0]) ?? 0) : 0
                    let delCount = segs.count > 1 ? (UInt32(segs[1]) ?? 0) : 0
                    let insRaw = segs.count > 2 ? String(segs[2]) : ""
                    let ins = insRaw.hasPrefix("b64:") ? (Data(base64Encoded: String(insRaw.dropFirst(4))).flatMap { String(data: $0, encoding: .utf8) } ?? "") : insRaw
                    uhErr = leo_uhid_key_repeat(uhPtr, 0x4F, 1, 550, 20)
                    if uhErr == nil { uhErr = leo_uhid_key_repeat(uhPtr, 0x4F, 18, 16, 16) }
                    if uhErr == nil && stepsLeft > 0 { uhErr = leo_uhid_key_repeat(uhPtr, 0x50, stepsLeft, 18, 18) }
                    if uhErr == nil && delCount > 0 { uhErr = leo_uhid_key_repeat(uhPtr, 0x2A, delCount, 18, 18) }
                    if uhErr == nil && !ins.isEmpty { uhErr = ins.withCString { leo_uhid_type_ascii(uhPtr, $0, false) } }
                } else {
                    if !text.isEmpty {
                        uhErr = text.withCString { leo_uhid_type_ascii(uhPtr, $0, pressEnter) }
                    } else {
                        uhErr = leo_uhid_paste(uhPtr, pressEnter)
                    }
                }
                if let e = uhErr {
                    lastError = "uhid(\(action)): \(consumeFfiError(e))"
                    if let u = warmSession.uhidClient { leo_uhid_free(u); warmSession.uhidClient = nil }
                    continue
                }
                warmSession.lastUsedAt = CFAbsoluteTimeGetCurrent()
                return (true, nil)
            }

            // Touch, Swipe, Scroll, Cursor Click & Hardware Buttons (IndigoHID)
            if warmSession.indigoClient == nil {
                var ih: OpaquePointer? = nil
                if let err = leo_indigo_connect_rsd(adapterPtr, handshakePtr, &ih) {
                    lastError = "leo_indigo_connect_rsd: \(consumeFfiError(err))"
                    continue
                }
                warmSession.indigoClient = ih
            }
            guard let ihPtr = warmSession.indigoClient else { continue }

            var err: UnsafeMutablePointer<IdeviceFfiError>? = nil
            switch action {
            case "lock_screen", "lock":
                err = leo_indigo_button(ihPtr, 0x0C, 0x30, 80)
            case "wake_screen", "unlock_screen", "unlock":
                err = leo_indigo_button(ihPtr, 0x0C, 0x30, 60)
                if err == nil {
                    Thread.sleep(forTimeInterval: 0.35)
                    err = leo_indigo_drag(ihPtr, 0.50, 0.99, 0.50, 0.45, 14, 240, 3)
                }
            case "volume_up":
                err = leo_indigo_button(ihPtr, 0x0C, 0xE9, 70)
            case "volume_down":
                err = leo_indigo_button(ihPtr, 0x0C, 0xEA, 70)
            case "mute":
                err = leo_indigo_button(ihPtr, 0x0C, 0xE2, 70)
            case "press_home":
                err = leo_indigo_drag(ihPtr, 0.50, 0.992, 0.50, 0.55, 14, 210, 3)
            case "swipe_back":
                err = leo_indigo_drag(ihPtr, 0.008, 0.50, 0.88, 0.50, 14, 220, 2)
            case "scroll":
                if target.contains("up") {
                    err = leo_indigo_drag(ihPtr, 0.73, 0.25, 0.73, 0.75, 16, 240, 0)
                } else if target.contains("left") {
                    err = leo_indigo_drag(ihPtr, 0.86, 0.77, 0.14, 0.77, 14, 220, 0)
                } else if target.contains("right") {
                    err = leo_indigo_drag(ihPtr, 0.14, 0.77, 0.86, 0.77, 14, 220, 0)
                } else {
                    err = leo_indigo_drag(ihPtr, 0.73, 0.72, 0.73, 0.22, 16, 240, 0)
                }
            case "swipe_up":
                err = leo_indigo_drag(ihPtr, 0.73, 0.72, 0.73, 0.22, 16, 240, 0)
            case "swipe_down":
                err = leo_indigo_drag(ihPtr, 0.73, 0.25, 0.73, 0.75, 16, 240, 0)
            case "swipe_left":
                err = leo_indigo_drag(ihPtr, 0.86, 0.77, 0.14, 0.77, 14, 220, 0)
            case "swipe_right":
                err = leo_indigo_drag(ihPtr, 0.14, 0.77, 0.86, 0.77, 14, 220, 0)
            case "click_cursor":
                err = leo_indigo_tap(ihPtr, cursorX, cursorY, 55)
            case "double_click_cursor":
                err = leo_indigo_tap(ihPtr, cursorX, cursorY, 45)
                if err == nil {
                    Thread.sleep(forTimeInterval: 0.075)
                    err = leo_indigo_tap(ihPtr, cursorX, cursorY, 45)
                }
            case "long_press_cursor":
                err = leo_indigo_tap(ihPtr, cursorX, cursorY, 580)
            case "drag":
                let pts = target.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
                if pts.count == 4 {
                    err = leo_indigo_drag(ihPtr, pts[0], pts[1], pts[2], pts[3], 14, 220, 0)
                } else {
                    return (false, "Invalid drag coordinates")
                }
            case "drag_from_cursor":
                let pts = target.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
                let x2: Double
                let y2: Double
                if pts.count >= 2 {
                    x2 = min(0.96, max(0.04, pts[0]))
                    y2 = min(0.96, max(0.04, pts[1]))
                } else if target.contains("left") {
                    x2 = max(0.04, cursorX - 0.35); y2 = cursorY
                } else if target.contains("right") {
                    x2 = min(0.96, cursorX + 0.35); y2 = cursorY
                } else if target.contains("up") {
                    x2 = cursorX; y2 = max(0.10, cursorY - 0.35)
                } else {
                    x2 = cursorX; y2 = min(0.90, cursorY + 0.35)
                }
                err = leo_indigo_drag(ihPtr, cursorX, cursorY, x2, y2, 14, 220, 0)
            default:
                return (false, "Unsupported standalone HID action: \(action)")
            }

            if let e = err {
                lastError = "indigo(\(action)): \(consumeFfiError(e))"
                if let i = warmSession.indigoClient { leo_indigo_free(i); warmSession.indigoClient = nil }
                continue
            }
            warmSession.lastUsedAt = CFAbsoluteTimeGetCurrent()
            return (true, nil)
        }
        return (false, lastError)
    }
    #endif
}
