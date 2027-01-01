import AVFoundation
import SwiftUI
import PDFKit
import UniformTypeIdentifiers
import WebKit

struct ContentView: View {
    @StateObject private var live = GeminiLiveClient()
    @StateObject private var meeting = MeetingCopilotClient()
    @StateObject private var alarmWatchdog = AlarmWatchdog()
    @ObservedObject private var voiceGuard = VoicePrintGuard.shared
    @ObservedObject private var iphoneControl = IPhoneControlEngine.shared
    @State private var showPairingImporter = false
    @Environment(\.scenePhase) private var scenePhase
    @State private var isUnlocked = LeoAPI.shared.hasCachedUnlock()
    @State private var checkingAuth = !LeoAPI.shared.hasCachedUnlock()
    @State private var pinInput = ""
    @State private var pinError = ""
    @State private var selectedTab = 0
    @State private var showColdLaunchIntro: Bool = true

    @State private var tasks: [LeoTask] = LeoAPI.shared.loadCachedTasks()
    @State private var habits: [LeoHabit] = []
    @State private var habitToday: String = ""
    @State private var ideas: [LeoIdea] = []
    @State private var memories: [LeoMemory] = []
    @State private var rules: [LeoRule] = []
    @State private var documents: [LeoDocument] = []
    @State private var reflections: [LeoReflection] = []
    @State private var emailAccounts: [LeoEmailAccount] = []
    @State private var bugReports: [LeoBugReport] = []
    @State private var bridgeMessages: [LeoBridgeMessage] = []
    @State private var contactsPermStatus: String = "unknown"
    @State private var visibleContactsCount: Int = 0
    @State private var manualBugSymptomInput: String = ""
    @State private var runningBugScan: Bool = false
    @State private var copiedBugId: Int? = nil
    @State private var sideStoreSourceUrl: String = ""
    @State private var latestCloudNativeVersion: String = "4.5.0"
    @State private var copiedOtaFeed: Bool = false

    @State private var showAddEmailSheet = false
    @State private var emailLabelInput = ""
    @State private var emailAddressInput = ""
    @State private var emailAppPassInput = ""
    @State private var emailStatusNote = ""
    @State private var savingEmail = false
    @State private var voiceEnrollStatus = ""
    @State private var abliteratorKeyInput = ""
    @State private var abliteratorMaskedKey = ""
    @State private var abliteratorNote = ""
    @State private var savingAbliteratorKey = false

    @State private var newTaskTitle = ""
    @State private var newTaskPriority = "high"
    @State private var newTaskRemindMins = 30

    @State private var showFileImporter = false
    @State private var showPasteDocSheet = false
    @State private var showCameraVision = false
    @State private var showLaptopMirror = false
    @State private var showVaultSuite = false
    @State private var showMeetingSheet = false
    @State private var selectedStoryCard: LeoRawSourceCard? = nil
    @State private var visionCameraPosition: AVCaptureDevice.Position = .back
    @State private var pasteDocTitle = ""
    @State private var pasteDocContent = ""
    @State private var docUploadStatus = ""

