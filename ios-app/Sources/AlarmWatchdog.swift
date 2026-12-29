import AVFoundation
import AudioToolbox
import Foundation
import UIKit
import UserNotifications

/**
 * Silent-Switch-Proof Loudspeaker Alarm & Timer Engine:
 * 1. Synthesizes a loud, rich dual-harmonic 12-second WAV alarm ringtone into ~/Library/Sounds/leo_alarm.wav
 *    so Lock-Screen UNNotificationSound("leo_alarm.wav") rings for 12 full seconds per wave!
 * 2. When Leo is open or in Background Standby, plays a loud AVAudioPlayer alarm directly over the
 *    iPhone loudspeaker (bypasses the iPhone Silent Switch 100%!) every 2.4 seconds until Sir says
 *    "Stop" / "Alarm off" or taps "Done, Sir".
 */
@MainActor
final class AlarmWatchdog: ObservableObject {
    static let customNotificationSoundName = "leo_alarm.wav"

    @Published var ringingTask: LeoTask? = nil

    private var trackedTasks: [LeoTask] = []
    private var triggeredIds: Set<Int> = []
    private var scheduledWaveSignatures: [Int: String] = [:]
    private var checkTimer: Task<Void, Never>?
    private var chimeTask: Task<Void, Never>?
    private var alarmPlayer: AVAudioPlayer?
    private lazy var shortBurstWav: Data = Self.synthesizeAlarmWav(durationSeconds: 1.6)

    var onAlarmFired: ((LeoTask) -> Void)?

    private let isoFractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private let isoStandard = ISO8601DateFormatter()

    init() {
        Self.installCustomNotificationSoundIfNeeded()
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
    }

    /// Writes a 12-second loud custom alarm ringtone into ~/Library/Sounds/leo_alarm.wav
    /// so iOS plays a real 12s alarm melody on Lock-Screen notifications even when Leo is closed!
    static func installCustomNotificationSoundIfNeeded() {
        guard let libDir = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first else { return }
        let soundsDir = libDir.appendingPathComponent("Sounds", isDirectory: true)
        let fileUrl = soundsDir.appendingPathComponent(customNotificationSoundName)
        if FileManager.default.fileExists(atPath: fileUrl.path) { return }
        try? FileManager.default.createDirectory(at: soundsDir, withIntermediateDirectories: true)
        let wav = synthesizeAlarmWav(durationSeconds: 12.0)
        try? wav.write(to: fileUrl, options: .atomic)
    }

    static func synthesizeAlarmWav(durationSeconds: Double) -> Data {
        let sampleRate = 24000
        let totalSamples = Int(Double(sampleRate) * durationSeconds)
        var pcm = [Int16](repeating: 0, count: totalSamples)

        // Crisp 4-pulse harmonic digital alarm pattern (880 Hz + 1320 Hz + 1760 Hz) repeating every 1.6s
        for i in 0..<totalSamples {
            let t = Double(i) / Double(sampleRate)
            let cyclePos = t.truncatingRemainder(dividingBy: 1.6)
            // 4 pulses at 0.00-0.14, 0.20-0.34, 0.40-0.54, 0.60-0.78
            let pulseIndex = Int(cyclePos / 0.20)
            let inPulsePos = cyclePos.truncatingRemainder(dividingBy: 0.20)
            if pulseIndex < 4 && inPulsePos < 0.145 {
                // Smooth attack/decay envelope to avoid clicks
                let env = min(1.0, inPulsePos / 0.012) * min(1.0, (0.145 - inPulsePos) / 0.02)
                let f1 = sin(2.0 * .pi * 880.0 * t) * 0.55
                let f2 = sin(2.0 * .pi * 1320.0 * t) * 0.25
                let f3 = sin(2.0 * .pi * 1760.0 * t) * 0.20
                let sample = (f1 + f2 + f3) * env * 0.92
                pcm[i] = Int16(max(-32767.0, min(32767.0, sample * 32767.0)))
            }
        }

        let dataBytes = totalSamples * 2
        let riffChunkSize = 36 + dataBytes
        var header = Data()
        header.append("RIFF".data(using: .ascii)!)
        header.append(uint32LE(UInt32(riffChunkSize)))
        header.append("WAVE".data(using: .ascii)!)
        header.append("fmt ".data(using: .ascii)!)
        header.append(uint32LE(16)) // PCM fmt chunk size
        header.append(uint16LE(1))  // AudioFormat = 1 (PCM)
        header.append(uint16LE(1))  // NumChannels = 1
        header.append(uint32LE(UInt32(sampleRate)))
        header.append(uint32LE(UInt32(sampleRate * 2))) // ByteRate
        header.append(uint16LE(2))  // BlockAlign
        header.append(uint16LE(16)) // BitsPerSample
        header.append("data".data(using: .ascii)!)
        header.append(uint32LE(UInt32(dataBytes)))

        pcm.withUnsafeBufferPointer { buf in
            header.append(UnsafeBufferPointer(start: UnsafeRawPointer(buf.baseAddress!)
                .assumingMemoryBound(to: UInt8.self), count: dataBytes))
        }
        return header
    }

    private static func uint32LE(_ v: UInt32) -> Data {
        var le = v.littleEndian
        return Data(bytes: &le, count: 4)
    }

    private static func uint16LE(_ v: UInt16) -> Data {
        var le = v.littleEndian
        return Data(bytes: &le, count: 2)
    }

    func updateTasks(_ tasks: [LeoTask]) {
        trackedTasks = tasks
        let activeIds = Set(tasks.map { $0.id })
        triggeredIds = triggeredIds.intersection(activeIds)

        // Cancel pending Lock-Screen notification waves for completed or deleted alarms
        for (oldId, _) in scheduledWaveSignatures where !activeIds.contains(oldId) {
            let ids = (0..<5).map { "leo-task-\(oldId)-w\($0)" }
            UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: ids)
            scheduledWaveSignatures.removeValue(forKey: oldId)
        }

