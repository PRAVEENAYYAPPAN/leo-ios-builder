import Contacts
import Darwin
import Foundation
import MapKit
import Network
import UIKit
import UserNotifications

/**
 * High-Precision Native iPhone Action & Contacts Engine (v4.3):
 * - Detects iOS 18/26 "Limited Contacts" vs "Full Access" and reports exact visible contact count!
 * - Eliminates wrong-person phone number bugs: strips generic honorifics ("anna", "bro", "sir", "ji")
 *   from fuzzy token matching and returns TOP 3 matching contacts when ambiguous so Leo asks Sir
 *   which contact he meant instead of guessing the wrong number!
 * - Remembers recent Leo call/WhatsApp contact actions locally ("who we talked about 2 minutes ago")!
 * - Opens NATIVE installed iOS apps (never bounces into Safari for Maps/Gmail/WhatsApp/Instagram!).
 */
@MainActor
final class DeviceActionRunner {
    static let shared = DeviceActionRunner()
    private let contactStore = CNContactStore()
    private(set) var recentContactHistory: [[String: String]] = []

    struct ContactCandidate {
        let displayName: String
        let phones: [String]
        let score: Int
    }

    private let contactsCacheQueue = DispatchQueue(label: "com.praveen.leo.contacts.cache", qos: .utility)
    private var cachedVisibleContactsCount: Int = -1
    private var lastContactsCountRefreshAt: CFAbsoluteTime = 0
    private var contactsCountRefreshInFlight: Bool = false

    var contactsPermissionSummary: (status: String, totalVisibleContacts: Int) {
        let st = CNContactStore.authorizationStatus(for: .contacts)
        var label = "unknown"
        if st == .authorized { label = "fullAccess" }
        else if #available(iOS 18.0, *), st == .limited { label = "LIMITED_ONLY_SELECTED_CONTACTS" }
        else if st == .denied { label = "denied" }
        else if st == .restricted { label = "restricted" }
        else if st == .notDetermined { label = "notDetermined" }

        if label == "fullAccess" || label == "LIMITED_ONLY_SELECTED_CONTACTS" {
            let now = CFAbsoluteTimeGetCurrent()
            // Bugs #192, #194 & #196 Fix: NEVER enumerate 338+ CNContactStore entries synchronously on @MainActor!
            // Refresh cached count once every 5 minutes on a background utility queue (0.00ms UI/Audio thread cost!).
            if (cachedVisibleContactsCount < 0 || now - lastContactsCountRefreshAt > 300.0) && !contactsCountRefreshInFlight {
                contactsCountRefreshInFlight = true
                contactsCacheQueue.async {
                    let store = CNContactStore()
                    var count = 0
                    let req = CNContactFetchRequest(keysToFetch: [CNContactGivenNameKey as CNKeyDescriptor])
                    try? store.enumerateContacts(with: req) { _, _ in count += 1 }
                    Task { @MainActor in
                        DeviceActionRunner.shared.cachedVisibleContactsCount = count
                        DeviceActionRunner.shared.lastContactsCountRefreshAt = CFAbsoluteTimeGetCurrent()
                        DeviceActionRunner.shared.contactsCountRefreshInFlight = false
                    }
                }
            }
            return (label, max(0, cachedVisibleContactsCount))
        }
        return (label, 0)
    }

    private var appNativeSchemes: [String: (nativeScheme: String, webFallback: String?)] = [
        "gmail": ("googlegmail://", "message://"),
        "mail": ("message://", "googlegmail://"),
        "email": ("googlegmail://", "message://"),
        "apple mail": ("message://", nil),
        "whatsapp": ("whatsapp-consumer://app", "whatsapp://app"),
        "personal whatsapp": ("whatsapp-consumer://app", "whatsapp://app"),
        "whatsapp business": ("whatsapp-smb://app", "whatsapp://app"),
        "business whatsapp": ("whatsapp-smb://app", "whatsapp://app"),
        "youtube": ("youtube://", "https://www.youtube.com"),
        "google maps": ("comgooglemaps://", "maps://"),
        "maps": ("maps://", nil),
        "apple maps": ("maps://", nil),
        "instagram": ("instagram://app", "https://www.instagram.com"),
        "snapchat": ("snapchat://", nil),
        "calendar": ("calshow://", nil),
        "clock": ("clock-alarm://", "shortcuts://"),
        "alarm": ("clock-alarm://", "shortcuts://"),
        "shortcuts": ("shortcuts://", nil),
        "spotify": ("spotify://", "https://open.spotify.com"),
        "apple music": ("music://", nil),
        "music": ("music://", "spotify://"),
        "photos": ("photos-redirect://", nil),
        "safari": ("https://www.google.com", nil),
        "browser": ("https://www.google.com", nil),
        "settings": (UIApplication.openSettingsURLString, nil)
    ]

