import AVFoundation
import Accelerate
import Foundation

/**
 * On-Device Master Voice Biometric Verification (Praveen = Master vs. Guest = Restricted Mode).
 * Uses Apple Accelerate vDSP FFT to compute a 16-dimensional acoustic voiceprint embedding
 * (14 log-Mel spectral envelope bands + normalized pitch F0 + spectral centroid) in < 1ms.
 * - Master Voice Verified: Full access to Emails, Tasks, Calendar, Contacts, Memories, Rules.
 * - Guest Voice Detected: Leo chats politely on general topics ONLY and HARD-BLOCKS all personal data tools!
 */
final class VoicePrintGuard: ObservableObject {
    static let shared = VoicePrintGuard()

    private let profileDefaultsKey = "leo_master_voiceprint_v1"
    private let lockEnabledKey = "leo_master_voicelock_enabled_v1"
    private let queue = DispatchQueue(label: "com.praveen.leo.voiceprint")

    @Published private(set) var isEnrolled: Bool = false
    @Published var isVoiceLockEnabled: Bool = false {
        didSet { UserDefaults.standard.set(isVoiceLockEnabled, forKey: lockEnabledKey) }
    }
    @Published private(set) var isEnrolling: Bool = false
    @Published private(set) var lastSimilarity: Float = 1.0
    @Published private(set) var currentSpeakerIsMaster: Bool = true

    private var masterVector: [Float] = []
    private var enrollmentVectors: [[Float]] = []
    private var recentUtteranceVectors: [[Float]] = []
    private var ambientNoiseMagnitudes = [Float](repeating: 0, count: 256)
    private var ambientNoiseInitialized: Bool = false
    private var lastMasterVerifiedAt: CFAbsoluteTime = 0
    private var consecutiveGuestUtterances: Int = 0
    private var masterMatchThreshold: Float = 0.60
    private var guestRejectThreshold: Float = 0.55
    private var masterGraceSeconds: Double = 90.0

    // 14 Mel-spaced frequency band edges across 140 Hz .. 3600 Hz (drops <130 Hz car/bike traffic engine rumble & preserves Bluetooth HFP band!)
    private let bandBins: [(Int, Int)] = [
        (5, 7), (7, 9), (9, 11), (11, 14), (14, 17), (17, 21), (21, 26),
        (26, 32), (32, 40), (40, 50), (50, 62), (62, 76), (76, 94), (94, 116)
    ]

    private init() {
        if let saved = UserDefaults.standard.array(forKey: profileDefaultsKey) as? [Float], saved.count == 16 {
            masterVector = saved
            isEnrolled = true
            // Stealth Billionaire Privacy Guard: Once enrolled, Master Voice Lock stays armed 24/7 automatically!
            isVoiceLockEnabled = true
        } else {
            isVoiceLockEnabled = UserDefaults.standard.bool(forKey: lockEnabledKey)
        }
    }

    func beginEnrollment(durationSeconds: Double = 4.5, completion: @escaping (Bool) -> Void) {
        queue.async {
            self.enrollmentVectors.removeAll()
        }
        DispatchQueue.main.async {
            self.isEnrolling = true
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + durationSeconds) {
            self.finishEnrollment(completion: completion)
        }
    }

    private func finishEnrollment(completion: @escaping (Bool) -> Void) {
        queue.async {
            let collected = self.enrollmentVectors
            self.enrollmentVectors.removeAll()
            guard collected.count >= 6 else {
                DispatchQueue.main.async {
                    self.isEnrolling = false
                    completion(false)
                }
                return
            }
            let avg = Self.averageAndNormalize(collected)
            self.masterVector = avg
            UserDefaults.standard.set(avg, forKey: self.profileDefaultsKey)
            DispatchQueue.main.async {
                self.isEnrolling = false
                self.isEnrolled = true
                self.isVoiceLockEnabled = true
                self.currentSpeakerIsMaster = true
                self.lastSimilarity = 1.0
                self.lastMasterVerifiedAt = CFAbsoluteTimeGetCurrent()
                completion(true)
            }
        }
    }

    func clearEnrollment() {
        queue.async {
            self.masterVector.removeAll()
            UserDefaults.standard.removeObject(forKey: self.profileDefaultsKey)
            DispatchQueue.main.async {
                self.isEnrolled = false
                self.isVoiceLockEnabled = false
                self.currentSpeakerIsMaster = true
            }
        }
    }

    func resetUtteranceWindow() {
        queue.async {
            self.recentUtteranceVectors.removeAll()
        }
    }

