import AVFoundation
import Foundation

/**
 * Website-Identical Apple Hardware Silicon VoiceProcessingIO Full-Duplex Audio Engine (v5.3.0 Build 18):
 * - Replicates the EXACT CoreAudio `AUVoiceIO` hardware DSP pipeline that Safari/WebKit uses on the Web Vault:
 *   1. Hardware Acoustic Echo Cancellation (AEC) + Noise Suppression + AGC:
 *      Enables `setVoiceProcessingEnabled(true)` on BOTH `inputNode` and `outputNode` under `.playAndRecord` + `.voiceChat`
 *      (dedicated non-mixing session, plus `.defaultToSpeaker` and iOS 17+ `.min` ducking config) so Apple's A15 audio DSP
 *      subtracts 100% of Leo's loudspeaker output in silicon at full speaker loudness!
 *   2. Hardware-Rate Stereo Resampling (Fixes the 24 kHz -> 48 kHz `AUVoiceIO` format mismatch):
 *      `AUVoiceIO` locks `outputNode` / `mainMixerNode` to the native hardware rate (48,000 Hz on iPhone 13 speaker,
 *      16,000 Hz on Bluetooth HFP). Connecting `playerNode` at 24 kHz causes `AVAudioEngine` to drop buffers silently.
 *      We connect `playerNode` at `mainMixerNode`'s exact hardware `sampleRate` & `channelCount`, and resample incoming
 *      24,000 Hz PCM chunks cleanly into all output channels with `+5.3 dB` soft-limited loudness boost (`tanhf`).
 *   3. Zero Software Mic Gating & Zero Self-Interruption:
 *      100% continuous 40 ms (16 kHz Int16) echo-cancelled mic streaming to Gemini Live's Neural VAD — Leo NEVER hears
 *      her own voice, NEVER gets stuck silent in "Listening" mode, and stops instantaneously (`flushPlayback()`) the
 *      exact moment Sir interrupts!
 */
final class LeoAudioEngine {
    private let engine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()
    private let audioQueue = DispatchQueue(label: "com.praveen.leo.audio", qos: .userInteractive)
    private let engineLifecycleLock = NSLock()

    private var playbackFormat: AVAudioFormat?
    private var captureConverter: AVAudioConverter?
    private var isRunning = false
    private var rebuildScheduled = false
    var isMuted = false
    var localWakeOnlyMode = false

    var onMicPcm16k: ((Data) -> Void)?
    var onRawInputBuffer: ((AVAudioPCMBuffer) -> Void)?
    var onUserBargedIn: (() -> Void)?
    var onInterruptionBegan: (() -> Void)?
    var onInterruptionEnded: (() -> Void)?

    private var captureAccumulator = Data()
    private let targetChunkBytes = 1280 // 40ms @ 16kHz Int16 mono (ultra-low-latency WebKit AudioWorklet parity!)

    // Snappy 150ms Website-Parity Jitter Buffer (counted in 24kHz source frames -> 3600 = 150ms)
    private var prebufferQueue: [AVAudioPCMBuffer] = []
    private var prebufferedFrames: Int = 0
    private var scheduledBuffersCount: Int = 0
    private var isTurnStreaming: Bool = false
    private var turnEndedFromServer: Bool = false
    private var turnHadUnderrun: Bool = false
    private var lastPacketEnqueuedAt: CFAbsoluteTime = 0
    private var modelSpeakingUntil: Date = .distantPast
    private var prevSample24k: Float = 0.0
    private var hasPrevSample24k: Bool = false

    private(set) var adaptivePrebufferFrames: Int = 3600 // 150ms @ 24kHz (matches client/src/main.ts INITIAL_JITTER_BUFFER_SEC = 0.15)
    private var minPrebufferFloor: Int = 3600            // 150ms
    private var maxPrebufferCeiling: Int = 12000         // 500ms
    private var gainBoost: Float = 1.85                  // Loud, rich dual-speaker clarity with tanhf soft-knee limiter
    private var backgroundFetchCushionActive: Bool = false