    var body: some View {
        ZStack {
            Color(red: 0.024, green: 0.027, blue: 0.043).ignoresSafeArea()

            if checkingAuth {
                ProgressView().tint(.white.opacity(0.6))
            } else if !isUnlocked {
                pinVaultView
            } else {
                mainAppView
            }

            // Cold-Launch ONLY: 60 FPS AE Glitch Lion + South Indian / Tamil Cinema White & Crimson-Red "LEO" Title Card
            // Disappears 100% completely after 2.75s into the unchanged normal LIVE UI!
            if isUnlocked && showColdLaunchIntro {
                LeoColdLaunchIntroView {
                    withAnimation(.easeOut(duration: 0.16)) {
                        showColdLaunchIntro = false
                    }
                }
                .ignoresSafeArea()
                .zIndex(50)
            }

            if let ringing = alarmWatchdog.ringingTask {
                VStack(spacing: 16) {
                    Image(systemName: "alarm.waves.left.and.right.fill")
                        .font(.system(size: 44))
                        .foregroundColor(.mint)
                    Text("Reminder Due, Sir")
                        .font(.headline)
                        .foregroundColor(.white.opacity(0.75))
                    Text(ringing.title)
                        .font(.title2.weight(.bold))
                        .foregroundColor(.white)
                        .multilineTextAlignment(.center)
                    HStack(spacing: 14) {
                        Button("Snooze 5m") {
                            let id = ringing.id
                            alarmWatchdog.dismissCurrent()
                            live.isAlarmRinging = false
                            Task {
                                await LeoAPI.shared.snoozeTask(id: id, minutes: 5)
                                await refreshAllData()
                            }
                        }
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 12)
                        .background(Color.white.opacity(0.14))
                        .clipShape(Capsule())

                        Button("Done, Sir") {
                            let id = ringing.id
                            alarmWatchdog.dismissCurrent()
                            live.isAlarmRinging = false
                            Task {
                                await LeoAPI.shared.completeTask(id: id)
                                await refreshAllData()
                            }
                        }
                        .font(.subheadline.weight(.bold))
                        .foregroundColor(.black)
                        .padding(.horizontal, 24)
                        .padding(.vertical, 12)
                        .background(Color.mint)
                        .clipShape(Capsule())
                    }
                }
                .padding(28)
                .frame(maxWidth: 330)
                .background(Color(red: 0.08, green: 0.1, blue: 0.14))
                .overlay(RoundedRectangle(cornerRadius: 24).stroke(Color.mint.opacity(0.5), lineWidth: 1.5))
                .clipShape(RoundedRectangle(cornerRadius: 24))
                .shadow(color: .black.opacity(0.65), radius: 30)
            }
        }
        .onChange(of: scenePhase) { phase in
            if phase == .active && isUnlocked {
                live.handleAppBecameActive()
                iphoneControl.startStandaloneCloudRelay()
                if !live.isSpeakingOrFetching {
                    Task { await refreshAllData() }
                }
            } else if phase == .inactive && iphoneControl.vpnConnected && live.state != .active {
                live.handOffAudioForBackgroundStandaloneRelay(forceForMediaApp: false)
            }
        }
        .onChange(of: showCameraVision) { isOpen in
            live.setVisionSheetOpenState(isOpen)
        }
        .onChange(of: showLaptopMirror) { isOpen in
            live.isLaptopMirrorCurrentlyOpen = isOpen
        }
        .onChange(of: showVaultSuite) { isOpen in
            live.isVaultCurrentlyOpen = isOpen
        }
        .fullScreenCover(isPresented: $showCameraVision) {
            CameraPicker(
                initialPosition: visionCameraPosition,
                onImagePicked: { image in
                    live.sendVisionImage(image)
                },
                onLiveVideoFrame: { jpegData, isNewScene in
                    live.sendLiveVisionVideoFrame(jpegData, isNewScene: isNewScene)
                }
            )
            .ignoresSafeArea()
        }
        .fullScreenCover(isPresented: $showLaptopMirror) {
            LiveLaptopMirrorSheet(live: live)
        }
        .sheet(isPresented: $showVaultSuite) {
            vaultTab
        }
        .fullScreenCover(isPresented: $showMeetingSheet) {
            meetingTab
        }
        .fullScreenCover(item: $selectedStoryCard) { storyCard in
            LeoRichStoryDashboardSheet(
                initialCard: storyCard,
                queryContext: live.rawSourceQueryTitle
            )
        }
        .task {
            // Wire callbacks immediately at 0ms so instant-unlocked UI works without waiting on Render!
            wireLiveCallbacks()
            if isUnlocked {
                live.prewarm()
                live.wakeToActiveOnUserTap(coldLaunchGreeting: true)
                // Defer vault list fetches by 1.5s so 100% of iPhone bandwidth goes into instant <300ms Live voice startup!
                Task {
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                    await refreshAllData()
                }
            }
            let authState = await LeoAPI.shared.verifyAuthState()
            if authState == .authenticated {
                let wasLocked = !isUnlocked
                isUnlocked = true
                checkingAuth = false
                if wasLocked {
                    live.prewarm()
                    live.wakeToActiveOnUserTap(coldLaunchGreeting: true)
                    await refreshAllData()
                }
            } else if authState == .unauthenticated {
                live.disconnect()
                isUnlocked = false
                checkingAuth = false
            } else {
                // Network offline blip: keep cached unlock state without spinner
                checkingAuth = false
            }
        }
    }

    private func wireLiveCallbacks() {
        alarmWatchdog.onAlarmFired = { task in
            live.isAlarmRinging = true
            live.announceAlarm(task)
        }
        live.onStopRingingAlarm = {
            if let ringing = alarmWatchdog.ringingTask {
                let id = ringing.id
                alarmWatchdog.dismissCurrent()
                live.isAlarmRinging = false
                Task {
                    await LeoAPI.shared.completeTask(id: id)
                    await refreshAllData()
                }
            }
        }
        live.onDataChanged = {
            Task { await refreshAllData() }
        }
        live.onScheduleNativeAlarm = { taskId, title, remindIso in
            alarmWatchdog.armImmediateAlarm(taskId: taskId, title: title, remindAtIso: remindIso)
        }
        live.onSwitchToMeetingMode = {
            showMeetingSheet = true
        }
        live.onOpenEmailVault = {
            showVaultSuite = true
        }
        live.onCloseEmailVault = {
            showVaultSuite = false
        }
        live.onOpenLaptopMirror = {
            showLaptopMirror = true
        }
        live.onCloseLaptopMirror = {
            showLaptopMirror = false
        }
        live.onAutoOpenStoryCard = { card in
            selectedStoryCard = card
        }
        live.onReturnToHome = {
            withAnimation(.easeInOut(duration: 0.22)) {
                selectedStoryCard = nil
                showLaptopMirror = false
                showVaultSuite = false
                showCameraVision = false
                showMeetingSheet = false
            }
        }
        live.onControlVisionCamera = { cmd in
            switch cmd {
            case "open_front":
                visionCameraPosition = .front
                if showCameraVision {
                    NotificationCenter.default.post(name: .leoVisionCameraCommand, object: nil, userInfo: ["command": "open_front"])
                } else {
                    showCameraVision = true
                }
            case "open_back":
                visionCameraPosition = .back
                if showCameraVision {
                    NotificationCenter.default.post(name: .leoVisionCameraCommand, object: nil, userInfo: ["command": "open_back"])
                } else {
                    showCameraVision = true
                }
            case "flip":
                if showCameraVision {
                    NotificationCenter.default.post(name: .leoVisionCameraCommand, object: nil, userInfo: ["command": "flip"])
                } else {
                    visionCameraPosition = (visionCameraPosition == .back) ? .front : .back
                    showCameraVision = true
                }
            case "capture":
                if showCameraVision {
                    NotificationCenter.default.post(name: .leoVisionCameraCommand, object: nil, userInfo: ["command": "capture"])
                } else {
                    visionCameraPosition = .back
                    showCameraVision = true
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 850_000_000)
                        NotificationCenter.default.post(name: .leoVisionCameraCommand, object: nil, userInfo: ["command": "capture"])
                    }
                }
            case "close":
                if showCameraVision {
                    NotificationCenter.default.post(name: .leoVisionCameraCommand, object: nil, userInfo: ["command": "close"])
                    showCameraVision = false
                }
            default:
                visionCameraPosition = .back
                showCameraVision = true
            }
        }
    }

    private var pinVaultView: some View {
        VStack(spacing: 28) {
            HStack(spacing: 14) {
                ForEach(0..<6, id: \.self) { idx in
                    Circle()
                        .fill(idx < pinInput.count ? Color.white : Color.clear)
                        .overlay(Circle().stroke(Color.white.opacity(0.35), lineWidth: 1.5))
                        .frame(width: 12, height: 12)
                }
            }

            Text(pinError)
                .font(.footnote)
                .foregroundColor(.pink.opacity(0.85))
                .frame(height: 18)

            let rows = [["1", "2", "3"], ["4", "5", "6"], ["7", "8", "9"], ["", "0", "⌫"]]
            VStack(spacing: 16) {
                ForEach(rows, id: \.self) { row in
                    HStack(spacing: 18) {
                        ForEach(row, id: \.self) { key in
                            if key.isEmpty {
                                Color.clear.frame(width: 74, height: 74)
                            } else {
                                Button {
                                    handlePinTap(key)
                                } label: {
                                    Text(key)
                                        .font(.system(size: 26, weight: .regular))
                                        .foregroundColor(.white)
                                        .frame(width: 74, height: 74)
                                        .background(Color.white.opacity(0.06))
                                        .clipShape(Circle())
                                        .overlay(Circle().stroke(Color.white.opacity(0.1), lineWidth: 1))
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private func handlePinTap(_ key: String) {
        pinError = ""
        if key == "⌫" {
            if !pinInput.isEmpty { pinInput.removeLast() }
            return
        }
        if pinInput.count < 6 {
            pinInput.append(key)
        }
        if pinInput.count == 6 {
            let attempt = pinInput
            Task {
                let (ok, err) = await LeoAPI.shared.login(pin: attempt)
                if ok {
                    pinInput = ""
                    isUnlocked = true
                    wireLiveCallbacks()
                    live.prewarm()
                    live.wakeToActiveOnUserTap(coldLaunchGreeting: true)
                    await refreshAllData()
                } else {
                    pinError = err ?? "Invalid PIN"
                    pinInput = ""
                }
            }
        }
    }

    /// 100% Hands-Free Stealth Single-Screen View (`v7.0.0`, Bug #187 & Turn #6178):
    /// Hides Tasks and Wallet/Vault bottom tabs completely so nobody looking at Sir's phone sees private tasks or mailboxes!
    private var mainAppView: some View {
        voiceTab
    }

    private var meetingTab: some View {
        NavigationStack {
            VStack(spacing: 14) {
                // Status + Controls Header
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(meeting.state == .idle ? Color.gray : Color.mint)
                                .frame(width: 8, height: 8)
                            Text(meeting.state == .idle ? "Silent Interview Copilot" : "100% SILENT · \(meeting.elapsedFormatted)")
                                .font(.caption.weight(.semibold))
                                .foregroundColor(meeting.state == .idle ? .white.opacity(0.6) : .mint)
                        }
                        Text("\(documents.filter { $0.active == 1 }.count) doc(s) active · Parakeet Instant Mode")
                            .font(.caption2)
                            .foregroundColor(.white.opacity(0.45))
                    }
                    Spacer()
                    Button {
                        if meeting.state == .idle {
                            live.disconnect()
                            meeting.start()
                        } else {
                            meeting.stop()
                        }
                    } label: {
                        Text(meeting.state == .idle ? "Start" : "Stop")
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(meeting.state == .idle ? .black : .white)
                            .padding(.horizontal, 18)
                            .padding(.vertical, 8)
                            .background(meeting.state == .idle ? Color.mint : Color.pink.opacity(0.85))
                            .clipShape(Capsule())
                    }
                }
                .padding(.horizontal, 18)
                .padding(.top, 8)

                // Parakeet-style Live Transcript Bar (what interviewer is saying right now)
                if meeting.state != .idle {
                    HStack(alignment: .top, spacing: 8) {
                        Text("LIVE")
                            .font(.caption2.weight(.bold))
                            .foregroundColor(.black)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.cyan)
                            .clipShape(Capsule())
                        Text(meeting.liveHeard.isEmpty ? "Listening to room audio..." : meeting.liveHeard)
                            .font(.caption)
                            .foregroundColor(.white.opacity(0.75))
                            .lineLimit(2)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(Color.white.opacity(0.05))
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .padding(.horizontal, 16)
                }

                // Large High-Contrast Teleprompter Card
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text(meeting.state == .answering ? "STREAMING ANSWER..." : "READY-TO-SPEAK ANSWER")
                            .font(.caption2.weight(.bold))
                            .foregroundColor(.mint.opacity(0.9))
                        Spacer()
                        if meeting.state != .idle {
                            Button("Answer Now") {
                                meeting.triggerAnswerNow()
                            }
                            .font(.caption.weight(.semibold))
                            .foregroundColor(.black)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 5)
                            .background(Color.mint)
                            .clipShape(Capsule())
                        }
                    }

                    ScrollView {
                        if !meeting.liveAnswer.isEmpty {
                            Text(meeting.liveAnswer)
                                .font(.system(size: 19, weight: .medium))
                                .foregroundColor(.white)
                                .lineSpacing(5)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        } else if !meeting.lastSummary.isEmpty {
                            Text("Meeting Summary:\n\(meeting.lastSummary)")
                                .font(.subheadline)
                                .foregroundColor(.white.opacity(0.85))
                                .frame(maxWidth: .infinity, alignment: .leading)
                        } else {
                            Text(
                                meeting.state != .idle
                                    ? "Listening silently... The full ready-to-speak answer will appear here in ~1.5s as soon as a question is asked."
                                    : "Upload your resume or notes below, then tap Start. Leo transcribes silently on-device and flashes the full answer in ~1.5s."
                            )
                            .font(.subheadline)
                            .foregroundColor(.white.opacity(0.45))
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .frame(minHeight: 165, maxHeight: 240)

                    if !meeting.statusNote.isEmpty {
                        Text(meeting.statusNote)
                            .font(.caption2)
                            .foregroundColor(.pink.opacity(0.85))
                    }

                    if meeting.state != .idle {
                        HStack(spacing: 10) {
                            Button {
                                meeting.clearScreen()
                            } label: {
                                Text("Clear")
                                    .font(.caption.weight(.medium))
                                    .foregroundColor(.white.opacity(0.75))
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 8)
                                    .background(Color.white.opacity(0.08))
                                    .clipShape(RoundedRectangle(cornerRadius: 10))
                            }
                            Button {
                                Task {
                                    await meeting.endAndSummarize()
                                    await refreshAllData()
                                }
                            } label: {
                                Text("End & Save Summary")
                                    .font(.caption.weight(.medium))
                                    .foregroundColor(.white.opacity(0.85))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 8)
                                    .background(Color.white.opacity(0.08))
                                    .clipShape(RoundedRectangle(cornerRadius: 10))
                            }
                        }
                    }
                }
                .padding(16)
                .background(Color.white.opacity(0.06))
                .overlay(RoundedRectangle(cornerRadius: 18).stroke(Color.mint.opacity(0.22), lineWidth: 1))
                .clipShape(RoundedRectangle(cornerRadius: 18))
                .padding(.horizontal, 16)

                // Document Upload Bar
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Documents (Resume / Notes)")
                            .font(.caption.weight(.semibold))
                            .foregroundColor(.white.opacity(0.7))
                        Spacer()
                        Button {
                            showFileImporter = true
                        } label: {
                            Label("Upload PDF/TXT", systemImage: "doc.badge.plus")
                                .font(.caption.weight(.medium))
                                .foregroundColor(.mint)
                        }
                        Button {
                            showPasteDocSheet = true
                        } label: {
                            Label("Paste", systemImage: "square.and.pencil")
                                .font(.caption.weight(.medium))
                                .foregroundColor(.cyan)
                        }
                        .padding(.leading, 8)
                    }
                    .padding(.horizontal, 18)

                    if !docUploadStatus.isEmpty {
                        Text(docUploadStatus)
                            .font(.caption2)
                            .foregroundColor(.mint)
                            .padding(.horizontal, 18)
                    }

                    if !documents.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(documents) { doc in
                                    HStack(spacing: 6) {
                                        Button {
                                            Task {
                                                await LeoAPI.shared.toggleDocument(id: doc.id, active: doc.active == 0)
                                                await refreshAllData()
                                            }
                                        } label: {
                                            Image(systemName: doc.active == 1 ? "checkmark.circle.fill" : "circle")
                                                .foregroundColor(doc.active == 1 ? .mint : .gray)
                                        }
                                        Text(doc.title)
                                            .font(.caption)
                                            .foregroundColor(.white)
                                            .lineLimit(1)
                                        Button {
                                            Task {
                                                await LeoAPI.shared.deleteDocument(id: doc.id)
                                                await refreshAllData()
                                            }
                                        } label: {
                                            Image(systemName: "xmark")
                                                .font(.caption2)
                                                .foregroundColor(.white.opacity(0.45))
                                        }
                                    }
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .background(Color.white.opacity(0.08))
                                    .clipShape(Capsule())
                                }
                            }
                            .padding(.horizontal, 18)
                        }
                    }
                }

                // Previous Answers History
                List {
                    if !meeting.history.isEmpty {
                        Section("Previous Answers") {
                            ForEach(meeting.history) { item in
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(item.timestamp)
                                        .font(.caption2)
                                        .foregroundColor(.mint)
                                    Text(item.answer)
                                        .font(.subheadline)
                                }
                                .padding(.vertical, 2)
                            }
                        }
                    }
                }
                .listStyle(.plain)
            }
            .background(Color(red: 0.024, green: 0.027, blue: 0.043))
            .navigationTitle("Meeting")
            .navigationBarTitleDisplayMode(.inline)
            .fileImporter(
                isPresented: $showFileImporter,
                allowedContentTypes: [.pdf, .plainText, .utf8PlainText],
                allowsMultipleSelection: false
            ) { result in
                handlePickedDocument(result)
            }
            .sheet(isPresented: $showPasteDocSheet) {
                NavigationStack {
                    Form {
                        TextField("Title (e.g., My Resume, Client Brief)", text: $pasteDocTitle)
                        TextEditor(text: $pasteDocContent)
                            .frame(minHeight: 220)
                    }
                    .navigationTitle("Add Notes")
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Cancel") { showPasteDocSheet = false }
                        }
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Save") {
                                let t = pasteDocTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                                let c = pasteDocContent.trimmingCharacters(in: .whitespacesAndNewlines)
                                guard !t.isEmpty, !c.isEmpty else { return }
                                showPasteDocSheet = false
                                pasteDocTitle = ""
                                pasteDocContent = ""
                                Task {
                                    let ok = await LeoAPI.shared.uploadDocument(title: t, content: c)
                                    docUploadStatus = ok ? "Saved \"\(t)\"" : "Upload failed"
                                    await refreshAllData()
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private func handlePickedDocument(_ result: Result<[URL], Error>) {
        guard case .success(let urls) = result, let url = urls.first else { return }
        let secured = url.startAccessingSecurityScopedResource()
        defer { if secured { url.stopAccessingSecurityScopedResource() } }

        let title = url.lastPathComponent
        var extracted = ""
        if url.pathExtension.lowercased() == "pdf" {
            if let pdf = PDFDocument(url: url) {
                extracted = pdf.string ?? ""
            }
        } else {
            extracted = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        }

        let cleaned = extracted.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else {
            docUploadStatus = "Could not extract text from \(title)"
            return
        }

        Task {
            let ok = await LeoAPI.shared.uploadDocument(title: title, content: cleaned)
            docUploadStatus = ok ? "Loaded \"\(title)\" (\(cleaned.count) chars)" : "Upload failed"
            await refreshAllData()
        }
    }

    private var voiceTab: some View {
        let crimson = Color(red: 1.0, green: 0.12, blue: 0.18)
        let isStandby = (live.state == .standby)
        let isLive = (live.state == .active)
        return ZStack {
            // Pure Edge-to-Edge Obsidian Black Canvas (`v7.4.0` Borderless Red / White / Black)
            Color(red: 0.016, green: 0.016, blue: 0.024).ignoresSafeArea()

            // Locked 60 FPS Metal-Backed Dual-Layer Crimson & White Perimeter Edge Rim (Zero offscreen shadow overhead!)
            TimelineView(.animation(minimumInterval: isLive ? (1.0 / 60.0) : (1.0 / 20.0))) { timeline in
                let t = timeline.date.timeIntervalSinceReferenceDate
                let pulse = isLive ? (0.68 + 0.32 * abs(sin(t * 2.6))) : (isStandby ? (0.20 + 0.14 * abs(sin(t * 1.0))) : 0.08)
                let rotAngle = Angle.degrees((t * (isLive ? 68 : 16)).truncatingRemainder(dividingBy: 360))
                let grad = AngularGradient(
                    colors: isLive
                        ? [crimson, .white.opacity(0.95), crimson.opacity(0.30), crimson, .white.opacity(0.85), crimson]
                        : [crimson.opacity(0.45), .white.opacity(0.12), crimson.opacity(0.35), .white.opacity(0.08), crimson.opacity(0.45)],
                    center: .center,
                    angle: rotAngle
                )
                ZStack {
                    // Outer soft GPU glow stroke (replaces expensive CoreAnimation offscreen shadow!)
                    if isLive {
                        RoundedRectangle(cornerRadius: 44, style: .continuous)
                            .strokeBorder(grad, lineWidth: 7.0)
                            .opacity(0.24 * pulse)
                    }
                    // Crisp inner precision rim
                    RoundedRectangle(cornerRadius: 44, style: .continuous)
                        .strokeBorder(grad, lineWidth: isLive ? 2.4 : 1.2)
                        .opacity(pulse)
                }
                .drawingGroup(opaque: false)
                .ignoresSafeArea()
                .allowsHitTesting(false)
            }

            VStack(spacing: 0) {
                // Minimalist Top Wordmark (hidden in Standby for pure focus)
                if !isStandby {
                    HStack {
                        HStack(spacing: 8) {
                            Circle()
                                .fill(isLive ? crimson : Color.white.opacity(0.3))
                                .frame(width: 6, height: 6)
                                .shadow(color: crimson.opacity(isLive ? 0.9 : 0), radius: 6)
                            Text("LEO")
                                .font(.system(size: 13, weight: .bold, design: .rounded))
                                .tracking(3.6)
                                .foregroundColor(.white)
                            if live.activeVoicePersona == "MALE" || live.activeVoicePersona == "FEMALE" {
                                Text(live.activeVoicePersona)
                                    .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                                    .tracking(1.2)
                                    .foregroundColor(crimson)
                            }
                        }
                        Spacer()
                        if isLive && (live.isStreamingDesktopToBrain || !live.liveDesktopVisionEnabled) {
                            Button {
                                live.liveDesktopVisionEnabled.toggle()
                            } label: {
                                Text(live.liveDesktopVisionEnabled ? "PC" : "PC OFF")
                                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                                    .tracking(1.2)
                                    .foregroundColor(live.liveDesktopVisionEnabled ? .white : .white.opacity(0.35))
                                    .padding(.trailing, 10)
                            }
                        }
                        Text(live.isExecutingAction ? "EXEC" : (isLive ? "LIVE" : "READY"))
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .tracking(2.0)
                            .foregroundColor(isLive ? crimson : .white.opacity(0.45))
                    }
                    .padding(.horizontal, 24)
                    .padding(.top, 12)
                    .padding(.bottom, 10)
                }

                // FULL-HEIGHT EDGE-TO-EDGE CONTENT (100% space from under LEO down to above Mic, ZERO boxes!)
                if isStandby {
                    standbyScannerView
                        .transition(.opacity)
                } else {
                    VStack(alignment: .leading, spacing: 0) {
                        if !live.rawSourceCards.isEmpty {
                            rawSourceExtractedFeedView
                                .transition(.opacity.combined(with: .move(edge: .bottom)))
                        } else {
                            liveExecutionChecklistView
                                .transition(.opacity)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }

                // Minimalist Bottom 2-Button Hands-Free Bar (hidden in Standby for pure screen)
                if !isStandby {
                    HStack(spacing: 32) {
                        if live.state == .disconnected {
                            Button {
                                live.startStandby()
                            } label: {
                                Text("STANDBY")
                                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                                    .tracking(2.0)
                                    .foregroundColor(.white.opacity(0.85))
                                    .padding(.horizontal, 24)
                                    .padding(.vertical, 12)
                                    .background(Color.white.opacity(0.06))
                                    .clipShape(Capsule())
                            }
                        } else {
                            Button {
                                live.toggleMute()
                            } label: {
                                Image(systemName: live.isMuted ? "mic.slash.fill" : "mic.fill")
                                    .font(.system(size: 17, weight: .regular))
                                    .foregroundColor(live.isMuted ? crimson : .white)
                                    .frame(width: 48, height: 48)
                                    .background(Color.white.opacity(live.isMuted ? 0.14 : 0.05))
                                    .clipShape(Circle())
                            }

                            Button {
                                live.disconnect()
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 15, weight: .medium))
                                    .foregroundColor(.white.opacity(0.65))
                                    .frame(width: 48, height: 48)
                                    .background(Color.white.opacity(0.05))
                                    .clipShape(Circle())
                            }
                        }
                    }
                    .padding(.top, 10)
                    .padding(.bottom, 18)
                }
            }
            .animation(.spring(response: 0.34, dampingFraction: 0.86), value: live.state)
            .animation(.spring(response: 0.32, dampingFraction: 0.88), value: live.rawSourceCards.isEmpty)
        }
    }

    /// Ultra-Minimal Standby View: Locked 60 FPS CoreAnimation Render-Server scanner bar (zero SwiftUI body churn!)
    private var standbyScannerView: some View {
        Button {
            live.toggleOrb()
        } label: {
            StandbyHorizonScannerView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .buttonStyle(.plain)
    }

    /// Borderless Full-Height Conversation & Step-by-Step Execution Stream (`v7.4.0`):
    /// Uses 100% of vertical space from under LEO down to above Mic with ZERO trapped boxes!
    private var liveExecutionChecklistView: some View {
        let crimson = Color(red: 1.0, green: 0.12, blue: 0.18)
        return Button {
            live.toggleOrb()
        } label: {
            VStack(alignment: .leading, spacing: 18) {
                // Spoken Conversation Stream (Top-aligned, clean high-contrast white & crimson typography)
                if !live.userCaption.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("YOU")
                            .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                            .tracking(2.2)
                            .foregroundColor(.white.opacity(0.35))
                        Text(live.userCaption)
                            .font(.system(size: 14.5, weight: .regular))
                            .foregroundColor(.white.opacity(0.58))
                            .multilineTextAlignment(.leading)
                    }
                }

                if !live.modelCaption.isEmpty {
                    if !live.userCaption.isEmpty {
                        Rectangle()
                            .fill(Color.white.opacity(0.07))
                            .frame(height: 1)
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        Text("LEO")
                            .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                            .tracking(2.2)
                            .foregroundColor(crimson)
                        Text(live.modelCaption)
                            .font(.system(size: 21, weight: .semibold, design: .rounded))
                            .foregroundColor(.white)
                            .multilineTextAlignment(.leading)
                            .lineSpacing(3)
                    }
                } else if !live.statusNote.isEmpty {
                    Text(live.statusNote)
                        .font(.system(size: 14, weight: .medium, design: .monospaced))
                        .foregroundColor(crimson.opacity(0.9))
                }

                // Borderless Step-by-Step Execution Timeline (directly on obsidian black, no box!)
                if !live.liveActionLog.isEmpty {
                    Rectangle()
                        .fill(Color.white.opacity(0.07))
                        .frame(height: 1)
                        .padding(.top, 2)

                    ScrollView(.vertical, showsIndicators: false) {
                        VStack(alignment: .leading, spacing: 13) {
                            ForEach(live.liveActionLog) { step in
                                HStack(alignment: .top, spacing: 11) {
                                    Circle()
                                        .fill(
                                            step.status == .inProgress
                                                ? crimson
                                                : (step.status == .failed ? Color.orange : Color.white.opacity(0.85))
                                        )
                                        .frame(width: step.status == .inProgress ? 7 : 5, height: step.status == .inProgress ? 7 : 5)
                                        .shadow(color: step.status == .inProgress ? crimson.opacity(0.9) : .clear, radius: 5)
                                        .padding(.top, 5)

                                    VStack(alignment: .leading, spacing: 2) {
                                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                                            Text(step.title)
                                                .font(.system(size: 12.5, weight: step.status == .inProgress ? .semibold : .regular, design: .monospaced))
                                                .foregroundColor(step.status == .inProgress ? .white : .white.opacity(0.68))
                                                .multilineTextAlignment(.leading)
                                            Spacer(minLength: 4)
                                            if let dur = step.durationText, !dur.isEmpty {
                                                Text(dur)
                                                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                                    .foregroundColor(step.status == .inProgress ? crimson : .white.opacity(0.32))
                                            }
                                        }
                                        if let detail = step.detail, !detail.isEmpty {
                                            Text(detail)
                                                .font(.system(size: 11, weight: .regular, design: .monospaced))
                                                .foregroundColor(step.status == .inProgress ? crimson.opacity(0.78) : .white.opacity(0.36))
                                                .lineLimit(2)
                                                .multilineTextAlignment(.leading)
                                        }
                                    }
                                }
                            }
                        }
                    }
                }

                Spacer(minLength: 0)

                // Subtle bottom crimson/white hairline accent right above Mic
                HStack(spacing: 6) {
                    Capsule().fill(crimson).frame(width: 34, height: 2)
                    Capsule().fill(Color.white.opacity(0.75)).frame(width: 14, height: 2)
                    Capsule().fill(Color.white.opacity(0.28)).frame(width: 6, height: 2)
                }
                .padding(.bottom, 6)
            }
            .padding(.horizontal, 24)
            .padding(.top, 10)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .buttonStyle(.plain)
    }

    private var rawSourceExtractedFeedView: some View {
        let crimson = Color(red: 1.0, green: 0.12, blue: 0.18)
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                HStack(spacing: 7) {
                    RoundedRectangle(cornerRadius: 2)
                        .fill(crimson)
                        .frame(width: 8, height: 8)
                    Text(live.rawSourceQueryTitle.isEmpty ? "LIVE FEED · TAP OR ASK TO OPEN" : live.rawSourceQueryTitle.uppercased())
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .tracking(1.4)
                        .foregroundColor(.white.opacity(0.75))
                        .lineLimit(1)
                }
                Spacer()
                if live.hasDeferredSourceUpdate {
                    Button {
                        live.applyDeferredSourceCardsIfAny()
                    } label: {
                        Text("NEW · TAP")
                            .font(.system(size: 9, weight: .bold, design: .monospaced))
                            .foregroundColor(.white)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(crimson)
                            .clipShape(Capsule())
                    }
                }
                Button {
                    live.clearRawSourceCards()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundColor(.white.opacity(0.55))
                        .frame(width: 26, height: 26)
                        .background(Color.white.opacity(0.06))
                        .clipShape(Circle())
                }
            }
            .padding(.horizontal, 24)

            // Full-Screen Borderless Red/White/Black Editorial News & Source Feed (NO maxHeight cutoff!)
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(live.rawSourceCards.enumerated()), id: \.element.id) { idx, card in
                        Button {
                            live.markUserScreenEngagement()
                            selectedStoryCard = card
                        } label: {
                            VStack(alignment: .leading, spacing: 8) {
                                HStack(alignment: .top, spacing: 12) {
                                    let thumbStr = card.imageUrl ?? card.images.first?.url
                                    if let imgStr = thumbStr, let imgUrl = URL(string: imgStr) {
                                        AsyncImage(url: imgUrl) { phase in
                                            switch phase {
                                            case .success(let image):
                                                image
                                                    .resizable()
                                                    .aspectRatio(contentMode: .fill)
                                                    .frame(width: 68, height: 68)
                                                    .clipShape(RoundedRectangle(cornerRadius: 10))
                                            default:
                                                EmptyView()
                                            }
                                        }
                                    }

                                    VStack(alignment: .leading, spacing: 4) {
                                        HStack(spacing: 8) {
                                            Text(card.source.uppercased())
                                                .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                                                .tracking(1.0)
                                                .foregroundColor(crimson)
                                                .lineLimit(1)
                                            Spacer(minLength: 4)
                                            if let badge = card.badge, !badge.isEmpty {
                                                Text(badge)
                                                    .font(.system(size: 9, weight: .medium, design: .monospaced))
                                                    .foregroundColor(.white.opacity(0.45))
                                                    .lineLimit(1)
                                            }
                                        }
                                        Text(card.title)
                                            .font(.system(size: 15.5, weight: .semibold))
                                            .foregroundColor(.white)
                                            .lineLimit(3)
                                            .multilineTextAlignment(.leading)
                                    }
                                }

                                if !card.snippet.isEmpty && card.snippet != card.title {
                                    Text(card.snippet)
                                        .font(.system(size: 12.5))
                                        .foregroundColor(.white.opacity(0.55))
                                        .lineLimit(2)
                                        .multilineTextAlignment(.leading)
                                }

                                HStack(spacing: 12) {
                                    if !card.videos.isEmpty {
                                        Text("\(card.videos.count) VIDEO\(card.videos.count > 1 ? "S" : "")")
                                            .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                                            .foregroundColor(.white.opacity(0.55))
                                    }
                                    Spacer()
                                    HStack(spacing: 3) {
                                        Text("OPEN FULL STORY")
                                            .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                                            .tracking(0.8)
                                        Image(systemName: "chevron.right")
                                            .font(.system(size: 9, weight: .bold))
                                    }
                                    .foregroundColor(crimson)
                                }
                            }
                            .padding(.vertical, 14)
                        }
                        .buttonStyle(.plain)

                        if idx < live.rawSourceCards.count - 1 {
                            Rectangle()
                                .fill(Color.white.opacity(0.09))
                                .frame(height: 1)
                        }
                    }
                }
                .padding(.horizontal, 24)
                .padding(.bottom, 12)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .simultaneousGesture(
                DragGesture(minimumDistance: 2)
                    .onChanged { _ in
                        live.markUserScreenEngagement()
                    }
            )
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var tasksTab: some View {
        NavigationStack {
            List {
                Section {
                    HStack {
                        TextField("Add priority task...", text: $newTaskTitle)
                        Button("Add") {
                            let t = newTaskTitle.trimmingCharacters(in: .whitespaces)
                            guard !t.isEmpty else { return }
                            newTaskTitle = ""
                            Task {
                                await LeoAPI.shared.addTask(title: t, priority: newTaskPriority, remindInMinutes: newTaskRemindMins)
                                await refreshAllData()
                            }
                        }
                        .foregroundColor(.mint)
                    }
                }

                Section("Priorities") {
                    if tasks.isEmpty {
                        Text("All clear!").foregroundColor(.secondary)
                    } else {
                        ForEach(tasks) { task in
                            HStack {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(task.title).font(.body)
                                    Text(task.priority.uppercased())
                                        .font(.caption2)
                                        .foregroundColor(task.priority == "high" ? .pink : .secondary)
                                }
                                Spacer()
                                Button("Done") {
                                    Task {
                                        await LeoAPI.shared.completeTask(id: task.id)
                                        await refreshAllData()
                                    }
                                }
                                .buttonStyle(.bordered)
                                .tint(.mint)
                            }
                        }
                    }
                }
            }
            .navigationTitle("Tasks")
            .refreshable { await refreshAllData() }
        }
    }

    /// Ultra-Clean Billionaire Executive Suite UI (Bug #69):
    /// Zero exposed diagnostic internals, zero OTA/bridge/bug logs, zero memory/rules exposure,
    /// zero biometric enrollment labels or reset buttons, and zero destructive email delete buttons!
    private var vaultTab: some View {
        let crimson = Color(red: 1.0, green: 0.12, blue: 0.18)
        let obsidian = Color(red: 0.016, green: 0.016, blue: 0.024)
        return NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    // Unified Obsidian-Crimson Header Card (Matches Intro, LIVE, News, Vision & Mirror)
                    HStack(spacing: 14) {
                        ZStack {
                            Circle()
                                .fill(
                                    LinearGradient(
                                        colors: [crimson.opacity(0.32), crimson.opacity(0.06)],
                                        startPoint: .topLeading,
                                        endPoint: .bottomTrailing
                                    )
                                )
                                .frame(width: 44, height: 44)
                                .overlay(Circle().stroke(crimson.opacity(0.45), lineWidth: 1))
                            Image(systemName: "shield.lefthalf.filled")
                                .font(.system(size: 18, weight: .semibold))
                                .foregroundColor(crimson)
                        }
                        VStack(alignment: .leading, spacing: 3) {
                            Text("LEO PRIVATE SUITE")
                                .font(.system(size: 12, weight: .bold, design: .monospaced))
                                .tracking(2.0)
                                .foregroundColor(crimson)
                            Text("Always-on executive voice concierge")
                                .font(.caption)
                                .foregroundColor(.white.opacity(0.55))
                        }
                        Spacer()
                    }
                    .padding(16)
                    .background(
                        LinearGradient(
                            colors: [crimson.opacity(0.10), Color.white.opacity(0.025)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .overlay(RoundedRectangle(cornerRadius: 16).stroke(crimson.opacity(0.28), lineWidth: 1))
                    .clipShape(RoundedRectangle(cornerRadius: 16))

                    if contactsPermStatus == "LIMITED_ONLY_SELECTED_CONTACTS" || contactsPermStatus == "denied" {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 8) {
                                Image(systemName: "person.crop.circle.badge.exclamationmark")
                                    .foregroundColor(crimson)
                                Text("Full Contacts Access Needed")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundColor(.white)
                            }
                            Button {
                                if let url = URL(string: UIApplication.openSettingsURLString) {
                                    UIApplication.shared.open(url)
                                }
                            } label: {
                                Text("Enable Full Access in Settings")
                                    .font(.caption.weight(.bold))
                                    .foregroundColor(crimson)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(16)
                        .background(Color.white.opacity(0.03))
                        .overlay(RoundedRectangle(cornerRadius: 16).stroke(crimson.opacity(0.32), lineWidth: 1))
                        .clipShape(RoundedRectangle(cornerRadius: 16))
                    }

                    // Voice Presence Card (ONLY Always-On Standby — zero Voice Lock / Reset UI exposed)
                    VStack(alignment: .leading, spacing: 12) {
                        Text("VOICE PRESENCE")
                            .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                            .tracking(1.6)
                            .foregroundColor(.white.opacity(0.48))

                        Toggle(isOn: $live.alwaysOnStandbyEnabled) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text("Always-On Standby")
                                    .font(.body.weight(.medium))
                                    .foregroundColor(.white)
                                Text("Instant hands-free wake when you call \"Leo\"")
                                    .font(.caption)
                                    .foregroundColor(.white.opacity(0.5))
                            }
                        }
                        .tint(crimson)
                    }
                    .padding(16)
                    .background(Color.white.opacity(0.03))
                    .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.white.opacity(0.09), lineWidth: 1))
                    .clipShape(RoundedRectangle(cornerRadius: 16))

                    // AI Engines Card: Abliterator.ai API key (masked, paste-only)
                    VStack(alignment: .leading, spacing: 10) {
                        Text("AI ENGINES")
                            .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                            .tracking(1.6)
                            .foregroundColor(.white.opacity(0.48))
                        Text(abliteratorMaskedKey.isEmpty ? "Abliterator: not connected" : "Abliterator: \(abliteratorMaskedKey)")
                            .font(.subheadline.weight(.medium))
                            .foregroundColor(abliteratorMaskedKey.isEmpty ? .white.opacity(0.6) : crimson)
                        HStack(spacing: 8) {
                            SecureField("Paste Abliterator key (ak_...)", text: $abliteratorKeyInput)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled(true)
                                .font(.caption)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 8)
                                .background(Color.white.opacity(0.06))
                                .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.white.opacity(0.10), lineWidth: 0.8))
                                .clipShape(RoundedRectangle(cornerRadius: 10))
                            Button(savingAbliteratorKey ? "..." : "Save") {
                                let k = abliteratorKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
                                guard !k.isEmpty, !savingAbliteratorKey else { return }
                                savingAbliteratorKey = true
                                Task {
                                    let (ok, masked, note) = await LeoAPI.shared.saveAbliteratorKey(k)
                                    savingAbliteratorKey = false
                                    abliteratorNote = note
                                    if ok {
                                        abliteratorKeyInput = ""
                                        abliteratorMaskedKey = masked
                                    }
                                }
                            }
                            .font(.caption.weight(.bold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(crimson)
                            .clipShape(Capsule())
                        }
                        if !abliteratorNote.isEmpty {
                            Text(abliteratorNote)
                                .font(.caption2)
                                .foregroundColor(.white.opacity(0.55))
                        }
                    }
                    .padding(16)
                    .background(Color.white.opacity(0.03))
                    .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.white.opacity(0.09), lineWidth: 1))
                    .clipShape(RoundedRectangle(cornerRadius: 16))
                    .task {
                        abliteratorMaskedKey = await LeoAPI.shared.fetchAbliteratorMaskedKey()
                    }

                    // iPhone On-Device Control Card (LocalDevVPN + SideStore Pairing · ₹0 Standalone Streaming)
                    VStack(alignment: .leading, spacing: 14) {
                        HStack {
                            HStack(spacing: 7) {
                                Circle()
                                    .fill(iphoneControl.vpnConnected && iphoneControl.hasPairingFile ? crimson : Color.white.opacity(0.3))
                                    .frame(width: 7, height: 7)
                                Text("IPHONE LIVE CONTROL")
                                    .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                                    .tracking(1.6)
                                    .foregroundColor(.white.opacity(0.65))
                            }
                            Spacer()
                            Text(iphoneControl.vpnConnected ? "10.7.0.1 ON" : "VPN OFF")
                                .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                                .foregroundColor(iphoneControl.vpnConnected ? .white : .white.opacity(0.55))
                                .padding(.horizontal, 9)
                                .padding(.vertical, 4)
                                .background(iphoneControl.vpnConnected ? crimson : Color.white.opacity(0.08))
                                .clipShape(Capsule())
                        }

                        Text("Pairing: \(iphoneControl.pairingStatusText)")
                            .font(.caption)
                            .foregroundColor(.white.opacity(0.78))

                        Text(iphoneControl.lastStatusMessage)
                            .font(.caption2)
                            .foregroundColor(.white.opacity(0.55))

                        HStack(spacing: 8) {
                            Button {
                                showPairingImporter = true
                            } label: {
                                Text(iphoneControl.hasPairingFile ? "Re-Import Pairing" : "Import Pairing")
                                    .font(.caption.weight(.semibold))
                                    .foregroundColor(.white)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 7)
                                    .background(crimson)
                                    .clipShape(Capsule())
                            }

                            Button {
                                iphoneControl.openLocalDevVPNApp()
                            } label: {
                                Text("LocalDevVPN")
                                    .font(.caption.weight(.semibold))
                                    .foregroundColor(.white)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 7)
                                    .background(Color.white.opacity(0.09))
                                    .clipShape(Capsule())
                            }

                            Button {
                                Task { _ = await iphoneControl.runConnectionAndFrameTest() }
                            } label: {
                                Text("Test Live Frame")
                                    .font(.caption.weight(.semibold))
                                    .foregroundColor(.white)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 7)
                                    .background(Color.white.opacity(0.09))
                                    .clipShape(Capsule())
                            }
                        }

                        Toggle("Auto-stream screen on iPhone tasks", isOn: $iphoneControl.autoStreamOnTasks)
                            .font(.caption)
                            .foregroundColor(.white.opacity(0.85))
                            .tint(crimson)

                        if let thumb = iphoneControl.lastTestThumbnail {
                            Image(uiImage: thumb)
                                .resizable()
                                .aspectRatio(contentMode: .fit)
                                .frame(maxHeight: 160)
                                .clipShape(RoundedRectangle(cornerRadius: 12))
                                .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.white.opacity(0.14), lineWidth: 0.8))
                        }
                    }
                    .padding(16)
                    .background(Color.white.opacity(0.03))
                    .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.white.opacity(0.09), lineWidth: 1))
                    .clipShape(RoundedRectangle(cornerRadius: 16))
                    .task {
                        iphoneControl.refreshPairingStatus()
                        _ = await iphoneControl.checkVPNStatus()
                    }
                    .fileImporter(
                        isPresented: $showPairingImporter,
                        allowedContentTypes: [.propertyList, .xml, .data, .item],
                        allowsMultipleSelection: false
                    ) { result in
                        if case .success(let urls) = result, let first = urls.first {
                            iphoneControl.importPairing(url: first)
                        }
                    }

                    // Connected Mailboxes Card (Read-only display + Add button ONLY — deletion strictly via verified voice!)
                    VStack(alignment: .leading, spacing: 14) {
                        HStack {
                            Text("CONNECTED MAILBOXES")
                                .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                                .tracking(1.6)
                                .foregroundColor(.white.opacity(0.48))
                            Spacer()
                            Button {
                                emailStatusNote = ""
                                showAddEmailSheet = true
                            } label: {
                                Label("Add Account", systemImage: "plus")
                                    .font(.caption.weight(.bold))
                                    .foregroundColor(.white)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 6)
                                    .background(crimson)
                                    .clipShape(Capsule())
                            }
                        }

                        if emailAccounts.isEmpty {
                            Text("No mailboxes connected yet.")
                                .font(.subheadline)
                                .foregroundColor(.white.opacity(0.45))
                                .padding(.vertical, 6)
                        } else {
                            ForEach(emailAccounts) { acc in
                                HStack(spacing: 12) {
                                    Circle()
                                        .fill(crimson)
                                        .frame(width: 7, height: 7)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(acc.label)
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundColor(.white)
                                        Text(acc.email)
                                            .font(.caption)
                                            .foregroundColor(.white.opacity(0.52))
                                    }
                                    Spacer()
                                    Image(systemName: "checkmark.seal.fill")
                                        .font(.caption)
                                        .foregroundColor(crimson)
                                }
                                .padding(.vertical, 6)
                            }
                        }
                    }
                    .padding(16)
                    .background(Color.white.opacity(0.03))
                    .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.white.opacity(0.09), lineWidth: 1))
                    .clipShape(RoundedRectangle(cornerRadius: 16))
                }
                .padding(.horizontal, 18)
                .padding(.top, 12)
                .padding(.bottom, 32)
            }
            .background(obsidian.ignoresSafeArea())
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    HStack(spacing: 7) {
                        Circle().fill(crimson).frame(width: 6, height: 6)
                        Text("LEO")
                            .font(.system(size: 13, weight: .bold, design: .rounded))
                            .tracking(3.2)
                            .foregroundColor(.white)
                        Text("VAULT")
                            .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                            .tracking(1.6)
                            .foregroundColor(crimson)
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        showVaultSuite = false
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundColor(.white.opacity(0.7))
                            .frame(width: 28, height: 28)
                            .background(Color.white.opacity(0.08))
                            .clipShape(Circle())
                    }
                }
            }
            .toolbarBackground(obsidian, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
            .refreshable { await refreshAllData() }
            .sheet(isPresented: $showAddEmailSheet) {
                NavigationStack {
                    Form {
                        Section("Account Details") {
                            TextField("Label (e.g., Personal, Work)", text: $emailLabelInput)
                            TextField("Email (e.g., name@gmail.com)", text: $emailAddressInput)
                                .keyboardType(.emailAddress)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                            SecureField("16-digit App Password", text: $emailAppPassInput)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                        }
                        Section {
                            Text("For Gmail: Google Account → Security → 2-Step Verification → App Passwords → generate a 16-letter password. Encrypted with AES-256 in your private vault.")
                                .font(.caption)
                                .foregroundColor(.secondary)
                            if !emailStatusNote.isEmpty {
                                Text(emailStatusNote)
                                    .font(.caption)
                                    .foregroundColor(.pink)
                            }
                        }
                    }
                    .navigationTitle("Connect Email")
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Cancel") { showAddEmailSheet = false }
                        }
                        ToolbarItem(placement: .confirmationAction) {
                            Button(savingEmail ? "Verifying..." : "Connect") {
                                guard !savingEmail else { return }
                                savingEmail = true
                                emailStatusNote = ""
                                Task {
                                    let (ok, err) = await LeoAPI.shared.addEmailAccount(
                                        label: emailLabelInput.isEmpty ? "Primary" : emailLabelInput,
                                        email: emailAddressInput,
                                        appPassword: emailAppPassInput
                                    )
                                    savingEmail = false
                                    if ok {
                                        emailLabelInput = ""
                                        emailAddressInput = ""
                                        emailAppPassInput = ""
                                        showAddEmailSheet = false
                                        live.prewarm()
                                        await refreshAllData()
                                    } else {
                                        emailStatusNote = err ?? "Verification failed — check App Password"
                                    }
                                }
                            }
                            .disabled(emailAddressInput.isEmpty || emailAppPassInput.isEmpty || savingEmail)
                        }
                    }
                }
            }
        }
    }

    private func runVoiceEnrollment() {
        voiceEnrollStatus = "Speak now: 'Hello Leo, I am Praveen your master, unlock my personal vault'..."
        live.enrollMasterVoice { ok in
            voiceEnrollStatus = ok
                ? "Master Voice enrolled! Guests are now restricted from private data."
                : "Too quiet — please tap and speak clearly for 5 seconds."
        }
    }

    /// Lightweight iPhone 13 Thermal-Safe Background Sync (`Bugs #192, #194 & #196`):
    /// Fetches ONLY alarms/tasks, connected email accounts, and Hot-OTA config (cutting 8 unused HTTP JSON fetches!),
    /// and yields completely whenever Leo is actively speaking so audio NEVER stutters!
    private func refreshAllData() async {
        if live.isSpeakingOrFetching { return }
        let perm = DeviceActionRunner.shared.contactsPermissionSummary
        contactsPermStatus = perm.status
        visibleContactsCount = perm.totalVisibleContacts
        async let t = LeoAPI.shared.listTasks()
        async let e = LeoAPI.shared.listEmailAccounts()
        async let ota = LeoAPI.shared.fetchOtaInfo()
        tasks = await t
        alarmWatchdog.updateTasks(tasks)
        emailAccounts = await e
        let (otaCfg, ssUrl) = await ota
        if let cfg = otaCfg {
            live.applyCloudHotOtaConfig(cfg)
            if let v = cfg.latestNativeVersion { latestCloudNativeVersion = v }
        }
        if let u = ssUrl { sideStoreSourceUrl = u }
    }
}