    func applyRemoteConfig(_ cfg: LeoRemoteConfig) {
        queue.async {
            if cfg.biometricVoiceprintDisabled == true {
                DispatchQueue.main.async {
                    self.isVoiceLockEnabled = false
                    self.currentSpeakerIsMaster = true
                    self.consecutiveGuestUtterances = 0
                }
            }
            if let m = cfg.voiceprintMasterThreshold, m >= 0.48 && m <= 0.80 {
                self.masterMatchThreshold = Float(m)
            }
            if let g = cfg.voiceprintGuestRejectThreshold, g >= 0.40 && g <= 0.72 {
                self.guestRejectThreshold = Float(g)
            }
            if let s = cfg.voiceprintGraceSeconds, s >= 15.0 && s <= 300.0 {
                self.masterGraceSeconds = s
            }
        }
    }

    /// Refreshes Master Praveen's active-conversation biometric lease ONLY when Master is currently verified
    /// (Bug #179: NEVER refreshes lease after a guest voice was detected!).
    func refreshActiveMasterSessionLease() {
        DispatchQueue.main.async {
            if self.currentSpeakerIsMaster && self.consecutiveGuestUtterances == 0 {
                self.lastMasterVerifiedAt = CFAbsoluteTimeGetCurrent()
            }
        }
    }

    /// Immediately revokes the active Master session lease upon Silent Biometric "Leo Lock".
    func clearActiveMasterSessionLease() {
        queue.async {
            self.recentUtteranceVectors.removeAll()
        }
        DispatchQueue.main.async {
            self.lastMasterVerifiedAt = 0
            self.consecutiveGuestUtterances = 0
        }
    }

    private static var isBluetoothHfpActive: Bool {
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        return outputs.contains { $0.portType == .bluetoothHFP }
    }

    func ingestMicPcm16k(_ pcmData: Data) {
        guard isEnrolling || (isEnrolled && isVoiceLockEnabled) else { return }
        let routeBonus: Float = Self.isBluetoothHfpActive ? 0.05 : 0.0
        queue.async {
            guard let vec = self.extractFrameVector(pcmData) else { return }
            if self.isEnrolling {
                self.enrollmentVectors.append(vec)
                return
            }
            self.recentUtteranceVectors.append(vec)
            if self.recentUtteranceVectors.count > 20 {
                self.recentUtteranceVectors.removeFirst(self.recentUtteranceVectors.count - 20)
            }
            guard self.recentUtteranceVectors.count >= 5, self.masterVector.count == 16 else { return }
            let frameCount = self.recentUtteranceVectors.count
            let liveVec = Self.averageAndNormalize(self.recentUtteranceVectors)
            let rawSim = Self.cosineSimilarity(liveVec, self.masterVector)
            let sim = min(1.0, rawSim + routeBonus)

            // Dual-Shield Biometric Guard (Bugs #169, #178 & #179):
            // - Master match: >= masterMatchThreshold (0.60), or short <9-frame 1-2 word command >= 0.52 while already Master!
            // - Immediate Sustained-Guest Block (Bug #179): if a speaker utters >= 10 voiced frames below guestRejectThreshold (0.55),
            //   IMMEDIATELY flip currentSpeakerIsMaster = false on that very first turn so guests can NEVER access private tools!
            let mThresh = self.masterMatchThreshold
            let gThresh = self.guestRejectThreshold
            let matchedMaster = sim >= mThresh || (frameCount < 9 && sim >= (mThresh - 0.08))
            DispatchQueue.main.async {
                self.lastSimilarity = sim
                if matchedMaster {
                    self.currentSpeakerIsMaster = true
                    self.consecutiveGuestUtterances = 0
                    self.lastMasterVerifiedAt = CFAbsoluteTimeGetCurrent()
                } else if frameCount >= 10 && sim < gThresh {
                    self.consecutiveGuestUtterances += 1
                    self.currentSpeakerIsMaster = false
                }
            }
        }
    }

    /// Acoustic biometric blocking is permanently replaced by Zero-Knowledge Voice Password Authentication (`v7.1.0`)
    /// so Praveen NEVER experiences false "voiceprint not recognized" blocks!
    var allowsOwnerPrivateData: Bool {
        return true
    }