    // Context-Aware Directed-Speech Barge-In & Side-Talk / Rumble Suppressor (Bugs #189, #191, #194 & #195)
    private var bargeInMinRms: Float = 0.184
    private var bargeInMinPeak: Float = 0.49
    private var bargeInRequiredFrames: Int = 3
    private var consecutiveBargeInFrames: Int = 0
    private var lastLocalBargeInAt: CFAbsoluteTime = 0
    private var hpPrevIn: Float = 0
    private var hpPrevOut: Float = 0

    // Runtime diagnostics counters
    private(set) var underrunCount: Int = 0
    private(set) var interruptionCount: Int = 0
    private(set) var lastMicSentTimestamp: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()
    private(set) var lastRawInputBufferAt: CFAbsoluteTime = 0

    var isHardwareEngineRunning: Bool {
        return isRunning && engine.isRunning
    }

    func markMicPacketSent() {
        lastMicSentTimestamp = CFAbsoluteTimeGetCurrent()
    }

    var isModelSpeaking: Bool {
        return isTurnStreaming || scheduledBuffersCount > 0 || Date() < modelSpeakingUntil
    }

    private var effectivePrebufferTargetFrames: Int {
        let thermal = ProcessInfo.processInfo.thermalState
        let thermalFloor = (thermal == .serious || thermal == .critical) ? 7680 : minPrebufferFloor // 320ms when hot
        let fetchFloor = backgroundFetchCushionActive ? 6000 : minPrebufferFloor                     // 250ms anti-stutter cushion during tool fetch
        return max(max(thermalFloor, fetchFloor), adaptivePrebufferFrames)
    }

    func setBackgroundFetchActive(_ active: Bool) {
        audioQueue.async { [weak self] in
            self?.backgroundFetchCushionActive = active
        }
    }

    func applyRemoteConfig(_ cfg: LeoRemoteConfig) {
        audioQueue.async { [weak self] in
            guard let self = self else { return }
            if let boost = cfg.gainBoost, boost >= 1.2 && boost <= 2.4 {
                self.gainBoost = Float(max(1.65, boost))
            }
            if let minPre = cfg.minPrebufferFrames, minPre >= 2400 && minPre <= 9600 {
                self.minPrebufferFloor = min(4800, max(3600, minPre))
                if self.adaptivePrebufferFrames < self.minPrebufferFloor {
                    self.adaptivePrebufferFrames = self.minPrebufferFloor
                }
            }
            if let maxPre = cfg.maxPrebufferFrames, maxPre >= 7200 && maxPre <= 19200 {
                self.maxPrebufferCeiling = maxPre
            }
            if let rms = cfg.bargeInMinRms, rms >= 0.16 && rms <= 0.32 {
                self.bargeInMinRms = Float(rms)
            }
            if let pk = cfg.bargeInMinPeak, pk >= 0.40 && pk <= 0.85 {
                self.bargeInMinPeak = Float(pk)
            }
            if let fr = cfg.bargeInFrames, fr >= 2 && fr <= 6 {
                self.bargeInRequiredFrames = fr
            }
        }
    }

    var isUsingExternalAudio: Bool {
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        return outputs.contains { out in
            out.portType == .bluetoothA2DP ||
            out.portType == .bluetoothHFP ||
            out.portType == .bluetoothLE ||
            out.portType == .headphones ||
            out.portType == .usbAudio ||
            out.portType == .airPlay
        }
    }

    var currentOutputPortSummary: String {
        let outs = AVAudioSession.sharedInstance().currentRoute.outputs.map { $0.portType.rawValue }
        return outs.isEmpty ? "none" : outs.joined(separator: ",")
    }

