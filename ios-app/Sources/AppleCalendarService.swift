import EventKit
import Foundation

/**
 * Zero-setup Native iPhone Calendar (EventKit) Integration.
 * Supports iOS 16 -> iOS 26+ (.fullAccess & .authorized) to read today's/upcoming
 * meetings and schedule new Calendar events hands-free in < 30ms.
 */
@MainActor
final class AppleCalendarService {
    static let shared = AppleCalendarService()
    private let store = EKEventStore()

    private let isoFractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private let isoStandard = ISO8601DateFormatter()

    private func ensureCalendarAccess() async -> Bool {
        let status = EKEventStore.authorizationStatus(for: .event)
        if status == .authorized { return true }
        if #available(iOS 17.0, *), status == .fullAccess { return true }
        if status == .denied || status == .restricted { return false }

        if #available(iOS 17.0, *) {
            return (try? await store.requestFullAccessToEvents()) ?? false
        } else {
            return await withCheckedContinuation { cont in
                store.requestAccess(to: .event) { ok, _ in
                    cont.resume(returning: ok)
                }
            }
        }
    }

    func handleTool(args: [String: Any]) async -> [String: Any] {
        let granted = await ensureCalendarAccess()
        guard granted else {
            return [
                "ok": false,
                "error": "Calendar permission not granted. Ask Sir to enable Calendars for Leo in iPhone Settings."
            ]
        }

        let action = (args["action"] as? String ?? "list").lowercased()
        if action == "add" {
            return addEvent(args: args)
        }
        let days = max(1, min(14, args["days_ahead"] as? Int ?? 2))
        return listEvents(daysAhead: days)
    }

    private func listEvents(daysAhead: Int) -> [String: Any] {
        let start = Calendar.current.startOfDay(for: Date())
        let end = Calendar.current.date(byAdding: .day, value: daysAhead, to: start) ?? Date().addingTimeInterval(86400 * 2)
        let predicate = store.predicateForEvents(withStart: start, end: end, calendars: nil)
        let events = store.events(matching: predicate).sorted { $0.startDate < $1.startDate }

        let df = DateFormatter()
        df.dateFormat = "EEE, MMM d · h:mm a"

        let mapped: [[String: Any]] = events.prefix(15).map { ev in
            [
                "title": ev.title ?? "Untitled Event",
                "start": df.string(from: ev.startDate),
                "end": df.string(from: ev.endDate),
                "allDay": ev.isAllDay,
                "location": ev.location ?? ""
            ]
        }

        return [
            "ok": true,
            "count": mapped.count,
            "events": mapped
        ]
    }

    private func addEvent(args: [String: Any]) -> [String: Any] {
        let title = (args["title"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else {
            return ["ok": false, "error": "Event title is required."]
        }

        var startDate: Date?
        if let iso = args["start_iso"] as? String, !iso.isEmpty {
            startDate = isoFractional.date(from: iso) ?? isoStandard.date(from: iso)
        }
        if startDate == nil, let mins = args["in_minutes"] as? Double, mins > 0 {
            startDate = Date().addingTimeInterval(mins * 60.0)
        } else if startDate == nil, let minsInt = args["in_minutes"] as? Int, minsInt > 0 {
            startDate = Date().addingTimeInterval(Double(minsInt) * 60.0)
        }
        let finalStart = startDate ?? Date().addingTimeInterval(3600)
        let durationMins = Double(args["duration_minutes"] as? Int ?? 30)
        let finalEnd = finalStart.addingTimeInterval(max(10, durationMins) * 60.0)

        guard let targetCalendar = store.defaultCalendarForNewEvents ?? store.calendars(for: .event).first(where: { $0.allowsContentModifications }) else {
            return ["ok": false, "error": "No writable Calendar found on iPhone."]
        }

        // Proactive Schedule Conflict Check (Bug #9)
        let conflictPred = store.predicateForEvents(
            withStart: finalStart.addingTimeInterval(-15 * 60),
            end: finalEnd.addingTimeInterval(15 * 60),
            calendars: nil
        )
        let overlapping = store.events(matching: conflictPred).filter { !$0.isAllDay }

        let event = EKEvent(eventStore: store)
        event.title = title
        event.startDate = finalStart
        event.endDate = finalEnd
        if let notes = args["notes"] as? String, !notes.isEmpty {
            event.notes = notes
        }
        event.calendar = targetCalendar
        event.addAlarm(EKAlarm(relativeOffset: -10 * 60)) // 10-min pre-meeting alert

        do {
            try store.save(event, span: .thisEvent)
            let df = DateFormatter()
            df.dateFormat = "EEE, MMM d · h:mm a"
            var result: [String: Any] = [
                "ok": true,
                "created": true,
                "title": title,
                "scheduled_for": df.string(from: finalStart),
                "duration_minutes": Int(durationMins)
            ]
            if !overlapping.isEmpty {
                let conflictNames = overlapping.prefix(3).map { "\($0.title ?? "Event") (\(df.string(from: $0.startDate)))" }
                result["schedule_conflict_warning"] = "Overlaps with existing calendar event(s): \(conflictNames.joined(separator: ", ")). Politely inform Sir!"
            }
            return result
        } catch {
            return ["ok": false, "error": error.localizedDescription]
        }
    }
}