struct LiveLaptopMirrorSheet: View {
    @ObservedObject var live: GeminiLiveClient
    @Environment(\.dismiss) private var dismiss

    @State private var currentFrame: UIImage? = nil
    @State private var statusText: String = "Connecting zero-latency stream..."
    @State private var watchOnly: Bool = false
    @State private var doubleTapMode: Bool = false
    @State private var ultraHdMode: Bool = true
    @State private var fillViewportMode: Bool = false
    @State private var hudVisible: Bool = true
    @State private var showKeyboardBar: Bool = false
    @State private var streamReloadToken: Int = 0
    @State private var typeInput: String = ""
    @State private var tapIndicator: CGPoint? = nil

    // Smooth 1x-5x Pinch-to-Zoom & 1-Finger Pan State (v6.9.0 zero-lag iOS 26.1 touch disambiguation)
    @State private var zoomScale: CGFloat = 1.0
    @State private var lastZoomScale: CGFloat = 1.0
    @State private var panOffset: CGSize = .zero
    @State private var lastPanOffset: CGSize = .zero
    @State private var isPinching: Bool = false
    @State private var lastPinchEndedAt: CFAbsoluteTime = 0
    @State private var lastCoalescedScrollAt: CFAbsoluteTime = 0
    @State private var lastScrollDragY: CGFloat = 0
    @State private var scrollModeWhenZoomed: Bool = false
    @State private var lastTouchedX: Double = 0.5
    @State private var lastTouchedY: Double = 0.5
    private let crimson = Color(red: 1.0, green: 0.12, blue: 0.18)

