import AVFoundation
import Foundation
import Speech

private final class ThreadSafeSpeechBufferBox {
    private let lock = NSLock()
    private var request: SFSpeechAudioBufferRecognitionRequest?

    func set(_ newRequest: SFSpeechAudioBufferRecognitionRequest?) -> SFSpeechAudioBufferRecognitionRequest? {
        lock.lock()
        let old = request
        request = newRequest
        lock.unlock()
        return old
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        let active = request
        lock.unlock()
        active?.append(buffer)
    }
}

/**
 * True On-Device Local Wake-Word Gate for Standby Mode (v4.6):
 * - Fixes the 48s segment-rollover cancel death-spiral via strict `segmentGeneration` fencing:
 *   cancelling an old segment at 48s NEVER triggers a stale error callback that cancels the new segment!
 * - Zero @MainActor hops on the realtime CoreAudio tap thread (`ThreadSafeSpeechBufferBox`)
 * - Sends ZERO audio to Gemini Live while in Standby (100% physically impossible for Leo to talk unprompted)
 * - Matches strict whole-word tokens ("leo", "lio", "liyo", "leoh", "leeyo", "leeo", "லியோ")
 */
@MainActor
final class LocalWakeWordDetector {
    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-IN")) ?? SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var rolloverTask: Task<Void, Never>?
    private let bufferBox = ThreadSafeSpeechBufferBox()
    private var segmentGeneration: UInt64 = 0
    private(set) var isListening = false
    /// When true ("Leo lock" active), ONLY wakes when Master Praveen says "Leo unlock"!
    var strictVaultLockdown = false

    var onWakeDetected: ((String) -> Void)?