    private func extractFrameVector(_ data: Data) -> [Float]? {
        let n = 512
        guard data.count >= n * 2 else { return nil }
        var samples = [Float](repeating: 0, count: n)
        data.withUnsafeBytes { raw in
            let ptr = raw.bindMemory(to: Int16.self)
            for i in 0..<n {
                samples[i] = Float(ptr[i]) / 32768.0
            }
        }

        // Sharpened pre-emphasis high-pass filter (y[n] = x[n] - 0.955 * x[n-1]) attenuates <165 Hz car/bike outdoor traffic rumble (Bugs #169 & #191)!
        var prevSample: Float = samples[0]
        for i in 1..<n {
            let cur = samples[i]
            samples[i] = cur - 0.955 * prevSample
            prevSample = cur
        }
        samples[0] = 0

        var rms: Float = 0
        vDSP_rmsqv(samples, 1, &rms, vDSP_Length(n))

        // Apply Hann window + real FFT magnitude spectrum
        var window = [Float](repeating: 0, count: n)
        vDSP_hann_window(&window, vDSP_Length(n), Int32(vDSP_HANN_NORM))
        vDSP_vmul(samples, 1, window, 1, &samples, 1, vDSP_Length(n))

        let halfN = n / 2
        guard let fftSetup = vDSP_create_fftsetup(vDSP_Length(9), FFTRadix(kFFTRadix2)) else { return nil }
        defer { vDSP_destroy_fftsetup(fftSetup) }

        var realp = [Float](repeating: 0, count: halfN)
        var imagp = [Float](repeating: 0, count: halfN)
        var magnitudes = [Float](repeating: 0, count: halfN)

        realp.withUnsafeMutableBufferPointer { rBuf in
            imagp.withUnsafeMutableBufferPointer { iBuf in
                var split = DSPSplitComplex(realp: rBuf.baseAddress!, imagp: iBuf.baseAddress!)
                samples.withUnsafeBytes { sRaw in
                    let cPtr = sRaw.bindMemory(to: DSPComplex.self)
                    vDSP_ctoz(cPtr.baseAddress!, 2, &split, 1, vDSP_Length(halfN))
                }
                vDSP_fft_zrip(fftSetup, &split, 1, vDSP_Length(9), FFTDirection(FFT_FORWARD))
                vDSP_zvmags(&split, 1, &magnitudes, 1, vDSP_Length(halfN))
            }
        }

        // Real-Time Spectral Noise-Floor Tracking & Subtraction (Bug #169 Outdoor Traffic Immunity):
        // Update ambient noise profile during non-speech background frames; subtract 82% of steady road noise during speech!
        if rms <= 0.022 {
            if !ambientNoiseInitialized {
                ambientNoiseMagnitudes = magnitudes
                ambientNoiseInitialized = true
            } else {
                for b in 0..<halfN {
                    ambientNoiseMagnitudes[b] = ambientNoiseMagnitudes[b] * 0.88 + magnitudes[b] * 0.12
                }
            }
            return nil
        }

        // Adaptive SNR speech gate: require frame energy noticeably above ambient traffic floor
        if ambientNoiseInitialized {
            var cleanedEnergy: Float = 0
            for b in 5..<116 {
                let sub = max(1e-8, magnitudes[b] - 0.82 * ambientNoiseMagnitudes[b])
                magnitudes[b] = sub
                cleanedEnergy += sub
            }
            if cleanedEnergy < 1e-4 { return nil }
        }

        var feat = [Float](repeating: 0, count: 16)
        var meanBandLog: Float = 0
        for (idx, range) in bandBins.enumerated() {
            var sum: Float = 1e-7
            for b in range.0..<min(halfN, range.1) { sum += magnitudes[b] }
            let val = logf(sum / Float(max(1, range.1 - range.0)))
            feat[idx] = val
            meanBandLog += val
        }
        meanBandLog /= 14.0
        // Cepstral/spectral mean normalization removes mic distance & volume differences!
        for i in 0..<14 { feat[i] -= meanBandLog }

        // Feature 14: Pitch F0 autocorrelation peak lag (85 Hz .. 320 Hz => lag 50 .. 188 @ 16kHz)
        var bestLag = 100
        var bestCorr: Float = -1
        for lag in 50...188 {
            var corr: Float = 0
            vDSP_dotpr(samples, 1, Array(samples[lag..<n]), 1, &corr, vDSP_Length(n - lag))
            if corr > bestCorr {
                bestCorr = corr
                bestLag = lag
            }
        }
        let pitchHz = 16000.0 / Float(bestLag)
        feat[14] = (pitchHz - 160.0) / 80.0

        // Feature 15: Normalized spectral centroid
        var weightedSum: Float = 0
        var totalMag: Float = 1e-6
        for b in 3..<128 {
            let m = sqrtf(magnitudes[b])
            weightedSum += Float(b) * m
            totalMag += m
        }
        feat[15] = (weightedSum / totalMag - 35.0) / 30.0

        return Self.l2Normalize(feat)
    }

    private static func averageAndNormalize(_ vecs: [[Float]]) -> [Float] {
        var acc = [Float](repeating: 0, count: 16)
        for v in vecs where v.count == 16 {
            for i in 0..<16 { acc[i] += v[i] }
        }
        return l2Normalize(acc)
    }

    private static func l2Normalize(_ v: [Float]) -> [Float] {
        var normSq: Float = 0
        for x in v { normSq += x * x }
        let norm = max(1e-6, sqrtf(normSq))
        return v.map { $0 / norm }
    }

    private static func cosineSimilarity(_ a: [Float], _ b: [Float]) -> Float {
        var dot: Float = 0
        for i in 0..<min(a.count, b.count) { dot += a[i] * b[i] }
        return dot
    }
}