    var body: some View {
        GeometryReader { outerGeo in
            let isLandscape = outerGeo.size.width > outerGeo.size.height

            ZStack {
                Color.black.ignoresSafeArea()

                if isLandscape {
                    // Edge-to-edge 100% full-screen landscape streaming viewport with non-blocking top/bottom HUD overlays
                    // (Bug #174 Fix: eliminates full-screen VStack Spacer overlay so center canvas NEVER loses touch hit-testing!)
                    videoStageView
                        .frame(width: outerGeo.size.width, height: outerGeo.size.height)
                        .ignoresSafeArea()
                        .overlay(alignment: .top) {
                            if hudVisible {
                                floatingLandscapeTopBar(isLandscape: true)
                                    .padding(.horizontal, max(12, outerGeo.safeAreaInsets.leading))
                                    .padding(.top, 8)
                                    .transition(.opacity)
                            }
                        }
                        .overlay(alignment: .bottom) {
                            if hudVisible {
                                floatingLandscapeBottomBar
                                    .padding(.horizontal, max(12, outerGeo.safeAreaInsets.leading))
                                    .padding(.bottom, 8)
                                    .transition(.opacity)
                            }
                        }
                        .overlay(alignment: .topTrailing) {
                            if !hudVisible {
                                Button {
                                    withAnimation(.easeInOut(duration: 0.18)) {
                                        hudVisible = true
                                    }
                                } label: {
                                    Image(systemName: "slider.horizontal.3")
                                        .font(.caption.weight(.bold))
                                        .foregroundColor(.white.opacity(0.9))
                                        .padding(9)
                                        .background(Color.black.opacity(0.55))
                                        .overlay(Circle().stroke(Color.white.opacity(0.18), lineWidth: 0.8))
                                        .clipShape(Circle())
                                }
                                .padding(.top, 10)
                                .padding(.trailing, max(14, outerGeo.safeAreaInsets.trailing))
                            }
                        }
                } else {
                    // Clean structured Portrait layout with 1-tap Rotate to Landscape
                    VStack(spacing: 0) {
                        portraitHeaderBar
                        videoStageView
                        portraitStatusBar
                        portraitToolbar
                    }
                    .background(Color(red: 0.024, green: 0.027, blue: 0.043))
                }
            }
            .statusBarHidden(isLandscape && !hudVisible)
            .onAppear {
                LeoAppDelegate.setMirrorLandscapeAllowed(true)
            }
            .onDisappear {
                LeoAppDelegate.setMirrorLandscapeAllowed(false)
            }
            .task(id: "\(ultraHdMode)-\(streamReloadToken)") {
                await LeoAPI.shared.streamDesktopWebSocketFrames(
                    ultraHd: ultraHdMode,
                    onFrame: { img, fps in
                        currentFrame = img
                        let fpsStr = String(format: "%.1f FPS", fps)
                        statusText = (ultraHdMode ? "1080p WS · " : "TURBO WS · ") + fpsStr
                    },
                    onStatus: { msg in
                        statusText = msg
                    }
                )
            }
        }
    }