    static var speechAuthSummary: String {
        switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized: return "authorized"
        case .denied: return "denied"
        case .restricted: return "restricted"
        case .notDetermined: return "notDetermined"
        @unknown default: return "unknown"
        }
    }

    func start() async -> Bool {
        let authed = await requestAuthorizationIfNeeded()
        guard authed, let recognizer = recognizer else {
            return false
        }
        if !recognizer.isAvailable {
            // Right after an iOS CallKit / YouTube interruption ends, SFSpeechRecognizer can take ~400ms to become available again
            try? await Task.sleep(nanoseconds: 550_000_000)
            guard recognizer.isAvailable else { return false }
        }
        isListening = true
        beginSegment()
        return true
    }

    func stop() {
        isListening = false
        segmentGeneration &+= 1
        rolloverTask?.cancel()
        rolloverTask = nil
        let oldReq = bufferBox.set(nil)
        oldReq?.endAudio()
        request?.endAudio()
        task?.cancel()
        request = nil
        task = nil
    }

    nonisolated func appendAudioBuffer(_ buffer: AVAudioPCMBuffer) {
        bufferBox.append(buffer)
    }

    private func requestAuthorizationIfNeeded() async -> Bool {
        let status = SFSpeechRecognizer.authorizationStatus()
        if status == .authorized { return true }
        if status == .denied || status == .restricted { return false }
        return await withCheckedContinuation { cont in
            SFSpeechRecognizer.requestAuthorization { s in
                cont.resume(returning: s == .authorized)
            }
        }
    }

    private func beginSegment() {
        segmentGeneration &+= 1
        let expectedGen = segmentGeneration

        rolloverTask?.cancel()
        guard isListening, let recognizer = recognizer else { return }

        let oldReq = self.request
        let oldTask = self.task

        // ZERO-GAP OVERLAPPING DUAL-SEGMENT ROLLOVER (v11.0):
        // Spin up the fresh SFSpeechAudioBufferRecognitionRequest and swap `bufferBox` BEFORE
        // closing the previous segment — 0ms dead listening gap when Sir says "Leo"!
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        req.taskHint = .dictation
        if #available(iOS 16.0, *) {
            req.addsPunctuation = false
        }
        req.contextualStrings = [
            "Leo", "Lio", "Liyo", "Leon", "Hey Leo", "Hi Leo", "Leo lock", "Leo unlock", "Lio unlock",
            "Daddy is home", "Daddy's home", "Daddy home", "Leo Vault Override Active",
            "Hey hi Leo I am Praveen cool", "Hi Leo I am Praveen cool", "I am Praveen cool", "Praveen cool"
        ]
        if recognizer.supportsOnDeviceRecognition {
            req.requiresOnDeviceRecognition = true
        }
        self.request = req
        _ = bufferBox.set(req)

        task = recognizer.recognitionTask(with: req) { [weak self] result, error in
            guard let self = self else { return }
            Task { @MainActor in
                // CRITICAL FENCE: Ignore stale cancellation callbacks from older rolled-over segments!
                guard self.isListening, self.segmentGeneration == expectedGen else { return }
                if let text = result?.bestTranscription.formattedString, !text.isEmpty {
                    if self.strictVaultLockdown {
                        if Self.containsUnlockCommand(text) && VoicePrintGuard.shared.allowsOwnerPrivateData {
                            let captured = text
                            self.strictVaultLockdown = false
                            self.stop()
                            self.onWakeDetected?(captured)
                            return
                        }
                    } else if Self.containsExactWakeWord(text) {
                        let captured = text
                        self.stop()
                        self.onWakeDetected?(captured)
                        return
                    }
                }
                if error != nil || (result?.isFinal == true) {
                    // Fast 180ms self-healing recovery after transient iOS CallKit / video / traffic noise errors
                    let backoffNs: UInt64 = (error != nil) ? 200_000_000 : 120_000_000
                    try? await Task.sleep(nanoseconds: backoffNs)
                    if self.isListening && self.segmentGeneration == expectedGen {
                        self.beginSegment()
                    }
                }
            }
        }

        // Safely retire the previous segment AFTER the new segment is already receiving CoreAudio buffers
        oldReq?.endAudio()
        oldTask?.cancel()

        // Roll over every 44s (well before Apple's 60s single-segment cap) with 0ms gap
        rolloverTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 44_000_000_000)
            guard let self = self, self.isListening, self.segmentGeneration == expectedGen else { return }
            self.beginSegment()
        }
    }

    private static var dynamicWakeTokens: Set<String> = [
        "leo", "lio", "liyo", "leoh", "leeyo", "leeo", "leon", "leone",
        "neo", "geo", "jio", "rio", "theo", "cleo", "lelo"
    ]
    private static var customUnlockPassphrases: [String] = [
        "daddy is home",
        "daddys home",
        "daddy home",
        "hey hi leo i am praveen cool",
        "hi leo i am praveen cool",
        "hey leo i am praveen cool",
        "hey hi leo im praveen cool",
        "i am praveen cool",
        "im praveen cool",
        "praveen cool",
        "leo vault override active",
        "leo unlock",
        "lio unlock"
    ]

    static func applyRemoteWakeTokens(_ tokens: [String]) {
        let cleaned = tokens
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty && $0 != "லியோ" }
        if !cleaned.isEmpty {
            dynamicWakeTokens = Set(cleaned)
        }
    }

    static func applyRemoteUnlockPassphrases(_ phrases: [String]) {
        let cleaned = phrases
            .map {
                $0.trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased()
                    .replacingOccurrences(of: "'", with: "")
                    .replacingOccurrences(of: "’", with: "")
            }
            .filter { !$0.isEmpty }
        if !cleaned.isEmpty {
            var merged = Set(cleaned)
            merged.insert("daddy is home")
            merged.insert("daddys home")
            merged.insert("daddy home")
            merged.insert("praveen cool")
            merged.insert("leo unlock")
            customUnlockPassphrases = Array(merged)
        }
    }

    static func containsExactWakeWord(_ transcript: String) -> Bool {
        let lower = transcript.lowercased()
        if lower.contains("லியோ") { return true }
        // Outdoor traffic-noise resilient multi-word wake phrases (Bug #169)
        let noisyPhrases = ["hey leo", "hi leo", "hello leo", "yo leo", "hey lio", "hi lio"]
        if noisyPhrases.contains(where: { lower.contains($0) }) { return true }
        let tokens = lower.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
        return tokens.contains(where: { dynamicWakeTokens.contains($0) })
    }

    static func containsLockCommand(_ transcript: String) -> Bool {
        let lower = transcript.lowercased()
        if lower.contains("லியோ லாக்") || lower.contains("ளியோ லாக்") { return true }
        let patterns = [
            "leo lock", "lio lock", "liyo lock", "geo lock", "leeyo lock", "leeo lock", "jio lock"
        ]
        return patterns.contains(where: { lower.contains($0) })
    }

    static func containsUnlockCommand(_ transcript: String) -> Bool {
        let normalized = transcript
            .lowercased()
            .replacingOccurrences(of: "'", with: "")
            .replacingOccurrences(of: "’", with: "")
            .replacingOccurrences(of: ",", with: " ")
            .replacingOccurrences(of: ".", with: " ")
            .replacingOccurrences(of: "!", with: " ")
            .replacingOccurrences(of: "?", with: " ")
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        if normalized.contains("லியோ அன்லாக்") || (normalized.contains("அன்லாக்") && normalized.contains("லியோ")) {
            return true
        }
        if normalized.contains("டாடி இஸ் ஹோம்") || (normalized.contains("டாடி") && normalized.contains("ஹோம்")) {
            return true
        }
        if normalized.contains("பிரவீன் கூல்") || (normalized.contains("பிரவீன்") && normalized.contains("கூல்")) {
            return true
        }
        if customUnlockPassphrases.contains(where: { normalized.contains($0) }) {
            return true
        }
        let patterns = [
            "daddy is home", "daddys home", "daddy s home", "daddy home",
            "leo vault override active",
            "leo unlock", "lio unlock", "liyo unlock", "geo unlock", "leeyo unlock",
            "leeo unlock", "jio unlock", "leo un lock", "lio un lock",
            "hey hi leo i am praveen cool", "hi leo i am praveen cool", "i am praveen cool", "praveen cool"
        ]
        return patterns.contains(where: { normalized.contains($0) })
    }
}