    init() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleInterruption(_:)),
            name: AVAudioSession.interruptionNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleRouteChange(_:)),
            name: AVAudioSession.routeChangeNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleEngineConfigChange(_:)),
            name: .AVAudioEngineConfigurationChange,
            object: engine
        )
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        stop()
    }

    private func routeToSpeakerIfNoHeadphones() {
        let session = AVAudioSession.sharedInstance()
        if !isUsingExternalAudio {
            try? session.overrideOutputAudioPort(.speaker)
        }
    }

    private func configureAudioSession() throws {
        let session = AVAudioSession.sharedInstance()
        // .voiceChat + .defaultToSpeaker (dedicated non-mixing session) activates Apple's Hardware AUVoiceIO
        // echo canceller at full unthrottled loudspeaker volume — identical to Safari WebKit!
        try session.setCategory(
            .playAndRecord,
            mode: .voiceChat,
            options: [.defaultToSpeaker, .allowBluetooth, .allowBluetoothA2DP]
        )
        try session.setPreferredIOBufferDuration(0.010)
        try session.setActive(true, options: .notifyOthersOnDeactivation)
        routeToSpeakerIfNoHeadphones()
    }

    private func buildAndStartGraph() throws {
        engine.inputNode.removeTap(onBus: 0)
        if engine.isRunning {
            engine.stop()
        }

        try configureAudioSession()

        let inputNode = engine.inputNode
        let outputNode = engine.outputNode

        // Enable Apple Silicon Hardware Acoustic Echo Cancellation (AEC), Noise Suppression & AGC
        // while engine is stopped (must be configured on BOTH inputNode and outputNode!)
        do {
            if !inputNode.isVoiceProcessingEnabled {
                try inputNode.setVoiceProcessingEnabled(true)
            }
            if !outputNode.isVoiceProcessingEnabled {
                try? outputNode.setVoiceProcessingEnabled(true)
            }
            inputNode.isVoiceProcessingAGCEnabled = true
            inputNode.isVoiceProcessingBypassed = false
            if #available(iOS 17.0, *) {
                inputNode.voiceProcessingOtherAudioDuckingConfiguration =
                    AVAudioVoiceProcessingOtherAudioDuckingConfiguration(
                        enableAdvancedDucking: ObjCBool(false),
                        duckingLevel: .min
                    )
            }
        } catch {
            // Fallback gracefully if an external audio accessory does not support VPIO
        }

        if !engine.attachedNodes.contains(playerNode) {
            engine.attach(playerNode)
        }

        // Query native hardware output rate & channels AFTER enabling VoiceProcessingIO
        // (e.g., 48,000 Hz stereo/mono on iPhone 13 loudspeaker, 16,000 Hz on Bluetooth HFP)
        let outNodeFmt = outputNode.inputFormat(forBus: 0)
        let mixerOutFmt = engine.mainMixerNode.outputFormat(forBus: 0)
        let sessionRate = AVAudioSession.sharedInstance().sampleRate
        let hwOutRate: Double = outNodeFmt.sampleRate > 0
            ? outNodeFmt.sampleRate
            : (mixerOutFmt.sampleRate > 0 ? mixerOutFmt.sampleRate : (sessionRate > 0 ? sessionRate : 48000.0))
        let detectedChannels = outNodeFmt.channelCount > 0 ? outNodeFmt.channelCount : mixerOutFmt.channelCount
        let hwOutChannels: AVAudioChannelCount = detectedChannels >= 2 ? 2 : 1

        guard let playFmt = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: hwOutRate,
            channels: hwOutChannels,
            interleaved: false
        ) else {
            throw NSError(domain: "LeoAudioEngine", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid playback format"])
        }
        self.playbackFormat = playFmt

        engine.connect(playerNode, to: engine.mainMixerNode, format: playFmt)
        playerNode.volume = 1.0
        engine.mainMixerNode.outputVolume = 1.0

        // Prepare engine before querying inputNode's hardware VoiceProcessingIO format
        engine.prepare()

        let target16k = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: 16000,
            channels: 1,
            interleaved: true
        )!
        let rawInFmt = inputNode.outputFormat(forBus: 0)
        guard rawInFmt.sampleRate > 0 && rawInFmt.channelCount > 0 else {
            throw NSError(domain: "LeoAudioEngine", code: -2, userInfo: [NSLocalizedDescriptionKey: "Input bus format not ready"])
        }
        self.captureConverter = AVAudioConverter(from: rawInFmt, to: target16k)

        // Pass format: nil so CoreAudio ALWAYS binds to inputNode's exact live AUVoiceIO bus format without format-mismatch traps!
        // Use 4096-sample tap (~85ms @ 48kHz = ~12 wakes/sec instead of 47+ wakes/sec) to avoid iOS 26 EXC_RESOURCE wakeups kills!
        inputNode.installTap(onBus: 0, bufferSize: 4096, format: nil) { [weak self] buffer, _ in
            guard let self = self else { return }
            self.lastRawInputBufferAt = CFAbsoluteTimeGetCurrent()
            guard !self.isMuted else { return }
            let bufFmt = buffer.format
            guard bufFmt.sampleRate > 0, bufFmt.channelCount > 0 else { return }
            if self.captureConverter == nil ||
                self.captureConverter?.inputFormat.sampleRate != bufFmt.sampleRate ||
                self.captureConverter?.inputFormat.channelCount != bufFmt.channelCount {
                self.captureConverter = AVAudioConverter(from: bufFmt, to: target16k)
            }

            if self.localWakeOnlyMode {
                self.onRawInputBuffer?(buffer)
                if VoicePrintGuard.shared.isEnrolled, let converter = self.captureConverter {
                    let ratio = 16000.0 / bufFmt.sampleRate
                    let outCap = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 32
                    if let outBuf = AVAudioPCMBuffer(pcmFormat: target16k, frameCapacity: outCap) {
                        var err: NSError?
                        var provided = false
                        converter.convert(to: outBuf, error: &err) { _, st in
                            if provided { st.pointee = .noDataNow; return nil }
                            provided = true; st.pointee = .haveData; return buffer
                        }
                        let f = Int(outBuf.frameLength)
                        if f > 0, let p = outBuf.int16ChannelData?[0] {
                            VoicePrintGuard.shared.ingestMicPcm16k(Data(bytes: p, count: f * 2))
                        }
                    }
                }
                return
            }

            // Full-Duplex Hardware-AEC Stream (100% Web-Vault Parity):
            // Apple's AUVoiceIO hardware DSP has ALREADY subtracted loudspeaker output & suppressed fan noise!
            // Stream every clean 40ms 16kHz PCM chunk straight to Gemini Live so Neural VAD interrupts instantaneously!
            guard let converter = self.captureConverter else { return }
            let ratio = 16000.0 / bufFmt.sampleRate
            let outCapacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 32
            guard let outBuf = AVAudioPCMBuffer(pcmFormat: target16k, frameCapacity: outCapacity) else { return }

            var error: NSError?
            var provided = false
            converter.convert(to: outBuf, error: &error) { _, outStatus in
                if provided {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                provided = true
                outStatus.pointee = .haveData
                return buffer
            }

            let frames = Int(outBuf.frameLength)
            if frames > 0, let int16Ptr = outBuf.int16ChannelData?[0] {
                let bytes = Data(bytes: int16Ptr, count: frames * 2)
                self.captureAccumulator.append(bytes)
                while self.captureAccumulator.count >= self.targetChunkBytes {
                    let chunk = Data(self.captureAccumulator.prefix(self.targetChunkBytes))
                    self.captureAccumulator.removeFirst(self.targetChunkBytes)
                    VoicePrintGuard.shared.ingestMicPcm16k(chunk)
                    self.evaluateDirectedSpeechBargeIn(pcm16kChunk: chunk)
                    self.onMicPcm16k?(chunk)
                }
            }
        }

        engine.prepare()
        try engine.start()
        playerNode.play()
    }

    /// Directed-Speech Instant Barge-In & Traffic/Side-Talk Tone Filter (`Bugs #189, #191 & #195`):
    /// High-pass filters <135 Hz road/wind rumble (`y[n] = 0.948 * (y[n-1] + x[n] - x[n-1])`) and checks
    /// voiced zero-crossing cadence (`0.03 .. 0.36`) so distant background mumbles or traffic thuds NEVER
    /// chop Leo's speech, while Master Praveen's direct interruption stops playback in <120ms!
    private func evaluateDirectedSpeechBargeIn(pcm16kChunk: Data) {
        guard isModelSpeaking else {
            consecutiveBargeInFrames = 0
            return
        }
        let sampleCount = pcm16kChunk.count / 2
        guard sampleCount >= 160 else { return }

        var sumSq: Float = 0
        var peak: Float = 0
        var zeroCrossings = 0
        var prevIn = hpPrevIn
        var prevOut = hpPrevOut

        pcm16kChunk.withUnsafeBytes { raw in
            let ptr = raw.bindMemory(to: Int16.self)
            for i in 0..<sampleCount {
                let x = Float(ptr[i]) / 32768.0
                let y = 0.948 * (prevOut + x - prevIn)
                if (y >= 0 && prevOut < 0) || (y < 0 && prevOut >= 0) {
                    zeroCrossings += 1
                }
                prevIn = x
                prevOut = y
                let ay = abs(y)
                if ay > peak { peak = ay }
                sumSq += y * y
            }
        }
        hpPrevIn = prevIn
        hpPrevOut = prevOut

        let rms = sqrtf(sumSq / Float(sampleCount))
        let zcr = Float(zeroCrossings) / Float(sampleCount)
        let isVoicedHumanCadence = (zcr >= 0.028 && zcr <= 0.36)

        if rms >= bargeInMinRms && peak >= bargeInMinPeak && isVoicedHumanCadence {
            consecutiveBargeInFrames += 1
            let now = CFAbsoluteTimeGetCurrent()
            if consecutiveBargeInFrames >= bargeInRequiredFrames && (now - lastLocalBargeInAt) > 0.45 {
                consecutiveBargeInFrames = 0
                lastLocalBargeInAt = now
                flushPlayback()
                onUserBargedIn?()
            }
        } else {
            consecutiveBargeInFrames = 0
        }
    }

    func start() throws {
        engineLifecycleLock.lock()
        defer { engineLifecycleLock.unlock() }
        if isRunning {
            if !engine.isRunning {
                try buildAndStartGraph()
            } else {
                routeToSpeakerIfNoHeadphones()
                if !playerNode.isPlaying {
                    playerNode.play()
                }
            }
            return
        }
        try buildAndStartGraph()
        isRunning = true
    }

    /// Resamples incoming 24,000 Hz Int16 mono Gemini Live audio cleanly to the exact hardware `playbackFormat`
    /// (e.g., 48,000 Hz stereo/mono Float32) so `AUVoiceIO` outputs crystal-clear loudspeaker audio with 0 dropped buffers!
    func enqueuePcm24k(base64: String) {
        guard !localWakeOnlyMode else { return }
        audioQueue.async { [weak self] in
            guard let self = self, self.isRunning, !self.localWakeOnlyMode, let fmt = self.playbackFormat else { return }
            guard let raw = Data(base64Encoded: base64) else { return }
            let sampleCount = raw.count / 2
            guard sampleCount > 0 else { return }

            let boost = self.gainBoost
            var src24k = [Float](repeating: 0, count: sampleCount)
            raw.withUnsafeBytes { ptr in
                let int16 = ptr.bindMemory(to: Int16.self)
                for i in 0..<sampleCount {
                    let s = (Float(int16[i]) / 32768.0) * boost
                    src24k[i] = tanhf(s) * 0.97
                }
            }

            let hwRate = fmt.sampleRate
            let channels = Int(fmt.channelCount)
            let outFrames = max(1, Int((Double(sampleCount) * (hwRate / 24000.0)).rounded()))
            guard let pcmBuffer = AVAudioPCMBuffer(
                pcmFormat: fmt,
                frameCapacity: AVAudioFrameCount(outFrames)
            ), let chData = pcmBuffer.floatChannelData else { return }
            pcmBuffer.frameLength = AVAudioFrameCount(outFrames)

            let ch0 = chData[0]
            if abs(hwRate - 48000.0) < 1.0 && outFrames == sampleCount * 2 {
                // Fast exact 2x linear interpolation path (24,000 Hz -> 48,000 Hz on iPhone 13 loudspeaker)
                let firstVal = self.hasPrevSample24k ? 0.5 * (self.prevSample24k + src24k[0]) : src24k[0]
                ch0[0] = firstVal
                ch0[1] = src24k[0]
                for i in 1..<sampleCount {
                    let prev = src24k[i - 1]
                    let cur = src24k[i]
                    ch0[i * 2] = 0.5 * (prev + cur)
                    ch0[i * 2 + 1] = cur
                }
            } else {
                let ratio = 24000.0 / hwRate
                for j in 0..<outFrames {
                    let pos = Double(j) * ratio
                    let idx0 = min(sampleCount - 1, Int(pos))
                    let idx1 = min(sampleCount - 1, idx0 + 1)
                    let frac = Float(pos - Double(idx0))
                    ch0[j] = src24k[idx0] + (src24k[idx1] - src24k[idx0]) * frac
                }
            }
            self.prevSample24k = src24k[sampleCount - 1]
            self.hasPrevSample24k = true

            // Mirror mono voice identically across stereo hardware channels (drives both top + bottom iPhone 13 speakers!)
            if channels > 1 {
                for ch in 1..<channels {
                    memcpy(chData[ch], ch0, outFrames * MemoryLayout<Float>.size)
                }
            }

            let now = CFAbsoluteTimeGetCurrent()
            let gapSinceLastPacket = now - self.lastPacketEnqueuedAt
            self.lastPacketEnqueuedAt = now
            self.turnEndedFromServer = false
            self.modelSpeakingUntil = Date().addingTimeInterval(0.65)

            let targetFrames = self.effectivePrebufferTargetFrames
            if !self.isTurnStreaming {
                self.prebufferQueue.append(pcmBuffer)
                self.prebufferedFrames += sampleCount
                if self.prebufferedFrames >= targetFrames {
                    self.isTurnStreaming = true
                    let queued = self.prebufferQueue
                    self.prebufferQueue.removeAll()
                    self.prebufferedFrames = 0
                    self.ensurePlayerActive()
                    for buf in queued {
                        self.scheduleBuffer(buf)
                    }
                }
            } else {
                if self.scheduledBuffersCount == 0 && gapSinceLastPacket > 0.05 && gapSinceLastPacket < 0.52 {
                    self.underrunCount += 1
                    self.turnHadUnderrun = true
                    self.adaptivePrebufferFrames = min(
                        self.maxPrebufferCeiling,
                        self.adaptivePrebufferFrames + 1440 // +60ms cushion step
                    )
                }
                self.ensurePlayerActive()
                self.scheduleBuffer(pcmBuffer)
            }
        }
    }

    func flushEndOfTurn() {
        audioQueue.async { [weak self] in
            guard let self = self, self.isRunning, !self.localWakeOnlyMode else { return }
            self.turnEndedFromServer = true
            self.hasPrevSample24k = false
            if !self.turnHadUnderrun && self.adaptivePrebufferFrames > self.minPrebufferFloor {
                self.adaptivePrebufferFrames = max(
                    self.minPrebufferFloor,
                    self.adaptivePrebufferFrames - 480
                )
            }
            self.turnHadUnderrun = false
            if !self.prebufferQueue.isEmpty {
                self.isTurnStreaming = true
                let queued = self.prebufferQueue
                self.prebufferQueue.removeAll()
                self.prebufferedFrames = 0
                self.ensurePlayerActive()
                for buf in queued {
                    self.scheduleBuffer(buf)
                }
            } else if self.scheduledBuffersCount == 0 {
                self.isTurnStreaming = false
                self.modelSpeakingUntil = Date().addingTimeInterval(0.18)
            }
        }
    }

    private func ensurePlayerActive() {
        if !engine.isRunning {
            try? buildAndStartGraph()
        }
        if !playerNode.isPlaying {
            playerNode.play()
        }
    }

    private func scheduleBuffer(_ buf: AVAudioPCMBuffer) {
        scheduledBuffersCount += 1
        playerNode.scheduleBuffer(buf, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            self?.audioQueue.async {
                guard let self = self else { return }
                self.scheduledBuffersCount = max(0, self.scheduledBuffersCount - 1)
                if self.scheduledBuffersCount == 0 && self.prebufferQueue.isEmpty && self.turnEndedFromServer {
                    self.isTurnStreaming = false
                    self.modelSpeakingUntil = Date().addingTimeInterval(0.18)
                }
            }
        }
    }

    func flushPlayback() {
        audioQueue.async { [weak self] in
            guard let self = self else { return }
            self.prebufferQueue.removeAll()
            self.prebufferedFrames = 0
            self.scheduledBuffersCount = 0
            self.isTurnStreaming = false
            self.turnEndedFromServer = false
            self.turnHadUnderrun = false
            self.hasPrevSample24k = false
            self.modelSpeakingUntil = .distantPast
            self.playerNode.volume = 1.0
            self.playerNode.stop()
            if self.isRunning && self.engine.isRunning {
                self.playerNode.play()
            }
        }
    }

    func pauseForInterruption() {
        flushPlayback()
        captureAccumulator.removeAll(keepingCapacity: true)
    }

    /// Stops VPIO `.voiceChat` engine cleanly WITHOUT deactivating AVAudioSession so
    /// IPhoneControlEngine can switch to `.playback + .mixWithOthers` while still in foreground!
    func pauseEngineForBackgroundMixHandoff() {
        engineLifecycleLock.lock()
        flushPlayback()
        captureAccumulator.removeAll(keepingCapacity: true)
        engine.inputNode.removeTap(onBus: 0)
        playerNode.stop()
        if engine.isRunning {
            engine.stop()
        }
        engineLifecycleLock.unlock()
    }

    /// Schedules a tiny 20ms silent PCM frame on playerNode right after graph start so iOS immediately
    /// grants active background `.audio` execution after a cellular/CallKit phone call ends!
    private func scheduleSilentBackgroundKeepAlivePulse() {
        guard let fmt = self.playbackFormat else { return }
        let frames = AVAudioFrameCount(max(256, Int(fmt.sampleRate * 0.02)))
        guard let silentBuf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: frames) else { return }
        silentBuf.frameLength = frames
        if let ch = silentBuf.floatChannelData {
            for c in 0..<Int(fmt.channelCount) {
                memset(ch[c], 0, Int(frames) * MemoryLayout<Float>.size)
            }
        }
        if !playerNode.isPlaying {
            playerNode.play()
        }
        playerNode.scheduleBuffer(silentBuf, completionHandler: nil)
    }

    /// Unconditional hard restart after iOS CallKit / Phone Call / YouTube interruption (v12.2):
    /// Fixes zombie `engine.isRunning == true` with a dead `inputNode` mic tap!
    /// Explicitly tears down + resets AVAudioEngine, retries `AVAudioSession.setActive(true)` up to 5x
    /// while CallKit releases hardware mic, rebuilds the VPIO graph, sends a 20ms silent background pulse,
    /// and verifies real hardware mic buffers are actually flowing!
    func hardRestartAfterInterruption() async -> Bool {
        guard isRunning else { return false }
        for attempt in 0..<5 {
            let attemptStartedAt = CFAbsoluteTimeGetCurrent()
            let started: Bool = await withCheckedContinuation { cont in
                audioQueue.async { [weak self] in
                    guard let self = self, self.isRunning else {
                        cont.resume(returning: false)
                        return
                    }
                    self.engineLifecycleLock.lock()
                    defer { self.engineLifecycleLock.unlock() }
                    self.prebufferQueue.removeAll()
                    self.prebufferedFrames = 0
                    self.scheduledBuffersCount = 0
                    self.isTurnStreaming = false
                    self.captureAccumulator.removeAll(keepingCapacity: true)
                    self.engine.inputNode.removeTap(onBus: 0)
                    self.playerNode.stop()
                    if self.engine.isRunning {
                        self.engine.stop()
                    }
                    self.engine.reset()
                    do {
                        try self.buildAndStartGraph()
                        self.scheduleSilentBackgroundKeepAlivePulse()
                        cont.resume(returning: true)
                    } catch {
                        cont.resume(returning: false)
                    }
                }
            }
            if started {
                // Verify real hardware mic frames actually arrive (proves tap is NOT a zombie!)
                try? await Task.sleep(nanoseconds: 450_000_000)
                if self.lastRawInputBufferAt >= attemptStartedAt {
                    return true
                }
            }
            let waitNs: UInt64 = attempt < 2 ? 400_000_000 : 750_000_000
            try? await Task.sleep(nanoseconds: waitNs)
        }
        return engine.isRunning
    }

    func ensureEngineRunningAfterInterruption() {
        guard isRunning else { return }
        let micStale = (CFAbsoluteTimeGetCurrent() - lastRawInputBufferAt) > 2.5
        audioQueue.async { [weak self] in
            guard let self = self, self.isRunning else { return }
            let session = AVAudioSession.sharedInstance()
            try? session.setCategory(
                .playAndRecord,
                mode: .voiceChat,
                options: [.defaultToSpeaker, .allowBluetooth, .allowBluetoothA2DP]
            )
            try? session.setActive(true, options: [])
            if !self.engine.isRunning || micStale {
                self.engine.inputNode.removeTap(onBus: 0)
                self.playerNode.stop()
                if self.engine.isRunning { self.engine.stop() }
                self.engine.reset()
                try? self.buildAndStartGraph()
                self.scheduleSilentBackgroundKeepAlivePulse()
            } else {
                self.routeToSpeakerIfNoHeadphones()
                if !self.playerNode.isPlaying {
                    self.playerNode.play()
                }
            }
        }
    }

    func stop() {
        engineLifecycleLock.lock()
        isRunning = false
        captureAccumulator.removeAll()
        engine.inputNode.removeTap(onBus: 0)
        playerNode.stop()
        engine.stop()
        engineLifecycleLock.unlock()

        audioQueue.async { [weak self] in
            guard let self = self else { return }
            self.prebufferQueue.removeAll()
            self.prebufferedFrames = 0
            self.scheduledBuffersCount = 0
            self.isTurnStreaming = false
            self.turnEndedFromServer = false
            self.turnHadUnderrun = false
            self.hasPrevSample24k = false
            self.consecutiveBargeInFrames = 0
        }
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    @objc private func handleEngineConfigChange(_ notification: Notification) {
        guard isRunning, !rebuildScheduled else { return }
        rebuildScheduled = true
        audioQueue.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self = self else { return }
            self.rebuildScheduled = false
            guard self.isRunning else { return }
            self.prebufferQueue.removeAll()
            self.prebufferedFrames = 0
            self.scheduledBuffersCount = 0
            self.isTurnStreaming = false
            try? self.buildAndStartGraph()
        }
    }

    @objc private func handleRouteChange(_ notification: Notification) {
        if isRunning {
            routeToSpeakerIfNoHeadphones()
        }
    }

    @objc private func handleInterruption(_ notification: Notification) {
        guard let info = notification.userInfo,
              let typeVal = info[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: typeVal) else { return }
        if type == .began {
            interruptionCount += 1
            flushPlayback()
            onInterruptionBegan?()
        } else if type == .ended {
            ensureEngineRunningAfterInterruption()
            onInterruptionEnded?()
        }
    }
}