    private var portraitHeaderBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Circle()
                    .fill(currentFrame != nil ? crimson : Color.white.opacity(0.35))
                    .frame(width: 7, height: 7)
                Image(systemName: "laptopcomputer")
                    .font(.caption.weight(.semibold))
                    .foregroundColor(.white)
                Text(ultraHdMode ? "LIVE LAPTOP" : "TURBO")
                    .font(.system(size: 12, weight: .bold, design: .monospaced))
                    .tracking(1.4)
                    .foregroundColor(.white)
                    .lineLimit(1)
            }

            Spacer()

            Button {
                LeoAppDelegate.setMirrorLandscapeAllowed(true, target: .landscapeRight)
            } label: {
                Image(systemName: "rectangle.landscape.rotate")
                    .font(.caption.weight(.bold))
                    .foregroundColor(.white)
                    .frame(width: 28, height: 28)
                    .background(Color.white.opacity(0.08))
                    .clipShape(Circle())
            }

            Button {
                cycleZoomPreset()
            } label: {
                Text(String(format: "%.1fx", zoomScale))
                    .font(.caption2.weight(.bold).monospacedDigit())
                    .foregroundColor(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(zoomScale > 1.05 ? crimson : Color.white.opacity(0.08))
                    .clipShape(Capsule())
            }

            Button {
                live.toggleOrb()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: live.state == .active ? "waveform" : "mic.fill")
                        .font(.caption2)
                    Text(live.state == .active ? "LIVE" : (live.state == .standby ? "STBY" : "TALK"))
                        .font(.caption2.weight(.bold))
                }
                .foregroundColor(.white)
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(live.state == .active ? crimson : Color.white.opacity(0.08))
                .clipShape(Capsule())
            }

            Button {
                streamReloadToken += 1
                statusText = "Refreshing stream..."
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.caption.weight(.bold))
                    .foregroundColor(.white)
                    .frame(width: 28, height: 28)
                    .background(Color.white.opacity(0.08))
                    .clipShape(Circle())
            }

            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.title3)
                    .foregroundColor(.white.opacity(0.75))
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(Color(red: 0.02, green: 0.02, blue: 0.028))
    }

    private func floatingLandscapeTopBar(isLandscape: Bool) -> some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Circle()
                    .fill(currentFrame != nil ? crimson : Color.white.opacity(0.35))
                    .frame(width: 7, height: 7)
                Text(statusText)
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .foregroundColor(.white.opacity(0.95))
                    .lineLimit(1)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color.black.opacity(0.58))
            .overlay(Capsule().stroke(Color.white.opacity(0.14), lineWidth: 0.8))
            .clipShape(Capsule())

            Spacer()

            HStack(spacing: 6) {
                Button {
                    withAnimation(.spring(response: 0.25, dampingFraction: 0.84)) {
                        fillViewportMode.toggle()
                        panOffset = .zero
                        lastPanOffset = .zero
                    }
                } label: {
                    Text(fillViewportMode ? "Fill" : "Fit")
                        .font(.caption2.weight(.bold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(fillViewportMode ? crimson : Color.white.opacity(0.12))
                        .clipShape(Capsule())
                }

                Button {
                    cycleZoomPreset()
                } label: {
                    Text(String(format: "%.1fx", zoomScale))
                        .font(.caption2.weight(.bold).monospacedDigit())
                        .foregroundColor(.white)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(zoomScale > 1.05 ? crimson : Color.white.opacity(0.12))
                        .clipShape(Capsule())
                }

                Button {
                    LeoAppDelegate.setMirrorLandscapeAllowed(true, target: isLandscape ? .portrait : .landscapeRight)
                } label: {
                    Image(systemName: isLandscape ? "rectangle.portrait.rotate" : "rectangle.landscape.rotate")
                        .font(.caption.weight(.bold))
                        .foregroundColor(.white)
                        .frame(width: 28, height: 28)
                        .background(Color.white.opacity(0.12))
                        .clipShape(Circle())
                }

                Button {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        showKeyboardBar.toggle()
                    }
                } label: {
                    Image(systemName: "keyboard")
                        .font(.caption.weight(.bold))
                        .foregroundColor(.white)
                        .frame(width: 28, height: 28)
                        .background(showKeyboardBar ? crimson : Color.white.opacity(0.12))
                        .clipShape(Circle())
                }

                Button {
                    live.toggleOrb()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: live.state == .active ? "waveform" : "mic.fill")
                            .font(.caption2)
                        Text(live.state == .active ? "LIVE" : "TALK")
                            .font(.caption2.weight(.bold))
                    }
                    .foregroundColor(live.state == .active ? .white : .white.opacity(0.85))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(live.state == .active ? crimson : Color.white.opacity(0.12))
                    .clipShape(Capsule())
                }

                Button {
                    streamReloadToken += 1
                    statusText = "Refreshing..."
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.caption.weight(.bold))
                        .foregroundColor(.white)
                        .frame(width: 28, height: 28)
                        .background(Color.white.opacity(0.12))
                        .clipShape(Circle())
                }

                Button {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        hudVisible = false
                        showKeyboardBar = false
                    }
                } label: {
                    Image(systemName: "eye.slash")
                        .font(.caption.weight(.bold))
                        .foregroundColor(.white.opacity(0.88))
                        .frame(width: 28, height: 28)
                        .background(Color.white.opacity(0.12))
                        .clipShape(Circle())
                }

                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.bold))
                        .foregroundColor(.white)
                        .frame(width: 28, height: 28)
                        .background(Color.red.opacity(0.65))
                        .clipShape(Circle())
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(Color.black.opacity(0.58))
            .overlay(Capsule().stroke(Color.white.opacity(0.14), lineWidth: 0.8))
            .clipShape(Capsule())
        }
    }

    private var floatingLandscapeBottomBar: some View {
        VStack(spacing: 6) {
            if showKeyboardBar && !watchOnly {
                HStack(spacing: 8) {
                    TextField("Type onto laptop...", text: $typeInput)
                        .textFieldStyle(.plain)
                        .font(.caption)
                        .foregroundColor(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(Color.black.opacity(0.72))
                        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.white.opacity(0.18), lineWidth: 0.8))
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                        .onSubmit { sendTypedText() }

                    Button("Send") { sendTypedText() }
                        .font(.caption.weight(.bold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(crimson)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                }
                .frame(maxWidth: 480)
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    mirrorChip(title: ultraHdMode ? "1080p" : "Turbo", active: ultraHdMode) {
                        ultraHdMode.toggle()
                    }
                    mirrorChip(title: scrollModeWhenZoomed ? "Scroll Pane" : "Pan", active: scrollModeWhenZoomed) {
                        scrollModeWhenZoomed.toggle()
                        statusText = scrollModeWhenZoomed ? "Drag scrolls active pane" : "Drag pans zoomed view"
                    }
                    mirrorChip(title: live.liveDesktopVisionEnabled ? "AI Eyes" : "Eyes Off", active: live.liveDesktopVisionEnabled) {
                        live.liveDesktopVisionEnabled.toggle()
                    }
                    mirrorChip(title: watchOnly ? "Watch" : "Touch", active: !watchOnly) {
                        watchOnly.toggle()
                        statusText = watchOnly ? "Watch-Only" : "Touch Enabled"
                    }
                    mirrorChip(title: doubleTapMode ? "2x Tap" : "1x Tap", active: doubleTapMode) {
                        doubleTapMode.toggle()
                    }
                    mirrorChip(title: "▲", active: false) {
                        Task { await LeoAPI.shared.sendDesktopTouch(action: "scroll", xPct: lastTouchedX, yPct: lastTouchedY, target: "up", amount: 6) }
                    }
                    mirrorChip(title: "▼", active: false) {
                        Task { await LeoAPI.shared.sendDesktopTouch(action: "scroll", xPct: lastTouchedX, yPct: lastTouchedY, target: "down", amount: 6) }
                    }
                    mirrorChip(title: "⏯", active: false) {
                        Task { await LeoAPI.shared.sendDesktopTouch(action: "system_control", target: "play_pause") }
                    }
                    mirrorChip(title: "Esc", active: false) {
                        Task { await LeoAPI.shared.sendDesktopTouch(action: "press_key", target: "Escape") }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Color.black.opacity(0.55))
                .overlay(Capsule().stroke(Color.white.opacity(0.14), lineWidth: 0.8))
                .clipShape(Capsule())
            }
        }
    }

    private var videoStageView: some View {
        // Pinch-to-Zoom (1x-5x) + Pan + Fit/Fill Aspect Ratio + Pixel-Exact Tap-to-Click Screen Stage
        GeometryReader { geo in
            ZStack {
                Color.black

                if let frame = currentFrame {
                    Image(uiImage: frame)
                        .resizable()
                        .interpolation(.high)
                        .antialiased(true)
                        .aspectRatio(contentMode: fillViewportMode ? .fill : .fit)
                        .frame(width: geo.size.width, height: geo.size.height)
                        .scaleEffect(zoomScale)
                        .offset(panOffset)
                } else {
                    VStack(spacing: 10) {
                        ProgressView().tint(crimson)
                        Text(statusText)
                            .font(.caption)
                            .foregroundColor(.white.opacity(0.65))
                    }
                }

                if let pt = tapIndicator {
                    Circle()
                        .stroke(crimson, lineWidth: 2.5)
                        .background(Circle().fill(crimson.opacity(0.28)))
                        .frame(width: 28, height: 28)
                        .position(pt)
                        .allowsHitTesting(false)
                }
            }
            .clipped()
            .contentShape(Rectangle())
            .onChange(of: geo.size) { newSize in
                if let frame = currentFrame {
                    let clamped = clampOffset(
                        panOffset,
                        scale: zoomScale,
                        imageSize: frame.size,
                        containerSize: newSize,
                        fillMode: fillViewportMode
                    )
                    panOffset = clamped
                    lastPanOffset = clamped
                } else {
                    panOffset = .zero
                    lastPanOffset = .zero
                }
            }
            // Bug #174 & #175 Fix: Put DragGesture(minimumDistance: 0) FIRST (simultaneous with MagnificationGesture)
            // so single-finger taps fire instantaneously in 0ms on iOS 26.1 without MagnificationGesture touch-delay!
            .gesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .local)
                    .onChanged { value in
                        guard !isPinching else { return }
                        if (zoomScale > 1.05 || fillViewportMode) && !scrollModeWhenZoomed {
                            let dist = hypot(value.translation.width, value.translation.height)
                            if dist > 8 {
                                let imgSz = currentFrame?.size ?? CGSize(width: 16, height: 9)
                                let proposed = CGSize(
                                    width: lastPanOffset.width + value.translation.width,
                                    height: lastPanOffset.height + value.translation.height
                                )
                                panOffset = clampOffset(proposed, scale: zoomScale, imageSize: imgSz, containerSize: geo.size, fillMode: fillViewportMode)
                            }
                            return
                        }
                        // Universal Pane-Exact Fast-Touch Live Scroll Lane (Left Sidebar, Center, Right Panel, Top/Bottom — ANY app!):
                        guard !watchOnly, let frame = currentFrame else { return }
                        let dy = value.translation.height
                        let dx = value.translation.width
                        let mapScrollStartToPct: () -> (Double, Double) = {
                            let r = renderedImageRect(imageSize: frame.size, containerSize: geo.size, fillMode: fillViewportMode)
                            let center = CGPoint(x: geo.size.width / 2, y: geo.size.height / 2)
                            let unzoomedX = (value.startLocation.x - center.x - panOffset.width) / max(1.0, zoomScale) + center.x
                            let unzoomedY = (value.startLocation.y - center.y - panOffset.height) / max(1.0, zoomScale) + center.y
                            let sx = min(0.995, max(0.005, Double((unzoomedX - r.minX) / max(1, r.width))))
                            let sy = min(0.995, max(0.005, Double((unzoomedY - r.minY) / max(1, r.height))))
                            return (sx, sy)
                        }
                        if abs(dy) > 22 && abs(dy) > abs(dx) * 1.1 {
                            let deltaStep = dy - lastScrollDragY
                            let now = CFAbsoluteTimeGetCurrent()
                            if abs(deltaStep) >= 20 && (now - lastCoalescedScrollAt) >= 0.042 {
                                lastCoalescedScrollAt = now
                                lastScrollDragY = dy
                                let notches = max(2, min(8, Int(abs(deltaStep) / 16)))
                                let (sx, sy) = mapScrollStartToPct()
                                Task {
                                    await LeoAPI.shared.sendDesktopTouch(
                                        action: "scroll",
                                        xPct: sx,
                                        yPct: sy,
                                        target: deltaStep < 0 ? "down" : "up",
                                        amount: notches
                                    )
                                }
                            }
                        }
                    }
                    .onEnded { value in
                        let alreadyCoalescedScroll = abs(lastScrollDragY) > 18
                        lastScrollDragY = 0
                        if isPinching || (CFAbsoluteTimeGetCurrent() - lastPinchEndedAt) < 0.18 {
                            return
                        }
                        if alreadyCoalescedScroll {
                            return
                        }
                        let dx = value.translation.width
                        let dy = value.translation.height
                        let dist = hypot(dx, dy)

                        if (zoomScale > 1.05 || fillViewportMode) && !scrollModeWhenZoomed && dist > 12 {
                            lastPanOffset = panOffset
                            return
                        }

                        if watchOnly && dist < 10 {
                            withAnimation(.easeInOut(duration: 0.18)) {
                                hudVisible.toggle()
                            }
                            return
                        }

                        guard !watchOnly, let frame = currentFrame else { return }

                        let imgRectForGesture = renderedImageRect(imageSize: frame.size, containerSize: geo.size, fillMode: fillViewportMode)
                        let center = CGPoint(x: geo.size.width / 2, y: geo.size.height / 2)
                        let startUnzoomedX = (value.startLocation.x - center.x - panOffset.width) / max(1.0, zoomScale) + center.x
                        let startUnzoomedY = (value.startLocation.y - center.y - panOffset.height) / max(1.0, zoomScale) + center.y
                        let startXPct = min(0.995, max(0.005, Double((startUnzoomedX - imgRectForGesture.minX) / max(1, imgRectForGesture.width))))
                        let startYPct = min(0.995, max(0.005, Double((startUnzoomedY - imgRectForGesture.minY) / max(1, imgRectForGesture.height))))

                        if (scrollModeWhenZoomed || (zoomScale <= 1.05 && !fillViewportMode)) && abs(dy) > 24 && abs(dy) >= abs(dx) {
                            let amount = max(3, min(12, Int(abs(dy) / 32)))
                            lastTouchedX = startXPct
                            lastTouchedY = startYPct
                            statusText = dy < 0 ? "Scrolling down..." : "Scrolling up..."
                            Task {
                                await LeoAPI.shared.sendDesktopTouch(
                                    action: "scroll",
                                    xPct: startXPct,
                                    yPct: startYPct,
                                    target: dy < 0 ? "down" : "up",
                                    amount: amount
                                )
                            }
                            return
                        }

                        if (scrollModeWhenZoomed || (zoomScale <= 1.05 && !fillViewportMode)) && abs(dx) > 36 && abs(dx) > abs(dy) * 1.4 {
                            let amount = max(2, min(10, Int(abs(dx) / 42)))
                            lastTouchedX = startXPct
                            lastTouchedY = startYPct
                            statusText = dx < 0 ? "Scrolling right..." : "Scrolling left..."
                            Task {
                                await LeoAPI.shared.sendDesktopTouch(
                                    action: "scroll",
                                    xPct: startXPct,
                                    yPct: startYPct,
                                    target: dx < 0 ? "right" : "left",
                                    amount: amount
                                )
                            }
                            return
                        }

                        // Inverse-map touch through active zoomScale + panOffset + Fit/Fill renderedImageRect (with ±16pt edge tolerance!)
                        let unzoomedX = center.x + (value.location.x - panOffset.width - center.x) / zoomScale
                        let unzoomedY = center.y + (value.location.y - panOffset.height - center.y) / zoomScale
                        let unzoomedPt = CGPoint(x: unzoomedX, y: unzoomedY)

                        let rect = renderedImageRect(imageSize: frame.size, containerSize: geo.size, fillMode: fillViewportMode)
                        let hitRect = rect.insetBy(dx: -16, dy: -16)
                        guard rect.width > 1, rect.height > 1, hitRect.contains(unzoomedPt) else { return }
                        let xPct = max(0, min(1, Double((unzoomedPt.x - rect.minX) / rect.width)))
                        let yPct = max(0, min(1, Double((unzoomedPt.y - rect.minY) / rect.height)))
                        lastTouchedX = xPct
                        lastTouchedY = yPct
                        tapIndicator = value.location
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        statusText = doubleTapMode ? "Double-clicking..." : "Clicking..."
                        Task {
                            await LeoAPI.shared.sendDesktopTouch(
                                action: "click",
                                xPct: xPct,
                                yPct: yPct,
                                button: doubleTapMode ? "double" : "left"
                            )
                            try? await Task.sleep(nanoseconds: 260_000_000)
                            tapIndicator = nil
                        }
                    }
                    .simultaneously(
                        with: MagnificationGesture()
                            .onChanged { val in
                                isPinching = true
                                let next = min(5.0, max(1.0, lastZoomScale * val))
                                zoomScale = next
                                let imgSz = currentFrame?.size ?? CGSize(width: 16, height: 9)
                                if next <= 1.02 && !fillViewportMode {
                                    panOffset = .zero
                                    lastPanOffset = .zero
                                } else {
                                    panOffset = clampOffset(panOffset, scale: next, imageSize: imgSz, containerSize: geo.size, fillMode: fillViewportMode)
                                }
                            }
                            .onEnded { _ in
                                isPinching = false
                                lastPinchEndedAt = CFAbsoluteTimeGetCurrent()
                                lastZoomScale = zoomScale
                                let imgSz = currentFrame?.size ?? CGSize(width: 16, height: 9)
                                if zoomScale <= 1.02 {
                                    zoomScale = 1.0
                                    lastZoomScale = 1.0
                                    let clamped = fillViewportMode
                                        ? clampOffset(panOffset, scale: 1.0, imageSize: imgSz, containerSize: geo.size, fillMode: true)
                                        : .zero
                                    panOffset = clamped
                                    lastPanOffset = clamped
                                } else {
                                    panOffset = clampOffset(panOffset, scale: zoomScale, imageSize: imgSz, containerSize: geo.size, fillMode: fillViewportMode)
                                    lastPanOffset = panOffset
                                }
                            }
                    )
            )
        }
    }

    private var portraitStatusBar: some View {
        HStack {
            Text(scrollModeWhenZoomed ? "\(statusText) · Swipe ANY pane to scroll" : (zoomScale > 1.05 ? "\(statusText) · Tap 'Scroll' to scroll sidebar" : statusText))
                .font(.caption2.monospaced())
                .foregroundColor(crimson)
                .lineLimit(1)
            Spacer()
            if !live.modelCaption.isEmpty {
                Text(live.modelCaption)
                    .font(.caption2)
                    .foregroundColor(.white.opacity(0.75))
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(Color.black)
    }

    private var portraitToolbar: some View {
        VStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    mirrorChip(title: scrollModeWhenZoomed ? "Scroll: ON" : "Scroll Pane", active: scrollModeWhenZoomed) {
                        scrollModeWhenZoomed.toggle()
                        statusText = scrollModeWhenZoomed ? "Pane Scroll ON · Swipe sidebar/center" : "Pan & Tap Mode"
                    }
                    mirrorChip(title: "▲ Up", active: false) {
                        Task { await LeoAPI.shared.sendDesktopTouch(action: "scroll", xPct: lastTouchedX, yPct: lastTouchedY, target: "up", amount: 6) }
                    }
                    mirrorChip(title: "▼ Down", active: false) {
                        Task { await LeoAPI.shared.sendDesktopTouch(action: "scroll", xPct: lastTouchedX, yPct: lastTouchedY, target: "down", amount: 6) }
                    }
                    mirrorChip(title: ultraHdMode ? "1080p" : "Turbo", active: ultraHdMode) {
                        ultraHdMode.toggle()
                    }
                    mirrorChip(title: fillViewportMode ? "Fill" : "Fit 16:9", active: fillViewportMode) {
                        fillViewportMode.toggle()
                        panOffset = .zero
                        lastPanOffset = .zero
                    }
                    mirrorChip(title: zoomScale > 1.05 ? "Reset 1x" : "Zoom 2x", active: zoomScale > 1.05) {
                        cycleZoomPreset()
                    }
                    mirrorChip(title: live.liveDesktopVisionEnabled ? "AI Eyes: ON" : "AI Eyes: OFF", active: live.liveDesktopVisionEnabled) {
                        live.liveDesktopVisionEnabled.toggle()
                    }
                    mirrorChip(title: watchOnly ? "Watch Only" : "Touch: ON", active: watchOnly) {
                        watchOnly.toggle()
                        statusText = watchOnly ? "Watch-Only Video Mode" : "Touch & Swipe Enabled"
                    }
                    mirrorChip(title: doubleTapMode ? "Tap: 2x" : "Tap: 1x", active: doubleTapMode) {
                        doubleTapMode.toggle()
                    }
                    mirrorChip(title: "⏯", active: false) {
                        Task { await LeoAPI.shared.sendDesktopTouch(action: "system_control", target: "play_pause") }
                    }
                    mirrorChip(title: "Esc", active: false) {
                        Task { await LeoAPI.shared.sendDesktopTouch(action: "press_key", target: "Escape") }
                    }
                }
                .padding(.horizontal, 12)
            }

            if !watchOnly {
                HStack(spacing: 8) {
                    TextField("Type onto laptop...", text: $typeInput)
                        .textFieldStyle(.plain)
                        .font(.subheadline)
                        .foregroundColor(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(Color.white.opacity(0.07))
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                        .onSubmit { sendTypedText() }

                    Button("Send") { sendTypedText() }
                        .font(.caption.weight(.bold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .background(crimson)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                }
                .padding(.horizontal, 12)
            }
        }
        .padding(.vertical, 10)
        .background(Color(red: 0.02, green: 0.02, blue: 0.028))
    }

    private func cycleZoomPreset() {
        withAnimation(.spring(response: 0.25, dampingFraction: 0.82)) {
            if zoomScale < 1.8 {
                zoomScale = 2.0
                lastZoomScale = 2.0
            } else if zoomScale < 2.9 {
                zoomScale = 3.2
                lastZoomScale = 3.2
            } else {
                zoomScale = 1.0
                lastZoomScale = 1.0
                panOffset = .zero
                lastPanOffset = .zero
            }
        }
    }

    private func clampOffset(
        _ offset: CGSize,
        scale: CGFloat,
        imageSize: CGSize,
        containerSize: CGSize,
        fillMode: Bool
    ) -> CGSize {
        let baseRect = renderedImageRect(imageSize: imageSize, containerSize: containerSize, fillMode: fillMode)
        let scaledW = baseRect.width * scale
        let scaledH = baseRect.height * scale
        let maxX = max(0, (scaledW - containerSize.width) / 2.0)
        let maxY = max(0, (scaledH - containerSize.height) / 2.0)
        return CGSize(
            width: min(maxX, max(-maxX, offset.width)),
            height: min(maxY, max(-maxY, offset.height))
        )
    }

    private func sendTypedText() {
        let trimmed = typeInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        typeInput = ""
        statusText = "Typing on laptop..."
        Task {
            await LeoAPI.shared.sendDesktopTouch(action: "type_text", text: trimmed)
        }
    }

    private func mirrorChip(title: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundColor(.white)
                .padding(.horizontal, 11)
                .padding(.vertical, 6)
                .background(active ? crimson.opacity(0.28) : Color.white.opacity(0.07))
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(active ? crimson.opacity(0.75) : Color.white.opacity(0.14), lineWidth: 0.9)
                )
                .clipShape(RoundedRectangle(cornerRadius: 8))
        }
    }

    private func renderedImageRect(imageSize: CGSize, containerSize: CGSize, fillMode: Bool = false) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0, containerSize.width > 0, containerSize.height > 0 else {
            return .zero
        }
        let imgAspect = imageSize.width / imageSize.height
        let boxAspect = containerSize.width / containerSize.height
        let fitByWidth = fillMode ? (imgAspect < boxAspect) : (imgAspect > boxAspect)
        if fitByWidth {
            let h = containerSize.width / imgAspect
            let y = (containerSize.height - h) / 2
            return CGRect(x: 0, y: y, width: containerSize.width, height: h)
        } else {
            let w = containerSize.height * imgAspect
            let x = (containerSize.width - w) / 2
            return CGRect(x: x, y: 0, width: w, height: containerSize.height)
        }
    }
}

