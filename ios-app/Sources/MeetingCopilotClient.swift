import AVFoundation
import Foundation
import Speech

struct MeetingAnswerItem: Identifiable {
    let id = UUID()
    let timestamp: String
    let questionSnippet: String
    let answer: String
}

enum MeetingCopilotState: String {
    case idle = "Ready"
    case listening = "Listening (Silent)"
    case answering = "Generating..."
}

/**
 * Parakeet AI-style 2-Stage Silent Interview / Meeting Copilot:
 * - Stage 1: Native Apple SFSpeechRecognizer (on-device, millisecond live transcript,
 *   100% physically silent — never opens speaker playback, auto-rolls every 50s for 2+ hr calls!)
 * - Stage 2: Fast SSE streaming via /api/meeting/stream (gemini-3-flash-preview) — bursts the
 *   ENTIRE crisp 3-5 sentence ready-to-speak answer on screen in ~1.5 seconds total!
 */
@MainActor
final class MeetingCopilotClient: ObservableObject {
    @Published var state: MeetingCopilotState = .idle
    @Published var liveAnswer: String = ""
    @Published var liveHeard: String = ""
    @Published var history: [MeetingAnswerItem] = []
    @Published var elapsedSeconds: Int = 0
    @Published var statusNote: String = ""
    @Published var lastSummary: String = ""
    @Published var autoDetectQuestions: Bool = true

    private let audioEngine = AVAudioEngine()
    private var speechRecognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?

    private var intentionalStop = false
    private var currentUtterance = ""
    private var lastAnsweredUtterance = ""
    private var rollingTranscript = ""
    private var historySummary = ""
    private var isGenerating = false

    private var pauseDetectTask: Task<Void, Never>?
    private var rolloverTask: Task<Void, Never>?
    private var timerTask: Task<Void, Never>?
    private var activeStreamTask: Task<Void, Never>?

    var elapsedFormatted: String {
        let h = elapsedSeconds / 3600
        let m = (elapsedSeconds % 3600) / 60
        let s = elapsedSeconds % 60
        return h > 0
            ? String(format: "%02d:%02d:%02d", h, m, s)
            : String(format: "%02d:%02d", m, s)
    }

    func start() {
        guard state == .idle else { return }
        intentionalStop = false
        statusNote = ""
        liveAnswer = ""
        liveHeard = ""
        lastSummary = ""
        currentUtterance = ""
        lastAnsweredUtterance = ""
        rollingTranscript = ""
        historySummary = ""
        elapsedSeconds = 0

        Task {
            let authorized = await requestSpeechPermission()
            guard authorized else {
                statusNote = "Enable Speech Recognition in iPhone Settings → Leo"
                return
            }
            do {
                try startAudioCapture()
                startRecognitionSegment()
                state = .listening
                startElapsedTimer()
            } catch {
                statusNote = error.localizedDescription
                stop()
            }
        }
    }

    func stop() {
        intentionalStop = true
        pauseDetectTask?.cancel()
        rolloverTask?.cancel()
        timerTask?.cancel()
        activeStreamTask?.cancel()
        stopRecognitionSegment()
        if audioEngine.isRunning {
            audioEngine.inputNode.removeTap(onBus: 0)
            audioEngine.stop()
        }
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        isGenerating = false
        state = .idle
    }

    func clearScreen() {
        liveAnswer = ""
        liveHeard = ""
        currentUtterance = ""
    }

