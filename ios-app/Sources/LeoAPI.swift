import Foundation
import UIKit
import UserNotifications

struct LeoTask: Identifiable, Codable {
    let id: Int
    let title: String
    let notes: String
    let priority: String
    let status: String
    let recurrence: String?
    let remind_at: String?
}

struct LeoReflection: Identifiable, Codable {
    let id: Int
    let lesson: String
    let category: String
}

struct LeoHabit: Identifiable, Codable {
    let id: Int
    let name: String
    let streak: Int
    let best_streak: Int
    let last_completed_date: String?
}

struct LeoIdea: Identifiable, Codable {
    let id: Int
    let content: String
    let category: String
}

struct LeoMemory: Identifiable, Codable {
    let id: Int
    let fact: String
    let category: String
}

struct LeoRule: Identifiable, Codable {
    let id: Int
    let rule: String
    let category: String
}

struct LeoEmailAccount: Identifiable, Codable {
    let id: Int
    let label: String
    let email: String
    let imap_host: String
    let smtp_host: String
}

struct LeoMailAlert: Identifiable, Codable {
    let id: String
    let account: String
    let email: String
    let uid: Int
    let from: String
    let subject: String
}

struct LeoBugReport: Identifiable, Codable {
    let id: Int
    let symptom: String
    let root_cause: String
    let suspected_module: String
    let suggested_fix: String
    let severity: String
    let status: String
    let created_at: String
}

struct LeoBridgeMessage: Identifiable, Codable {
    let id: Int
    let sender: String
    let message: String
    let related_bug_ids: String
    let build_version: String
    let created_at: String
}

struct LeoDocument: Identifiable, Codable {
    let id: Int
    let title: String
    let content: String
    let char_count: Int
    let active: Int
}

struct MeetingSessionBundle: Codable {
    let ok: Bool
    let authToken: String
    let expiresAt: Double
    let model: String
    let fallbackModel: String
    let systemInstruction: String
    let activeDocumentsCount: Int
}

struct LiveSessionBundle: Codable {
    let ok: Bool
    let authToken: String
    let expiresAt: Double
    let model: String
    let fallbackModel: String
    let voice: String
    let voicePersona: String?
    let assistantName: String
    let systemInstruction: String
    let functionDeclarations: [[String: AnyCodable]]
    let remoteConfig: LeoRemoteConfig?
}

struct LeoRemoteConfig: Codable {
    let otaConfigVersion: String?
    let latestNativeVersion: String?
    let latestBuildNumber: Int?
    let wakeTokens: [String]?
    let sleepWords: [String]?
    let customUnlockPassphrases: [String]?
    let voiceprintMasterThreshold: Double?
    let voiceprintGuestRejectThreshold: Double?
    let voiceprintGraceSeconds: Double?
    let appSchemes: [String: String]?
    let bargeInEchoMultiplier: Double?
    let bargeInMinRms: Double?
    let bargeInMinPeak: Double?
    let bargeInFrames: Int?
    let gainBoost: Double?
    let minPrebufferFrames: Int?
    let maxPrebufferFrames: Int?
    let activeMailPollSeconds: Int?
    let standbyMailPollSeconds: Int?
    let lowPowerMailPollSeconds: Int?
    let voicePersonas: [String: String]?
    let laptopWolMacs: [String]?
    let laptopLanIp: String?
    let laptopBroadcastIp: String?
    let biometricVoiceprintDisabled: Bool?
}

struct LeoRichVideoItem: Identifiable, Codable, Equatable {
    var id: String { videoId }
    let videoId: String
    let title: String
    let channel: String
    let thumbnailUrl: String
    let embedUrl: String
    let watchUrl: String
    let summary: String
}

struct LeoRichImageItem: Identifiable, Codable, Equatable {
    var id: String { url }
    let url: String
    let caption: String
}

struct LeoRichRelatedArticle: Identifiable, Codable, Equatable {
    var id: String { "\(source)-\(title)" }
    let title: String
    let source: String
    let published: String
    let url: String?
}

struct LeoRichStoryDetailPayload: Codable, Equatable {
    let title: String
    let source: String
    let fullText: String
    let keyPoints: [String]?
    let images: [LeoRichImageItem]?
    let videos: [LeoRichVideoItem]?
    let relatedArticles: [LeoRichRelatedArticle]?
    let resolvedUrl: String?
}

struct AnyCodable: Codable {
    let value: Any

    init(_ value: Any) {
        self.value = value
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            value = NSNull()
        } else if let bool = try? container.decode(Bool.self) {
            value = bool
        } else if let int = try? container.decode(Int.self) {
            value = int
        } else if let double = try? container.decode(Double.self) {
            value = double
        } else if let string = try? container.decode(String.self) {
            value = string
        } else if let array = try? container.decode([AnyCodable].self) {
            value = array.map { $0.value }
        } else if let dict = try? container.decode([String: AnyCodable].self) {
            value = dict.mapValues { $0.value }
        } else {
            value = NSNull()
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch value {
        case is NSNull:
            try container.encodeNil()
        case let bool as Bool:
            try container.encode(bool)
        case let int as Int:
            try container.encode(int)
        case let double as Double:
            try container.encode(double)
        case let string as String:
            try container.encode(string)
        case let array as [Any]:
            try container.encode(array.map { AnyCodable($0) })
        case let dict as [String: Any]:
            try container.encode(dict.mapValues { AnyCodable($0) })
        default:
            try container.encodeNil()
        }
    }
}

enum LeoAuthState {
    case authenticated
    case unauthenticated
    case networkError
}

final class LeoAPI {
    static let shared = LeoAPI()
    let baseURL = "https://152-67-181-224.nip.io"
    private let unlockedDefaultsKey = "leo_unlocked_v4"
    private let sessionTokenDefaultsKey = "leo_session_token_v64"
    private let cachedTasksDefaultsKey = "leo_cached_tasks_v4"
    private let cachedBundleDefaultsKey = "leo_cached_bundle_v4"

    var savedSessionToken: String? {
        let t = UserDefaults.standard.string(forKey: sessionTokenDefaultsKey)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (t?.isEmpty == false) ? t : nil
    }