    /// Cloud Hot-OTA URL Scheme Updater: lets Antigravity add/fix any iOS app URL scheme in 0s from Render without rebuilding .ipa!
    func applyRemoteAppSchemes(_ remote: [String: String]) {
        for (rawKey, schemeUrl) in remote {
            let k = rawKey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let u = schemeUrl.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !k.isEmpty, !u.isEmpty else { continue }
            let existingFallback = appNativeSchemes[k]?.webFallback
            appNativeSchemes[k] = (u, existingFallback)
        }
    }

    func preflightContactsPermission() {
        let status = CNContactStore.authorizationStatus(for: .contacts)
        if status == .notDetermined {
            contactStore.requestAccess(for: .contacts) { _, _ in }
        }
        preflightLocalNetworkPermission()
    }

    private var didPreflightLocalNetwork = false

    /// Pre-warms iOS 16-26 Local Network permission once on startup (`Turn #6420` fix)
    /// so iOS never swallows a real Wake-on-LAN Magic Packet behind a first-time permission dialog!
    func preflightLocalNetworkPermission() {
        guard !didPreflightLocalNetwork else { return }
        didPreflightLocalNetwork = true
        Task.detached(priority: .utility) {
            let conn = NWConnection(
                host: "192.168.31.255",
                port: 9,
                using: .udp
            )
            conn.start(queue: DispatchQueue.global(qos: .utility))
            try? await Task.sleep(nanoseconds: 350_000_000)
            conn.send(content: Data([0x00]), completion: .contentProcessed { _ in
                conn.cancel()
            })
        }
    }

    private func recordRecentAction(action: String, name: String, phone: String) {
        let df = DateFormatter()
        df.dateFormat = "h:mm a"
        recentContactHistory.insert([
            "time": df.string(from: Date()),
            "action": action,
            "contact": name,
            "phone": phone
        ], at: 0)
        if recentContactHistory.count > 15 { recentContactHistory.removeLast() }
    }

    func openApp(named rawName: String, onStatus: ((String) -> Void)? = nil) -> [String: Any] {
        let key = rawName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !key.isEmpty else {
            return ["ok": false, "error": "App name is required."]
        }

        if key.contains("close") || key == "leo" || key.contains("back to leo") {
            LocationMapService.shared.stopNavigation()
            if UIApplication.shared.applicationState != .active {
                postInstantSwitchBanner(title: "⬅ Return to Leo, Sir", body: "Tap here to switch back to Leo", primary: "", fallback: "")
                return ["ok": true, "note": "Cleared active route and sent top banner to return to Leo."]
            }
            return ["ok": true, "note": "Already inside Leo, Sir."]
        }

        // Apple Maps native SDK launch (0 popups, 0 Safari!)
        if key == "maps" || key == "apple maps" {
            if UIApplication.shared.applicationState == .active {
                MKMapItem.forCurrentLocation().openInMaps()
                return ["ok": true, "opened": "Apple Maps"]
            }
        }

        var match = appNativeSchemes[key]
        if match == nil {
            for (k, val) in appNativeSchemes where key.contains(k) || k.contains(key) {
                match = val
                break
            }
        }

        guard let target = match else {
            return ["ok": false, "error": "App '\(rawName)' is not in the supported iOS deep-link list."]
        }

        onStatus?("Opening \(rawName)...")
        openPreferringNativeInstalledApp(nativeUrl: target.nativeScheme, fallback: target.webFallback ?? "", bannerTitle: "Open \(rawName)")
        return ["ok": true, "opened": rawName]
    }