    func endAndSummarize() async {
        let transcriptCopy = rollingTranscript
        stop()
        if !transcriptCopy.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            statusNote = "Saving meeting summary..."
            let sum = await LeoAPI.shared.summarizeMeeting(transcript: transcriptCopy, saveToMemory: true)
            lastSummary = sum
            statusNote = sum.isEmpty ? "" : "Saved summary to Long-Term Memory"
        }
    }

    func triggerAnswerNow() {
        let q = currentUtterance.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallback = String(rollingTranscript.suffix(400)).trimmingCharacters(in: .whitespacesAndNewlines)
        let target = q.count >= 8 ? q : fallback
        guard !target.isEmpty else {
            statusNote = "Listening for a question..."
            return
        }
        generateAnswer(for: target)
    }

    private func requestSpeechPermission() async -> Bool {
        await withCheckedContinuation { cont in
            SFSpeechRecognizer.requestAuthorization { status in
                cont.resume(returning: status == .authorized)
            }
        }
    }

    private func startAudioCapture() throws {
        // Record-only session: 100% PHYSICALLY SILENT (never routes to speaker!)
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.record, mode: .measurement, options: [.duckOthers])
        try session.setActive(true, options: .notifyOthersOnDeactivation)

        let inputNode = audioEngine.inputNode
        let format = inputNode.outputFormat(forBus: 0)
        inputNode.removeTap(onBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            self?.recognitionRequest?.append(buffer)
        }
        audioEngine.prepare()
        try audioEngine.start()
    }

    private func startRecognitionSegment() {
        stopRecognitionSegment()
        guard !intentionalStop else { return }

        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        req.addsPunctuation = true
        self.recognitionRequest = req

        guard let recognizer = speechRecognizer, recognizer.isAvailable else {
            statusNote = "Speech recognizer unavailable"
            return
        }

        recognitionTask = recognizer.recognitionTask(with: req) { [weak self] result, error in
            guard let self = self else { return }
            Task { @MainActor in
                if let result = result {
                    let text = result.bestTranscription.formattedString
                    self.handleLiveTranscript(text)
                }
                if error != nil || (result?.isFinal == true) {
                    if !self.intentionalStop {
                        self.commitSegmentToRolling()
                        try? await Task.sleep(nanoseconds: 150_000_000)
                        if !self.intentionalStop {
                            self.startRecognitionSegment()
                        }
                    }
                }
            }
        }

        // Apple limits single SFSpeechRecognitionTask to ~60s -> seamlessly roll over at 50s for 2+ hour calls!
        rolloverTask?.cancel()
        rolloverTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 50_000_000_000)
            guard let self = self, !self.intentionalStop else { return }
            self.commitSegmentToRolling()
            self.startRecognitionSegment()
        }
    }

    private func stopRecognitionSegment() {
        rolloverTask?.cancel()
        recognitionRequest?.endAudio()
        recognitionTask?.cancel()
        recognitionRequest = nil
        recognitionTask = nil
    }

    private func commitSegmentToRolling() {
        let trimmed = currentUtterance.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            rollingTranscript = String((rollingTranscript + "\n" + trimmed).suffix(16_000))
            currentUtterance = ""
        }
    }

    private func handleLiveTranscript(_ text: String) {
        currentUtterance = text
        liveHeard = String(text.suffix(220))

        guard autoDetectQuestions else { return }
        pauseDetectTask?.cancel()
        pauseDetectTask = Task { [weak self] in
            // 1.15s natural pause after interviewer finishes speaking -> instant Parakeet answer!
            try? await Task.sleep(nanoseconds: 1_150_000_000)
            guard let self = self, !self.intentionalStop, !self.isGenerating else { return }
            let candidate = self.currentUtterance.trimmingCharacters(in: .whitespacesAndNewlines)
            guard candidate != self.lastAnsweredUtterance, self.looksLikeQuestionOrPrompt(candidate) else { return }
            self.generateAnswer(for: candidate)
        }
    }

    private func looksLikeQuestionOrPrompt(_ text: String) -> Bool {
        let lower = text.lowercased()
        if text.count < 16 { return false }
        if lower.contains("?") { return true }
        let cues = [
            "what ", "how ", "why ", "when ", "where ", "which ", "who ",
            "can you", "could you", "would you", "tell me", "walk me",
            "explain", "describe", "difference between", "experience with",
            "have you", "do you", "did you", "talk about", "example of",
            "challenge", "architecture", "optimize", "design "
        ]
        if cues.contains(where: { lower.contains($0) }) { return true }
        return text.count >= 65
    }

    private func generateAnswer(for question: String) {
        activeStreamTask?.cancel()
        lastAnsweredUtterance = question
        isGenerating = true
        state = .answering
        statusNote = ""
        liveAnswer = ""

        // Capture latest transcript context
        let combinedRecent = "\(rollingTranscript)\n\(question)"
        let recent = String(combinedRecent.suffix(2000))
        let summarySnap = historySummary

        activeStreamTask = Task<Void, Never> { @MainActor [weak self] in
            guard let self = self else { return }
            do {
                let full = try await LeoAPI.shared.streamMeetingAnswer(
                    question: question,
                    recentTranscript: recent,
                    historySummary: summarySnap
                ) { [weak self] delta in
                    self?.liveAnswer += delta
                }

                guard !Task.isCancelled else { return }
                if !full.isEmpty {
                    let df = DateFormatter()
                    df.dateFormat = "h:mm a"
                    let item = MeetingAnswerItem(
                        timestamp: df.string(from: Date()),
                        questionSnippet: String(question.suffix(120)),
                        answer: full
                    )
                    self.history.insert(item, at: 0)
                    if self.history.count > 40 { self.history.removeLast() }
                    let updatedTranscript = "\(self.rollingTranscript)\nQ: \(question)\nA: \(full)\n"
                    self.rollingTranscript = String(updatedTranscript.suffix(16_000))
                    // Reset segment so next question starts clean
                    self.currentUtterance = ""
                    self.startRecognitionSegment()
                }
            } catch {
                if !Task.isCancelled {
                    self.statusNote = "Stream error: \(error.localizedDescription)"
                }
            }
            self.isGenerating = false
            if !self.intentionalStop {
                self.state = .listening
            }
        }
    }

    private func startElapsedTimer() {
        timerTask?.cancel()
        timerTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self = self, !self.intentionalStop else { break }
                self.elapsedSeconds += 1
                // Every 20 minutes, refresh compact rolling summary in background
                if self.elapsedSeconds > 0 && self.elapsedSeconds % 1200 == 0 && !self.rollingTranscript.isEmpty {
                    let snap = self.rollingTranscript
                    let sum = await LeoAPI.shared.summarizeMeeting(transcript: snap, saveToMemory: false)
                    if !sum.isEmpty { self.historySummary = sum }
                }
            }
        }
    }
}