    func setSavedSessionToken(_ token: String?) {
        if let t = token?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty {
            UserDefaults.standard.set(t, forKey: sessionTokenDefaultsKey)
        } else {
            UserDefaults.standard.removeObject(forKey: sessionTokenDefaultsKey)
        }
    }

    private func attachAuthHeader(to req: inout URLRequest) {
        if let token = savedSessionToken {
            req.setValue(token, forHTTPHeaderField: "X-Leo-Session")
        }
    }

    private let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.httpCookieStorage = HTTPCookieStorage.shared
        config.httpShouldSetCookies = true
        config.timeoutIntervalForRequest = 45
        return URLSession(configuration: config)
    }()

    // MARK: - 0ms Local Launch Cache

    func hasCachedUnlock() -> Bool {
        if UserDefaults.standard.bool(forKey: unlockedDefaultsKey) {
            return true
        }
        if let url = URL(string: baseURL),
           let cookies = HTTPCookieStorage.shared.cookies(for: url),
           cookies.contains(where: { ($0.expiresDate ?? .distantFuture) > Date() }) {
            UserDefaults.standard.set(true, forKey: unlockedDefaultsKey)
            return true
        }
        return false
    }

    func setCachedUnlock(_ unlocked: Bool) {
        UserDefaults.standard.set(unlocked, forKey: unlockedDefaultsKey)
        if !unlocked {
            UserDefaults.standard.removeObject(forKey: cachedBundleDefaultsKey)
            setSavedSessionToken(nil)
        }
    }

    func loadCachedTasks() -> [LeoTask] {
        guard let data = UserDefaults.standard.data(forKey: cachedTasksDefaultsKey),
              let decoded = try? JSONDecoder().decode([LeoTask].self, from: data) else {
            return []
        }
        return decoded
    }

    private func saveCachedTasks(_ tasks: [LeoTask]) {
        if let data = try? JSONEncoder().encode(tasks) {
            UserDefaults.standard.set(data, forKey: cachedTasksDefaultsKey)
        }
    }

    func loadCachedLiveBundle() -> LiveSessionBundle? {
        guard let data = UserDefaults.standard.data(forKey: cachedBundleDefaultsKey),
              let bundle = try? JSONDecoder().decode(LiveSessionBundle.self, from: data) else {
            return nil
        }
        // Ensure at least 15 minutes of validity remaining on the 90-min ephemeral token
        let nowMs = Date().timeIntervalSince1970 * 1000.0
        guard bundle.expiresAt - nowMs > 15 * 60_000 else {
            return nil
        }
        return bundle
    }

    private func saveCachedLiveBundleData(_ data: Data) {
        UserDefaults.standard.set(data, forKey: cachedBundleDefaultsKey)
    }

    private func request(_ path: String, method: String = "GET", body: [String: Any]? = nil) async throws -> Data {
        guard let url = URL(string: baseURL + path) else { throw URLError(.badURL) }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        attachAuthHeader(to: &req)
        if let body {
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, _) = try await session.data(for: req)
        return data
    }

    func verifyAuthState() async -> LeoAuthState {
        do {
            guard let url = URL(string: baseURL + "/api/auth/status") else { return .networkError }
            var req = URLRequest(url: url)
            req.timeoutInterval = 10
            attachAuthHeader(to: &req)
            let (data, resp) = try await session.data(for: req)
            if let http = resp as? HTTPURLResponse, http.statusCode == 401 || http.statusCode == 403 {
                setCachedUnlock(false)
                return .unauthenticated
            }
            let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            let authed = (obj?["authenticated"] as? Bool) == true
            setCachedUnlock(authed)
            if authed && savedSessionToken == nil {
                Task {
                    if let tokData = try? await self.request("/api/auth/session-token"),
                       let tokObj = try? JSONSerialization.jsonObject(with: tokData) as? [String: Any],
                       let tok = tokObj["sessionToken"] as? String {
                        self.setSavedSessionToken(tok)
                    }
                }
            }
            return authed ? .authenticated : .unauthenticated
        } catch {
            // Never lock out the already-authenticated owner on an offline/elevator network blip!
            return .networkError
        }
    }

    func checkAuth() async -> Bool {
        let state = await verifyAuthState()
        return state == .authenticated || (state == .networkError && hasCachedUnlock())
    }

    func login(pin: String) async -> (Bool, String?) {
        do {
            let data = try await request("/api/auth/login", method: "POST", body: ["pin": pin])
            let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            if (obj?["ok"] as? Bool) == true {
                if let tok = obj?["sessionToken"] as? String {
                    setSavedSessionToken(tok)
                }
                setCachedUnlock(true)
                return (true, nil)
            }
            return (false, obj?["error"] as? String ?? "Invalid PIN")
        } catch {
            return (false, "Connection error")
        }
    }

    func fetchLiveBundle(initialStandby: Bool, voiceOverride: String? = nil) async throws -> LiveSessionBundle {
        var body: [String: Any] = ["initialStandby": initialStandby]
        if let v = voiceOverride?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty {
            body["voiceOverride"] = v
        }
        let data = try await request("/api/live/session", method: "POST", body: body)
        let decoded = try JSONDecoder().decode(LiveSessionBundle.self, from: data)
        if !initialStandby {
            saveCachedLiveBundleData(data)
        }
        return decoded
    }

    func clearCachedLiveBundle() {
        UserDefaults.standard.removeObject(forKey: cachedBundleDefaultsKey)
    }

    func pushClipboardToWindows(text: String) async -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        do {
            let data = try await request(
                "/api/desktop/push-to-iphone",
                method: "POST",
                body: [
                    "direction": "iphone_to_windows",
                    "title": "iPhone Clipboard Sync",
                    "text": trimmed
                ]
            )
            let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            return (obj?["ok"] as? Bool) == true
        } catch {
            return false
        }
    }

    func fetchRichStoryDetail(
        title: String,
        source: String?,
        url: String?,
        snippet: String?,
        query: String?
    ) async -> LeoRichStoryDetailPayload? {
        struct Resp: Codable {
            let ok: Bool
            let story: LeoRichStoryDetailPayload?
        }
        var body: [String: Any] = ["title": title]
        if let s = source, !s.isEmpty { body["source"] = s }
        if let u = url, !u.isEmpty { body["url"] = u }
        if let sn = snippet, !sn.isEmpty { body["snippet"] = sn }
        if let q = query, !q.isEmpty { body["query"] = q }
        do {
            let data = try await request("/api/research/story-detail", method: "POST", body: body)
            let decoded = try JSONDecoder().decode(Resp.self, from: data)
            return decoded.story
        } catch {
            return nil
        }
    }

    func reportPrimaryQuota() {
        Task {
            _ = try? await request("/api/live/report-quota", method: "POST")
        }
    }

    func analyzeVisionImage(jpegBase64: String, question: String? = nil) async -> (Bool, String) {
        do {
            var body: [String: Any] = [
                "imageBase64": jpegBase64,
                "mimeType": "image/jpeg"
            ]
            if let q = question, !q.isEmpty { body["question"] = q }
            let data = try await request("/api/vision/analyze", method: "POST", body: body)
            let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            if (obj?["ok"] as? Bool) == true, let ans = obj?["answer"] as? String {
                return (true, ans)
            }
            return (false, obj?["error"] as? String ?? "Vision failed")
        } catch {
            return (false, error.localizedDescription)
        }
    }

    func fetchMeetingBundle(rollingSummary: String? = nil) async throws -> MeetingSessionBundle {
        var body: [String: Any] = [:]
        if let s = rollingSummary, !s.isEmpty {
            body["rollingSummary"] = s
        }
        let data = try await request("/api/live/meeting-session", method: "POST", body: body)
        return try JSONDecoder().decode(MeetingSessionBundle.self, from: data)
    }

    func summarizeMeeting(transcript: String, saveToMemory: Bool) async -> String {
        do {
            let data = try await request(
                "/api/meeting/summarize",
                method: "POST",
                body: ["transcript": transcript, "saveToMemory": saveToMemory]
            )
            let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            return obj?["summary"] as? String ?? ""
        } catch {
            return ""
        }
    }

    /// Parakeet-style ultra-fast SSE streaming answer (~1.1s TTFT, ~1.6s full answer!)
    func streamMeetingAnswer(
        question: String,
        recentTranscript: String,
        historySummary: String,
        onDelta: @escaping @MainActor (String) -> Void
    ) async throws -> String {
        guard let url = URL(string: baseURL + "/api/meeting/stream") else { throw URLError(.badURL) }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        attachAuthHeader(to: &req)
        req.httpBody = try JSONSerialization.data(withJSONObject: [
            "question": question,
            "recentTranscript": recentTranscript,
            "historySummary": historySummary
        ])

        let (bytes, response) = try await session.bytes(for: req)
        if let http = response as? HTTPURLResponse, http.statusCode >= 400 {
            throw URLError(.badServerResponse)
        }

        var full = ""
        for try await line in bytes.lines {
            guard line.hasPrefix("data: ") else { continue }
            let jsonStr = String(line.dropFirst(6))
            guard let data = jsonStr.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }

            if let delta = obj["delta"] as? String, !delta.isEmpty {
                full += delta
                await onDelta(delta)
            }
            if let err = obj["error"] as? String {
                throw NSError(domain: "LeoMeeting", code: 1, userInfo: [NSLocalizedDescriptionKey: err])
            }
            if (obj["done"] as? Bool) == true {
                break
            }
        }
        return full.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func executeTool(name: String, args: [String: Any]) async -> [String: Any] {
        do {
            let encoded = name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? name
            let data = try await request("/api/tools/\(encoded)", method: "POST", body: args)
            return (try JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? ["ok": false]
        } catch {
            return ["ok": false, "error": error.localizedDescription]
        }
    }

    func saveTurn(role: String, content: String) {
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2 else { return }
        Task {
            _ = try? await request("/api/conversation/turn", method: "POST", body: ["role": role, "content": trimmed])
        }
    }

    /// Phase 1 Global Stop Control: immediately cancels all active cloud & Windows workflow steps.
    func triggerGlobalStop(reason: String) {
        Task {
            _ = try? await request(
                "/api/workflows/stop",
                method: "POST",
                body: ["reason": reason, "source": "ios"]
            )
        }
    }

    func listTasks() async -> [LeoTask] {
        struct Resp: Codable { let tasks: [LeoTask] }
        do {
            let data = try await request("/api/tasks?status=active")
            let tasks = try JSONDecoder().decode(Resp.self, from: data).tasks
            saveCachedTasks(tasks)
            syncNativeLocalAlarms(tasks: tasks)
            return tasks
        } catch {
            return loadCachedTasks()
        }
    }

    func addTask(title: String, priority: String, remindInMinutes: Int?) async {
        var body: [String: Any] = ["title": title, "priority": priority]
        if let mins = remindInMinutes, mins > 0 { body["remind_in_minutes"] = mins }
        _ = try? await request("/api/tasks", method: "POST", body: body)
    }

    func completeTask(id: Int) async {
        _ = try? await request("/api/tasks/\(id)", method: "PATCH", body: ["status": "done"])
    }

    func snoozeTask(id: Int, minutes: Int) async {
        _ = try? await request("/api/tasks/\(id)", method: "PATCH", body: ["snooze_minutes": minutes])
    }

    func listReflections() async -> [LeoReflection] {
        struct Resp: Codable { let reflections: [LeoReflection] }
        do {
            let data = try await request("/api/reflections")
            return try JSONDecoder().decode(Resp.self, from: data).reflections
        } catch {
            return []
        }
    }

    func deleteReflection(id: Int) async {
        _ = try? await request("/api/reflections/\(id)", method: "DELETE")
    }

    func deleteTask(id: Int) async {
        _ = try? await request("/api/tasks/\(id)", method: "DELETE")
    }

    func listHabits() async -> ([LeoHabit], String) {
        struct Resp: Codable { let habits: [LeoHabit]; let today: String }
        do {
            let data = try await request("/api/habits")
            let r = try JSONDecoder().decode(Resp.self, from: data)
            return (r.habits, r.today)
        } catch {
            return ([], "")
        }
    }

    func checkinHabit(id: Int) async {
        _ = try? await request("/api/habits/\(id)/checkin", method: "POST")
    }

    func listIdeas() async -> [LeoIdea] {
        struct Resp: Codable { let ideas: [LeoIdea] }
        do {
            let data = try await request("/api/ideas")
            return try JSONDecoder().decode(Resp.self, from: data).ideas
        } catch {
            return []
        }
    }

    func listMemories() async -> [LeoMemory] {
        struct Resp: Codable { let memories: [LeoMemory] }
        do {
            let data = try await request("/api/memories")
            return try JSONDecoder().decode(Resp.self, from: data).memories
        } catch {
            return []
        }
    }

    func listRules() async -> [LeoRule] {
        struct Resp: Codable { let rules: [LeoRule] }
        do {
            let data = try await request("/api/rules")
            return try JSONDecoder().decode(Resp.self, from: data).rules
        } catch {
            return []
        }
    }

    func deleteRule(id: Int) async {
        _ = try? await request("/api/rules/\(id)", method: "DELETE")
    }

    func listEmailAccounts() async -> [LeoEmailAccount] {
        struct Resp: Codable { let accounts: [LeoEmailAccount] }
        do {
            let data = try await request("/api/email-accounts")
            return try JSONDecoder().decode(Resp.self, from: data).accounts
        } catch {
            return []
        }
    }

    func addEmailAccount(label: String, email: String, appPassword: String) async -> (Bool, String?) {
        do {
            let data = try await request(
                "/api/email-accounts",
                method: "POST",
                body: [
                    "label": label,
                    "email": email,
                    "appPassword": appPassword,
                    "verifyConnection": true
                ]
            )
            let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            if (obj?["ok"] as? Bool) == true {
                return (true, nil)
            }
            return (false, obj?["error"] as? String ?? "Could not connect email")
        } catch {
            return (false, error.localizedDescription)
        }
    }

    func deleteEmailAccount(id: Int) async {
        _ = try? await request("/api/email-accounts/\(id)", method: "DELETE")
    }

    func fetchAbliteratorMaskedKey() async -> String {
        guard let data = try? await request("/api/abliterator/status"),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let status = obj["status"] as? [String: Any] else { return "" }
        return (status["maskedKey"] as? String) ?? ""
    }

    func saveAbliteratorKey(_ key: String) async -> (Bool, String, String) {
        do {
            let data = try await request("/api/abliterator/key", method: "POST", body: ["apiKey": key, "verify": true])
            let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            let ok = (obj?["ok"] as? Bool) == true
            return (ok, (obj?["maskedKey"] as? String) ?? "", (obj?["note"] as? String) ?? (ok ? "Saved" : "Failed"))
        } catch {
            return (false, "", error.localizedDescription)
        }
    }

    func pollMailAlerts() async -> [LeoMailAlert] {
        struct Resp: Codable { let alerts: [LeoMailAlert] }
        do {
            let data = try await request("/api/mail/alerts")
            return try JSONDecoder().decode(Resp.self, from: data).alerts
        } catch {
            return []
        }
    }

    func pushClientTelemetry(_ telemetry: [String: Any]) {
        Task {
            _ = try? await request("/api/diagnostics/client-telemetry", method: "POST", body: telemetry)
        }
    }

    func listBugReports() async -> [LeoBugReport] {
        struct Resp: Codable { let bugs: [LeoBugReport] }
        do {
            let data = try await request("/api/bugs")
            return try JSONDecoder().decode(Resp.self, from: data).bugs
        } catch {
            return []
        }
    }

    func deleteBugReport(id: Int) async {
        _ = try? await request("/api/bugs/\(id)", method: "DELETE")
    }

    func listBridgeMessages() async -> [LeoBridgeMessage] {
        struct Resp: Codable { let messages: [LeoBridgeMessage] }
        do {
            let data = try await request("/api/bridge")
            return try JSONDecoder().decode(Resp.self, from: data).messages
        } catch {
            return []
        }
    }

    func fetchOtaInfo() async -> (LeoRemoteConfig?, String?) {
        struct Resp: Codable {
            let ok: Bool
            let config: LeoRemoteConfig?
            let sideStoreSourceUrl: String?
        }
        do {
            let data = try await request("/api/ota/config")
            let decoded = try JSONDecoder().decode(Resp.self, from: data)
            return (decoded.config, decoded.sideStoreSourceUrl)
        } catch {
            return (nil, nil)
        }
    }

    func runSelfDiagnose(symptom: String, clientTelemetry: [String: Any]) async -> Bool {
        var body: [String: Any] = [
            "save_bug_report": true,
            "client_telemetry": clientTelemetry
        ]
        let trimmed = symptom.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            body["symptom"] = trimmed
        }
        let res = await executeTool(name: "self_diagnose", args: body)
        return (res["ok"] as? Bool) == true
    }

    func listDocuments() async -> [LeoDocument] {
        struct Resp: Codable { let documents: [LeoDocument] }
        do {
            let data = try await request("/api/documents")
            return try JSONDecoder().decode(Resp.self, from: data).documents
        } catch {
            return []
        }
    }

    func uploadDocument(title: String, content: String) async -> Bool {
        do {
            let data = try await request(
                "/api/documents",
                method: "POST",
                body: ["title": title, "content": content]
            )
            let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            return (obj?["ok"] as? Bool) == true
        } catch {
            return false
        }
    }

    func toggleDocument(id: Int, active: Bool) async {
        _ = try? await request("/api/documents/\(id)", method: "PATCH", body: ["active": active])
    }

    func deleteDocument(id: Int) async {
        _ = try? await request("/api/documents/\(id)", method: "DELETE")
    }

    // Schedule persistent 5-wave lock-screen alarm bursts + recurring daily alarms + 9 AM / 9 PM native check-ins!
    func syncNativeLocalAlarms(tasks: [LeoTask]) {
        let center = UNUserNotificationCenter.current()
        center.removeAllPendingNotificationRequests()

        let isoFormatter = ISO8601DateFormatter()
        isoFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let fallbackFormatter = ISO8601DateFormatter()

        let alarmSound = UNNotificationSound(named: UNNotificationSoundName(AlarmWatchdog.customNotificationSoundName))

        for task in tasks {
            guard let raw = task.remind_at else { continue }
            guard let date = isoFormatter.date(from: raw) ?? fallbackFormatter.date(from: raw) else { continue }

            // Recurring daily alarm
            if task.recurrence == "daily" {
                let comps = Calendar.current.dateComponents([.hour, .minute], from: date)
                let content = UNMutableNotificationContent()
                content.title = "⏰ Leo Daily Alarm, Sir"
                content.body = task.title
                content.sound = alarmSound
                content.categoryIdentifier = "LEO_ALARM"
                if #available(iOS 15.0, *) { content.interruptionLevel = .timeSensitive }
                let trigger = UNCalendarNotificationTrigger(dateMatching: comps, repeats: true)
                center.add(UNNotificationRequest(identifier: "leo-daily-\(task.id)", content: content, trigger: trigger))
                continue
            }

            // Recurring weekdays (Mon=2 ... Fri=6) alarm
            if task.recurrence == "weekdays" {
                let hm = Calendar.current.dateComponents([.hour, .minute], from: date)
                for wd in 2...6 {
                    var comps = DateComponents()
                    comps.weekday = wd
                    comps.hour = hm.hour
                    comps.minute = hm.minute
                    let content = UNMutableNotificationContent()
                    content.title = "⏰ Leo Weekday Alarm, Sir"
                    content.body = task.title
                    content.sound = alarmSound
                    content.categoryIdentifier = "LEO_ALARM"
                    if #available(iOS 15.0, *) { content.interruptionLevel = .timeSensitive }
                    let trigger = UNCalendarNotificationTrigger(dateMatching: comps, repeats: true)
                    center.add(UNNotificationRequest(identifier: "leo-wd-\(task.id)-\(wd)", content: content, trigger: trigger))
                }
                continue
            }

            let baseInterval = date.timeIntervalSinceNow
            guard baseInterval > 3 else { continue }

            // Persistent 5-wave 12s loud custom alarm burst (T+0s, +25s, +50s, +75s, +100s) until Sir dismisses!
            for wave in 0..<5 {
                let content = UNMutableNotificationContent()
                content.title = wave == 0 ? "⏰ Leo Alarm, Sir" : "🔔 Leo Alarm Ringing (\(wave + 1)/5), Sir"
                content.body = task.title
                content.sound = alarmSound
                content.categoryIdentifier = "LEO_ALARM"
                if #available(iOS 15.0, *) { content.interruptionLevel = .timeSensitive }
                let trigger = UNTimeIntervalNotificationTrigger(
                    timeInterval: baseInterval + Double(wave * 25),
                    repeats: false
                )
                center.add(UNNotificationRequest(identifier: "leo-task-\(task.id)-w\(wave)", content: content, trigger: trigger))
            }
        }

        // Native offline daily 9:00 AM Morning Check-In & 9:00 PM Night Wind-Down
        let checkins: [(String, Int, String, String)] = [
            ("leo-morning-checkin", 9, "☀️ Good Morning, Sir", "Ready to plan today's priorities with Leo?"),
            ("leo-evening-checkin", 21, "🌙 Evening Check-In, Sir", "Quick wrap-up with Leo before you wind down.")
        ]
        for (id, hour, title, body) in checkins {
            var comps = DateComponents()
            comps.hour = hour
            comps.minute = 0
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = .default
            let trigger = UNCalendarNotificationTrigger(dateMatching: comps, repeats: true)
            center.add(UNNotificationRequest(identifier: id, content: content, trigger: trigger))
        }
    }

    // MARK: - Live Windows Laptop Screen Mirror & Touch Remote (v5.8.0, Bug #125)

    func fetchDesktopScreenFrame(fast: Bool = true, hd: Bool = false) async -> (image: UIImage?, latencyMs: Int, offline: Bool) {
        let query = hd ? "hd=1" : (fast ? "fast=1" : "cached=0")
        let path = "/api/desktop/screen.jpg?\(query)&t=\(Int(Date().timeIntervalSince1970 * 1000))"
        guard let url = URL(string: baseURL + path) else {
            return (nil, 0, true)
        }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.timeoutInterval = 6
        req.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        attachAuthHeader(to: &req)
        let t0 = CFAbsoluteTimeGetCurrent()
        do {
            let (data, resp) = try await session.data(for: req)
            let ms = Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)
            if let http = resp as? HTTPURLResponse, http.statusCode != 200 {
                return (nil, ms, http.statusCode == 503)
            }
            let img = UIImage(data: data)
            return (img, ms, img == nil)
        } catch {
            let ms = Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)
            return (nil, ms, true)
        }
    }

    private var activeDesktopViewSocket: URLSessionWebSocketTask?
    private var activeDirectTouchUrl: String?

    func sendDesktopTouch(
        action: String,
        xPct: Double? = nil,
        yPct: Double? = nil,
        button: String? = nil,
        target: String? = nil,
        text: String? = nil,
        amount: Int? = nil
    ) async {
        var body: [String: Any] = ["action": action]
        if let xPct { body["xPct"] = xPct }
        if let yPct { body["yPct"] = yPct }
        if let button { body["button"] = button }
        if let target { body["target"] = target }
        if let text {
            body["text"] = text
            body["pressEnter"] = true
        }
        if let amount { body["amount"] = amount }

        // Option 3A: 0-Hop Direct Cloudflare Tunnel Touch (0 bytes Render bandwidth!)
        if let directStr = activeDirectTouchUrl, let directUrl = URL(string: directStr) {
            var req = URLRequest(url: directUrl)
            req.httpMethod = "POST"
            req.timeoutInterval = 3.0
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try? JSONSerialization.data(withJSONObject: body)
            if let (_, resp) = try? await session.data(for: req),
               let http = resp as? HTTPURLResponse,
               (200...299).contains(http.statusCode) {
                return
            }
        }

        // Zero-RTT WebSocket Touch Fast-Lane (v6.5.0): bypass HTTP POST round-trip when live viewer socket is open!
        if let ws = activeDesktopViewSocket, ws.state == .running {
            var wsPayload = body
            wsPayload["type"] = "touch"
            if let raw = try? JSONSerialization.data(withJSONObject: wsPayload),
               let jsonStr = String(data: raw, encoding: .utf8) {
                ws.send(.string(jsonStr)) { _ in }
                return
            }
        }
        _ = try? await request("/api/desktop/touch", method: "POST", body: body)
    }

    private final class LatestFrameSlot {
        private let lock = NSLock()
        private var pendingData: Data? = nil
        private var pendingWaiter: CheckedContinuation<Data?, Never>? = nil
        private var closed = false

        func push(_ data: Data) {
            var waiterToResume: CheckedContinuation<Data?, Never>? = nil
            lock.lock()
            if closed {
                lock.unlock()
                return
            }
            if let w = pendingWaiter {
                pendingWaiter = nil
                waiterToResume = w
            } else {
                // Overwrite un-decoded older frame immediately -> 0ms queue lag!
                pendingData = data
            }
            lock.unlock()
            waiterToResume?.resume(returning: data)
        }

        func popNext() async -> Data? {
            return await withCheckedContinuation { continuation in
                lock.lock()
                if let d = pendingData {
                    pendingData = nil
                    lock.unlock()
                    continuation.resume(returning: d)
                    return
                }
                if closed {
                    lock.unlock()
                    continuation.resume(returning: nil)
                    return
                }
                pendingWaiter = continuation
                lock.unlock()
            }
        }

        func close() {
            var waiterToResume: CheckedContinuation<Data?, Never>? = nil
            lock.lock()
            closed = true
            pendingData = nil
            waiterToResume = pendingWaiter
            pendingWaiter = nil
            lock.unlock()
            waiterToResume?.resume(returning: nil)
        }
    }

    /// Zero-Latency Binary WebSocket Video Stream (`v6.5.0`):
    /// Connects over `wss://.../ws/desktop-view` with `.responsiveAV` WMM interactive video QoS,
    /// stores incoming frames in `LatestFrameSlot` (overwriting stale frames -> 0.0ms queue lag!),
    /// decodes off `@MainActor` via `preparingForDisplay()`, and falls back to MJPEG if blocked.
    func streamDesktopWebSocketFrames(
        ultraHd: Bool = false,
        onFrame: @escaping @MainActor (UIImage, Double) -> Void,
        onStatus: @escaping @MainActor (String) -> Void
    ) async {
        // Option 3A: Prefer direct Cloudflare Unlimited Video Tunnel from MSI (0 bytes Render bandwidth!)
        if let statusData = try? await request("/api/desktop/status", method: "GET"),
           let status = (try? JSONSerialization.jsonObject(with: statusData)) as? [String: Any],
           let dv = status["directVideo"] as? [String: Any],
           let avail = dv["available"] as? Bool, avail,
           let directStreamStr = (ultraHd ? dv["mjpegUltraHdUrl"] : dv["mjpegUrl"]) as? String,
           let directStreamUrl = URL(string: directStreamStr) {
            activeDirectTouchUrl = dv["touchUrl"] as? String
            defer { activeDirectTouchUrl = nil }
            await onStatus("Direct Cloudflare Tunnel · 0B Render")
            await streamDesktopMjpegFrames(
                ultraHd: ultraHd,
                customUrl: directStreamUrl,
                onFrame: onFrame,
                onStatus: onStatus
            )
            if Task.isCancelled { return }
        }

        // Instant snapshot bootstrap while wss:// handshakes
        let bootTask = Task {
            let boot = await self.fetchDesktopScreenFrame(fast: !ultraHd, hd: ultraHd)
            if let img = boot.image, !Task.isCancelled {
                await onFrame(img, boot.latencyMs > 0 ? min(30.0, 1000.0 / Double(max(50, boot.latencyMs))) : 6.0)
            }
        }
        defer {
            bootTask.cancel()
            activeDesktopViewSocket?.cancel(with: .normalClosure, reason: nil)
            activeDesktopViewSocket = nil
        }

        let wsBase = baseURL
            .replacingOccurrences(of: "https://", with: "wss://")
            .replacingOccurrences(of: "http://", with: "ws://")
        var query = ultraHd ? "hd=2" : "hd=1"
        if let tok = savedSessionToken,
           let enc = tok.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
            query += "&leo_token=\(enc)"
        }
        guard let url = URL(string: "\(wsBase)/ws/desktop-view?\(query)") else {
            await streamDesktopMjpegFrames(ultraHd: ultraHd, onFrame: onFrame, onStatus: onStatus)
            return
        }

        let wsCfg = URLSessionConfiguration.default
        wsCfg.httpCookieStorage = HTTPCookieStorage.shared
        wsCfg.httpShouldSetCookies = true
        wsCfg.networkServiceType = .responsiveAV
        wsCfg.waitsForConnectivity = false
        let wsSession = URLSession(configuration: wsCfg)
        defer { wsSession.invalidateAndCancel() }

        var wsFailures = 0

        while !Task.isCancelled {
            var req = URLRequest(url: url)
            req.timeoutInterval = 12
            attachAuthHeader(to: &req)

            let task = wsSession.webSocketTask(with: req)
            activeDesktopViewSocket = task
            task.resume()

            let slot = LatestFrameSlot()
            let gotFirst = OSAllocatedState(initial: false)

            let decoderTask = Task.detached(priority: .userInteractive) {
                var lastFrameTime: CFAbsoluteTime = 0
                var smoothedFps: Double = 0
                while let jpegData = await slot.popNext() {
                    guard let rawImg = UIImage(data: jpegData) else { continue }
                    let readyImg: UIImage
                    if #available(iOS 15.0, *), let prep = rawImg.preparingForDisplay() {
                        readyImg = prep
                    } else {
                        readyImg = rawImg
                    }
                    let now = CFAbsoluteTimeGetCurrent()
                    if lastFrameTime > 0 {
                        let dt = max(0.02, now - lastFrameTime)
                        let instFps = min(60.0, 1.0 / dt)
                        smoothedFps = smoothedFps == 0 ? instFps : (smoothedFps * 0.6 + instFps * 0.4)
                    }
                    lastFrameTime = now
                    let fpsVal = smoothedFps
                    await onFrame(readyImg, fpsVal)
                }
            }

            let watchdogTask = Task.detached(priority: .utility) {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                if !gotFirst.get() && !Task.isCancelled {
                    task.cancel(with: .goingAway, reason: nil)
                }
            }

            while !Task.isCancelled {
                do {
                    let message = try await task.receive()
                    switch message {
                    case .data(let frameBytes):
                        if frameBytes.count > 100 {
                            gotFirst.set(true)
                            wsFailures = 0
                            slot.push(frameBytes)
                        }
                    case .string:
                        break
                    @unknown default:
                        break
                    }
                } catch {
                    break
                }
            }

            watchdogTask.cancel()
            slot.close()
            decoderTask.cancel()
            task.cancel(with: .normalClosure, reason: nil)
            if activeDesktopViewSocket === task {
                activeDesktopViewSocket = nil
            }

            if Task.isCancelled { break }

            if gotFirst.get() {
                await onStatus("Reconnecting zero-latency stream...")
                try? await Task.sleep(nanoseconds: 300_000_000)
            } else {
                wsFailures += 1
                if wsFailures >= 2 {
                    await onStatus("Switching to HD stream fallback...")
                    await streamDesktopMjpegFrames(ultraHd: ultraHd, onFrame: onFrame, onStatus: onStatus)
                    break
                }
                try? await Task.sleep(nanoseconds: 400_000_000)
            }
        }
    }

    enum DesktopBrainFrameOutcome {
        case frame(Data, String)
        case unchanged(String)
        case offline
    }

    /// Fetches the latest live 1024px Windows desktop frame from Render RAM (<5ms) with HTTP 304 static-screen deduplication
    /// so GeminiLiveClient can stream continuous 1 FPS live desktop video directly into Leo's brain while Sir talks (`v6.0.0`).
    func fetchDesktopBrainFrame(lastHash: String) async -> DesktopBrainFrameOutcome {
        var path = "/api/desktop/brain-frame.jpg?t=\(Int(Date().timeIntervalSince1970 * 1000))"
        if !lastHash.isEmpty,
           let enc = lastHash.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
            path += "&lastHash=\(enc)"
        }
        guard let url = URL(string: baseURL + path) else {
            return .offline
        }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.timeoutInterval = 4.5
        req.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        attachAuthHeader(to: &req)
        do {
            let (data, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse else { return .offline }
            let hash = http.value(forHTTPHeaderField: "X-Frame-Hash") ?? ""
            if http.statusCode == 304 {
                return .unchanged(hash.isEmpty ? lastHash : hash)
            }
            if http.statusCode == 200, data.count > 100 {
                return .frame(data, hash)
            }
            return .offline
        } catch {
            return .offline
        }
    }

    /// Background chunk-based MJPEG multipart parser (`v6.4.0`):
    /// Appends raw 4 KB-64 KB TCP chunks via O(1) bulk memcpy on a dedicated background OperationQueue
    /// (zero `@MainActor` byte-by-byte stalls!), decodes & force-decompresses JPEG off the UI thread,
    /// and guarantees zero-hang frame delivery even under strict iOS cookie partitioning.
    private final class MjpegChunkStreamParser: NSObject, URLSessionDataDelegate {
        private let crlf2 = Data([0x0D, 0x0A, 0x0D, 0x0A])
        private let boundaryMarker = Data("--leoframe".utf8)
        private var buffer = Data()
        private var expectedLength: Int? = nil
        private var lastFrameTime: CFAbsoluteTime = 0
        private var smoothedFps: Double = 0
        private var gotFirstFrame = false
        private let onFrame: @MainActor (UIImage, Double) -> Void
        private let onStatus: @MainActor (String) -> Void
        private let onFirstFrame: () -> Void
        private let onStreamClosed: (Int?) -> Void

        init(
            onFrame: @escaping @MainActor (UIImage, Double) -> Void,
            onStatus: @escaping @MainActor (String) -> Void,
            onFirstFrame: @escaping () -> Void,
            onStreamClosed: @escaping (Int?) -> Void
        ) {
            self.onFrame = onFrame
            self.onStatus = onStatus
            self.onFirstFrame = onFirstFrame
            self.onStreamClosed = onStreamClosed
            self.buffer.reserveCapacity(196_608)
            super.init()
        }

        func urlSession(
            _ session: URLSession,
            dataTask: URLSessionDataTask,
            didReceive response: URLResponse,
            completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
        ) {
            if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                let code = http.statusCode
                Task { @MainActor in
                    self.onStatus(code == 401 ? "Session locked — reopen Leo" : "Laptop offline (\(code))")
                }
                completionHandler(.cancel)
                onStreamClosed(code)
                return
            }
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            buffer.append(data)
            parseAvailableFrames()
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            let code = (task.response as? HTTPURLResponse)?.statusCode
            onStreamClosed(code)
        }

        private func parseAvailableFrames() {
            var latestJpegToDecode: Data? = nil

            while true {
                if let len = expectedLength {
                    if buffer.count < len {
                        break
                    }
                    let jpegSlice = Data(buffer.prefix(len))
                    buffer.removeSubrange(buffer.startIndex..<buffer.index(buffer.startIndex, offsetBy: len))
                    expectedLength = nil
                    latestJpegToDecode = jpegSlice
                } else {
                    guard let bRange = buffer.range(of: boundaryMarker) else {
                        if buffer.count > 16_384 {
                            // Retain last 32 bytes in case boundary straddles chunk end
                            let keepStart = buffer.index(buffer.endIndex, offsetBy: -32)
                            buffer = Data(buffer[keepStart...])
                        }
                        break
                    }
                    if bRange.lowerBound > buffer.startIndex {
                        buffer.removeSubrange(buffer.startIndex..<bRange.lowerBound)
                    }
                    guard let hEnd = buffer.range(of: crlf2) else {
                        break
                    }
                    let headerData = buffer[buffer.startIndex..<hEnd.lowerBound]
                    buffer.removeSubrange(buffer.startIndex..<hEnd.upperBound)
                    if let headerStr = String(data: headerData, encoding: .ascii) {
                        for line in headerStr.components(separatedBy: "\r\n") {
                            if line.lowercased().hasPrefix("content-length:") {
                                let val = line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)
                                if let parsed = Int(val), parsed > 100 && parsed < 4_500_000 {
                                    expectedLength = parsed
                                    break
                                }
                            }
                        }
                    }
                }
            }

            // Always decode ONLY the newest complete frame in this chunk burst so latency stays 0ms!
            guard let jpegData = latestJpegToDecode,
                  let rawImg = UIImage(data: jpegData) else {
                return
            }
            let readyImg: UIImage
            if #available(iOS 15.0, *), let prepared = rawImg.preparingForDisplay() {
                readyImg = prepared
            } else {
                readyImg = rawImg
            }

            let now = CFAbsoluteTimeGetCurrent()
            if lastFrameTime > 0 {
                let dt = max(0.03, now - lastFrameTime)
                let instFps = min(30.0, 1.0 / dt)
                smoothedFps = smoothedFps == 0 ? instFps : (smoothedFps * 0.65 + instFps * 0.35)
            }
            lastFrameTime = now

            if !gotFirstFrame {
                gotFirstFrame = true
                onFirstFrame()
            }
            let fpsVal = smoothedFps
            Task { @MainActor in
                self.onFrame(readyImg, fpsVal)
            }
        }
    }

    /// Persistent low-latency HD MJPEG live video stream over 1 TCP/TLS connection (`v6.4.0`):
    /// 1) Fires an instant parallel snapshot bootstrap so frame #1 appears in `<250ms`.
    /// 2) Streams whole TCP chunks off `@MainActor` via `MjpegChunkStreamParser` (0 UI freezes!).
    /// 3) Includes `X-Leo-Session` header auth + 3.5s proxy-blocking watchdog with automatic fast keep-alive fallback.
    func streamDesktopMjpegFrames(
        ultraHd: Bool = false,
        customUrl: URL? = nil,
        onFrame: @escaping @MainActor (UIImage, Double) -> Void,
        onStatus: @escaping @MainActor (String) -> Void
    ) async {
        // 1. Instant parallel first-frame bootstrap so tapping Laptop never stays stuck on "Connecting..."
        let bootTask = Task {
            if customUrl != nil { return }
            let boot = await self.fetchDesktopScreenFrame(fast: !ultraHd, hd: ultraHd)
            if let img = boot.image, !Task.isCancelled {
                await onFrame(img, boot.latencyMs > 0 ? min(30.0, 1000.0 / Double(max(60, boot.latencyMs))) : 4.0)
            } else if boot.offline, !Task.isCancelled {
                await onStatus("Laptop waking or connecting...")
            }
        }
        defer { bootTask.cancel() }

        let suffix = ultraHd ? "?hd=2" : "?hd=1"
        guard let url = customUrl ?? URL(string: baseURL + "/api/desktop/stream.mjpeg" + suffix) else {
            await onStatus("Invalid stream URL")
            return
        }

        let opQueue = OperationQueue()
        opQueue.name = "com.praveen.leo.mjpeg"
        opQueue.maxConcurrentOperationCount = 1
        opQueue.qualityOfService = .userInteractive

        var consecutiveStreamFailures = 0

        while !Task.isCancelled {
            let gotStreamFrameFlag = OSAllocatedState(initial: false)
            var req = URLRequest(url: url)
            req.httpMethod = "GET"
            req.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
            req.timeoutInterval = 35
            attachAuthHeader(to: &req)

            let streamClosedCode: Int? = await withCheckedContinuation { continuation in
                var resumed = false
                let finishOnce: (Int?) -> Void = { code in
                    guard !resumed else { return }
                    resumed = true
                    continuation.resume(returning: code)
                }

                let parser = MjpegChunkStreamParser(
                    onFrame: onFrame,
                    onStatus: onStatus,
                    onFirstFrame: {
                        gotStreamFrameFlag.set(true)
                    },
                    onStreamClosed: { code in
                        finishOnce(code)
                    }
                )
                let cfg = URLSessionConfiguration.default
                cfg.httpCookieStorage = HTTPCookieStorage.shared
                cfg.httpShouldSetCookies = true
                cfg.timeoutIntervalForRequest = 35
                cfg.timeoutIntervalForResource = 3600
                let streamSession = URLSession(configuration: cfg, delegate: parser, delegateQueue: opQueue)
                let dataTask = streamSession.dataTask(with: req)
                dataTask.resume()

                // 3.5s first-frame watchdog + cancellation monitor
                Task.detached(priority: .utility) {
                    let deadline = CFAbsoluteTimeGetCurrent() + 3.5
                    while !Task.isCancelled && !resumed {
                        try? await Task.sleep(nanoseconds: 150_000_000)
                        if !gotStreamFrameFlag.get() && CFAbsoluteTimeGetCurrent() > deadline {
                            dataTask.cancel()
                            streamSession.invalidateAndCancel()
                            finishOnce(-999)
                            return
                        }
                    }
                    if Task.isCancelled && !resumed {
                        dataTask.cancel()
                        streamSession.invalidateAndCancel()
                        finishOnce(-1000)
                    }
                }
            }

            if Task.isCancelled { break }

            if streamClosedCode == 401 {
                await onStatus("Session locked — reopen Leo")
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                continue
            }

            if gotStreamFrameFlag.get() {
                consecutiveStreamFailures = 0
                await onStatus("Reconnecting HD stream...")
                try? await Task.sleep(nanoseconds: 350_000_000)
            } else {
                consecutiveStreamFailures += 1
                // Automatic pipelined keep-alive fast-poll fallback when a carrier/proxy blocks multipart MJPEG!
                let rounds = consecutiveStreamFailures >= 2 ? 40 : 12
                for _ in 0..<rounds {
                    if Task.isCancelled { break }
                    let snap = await fetchDesktopScreenFrame(fast: !ultraHd, hd: ultraHd)
                    if let img = snap.image {
                        let fps = min(20.0, 1000.0 / Double(max(60, snap.latencyMs)))
                        await onFrame(img, fps)
                    } else if snap.offline {
                        await onStatus("Laptop offline — retrying...")
                    }
                    try? await Task.sleep(nanoseconds: 120_000_000)
                }
            }
        }
    }

    private final class OSAllocatedState<T> {
        private let lock = NSLock()
        private var value: T
        init(initial: T) { self.value = initial }
        func get() -> T {
            lock.lock()
            defer { lock.unlock() }
            return value
        }
        func set(_ next: T) {
            lock.lock()
            value = next
            lock.unlock()
        }
    }
}