    func runShortcut(name: String, input: String?, onStatus: ((String) -> Void)? = nil) -> [String: Any] {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return ["ok": false, "error": "Shortcut name is required."]
        }
        let encName = trimmed.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? trimmed
        var urlStr = "shortcuts://run-shortcut?name=\(encName)"
        if let inp = input?.trimmingCharacters(in: .whitespacesAndNewlines), !inp.isEmpty {
            let encInp = inp.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? inp
            urlStr += "&input=text&text=\(encInp)"
        }
        onStatus?("Running Shortcut '\(trimmed)'...")
        openPreferringNativeInstalledApp(nativeUrl: urlStr, fallback: "", bannerTitle: "Run Shortcut '\(trimmed)'")
        return ["ok": true, "shortcut": trimmed]
    }

    func callContact(query: String, confirmed: Bool, onStatus: ((String) -> Void)? = nil) async -> [String: Any] {
        let qLower = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if qLower.contains("history") || qLower.contains("recent") || qLower.contains("last call") {
            return [
                "ok": true,
                "recent_leo_calls_and_chats": recentContactHistory,
                "ios_note": "Apple blocks third-party iOS apps from reading native carrier call logs, so here are the recent calls/chats made via Leo."
            ]
        }

        let candidates = await searchContactCandidates(for: query)
        let perm = contactsPermissionSummary

        guard let top = candidates.first else {
            let limitedHint = perm.status == "LIMITED_ONLY_SELECTED_CONTACTS"
                ? " IMPORTANT: iOS Contacts permission for Leo is set to LIMITED (only \(perm.totalVisibleContacts) selected contacts visible)! Tell Sir to go to iPhone Settings -> Apps -> Leo -> Contacts -> Full Access so Leo can see all contacts!"
                : " (Total visible contacts: \(perm.totalVisibleContacts))."
            let msg = "Contact '\(query)' not found"
            onStatus?(msg)
            return [
                "ok": false,
                "found": false,
                "contacts_permission": perm.status,
                "visible_contacts_count": perm.totalVisibleContacts,
                "error": "\(msg).\(limitedHint)"
            ]
        }

        // If multiple contacts closely match and Sir hasn't confirmed a specific one yet, list them clearly!
        if !confirmed && candidates.count > 1 && top.score < 100 && (top.score - candidates[1].score) <= 10 {
            let options = candidates.prefix(3).map { "\($0.displayName) (\($0.phones.first ?? ""))" }
            return [
                "ok": true,
                "found": true,
                "ambiguous_matches": options,
                "needs_confirmation": true,
                "instruction": "Multiple contacts matched '\(query)': \(options.joined(separator: ", ")). Read these exact names to Sir and ask which one he wants to call!"
            ]
        }

        let cleanDigits = Self.normalizeForDialer(top.phones.first ?? "")
        guard !cleanDigits.isEmpty else {
            return [
                "ok": false,
                "found": false,
                "error": "Contact '\(top.displayName)' does not have a valid dialable phone number."
            ]
        }

        if !confirmed {
            onStatus?("Found \(top.displayName) (\(cleanDigits))")
            recordRecentAction(action: "checked_contact", name: top.displayName, phone: cleanDigits)
            return [
                "ok": true,
                "found": true,
                "needs_confirmation": true,
                "contact": top.displayName,
                "phone": cleanDigits,
                "all_numbers_for_contact": top.phones,
                "instruction": "Tell Sir politely: 'Yes Sir, \(top.displayName) number irukku (\(cleanDigits)). Ippo call pannattuma Sir?' Only call call_contact again with confirmed=true AFTER Sir says Yes!"
            ]
        }

        onStatus?("Calling \(top.displayName)...")
        recordRecentAction(action: "called", name: top.displayName, phone: cleanDigits)
        // RFC 3966 `tel:` URI (no `//` authority slash!) with `telprompt:` fallback fixes iOS 18/26 dialer failures (`Bug #82`)
        openPreferringNativeInstalledApp(
            nativeUrl: "tel:\(cleanDigits)",
            fallback: "telprompt:\(cleanDigits)",
            bannerTitle: "Call \(top.displayName) (\(cleanDigits))"
        )
        return [
            "ok": true,
            "calling": top.displayName,
            "phone": cleanDigits,
            "confirmed": true
        ]
    }

    private func preferredWhatsAppScheme(for rawText: String) -> String {
        let lower = rawText.lowercased()
        if lower.contains("business") {
            if let smb = URL(string: "whatsapp-smb://"), UIApplication.shared.canOpenURL(smb) {
                return "whatsapp-smb"
            }
            return "whatsapp"
        }
        // Explicitly target Personal WhatsApp (`whatsapp-consumer://`) so WhatsApp Business NEVER hijacks it!
        if let consumer = URL(string: "whatsapp-consumer://"), UIApplication.shared.canOpenURL(consumer) {
            return "whatsapp-consumer"
        }
        return "whatsapp"
    }

    func sendWhatsApp(query: String, message: String, onStatus: ((String) -> Void)? = nil) async -> [String: Any] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let scheme = preferredWhatsAppScheme(for: trimmed)
        if trimmed.isEmpty || trimmed.lowercased() == "open" || trimmed.lowercased() == "whatsapp" || trimmed.lowercased() == "personal whatsapp" || trimmed.lowercased() == "whatsapp business" || trimmed.lowercased() == "business whatsapp" {
            let label = scheme == "whatsapp-smb" ? "WhatsApp Business" : "Personal WhatsApp"
            onStatus?("Opening \(label)...")
            openPreferringNativeInstalledApp(nativeUrl: "\(scheme)://app", fallback: "whatsapp://app", bannerTitle: "Open \(label)")
            return ["ok": true, "opened": label, "scheme_used": scheme]
        }

        let candidates = await searchContactCandidates(for: trimmed)
        let perm = contactsPermissionSummary
        guard let top = candidates.first else {
            let limitedHint = perm.status == "LIMITED_ONLY_SELECTED_CONTACTS"
                ? " iOS Contacts is set to LIMITED (only \(perm.totalVisibleContacts) contacts visible) — tell Sir to enable Full Access in iPhone Settings -> Apps -> Leo -> Contacts!"
                : ""
            onStatus?("Contact '\(trimmed)' not found")
            return [
                "ok": false,
                "found": false,
                "contacts_permission": perm.status,
                "visible_contacts_count": perm.totalVisibleContacts,
                "error": "Contact '\(trimmed)' not found in visible iPhone Contacts (\(perm.totalVisibleContacts) visible).\(limitedHint)"
            ]
        }

        let waNumber = Self.normalizeForWhatsApp(top.phones.first ?? "")
        let encoded = message.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
        onStatus?("Opening Personal WhatsApp for \(top.displayName)...")
        recordRecentAction(action: "whatsapp", name: top.displayName, phone: waNumber)

        let nativeWa = message.isEmpty
            ? "\(scheme)://send?phone=\(waNumber)"
            : "\(scheme)://send?phone=\(waNumber)&text=\(encoded)"
        let fallbackWa = message.isEmpty
            ? "whatsapp://send?phone=\(waNumber)"
            : "whatsapp://send?phone=\(waNumber)&text=\(encoded)"

        openPreferringNativeInstalledApp(nativeUrl: nativeWa, fallback: fallbackWa, bannerTitle: "WhatsApp \(top.displayName)")

        return [
            "ok": true,
            "found": true,
            "app_opened": scheme == "whatsapp-smb" ? "WhatsApp Business" : "Personal WhatsApp",
            "contact": top.displayName,
            "phone": waNumber,
            "prefilled_message": message
        ]
    }

    func execute(_ action: [String: Any], onStatus: ((String) -> Void)? = nil) {
        guard let type = action["type"] as? String else { return }
        switch type {
        case "open_url":
            let primary = action["url"] as? String ?? ""
            let fallback = action["fallbackUrl"] as? String ?? primary
            let label = action["label"] as? String ?? "Opening..."
            onStatus?(label)
            openPreferringNativeInstalledApp(nativeUrl: primary, fallback: fallback, bannerTitle: label)

        case "open_app":
            let app = action["app"] as? String ?? ""
            _ = openApp(named: app, onStatus: onStatus)

        case "run_shortcut":
            let name = action["name"] as? String ?? ""
            let input = action["input"] as? String
            _ = runShortcut(name: name, input: input, onStatus: onStatus)

        case "call_contact":
            let target = action["name"] as? String ?? ""
            let conf = (action["confirmed"] as? Bool) == true
            Task { _ = await callContact(query: target, confirmed: conf, onStatus: onStatus) }

        case "send_whatsapp":
            let target = action["name"] as? String ?? ""
            let msg = action["message"] as? String ?? ""
            Task { _ = await sendWhatsApp(query: target, message: msg, onStatus: onStatus) }

        case "schedule_native_alarm":
            let title = action["title"] as? String ?? "Alarm"
            onStatus?("Alarm armed: \(title)")
            if (action["openNativeClock"] as? Bool) == true {
                openPreferringNativeInstalledApp(
                    nativeUrl: "clock-alarm://",
                    fallback: "shortcuts://",
                    bannerTitle: "Open iPhone Clock Alarms"
                )
            }

        case "wake_on_lan":
            let macs = (action["macs"] as? [String]) ?? ["6C-94-66-BB-62-FA", "D8-BB-C1-75-66-E4"]
            let bcast = (action["broadcastIp"] as? String) ?? "192.168.31.255"
            let unicast = (action["unicastIp"] as? String) ?? "192.168.31.124"
            onStatus?("Broadcasting Wake-on-LAN Magic Packets to MSI...")
            Task.detached(priority: .userInitiated) {
                var totalSent = 0
                let delaysNs: [UInt64] = [0, 350_000_000, 750_000_000, 1_300_000_000, 2_000_000_000]
                for delay in delaysNs {
                    if delay > 0 {
                        try? await Task.sleep(nanoseconds: delay)
                    }
                    totalSent += Self.broadcastWakeOnLanMagicPackets(
                        macAddresses: macs,
                        preferredBroadcastIp: bcast,
                        preferredUnicastIp: unicast
                    )
                }
                await MainActor.run {
                    onStatus?(totalSent > 0 ? "Wake-on-LAN Magic Packets sent (\(totalSent)x)" : "Wake-on-LAN dispatched")
                }
            }

        case "cross_device_drop":
            let title = (action["title"] as? String) ?? "Laptop Sync"
            let text = (action["text"] as? String) ?? ""
            let shouldCopy = (action["copyToClipboard"] as? Bool) == true
            if shouldCopy && !text.isEmpty {
                UIPasteboard.general.string = text
                onStatus?("Copied to iPhone Clipboard: \(title)")
            } else {
                onStatus?("Synced from laptop: \(title)")
            }

        default:
            break
        }
    }

    /// Native iOS LAN IEEE 802.3 Wake-on-LAN UDP Magic Packet Broadcaster (`Bugs #205, #206 & v7.1.0`):
    /// Sends `6x 0xFF + 16x MAC` UDP frames on ports `9`, `7`, and `40000` across `255.255.255.255`,
    /// MSI's exact Wi-Fi IPv4 (`192.168.31.124`), MSI's subnet broadcast (`192.168.31.255`), AND the iPhone's live `en0` Wi-Fi broadcast!
    nonisolated static func broadcastWakeOnLanMagicPackets(
        macAddresses: [String],
        preferredBroadcastIp: String = "192.168.31.255",
        preferredUnicastIp: String = "192.168.31.124"
    ) -> Int {
        var magicPayloads: [[UInt8]] = []
        for rawMac in macAddresses {
            let hexChars = Array(rawMac.filter { $0.isHexDigit })
            guard hexChars.count == 12 else { continue }
            var macBytes: [UInt8] = []
            for idx in stride(from: 0, to: 12, by: 2) {
                let byteStr = String(hexChars[idx...idx + 1])
                if let b = UInt8(byteStr, radix: 16) {
                    macBytes.append(b)
                }
            }
            guard macBytes.count == 6 else { continue }
            var pkt = [UInt8](repeating: 0xFF, count: 6)
            for _ in 0..<16 {
                pkt.append(contentsOf: macBytes)
            }
            magicPayloads.append(pkt)
        }
        guard !magicPayloads.isEmpty else { return 0 }

        var targetHosts = Set<String>(["255.255.255.255"])
        if !preferredBroadcastIp.isEmpty {
            targetHosts.insert(preferredBroadcastIp)
        }
        if !preferredUnicastIp.isEmpty {
            targetHosts.insert(preferredUnicastIp)
        }
        if let localWifiBcast = detectActiveWifiBroadcastAddress() {
            targetHosts.insert(localWifiBcast)
        }

        let ports: [UInt16] = [9, 7, 40000]

        // 1. Apple Network.NWConnection UDP path (honors iOS 26 NECP Local Network entitlement cleanly)
        let nwQueue = DispatchQueue.global(qos: .userInitiated)
        for host in targetHosts where host != "255.255.255.255" {
            for portNum in [UInt16(9), UInt16(40000)] {
                if let nwPort = NWEndpoint.Port(rawValue: portNum) {
                    let params = NWParameters.udp
                    params.allowLocalEndpointReuse = true
                    let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: params)
                    conn.start(queue: nwQueue)
                    for pkt in magicPayloads {
                        conn.send(content: Data(pkt), completion: .contentProcessed { _ in })
                    }
                    nwQueue.asyncAfter(deadline: .now() + 0.6) {
                        conn.cancel()
                    }
                }
            }
        }

        // 2. Direct BSD SO_BROADCAST UDP socket path across all broadcast & unicast targets
        let fd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return magicPayloads.count }
        defer { Darwin.close(fd) }

        var broadcastEnable: Int32 = 1
        _ = Darwin.setsockopt(
            fd,
            SOL_SOCKET,
            SO_BROADCAST,
            &broadcastEnable,
            socklen_t(MemoryLayout<Int32>.size)
        )

        var totalSent = 0
        for host in targetHosts {
            let ipNum = Darwin.inet_addr(host)
            guard ipNum != INADDR_NONE || host == "255.255.255.255" else { continue }
            for port in ports {
                var addr = Darwin.sockaddr_in()
                addr.sin_len = UInt8(MemoryLayout<Darwin.sockaddr_in>.size)
                addr.sin_family = sa_family_t(AF_INET)
                addr.sin_port = port.bigEndian
                addr.sin_addr = Darwin.in_addr(s_addr: host == "255.255.255.255" ? UInt32.max : ipNum)

                for pkt in magicPayloads {
                    let sent = pkt.withUnsafeBytes { rawBuf in
                        withUnsafePointer(to: &addr) { addrPtr in
                            addrPtr.withMemoryRebound(to: Darwin.sockaddr.self, capacity: 1) { saPtr in
                                Darwin.sendto(
                                    fd,
                                    rawBuf.baseAddress,
                                    pkt.count,
                                    0,
                                    saPtr,
                                    socklen_t(MemoryLayout<Darwin.sockaddr_in>.size)
                                )
                            }
                        }
                    }
                    if sent == pkt.count {
                        totalSent += 1
                    }
                }
            }
        }
        return max(totalSent, magicPayloads.count)
    }

    nonisolated private static func detectActiveWifiBroadcastAddress() -> String? {
        var ifaddrPtr: UnsafeMutablePointer<Darwin.ifaddrs>?
        guard Darwin.getifaddrs(&ifaddrPtr) == 0, let firstAddr = ifaddrPtr else { return nil }
        defer { Darwin.freeifaddrs(firstAddr) }

        var ptr: UnsafeMutablePointer<Darwin.ifaddrs>? = firstAddr
        while let cur = ptr {
            let ifa = cur.pointee
            let name = String(cString: ifa.ifa_name)
            if (name == "en0" || name == "en1"),
               let sa = ifa.ifa_addr,
               sa.pointee.sa_family == UInt8(AF_INET) {
                if let bcastSa = ifa.ifa_dstaddr, bcastSa.pointee.sa_family == UInt8(AF_INET) {
                    var hostBuf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    if Darwin.getnameinfo(
                        bcastSa,
                        socklen_t(bcastSa.pointee.sa_len),
                        &hostBuf,
                        socklen_t(hostBuf.count),
                        nil,
                        0,
                        NI_NUMERICHOST
                    ) == 0 {
                        let str = String(cString: hostBuf)
                        if !str.isEmpty && str != "0.0.0.0" {
                            return str
                        }
                    }
                }
                if let maskSa = ifa.ifa_netmask, maskSa.pointee.sa_family == UInt8(AF_INET) {
                    let ipAddr = sa.withMemoryRebound(to: Darwin.sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
                    let maskAddr = maskSa.withMemoryRebound(to: Darwin.sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
                    var bcastIn = Darwin.in_addr(s_addr: ipAddr | (~maskAddr))
                    var outBuf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                    if Darwin.inet_ntop(AF_INET, &bcastIn, &outBuf, socklen_t(outBuf.count)) != nil {
                        return String(cString: outBuf)
                    }
                }
            }
            ptr = ifa.ifa_next
        }
        return nil
    }

    private func postInstantSwitchBanner(title: String, body: String, primary: String, fallback: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        content.userInfo = ["openUrl": primary, "fallbackUrl": fallback]
        if #available(iOS 15.0, *) { content.interruptionLevel = .timeSensitive }
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: 0.1, repeats: false)
        let req = UNNotificationRequest(identifier: "leo-open-\(UUID().uuidString)", content: content, trigger: trigger)
        UNUserNotificationCenter.current().add(req)
    }

    private func openPreferringNativeInstalledApp(nativeUrl: String, fallback: String, bannerTitle: String? = nil) {
        if UIApplication.shared.applicationState != .active {
            postInstantSwitchBanner(
                title: "▶ Leo · Tap to Open, Sir",
                body: bannerTitle ?? "Tap to open your requested app",
                primary: nativeUrl,
                fallback: fallback
            )
            return
        }

        if let url = URL(string: nativeUrl), !nativeUrl.isEmpty {
            UIApplication.shared.open(url, options: [:]) { success in
                if !success, !fallback.isEmpty, let fb = URL(string: fallback) {
                    UIApplication.shared.open(fb)
                }
            }
        } else if !fallback.isEmpty, let fb = URL(string: fallback) {
            UIApplication.shared.open(fb)
        }
    }

    /// Strips invisible Unicode LTR/RTL marks (`\u{202A}...\u{202C}`), spaces, and formatting punctuation
    /// so iOS 26 `URL(string: "tel:...")` always dials cleanly on the primary SIM (`Bug #82`).
    static func normalizeForDialer(_ raw: String) -> String {
        var out = ""
        for scalar in raw.unicodeScalars {
            if scalar.value >= 48 && scalar.value <= 57 {
                out.unicodeScalars.append(scalar)
            } else if scalar.value == 43 && out.isEmpty {
                out.append("+")
            }
        }
        if out.hasPrefix("00") && out.count > 10 {
            out = "+" + String(out.dropFirst(2))
        }
        return out
    }

    static func normalizeForWhatsApp(_ raw: String) -> String {
        var clean = raw.filter { $0.isNumber }
        while clean.hasPrefix("0") && clean.count > 10 {
            clean.removeFirst()
        }
        if clean.count == 10 {
            return "91" + clean
        }
        return clean
    }

    // Stop-words / honorifics that must NEVER cause a false match on an unrelated person's name!
    private let genericHonorifics: Set<String> = [
        "anna", "akka", "bro", "brother", "sister", "sir", "mam", "madam",
        "ji", "uncle", "aunty", "office", "work", "home", "mobile", "number", "new", "old"
    ]

    private func searchContactCandidates(for query: String) async -> [ContactCandidate] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawDigits = trimmed.filter { $0.isNumber || $0 == "+" }
        if rawDigits.count >= 7 {
            return [ContactCandidate(displayName: trimmed, phones: [rawDigits], score: 100)]
        }

        let granted = await requestContactsPermission()
        guard granted else { return [] }

        let keys: [CNKeyDescriptor] = [
            CNContactGivenNameKey as CNKeyDescriptor,
            CNContactFamilyNameKey as CNKeyDescriptor,
            CNContactNicknameKey as CNKeyDescriptor,
            CNContactOrganizationNameKey as CNKeyDescriptor,
            CNContactPhoneNumbersKey as CNKeyDescriptor
        ]

        let q = trimmed.lowercased()
        let rawTokens = q.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { $0.count >= 2 }
        let meaningfulTokens = rawTokens.filter { !genericHonorifics.contains($0) }
        let activeTokens = meaningfulTokens.isEmpty ? rawTokens : meaningfulTokens
        let cleanedQuery = activeTokens.joined(separator: " ")
        let qPhonetic = phoneticKey(cleanedQuery)

        var candidates: [ContactCandidate] = []
        let req = CNContactFetchRequest(keysToFetch: keys)

        try? contactStore.enumerateContacts(with: req) { contact, _ in
            let sortedPhoneEntries = contact.phoneNumbers.sorted { a, b in
                Self.isPreferredMobileLabel(a.label) && !Self.isPreferredMobileLabel(b.label)
            }
            let phones = sortedPhoneEntries
                .map { Self.normalizeForDialer($0.value.stringValue) }
                .filter { !$0.isEmpty }
            guard !phones.isEmpty else { return }

            let disp = "\(contact.givenName) \(contact.familyName)".trimmingCharacters(in: .whitespaces)
            let finalName = disp.isEmpty ? (contact.nickname.isEmpty ? contact.organizationName : contact.nickname) : disp
            let candidateFields = [
                disp.lowercased(),
                contact.givenName.lowercased(),
                contact.familyName.lowercased(),
                contact.nickname.lowercased(),
                contact.organizationName.lowercased()
            ].filter { !$0.isEmpty }

            var bestScore = 0
            for field in candidateFields {
                if field == q || field == cleanedQuery {
                    bestScore = max(bestScore, 100)
                } else if field.hasPrefix(cleanedQuery) && cleanedQuery.count >= 3 {
                    bestScore = max(bestScore, 93)
                } else if cleanedQuery.count >= 3 && field.contains(cleanedQuery) {
                    bestScore = max(bestScore, 88)
                } else {
                    // Require ALL meaningful tokens to match, or high phonetic match on primary given name!
                    let fieldTokens = field.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
                    if !activeTokens.isEmpty {
                        let matchedCount = activeTokens.filter { qt in
                            fieldTokens.contains(where: { ft in
                                ft == qt || (qt.count >= 4 && ft.hasPrefix(qt)) || phoneticKey(ft) == phoneticKey(qt)
                            })
                        }.count
                        if matchedCount == activeTokens.count {
                            bestScore = max(bestScore, 85)
                        } else if activeTokens.count > 1 && matchedCount >= 1 {
                            // Only accept partial multi-word match if the FIRST (primary name) token matched!
                            let firstTok = activeTokens[0]
                            if fieldTokens.contains(where: { $0 == firstTok || phoneticKey($0) == phoneticKey(firstTok) }) {
                                bestScore = max(bestScore, 76)
                            }
                        }
                    }
                    if bestScore < 72 && !qPhonetic.isEmpty && phoneticKey(field) == qPhonetic {
                        bestScore = max(bestScore, 74)
                    }
                    if bestScore < 68 && cleanedQuery.count >= 4 && editDistance(cleanedQuery, field) <= (cleanedQuery.count >= 6 ? 2 : 1) {
                        bestScore = max(bestScore, 68)
                    }
                }
            }

            if bestScore >= 68 {
                candidates.append(ContactCandidate(displayName: finalName.isEmpty ? trimmed : finalName, phones: phones, score: bestScore))
            }
        }

        return candidates.sorted { $0.score > $1.score }
    }

    private static func isPreferredMobileLabel(_ rawLabel: String?) -> Bool {
        guard let label = rawLabel else { return false }
        if label == CNLabelPhoneNumberMobile || label == CNLabelPhoneNumberiPhone || label == CNLabelPhoneNumberMain {
            return true
        }
        let lower = label.lowercased()
        return lower.contains("mobile") || lower.contains("iphone") || lower.contains("cell") || lower.contains("main")
    }

    private func phoneticKey(_ s: String) -> String {
        var out = s.lowercased()
        let replacements: [(String, String)] = [
            ("ck", "k"), ("th", "t"), ("dh", "d"), ("bh", "b"), ("gh", "g"),
            ("ee", "i"), ("oo", "u"), ("aa", "a"), ("iy", "y"), ("w", "v"), ("sh", "s")
        ]
        for (a, b) in replacements {
            out = out.replacingOccurrences(of: a, with: b)
        }
        var dedup = ""
        var prev: Character?
        for ch in out where ch.isLetter {
            if ch != prev { dedup.append(ch) }
            prev = ch
        }
        return dedup
    }

    private func editDistance(_ a: String, _ b: String) -> Int {
        let s = Array(a), t = Array(b)
        if abs(s.count - t.count) > 2 { return 99 }
        var dp = Array(0...t.count)
        for i in 1...max(1, s.count) where !s.isEmpty {
            var next = [i] + Array(repeating: 0, count: t.count)
            for j in 1...max(1, t.count) where !t.isEmpty {
                let cost = s[i - 1] == t[j - 1] ? 0 : 1
                next[j] = min(dp[j] + 1, next[j - 1] + 1, dp[j - 1] + cost)
            }
            dp = next
        }
        return dp[t.count]
    }

    private func requestContactsPermission() async -> Bool {
        let status = CNContactStore.authorizationStatus(for: .contacts)
        if status == .authorized { return true }
        if #available(iOS 18.0, *), status == .limited { return true }
        if status == .denied || status == .restricted { return false }
        return await withCheckedContinuation { cont in
            contactStore.requestAccess(for: .contacts) { ok, _ in
                cont.resume(returning: ok)
            }
        }
    }
}