        // Schedule 60-second Lock-Screen custom alarm waves for all upcoming active alarms within 24h
        let now = Date()
        for task in tasks {
            guard !triggeredIds.contains(task.id), let raw = task.remind_at else { continue }
            guard let dueDate = isoFractional.date(from: raw) ?? isoStandard.date(from: raw) else { continue }
            let diff = dueDate.timeIntervalSince(now)
            if diff > 0.5 && diff <= 86_400 {
                if scheduledWaveSignatures[task.id] != raw {
                    scheduledWaveSignatures[task.id] = raw
                    scheduleLocalNotificationWaves(taskId: task.id, title: task.title, dueDate: dueDate)
                }
            }
        }

        if checkTimer == nil {
            startWatchdog()
        }
    }

    /// Zero-latency immediate alarm arming right when `set_alarm` executes over voice (`Bug #93`):
    /// Arms both the in-app silent-switch-proof loudspeaker watchdog AND 5x12s Lock-Screen notification waves!
    func armImmediateAlarm(taskId: Int, title: String, remindAtIso: String) {
        guard let dueDate = isoFractional.date(from: remindAtIso) ?? isoStandard.date(from: remindAtIso) else { return }
        triggeredIds.remove(taskId)
        let immediateTask = LeoTask(
            id: taskId,
            title: title,
            notes: "Persistent alarm/timer",
            priority: "high",
            status: "active",
            recurrence: nil,
            remind_at: remindAtIso
        )
        if let idx = trackedTasks.firstIndex(where: { $0.id == taskId }) {
            trackedTasks[idx] = immediateTask
        } else {
            trackedTasks.insert(immediateTask, at: 0)
        }
        scheduledWaveSignatures[taskId] = remindAtIso
        scheduleLocalNotificationWaves(taskId: taskId, title: title, dueDate: dueDate)
        if checkTimer == nil {
            startWatchdog()
        }
    }

    func scheduleLocalNotificationWaves(taskId: Int, title: String, dueDate: Date) {
        let center = UNUserNotificationCenter.current()
        let waveIds = (0..<5).map { "leo-task-\(taskId)-w\($0)" }
        center.removePendingNotificationRequests(withIdentifiers: waveIds)

        let baseDelay = dueDate.timeIntervalSinceNow
        guard baseDelay > -2.0 else { return }

        for wave in 0..<5 {
            let fireIn = max(1.0, baseDelay + Double(wave * 12))
            let content = UNMutableNotificationContent()
            content.title = wave == 0 ? "⏰ Alarm, Sir!" : "⏰ Ringing (\(wave + 1)/5) — \(title)"
            content.body = "\(title) · Tap to open Leo or say 'Alarm off'"
            content.sound = UNNotificationSound(named: UNNotificationSoundName(Self.customNotificationSoundName))
            if #available(iOS 15.0, *) {
                content.interruptionLevel = .timeSensitive
            }
            let trigger = UNTimeIntervalNotificationTrigger(timeInterval: fireIn, repeats: false)
            let req = UNNotificationRequest(identifier: "leo-task-\(taskId)-w\(wave)", content: content, trigger: trigger)
            center.add(req)
        }
    }

    func dismissCurrent() {
        chimeTask?.cancel()
        chimeTask = nil
        alarmPlayer?.stop()
        alarmPlayer = nil
        if let t = ringingTask {
            let ids = (0..<5).map { "leo-task-\(t.id)-w\($0)" }
            UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: ids)
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ids)
            scheduledWaveSignatures.removeValue(forKey: t.id)
        }
        ringingTask = nil
    }

    private func startWatchdog() {
        checkTimer?.cancel()
        checkTimer = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self = self else { break }
                self.scanDueAlarms()
            }
        }
    }

    private func scanDueAlarms() {
        guard ringingTask == nil else { return }
        let now = Date()
        for task in trackedTasks {
            guard !triggeredIds.contains(task.id), let raw = task.remind_at else { continue }
            guard let dueDate = isoFractional.date(from: raw) ?? isoStandard.date(from: raw) else { continue }
            let diff = dueDate.timeIntervalSince(now)
            if diff <= 0 && diff > -180 {
                triggeredIds.insert(task.id)
                triggerRing(for: task)
                break
            }
        }
    }

    private func playLoudBurstIgnoringSilentSwitch() {
        let session = AVAudioSession.sharedInstance()
        if session.category != .playAndRecord {
            try? session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try? session.setActive(true)
        } else {
            let hasExternalAudio = session.currentRoute.outputs.contains(where: {
                $0.portType == .headphones || $0.portType == .bluetoothA2DP || $0.portType == .bluetoothHFP || $0.portType == .bluetoothLE
            })
            if !hasExternalAudio {
                try? session.overrideOutputAudioPort(.speaker)
            }
        }
        if let player = try? AVAudioPlayer(data: shortBurstWav) {
            player.volume = 1.0
            player.prepareToPlay()
            player.play()
            self.alarmPlayer = player
        }
        AudioServicesPlaySystemSound(kSystemSoundID_Vibrate)
        UINotificationFeedbackGenerator().notificationOccurred(.warning)
    }

    private func triggerRing(for task: LeoTask) {
        ringingTask = task
        onAlarmFired?(task)
        chimeTask?.cancel()
        chimeTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self = self, self.ringingTask?.id == task.id else { break }
                self.playLoudBurstIgnoringSilentSwitch()
                try? await Task.sleep(nanoseconds: 2_600_000_000)
            }
        }
    }
}