// MARK: - In-App Comprehensive Rich Media News & Research Story Dashboard (v7.1.0)

private enum LeoStoryDashboardSection: String, CaseIterable, Identifiable {
    case fullStory = "Full Story"
    case videos = "Videos"
    case photos = "Photos"
    case sourceWeb = "Source Page"

    var id: String { rawValue }
}

struct LeoRichStoryDashboardSheet: View {
    let initialCard: LeoRawSourceCard
    let queryContext: String
    @Environment(\.dismiss) private var dismiss

    @State private var activeTitle: String
    @State private var activeSource: String
    @State private var activePublished: String?
    @State private var activeUrl: String?
    @State private var activeSnippet: String
    @State private var fullStoryText: String
    @State private var keyPoints: [String]
    @State private var images: [LeoRichImageItem]
    @State private var videos: [LeoRichVideoItem]
    @State private var relatedArticles: [LeoRichRelatedArticle]
    @State private var isHydrating = true
    @State private var selectedSection: LeoStoryDashboardSection = .fullStory
    @State private var playingVideoId: String? = nil
    @State private var zoomedPhotoItem: LeoRichImageItem? = nil

    init(initialCard: LeoRawSourceCard, queryContext: String) {
        self.initialCard = initialCard
        self.queryContext = queryContext
        _activeTitle = State(initialValue: initialCard.title)
        _activeSource = State(initialValue: initialCard.source)
        _activePublished = State(initialValue: initialCard.published)
        _activeUrl = State(initialValue: initialCard.url)
        _activeSnippet = State(initialValue: initialCard.snippet)
        let seedText = (initialCard.fullText?.isEmpty == false) ? initialCard.fullText! : initialCard.snippet
        _fullStoryText = State(initialValue: seedText)
        _keyPoints = State(initialValue: initialCard.keyPoints)
        var seededImages = initialCard.images
        if seededImages.isEmpty, let hero = initialCard.imageUrl, !hero.isEmpty {
            seededImages = [LeoRichImageItem(url: hero, caption: initialCard.title)]
        }
        _images = State(initialValue: seededImages)
        _videos = State(initialValue: initialCard.videos)
        _relatedArticles = State(initialValue: initialCard.relatedArticles)
    }

    private let crimson = Color(red: 1.0, green: 0.12, blue: 0.18)

    var body: some View {
        ZStack {
            Color(red: 0.016, green: 0.016, blue: 0.024).ignoresSafeArea()

            VStack(spacing: 0) {
                // Top Navigation Header (Red/White/Black)
                HStack(spacing: 12) {
                    Button {
                        dismiss()
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "chevron.down")
                                .font(.system(size: 13, weight: .bold))
                            Text("Back")
                                .font(.system(size: 13, weight: .semibold, design: .rounded))
                        }
                        .foregroundColor(.white.opacity(0.92))
                        .padding(.horizontal, 13)
                        .padding(.vertical, 8)
                        .background(Color.white.opacity(0.07))
                        .clipShape(Capsule())
                    }

                    Spacer()

                    if isHydrating {
                        HStack(spacing: 6) {
                            ProgressView()
                                .progressViewStyle(CircularProgressViewStyle(tint: crimson))
                                .scaleEffect(0.72)
                            Text("Loading full media...")
                                .font(.system(size: 11, weight: .medium, design: .monospaced))
                                .foregroundColor(crimson)
                        }
                    } else {
                        Text(activeSource.uppercased())
                            .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                            .tracking(1.1)
                            .foregroundColor(crimson)
                            .lineLimit(1)
                    }
                }
                .padding(.horizontal, 18)
                .padding(.top, 10)
                .padding(.bottom, 10)

                // Section Switcher Pills (Full Story / Videos / Photos / Source Page)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 9) {
                        ForEach(LeoStoryDashboardSection.allCases) { sec in
                            let countLabel: String = {
                                switch sec {
                                case .fullStory: return sec.rawValue
                                case .videos: return videos.isEmpty ? "Videos" : "Videos (\(videos.count))"
                                case .photos: return images.isEmpty ? "Photos" : "Photos (\(images.count))"
                                case .sourceWeb: return sec.rawValue
                                }
                            }()
                            Button {
                                withAnimation(.easeInOut(duration: 0.18)) {
                                    selectedSection = sec
                                }
                            } label: {
                                Text(countLabel)
                                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                                    .foregroundColor(selectedSection == sec ? .white : .white.opacity(0.75))
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 7)
                                    .background(selectedSection == sec ? crimson : Color.white.opacity(0.07))
                                    .clipShape(Capsule())
                            }
                        }
                    }
                    .padding(.horizontal, 18)
                    .padding(.bottom, 10)
                }

                Divider().background(Color.white.opacity(0.09))

                if selectedSection == .sourceWeb {
                    if let urlStr = activeUrl, let webUrl = URL(string: urlStr) {
                        InAppArticleWebView(url: webUrl)
                            .ignoresSafeArea(edges: .bottom)
                    } else {
                        VStack(spacing: 12) {
                            Image(systemName: "globe")
                                .font(.system(size: 34))
                                .foregroundColor(crimson.opacity(0.75))
                            Text("Full synthesized report is ready in the Full Story tab.")
                                .font(.subheadline)
                                .foregroundColor(.white.opacity(0.72))
                                .multilineTextAlignment(.center)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .padding(28)
                    }
                } else {
                    ScrollView(.vertical, showsIndicators: true) {
                        VStack(alignment: .leading, spacing: 18) {
                            // Headline & Publisher Metadata
                            VStack(alignment: .leading, spacing: 8) {
                                HStack(spacing: 8) {
                                    Text(activeSource.uppercased())
                                        .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                                        .foregroundColor(.white)
                                        .padding(.horizontal, 9)
                                        .padding(.vertical, 3.5)
                                        .background(crimson)
                                        .clipShape(Capsule())
                                    if let pub = activePublished, !pub.isEmpty {
                                        Text(pub)
                                            .font(.caption2)
                                            .foregroundColor(.white.opacity(0.55))
                                            .lineLimit(1)
                                    }
                                }
                                Text(activeTitle)
                                    .font(.system(size: 21, weight: .bold, design: .rounded))
                                    .foregroundColor(.white)
                                    .fixedSize(horizontal: false, vertical: true)
                            }

                            if selectedSection == .fullStory || selectedSection == .photos {
                                if !images.isEmpty {
                                    photoGallerySection
                                }
                            }

                            if selectedSection == .fullStory || selectedSection == .videos {
                                videoGallerySection
                            }

                            if selectedSection == .fullStory {
                                if !keyPoints.isEmpty {
                                    VStack(alignment: .leading, spacing: 9) {
                                        Label("KEY HIGHLIGHTS", systemImage: "sparkles")
                                            .font(.system(size: 11, weight: .bold, design: .rounded))
                                            .tracking(1.2)
                                            .foregroundColor(crimson)

                                        ForEach(Array(keyPoints.enumerated()), id: \.offset) { _, pt in
                                            HStack(alignment: .top, spacing: 9) {
                                                Image(systemName: "checkmark.circle.fill")
                                                    .font(.system(size: 12))
                                                    .foregroundColor(crimson)
                                                    .padding(.top, 2)
                                                Text(pt)
                                                    .font(.system(size: 13.5, weight: .medium))
                                                    .foregroundColor(.white.opacity(0.90))
                                                    .fixedSize(horizontal: false, vertical: true)
                                            }
                                        }
                                    }
                                    .padding(15)
                                    .background(Color.white.opacity(0.04))
                                    .overlay(RoundedRectangle(cornerRadius: 16).stroke(crimson.opacity(0.28), lineWidth: 0.9))
                                    .clipShape(RoundedRectangle(cornerRadius: 16))
                                }

                                // Full Detailed Story Context
                                VStack(alignment: .leading, spacing: 12) {
                                    Label("COMPLETE STORY & CONTEXT", systemImage: "doc.richtext")
                                        .font(.system(size: 11, weight: .bold, design: .rounded))
                                        .tracking(1.2)
                                        .foregroundColor(crimson)

                                    let paragraphs = fullStoryText
                                        .components(separatedBy: "\n\n")
                                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                                        .filter { !$0.isEmpty }

                                    ForEach(Array(paragraphs.enumerated()), id: \.offset) { _, para in
                                        Text(para)
                                            .font(.system(size: 15, weight: .regular))
                                            .foregroundColor(.white.opacity(0.90))
                                            .lineSpacing(5)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                }
                                .padding(16)
                                .background(Color.white.opacity(0.04))
                                .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.white.opacity(0.08), lineWidth: 0.8))
                                .clipShape(RoundedRectangle(cornerRadius: 16))

                                // Related Multi-Source Coverage (Tappable in-place!)
                                if !relatedArticles.isEmpty {
                                    VStack(alignment: .leading, spacing: 10) {
                                        Label("RELATED COVERAGE · TAP TO READ", systemImage: "newspaper")
                                            .font(.system(size: 11, weight: .bold, design: .rounded))
                                            .tracking(1.2)
                                            .foregroundColor(.white.opacity(0.70))

                                        ForEach(relatedArticles) { rel in
                                            Button {
                                                activeTitle = rel.title
                                                activeSource = rel.source
                                                activePublished = rel.published
                                                activeUrl = rel.url
                                                activeSnippet = rel.title
                                                playingVideoId = nil
                                            } label: {
                                                HStack(spacing: 10) {
                                                    VStack(alignment: .leading, spacing: 4) {
                                                        Text(rel.source)
                                                            .font(.system(size: 10.5, weight: .bold))
                                                            .foregroundColor(crimson)
                                                        Text(rel.title)
                                                            .font(.system(size: 13.5, weight: .semibold))
                                                            .foregroundColor(.white.opacity(0.94))
                                                            .multilineTextAlignment(.leading)
                                                        if !rel.published.isEmpty {
                                                            Text(rel.published)
                                                                .font(.caption2)
                                                                .foregroundColor(.white.opacity(0.45))
                                                        }
                                                    }
                                                    Spacer()
                                                    Image(systemName: "arrow.up.right.circle.fill")
                                                        .font(.system(size: 18))
                                                        .foregroundColor(crimson)
                                                }
                                                .padding(13)
                                                .background(Color.white.opacity(0.05))
                                                .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.white.opacity(0.09), lineWidth: 0.8))
                                                .clipShape(RoundedRectangle(cornerRadius: 14))
                                            }
                                            .buttonStyle(.plain)
                                        }
                                    }
                                }
                            }
                        }
                        .padding(18)
                        .padding(.bottom, 26)
                    }
                }
            }

            // Full-Screen Photo Lightbox Overlay when tapping any image
            if let photo = zoomedPhotoItem, let photoUrl = URL(string: photo.url) {
                ZStack(alignment: .topTrailing) {
                    Color.black.opacity(0.95).ignoresSafeArea()
                        .onTapGesture { zoomedPhotoItem = nil }

                    VStack(spacing: 14) {
                        Spacer()
                        AsyncImage(url: photoUrl) { phase in
                            if case .success(let image) = phase {
                                image
                                    .resizable()
                                    .aspectRatio(contentMode: .fit)
                                    .clipShape(RoundedRectangle(cornerRadius: 14))
                                    .padding(.horizontal, 12)
                            } else {
                                ProgressView().tint(crimson)
                            }
                        }
                        if !photo.caption.isEmpty {
                            Text(photo.caption)
                                .font(.footnote)
                                .foregroundColor(.white.opacity(0.85))
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 22)
                        }
                        Spacer()
                    }

                    Button {
                        zoomedPhotoItem = nil
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 28))
                            .foregroundColor(.white.opacity(0.9))
                            .padding(20)
                    }
                }
            }
        }
        .task(id: activeTitle) {
            await hydrateFullStoryMedia()
        }
    }

    private var photoGallerySection: some View {
        VStack(alignment: .leading, spacing: 9) {
            Label("VISUAL GALLERY (\(images.count)) · TAP TO ZOOM", systemImage: "photo.on.rectangle.angled")
                .font(.system(size: 11, weight: .bold, design: .rounded))
                .tracking(1.2)
                .foregroundColor(crimson)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 12) {
                    ForEach(images) { item in
                        if let u = URL(string: item.url) {
                            Button {
                                zoomedPhotoItem = item
                            } label: {
                                VStack(alignment: .leading, spacing: 6) {
                                    AsyncImage(url: u) { phase in
                                        switch phase {
                                        case .success(let img):
                                            img
                                                .resizable()
                                                .aspectRatio(contentMode: .fill)
                                                .frame(width: images.count == 1 ? 330 : 265, height: 176)
                                                .clipped()
                                        default:
                                            Rectangle()
                                                .fill(Color.white.opacity(0.06))
                                                .frame(width: images.count == 1 ? 330 : 265, height: 176)
                                                .overlay(ProgressView().tint(crimson))
                                        }
                                    }
                                    .clipShape(RoundedRectangle(cornerRadius: 14))

                                    if !item.caption.isEmpty {
                                        Text(item.caption)
                                            .font(.system(size: 11, weight: .medium))
                                            .foregroundColor(.white.opacity(0.72))
                                            .lineLimit(2)
                                            .frame(width: images.count == 1 ? 330 : 265, alignment: .leading)
                                    }
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        }
    }

    private var videoGallerySection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(
                videos.isEmpty ? "RELATED VIDEOS" : "RELATED VIDEOS (\(videos.count)) · PLAY IN APP",
                systemImage: "play.tv.fill"
            )
            .font(.system(size: 11, weight: .bold, design: .rounded))
            .tracking(1.2)
            .foregroundColor(crimson)

            if videos.isEmpty {
                HStack(spacing: 8) {
                    if isHydrating {
                        ProgressView().tint(crimson).scaleEffect(0.75)
                        Text("Fetching matching news & explainer videos...")
                            .font(.caption)
                            .foregroundColor(.white.opacity(0.65))
                    } else {
                        Image(systemName: "video.slash")
                            .foregroundColor(.white.opacity(0.4))
                        Text("No direct video broadcast attached to this bulletin.")
                            .font(.caption)
                            .foregroundColor(.white.opacity(0.55))
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.white.opacity(0.04))
                .clipShape(RoundedRectangle(cornerRadius: 14))
            } else {
                ForEach(videos) { vid in
                    VStack(alignment: .leading, spacing: 9) {
                        if playingVideoId == vid.videoId, let embedUrl = URL(string: vid.embedUrl + "?playsinline=1&autoplay=1&rel=0") {
                            YouTubeInlineWebPlayerView(embedUrl: embedUrl)
                                .frame(height: 205)
                                .clipShape(RoundedRectangle(cornerRadius: 14))
                        } else {
                            Button {
                                playingVideoId = vid.videoId
                            } label: {
                                ZStack {
                                    if let thumbUrl = URL(string: vid.thumbnailUrl) {
                                        AsyncImage(url: thumbUrl) { phase in
                                            if case .success(let image) = phase {
                                                image
                                                    .resizable()
                                                    .aspectRatio(contentMode: .fill)
                                                    .frame(height: 185)
                                                    .clipped()
                                            } else {
                                                Rectangle()
                                                    .fill(Color.white.opacity(0.07))
                                                    .frame(height: 185)
                                            }
                                        }
                                    } else {
                                        Rectangle()
                                            .fill(Color.white.opacity(0.07))
                                            .frame(height: 185)
                                    }

                                    LinearGradient(
                                        colors: [Color.black.opacity(0.15), Color.black.opacity(0.65)],
                                        startPoint: .top,
                                        endPoint: .bottom
                                    )

                                    HStack(spacing: 8) {
                                        Image(systemName: "play.fill")
                                            .font(.system(size: 16, weight: .bold))
                                            .foregroundColor(.white)
                                        Text("Play Video")
                                            .font(.system(size: 13, weight: .bold, design: .rounded))
                                            .foregroundColor(.white)
                                    }
                                    .padding(.horizontal, 16)
                                    .padding(.vertical, 10)
                                    .background(crimson)
                                    .clipShape(Capsule())
                                    .shadow(color: .black.opacity(0.45), radius: 10)
                                }
                                .frame(height: 185)
                                .clipShape(RoundedRectangle(cornerRadius: 14))
                            }
                            .buttonStyle(.plain)
                        }

                        VStack(alignment: .leading, spacing: 3) {
                            Text(vid.title)
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundColor(.white.opacity(0.96))
                                .fixedSize(horizontal: false, vertical: true)
                            HStack(spacing: 6) {
                                Text(vid.channel)
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundColor(crimson)
                                if !vid.summary.isEmpty {
                                    Text("· \(vid.summary)")
                                        .font(.system(size: 11))
                                        .foregroundColor(.white.opacity(0.55))
                                        .lineLimit(1)
                                }
                            }
                        }
                    }
                    .padding(12)
                    .background(Color.white.opacity(0.05))
                    .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.white.opacity(0.10), lineWidth: 0.8))
                    .clipShape(RoundedRectangle(cornerRadius: 16))
                }
            }
        }
    }

    private func hydrateFullStoryMedia() async {
        // Bug Fix: NEVER fetch external news or random YouTube videos for private Email / Windows Sync cards!
        let srcLower = activeSource.lowercased()
        let qLower = queryContext.lowercased()
        let isPrivateEmailOrDrop =
            srcLower.contains("mail") || srcLower.contains("gmail") || srcLower.contains("inbox") ||
            srcLower.contains("msi windows") || srcLower.contains("windows sync") ||
            qLower.contains("check_emails") || qLower.contains("email")
        if isPrivateEmailOrDrop {
            fullStoryText = activeSnippet.isEmpty ? activeTitle : activeSnippet
            images = []
            videos = []
            relatedArticles = []
            isHydrating = false
            return
        }

        isHydrating = true
        guard let detail = await LeoAPI.shared.fetchRichStoryDetail(
            title: activeTitle,
            source: activeSource,
            url: activeUrl,
            snippet: activeSnippet,
            query: queryContext
        ) else {
            isHydrating = false
            return
        }
        if !detail.fullText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            fullStoryText = detail.fullText
        }
        if let pts = detail.keyPoints, !pts.isEmpty {
            keyPoints = pts
        }
        if let imgs = detail.images, !imgs.isEmpty {
            var merged = imgs
            for existing in images where !merged.contains(where: { $0.url == existing.url }) {
                merged.append(existing)
            }
            images = merged
        }
        if let vids = detail.videos, !vids.isEmpty {
            videos = vids
        }
        if let rels = detail.relatedArticles, !rels.isEmpty {
            relatedArticles = rels
        }
        if let resolved = detail.resolvedUrl, !resolved.isEmpty {
            activeUrl = resolved
        }
        isHydrating = false
    }
}

struct YouTubeInlineWebPlayerView: UIViewRepresentable {
    let embedUrl: URL

    func makeUIView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.allowsInlineMediaPlayback = true
        cfg.mediaTypesRequiringUserActionForPlayback = []
        let webView = WKWebView(frame: .zero, configuration: cfg)
        webView.isOpaque = false
        webView.backgroundColor = .black
        webView.scrollView.isScrollEnabled = false
        var req = URLRequest(url: embedUrl)
        req.setValue("https://leo-private-vault.onrender.com", forHTTPHeaderField: "Referer")
        webView.load(req)
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

struct InAppArticleWebView: UIViewRepresentable {
    let url: URL

    func makeUIView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.allowsInlineMediaPlayback = true
        let webView = WKWebView(frame: .zero, configuration: cfg)
        webView.allowsBackForwardNavigationGestures = true
        webView.load(URLRequest(url: url))
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        if uiView.url != url {
            uiView.load(URLRequest(url: url))
        }
    }
}

/// Dedicated 60 FPS CoreAnimation Render-Server Standby Horizon Scanner (`v7.4.0`):
/// Drives both the breathing text opacity and sweeping crimson/white scanner bar natively on CoreAnimation's
/// GPU render thread with ZERO SwiftUI body re-evaluations per second!
private struct StandbyHorizonScannerView: View {
    @State private var scanActive = false
    @State private var textBreathing = false
    private let crimson = Color(red: 1.0, green: 0.12, blue: 0.18)

    var body: some View {
        VStack(spacing: 18) {
            Text("STANDBY MODE")
                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                .tracking(4.6)
                .foregroundColor(.white.opacity(textBreathing ? 0.85 : 0.36))

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.white.opacity(0.10))
                    .frame(width: 164, height: 2)
                Capsule()
                    .fill(
                        LinearGradient(
                            colors: [.clear, crimson, .white, crimson, .clear],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                    )
                    .frame(width: 64, height: 2)
                    .offset(x: scanActive ? 164 : -64)
            }
            .frame(width: 164, height: 4)
            .clipped()
            .drawingGroup(opaque: false)
        }
        .onAppear {
            withAnimation(.linear(duration: 2.2).repeatForever(autoreverses: false)) {
                scanActive = true
            }
            withAnimation(.easeInOut(duration: 2.6).repeatForever(autoreverses: true)) {
                textBreathing = true
            }
        }
    }
}
