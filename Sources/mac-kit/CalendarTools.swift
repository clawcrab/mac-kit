import Foundation

// MARK: - Calendar and reminder tool logic (no EventKit in here)

let calendarDefaultLimit = 5
let calendarMaxLimit = 50
private let maxTitleLength = 200
private let maxNotesLength = 300
private let maxFullNotesLength = 5000
private let maxRangeDays = 366

struct CalendarToolError: Error {
    let code: String
    let message: String

    static func invalid(_ message: String) -> CalendarToolError { .init(code: "invalid_args", message: message) }
    static func notFound(_ message: String) -> CalendarToolError { .init(code: "not_found", message: message) }

    var json: String { calendarJSON(["error": ["code": code, "message": message]]) }
}

func calendarJSON(_ object: [String: Any]) -> String {
    let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
    return data.map { String(decoding: $0, as: UTF8.self) } ?? "{}"
}

// MARK: - Arguments

/// Strict on purpose: a misspelled or mistyped argument is an error, never
/// silently dropped (a dropped `calendar_id` would write to the wrong calendar,
/// and `confirm: "true"` is not a confirmation).
struct CalendarArguments {
    private let values: [String: Any]

    init(_ raw: [String: Any], allowed: Set<String>) throws {
        let unknown = raw.keys.filter { !allowed.contains($0) }.sorted()
        guard unknown.isEmpty else {
            throw CalendarToolError.invalid("Unknown argument(s): \(unknown.joined(separator: ", ")). Allowed: \(allowed.sorted().joined(separator: ", ")).")
        }
        values = raw.filter { !($0.value is NSNull) }
    }

    func string(_ key: String) throws -> String? {
        guard let value = values[key] else { return nil }
        guard let string = value as? String else { throw CalendarToolError.invalid("\"\(key)\" must be a string.") }
        return string
    }

    func requiredString(_ key: String) throws -> String {
        guard let value = try string(key), !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw CalendarToolError.invalid("\"\(key)\" is required.")
        }
        return value
    }

    /// A field that may be left out but not emptied.
    func nonEmptyString(_ key: String) throws -> String? {
        try string(key) == nil ? nil : requiredString(key)
    }

    func strings(_ key: String) throws -> [String]? {
        guard let value = values[key] else { return nil }
        guard let array = value as? [Any], let strings = array as? [String], !strings.isEmpty else {
            throw CalendarToolError.invalid("\"\(key)\" must be a non-empty array of strings.")
        }
        return strings
    }

    func bool(_ key: String) throws -> Bool? {
        guard let value = values[key] else { return nil }
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
            throw CalendarToolError.invalid("\"\(key)\" must be true or false.")
        }
        return number.boolValue
    }

    func int(_ key: String, min: Int) throws -> Int? {
        guard let value = values[key] else { return nil }
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              let int = Int(exactly: number.doubleValue), int >= min else {
            throw CalendarToolError.invalid("\"\(key)\" must be a whole number, at least \(min).")
        }
        return int
    }

    func choice<T: RawRepresentable>(_ key: String, _ options: [T]) throws -> T? where T.RawValue == String {
        guard let raw = try string(key) else { return nil }
        guard let match = options.first(where: { $0.rawValue == raw }) else {
            throw CalendarToolError.invalid("\"\(key)\" must be one of: \(options.map(\.rawValue).joined(separator: ", ")).")
        }
        return match
    }
}

// MARK: - Times

enum CalendarMoment: Equatable {
    /// Midnight, local time.
    case day(Date)
    case time(Date)
}

struct CalendarClock {
    let timeZone: TimeZone
    let calendar: Calendar

    init(timeZone: TimeZone) {
        self.timeZone = timeZone
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        self.calendar = calendar
    }

    private static let pattern = try! NSRegularExpression(
        pattern: #"^(\d{4})-(\d{2})-(\d{2})(?:T(\d{2}):(\d{2})(?::(\d{2})(?:\.\d+)?)?(Z|[+-]\d{2}:?\d{2}))?$"#)

    func parse(_ text: String, _ key: String) throws -> CalendarMoment {
        let failure = CalendarToolError.invalid(
            "\"\(key)\" must be YYYY-MM-DD or ISO 8601 with an offset, e.g. 2026-03-01T15:00:00-08:00.")
        let range = NSRange(text.startIndex..., in: text)
        guard let match = Self.pattern.firstMatch(in: text, range: range) else { throw failure }
        func group(_ index: Int) -> String? { Range(match.range(at: index), in: text).map { String(text[$0]) } }
        func number(_ index: Int) -> Int { group(index).flatMap { Int($0) } ?? 0 }

        var zone = timeZone
        if let offset = group(7) {
            let digits = offset.filter(\.isNumber)
            let hours = Int(digits.prefix(2)) ?? 0, minutes = Int(digits.suffix(2)) ?? 0
            guard hours <= 14, minutes < 60,
                  let parsed = TimeZone(secondsFromGMT: (offset.hasPrefix("-") ? -1 : 1) * (hours * 3600 + minutes * 60))
            else { throw failure }
            zone = parsed
        }
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = zone
        let fields = DateComponents(year: number(1), month: number(2), day: number(3),
                                    hour: number(4), minute: number(5), second: number(6))
        // Calendar rolls 02-30 over to March; only accept dates that exist.
        guard number(4) < 24, number(5) < 60, number(6) < 60, let date = gregorian.date(from: fields) else { throw failure }
        let back = gregorian.dateComponents([.year, .month, .day], from: date)
        guard back.year == fields.year, back.month == fields.month, back.day == fields.day else { throw failure }
        return group(7) == nil ? .day(calendar.startOfDay(for: date)) : .time(date)
    }

    func nextDay(_ day: Date) -> Date {
        calendar.startOfDay(for: calendar.date(byAdding: .day, value: 1, to: day) ?? day.addingTimeInterval(86_400))
    }

    /// The last second of a day: where an all-day event ends.
    func endOfDay(_ day: Date) -> Date { nextDay(day).addingTimeInterval(-1) }

    /// Midnight of the last day an all-day event covers.
    func lastDay(start: Date, end: Date) -> Date {
        max(calendar.startOfDay(for: start), calendar.startOfDay(for: end.addingTimeInterval(-1)))
    }

    /// start (inclusive) and end (exclusive) of a range whose date-only ends mean the whole day.
    func bound(_ moment: CalendarMoment, isEnd: Bool) -> Date {
        switch moment {
        case .time(let date): return date
        case .day(let day): return isEnd ? nextDay(day) : day
        }
    }

    func dayText(_ date: Date) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    func timeText(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = timeZone
        return formatter.string(from: date)
    }
}

// MARK: - Tools

enum ReminderPriority: String, CaseIterable {
    case none, low, medium, high

    var value: Int { switch self { case .none: return 0; case .low: return 9; case .medium: return 5; case .high: return 1 } }

    init(value: Int) {
        switch value {
        case 1...4: self = .high
        case 5: self = .medium
        case 6...9: self = .low
        default: self = .none
        }
    }
}

struct CalendarTools {
    let store: CalendarStore
    let clock: CalendarClock
    /// For the permission errors: the mac-kit to run, by path.
    let executable: String

    init(store: CalendarStore, timeZone: TimeZone = .current, executable: String = "mac-kit") {
        self.store = store
        self.executable = executable
        clock = CalendarClock(timeZone: timeZone)
    }

    /// Tools that change something: after a lost reply their outcome is unknown.
    static let writeTools: Set<String> = [
        "event_create", "event_update", "event_delete", "reminder_create", "reminder_update", "reminder_delete"
    ]
    static let toolNames: Set<String> = writeTools.union([
        "calendar_list", "calendar_events", "reminder_lists", "reminder_search"
    ])

    func call(_ name: String, _ args: [String: Any]) throws -> [String: Any] {
        switch name {
        case "calendar_list": return try calendarList(args)
        case "calendar_events": return try calendarEvents(args)
        case "event_create": return try eventCreate(args)
        case "event_update": return try eventUpdate(args)
        case "event_delete": return try eventDelete(args)
        case "reminder_lists": return try reminderLists(args)
        case "reminder_search": return try reminderSearch(args)
        case "reminder_create": return try reminderCreate(args)
        case "reminder_update": return try reminderUpdate(args)
        case "reminder_delete": return try reminderDelete(args)
        default: throw CalendarToolError.invalid("Unknown tool: \(name)")
        }
    }

    // MARK: Access

    private func requireAccess(_ domain: CalendarDomain) throws {
        let pane = domain.settingsPane
        switch store.access(domain) {
        case .full:
            return
        case .notDetermined:
            throw CalendarToolError(code: "permission_not_requested", message: "mac-kit has not been given \(pane) access yet. Next step: run `\(executable) permissions request` on this Mac, and have the owner click Allow in the system prompt.")
        case .writeOnly:
            throw CalendarToolError(code: "access_denied", message: "mac-kit Helper may only add events. The owner has to give it Full Access in System Settings > Privacy & Security > \(pane).")
        case .denied:
            throw CalendarToolError(code: "access_denied", message: "The owner turned off \(pane) access for mac-kit Helper. They can turn it on in System Settings > Privacy & Security > \(pane).")
        case .restricted:
            throw CalendarToolError(code: "access_denied", message: "\(pane) access is blocked on this Mac by a policy (MDM or Screen Time).")
        }
    }

    // MARK: Calendars

    private func describe(_ info: CalendarInfo) -> [String: Any] {
        var out: [String: Any] = ["id": info.id, "title": clip(info.title, maxTitleLength),
                                  "source": info.source, "writable": info.writable]
        if info.systemGenerated { out["system_generated"] = true }
        return out
    }

    private func calendarList(_ raw: [String: Any]) throws -> [String: Any] {
        _ = try CalendarArguments(raw, allowed: [])
        try requireAccess(.events)
        return ["calendars": store.eventCalendars().map(describe)]
    }

    private func reminderLists(_ raw: [String: Any]) throws -> [String: Any] {
        _ = try CalendarArguments(raw, allowed: [])
        try requireAccess(.reminders)
        return ["lists": store.reminderLists().map(describe)]
    }

    private func select(_ ids: [String]?, from all: [CalendarInfo], listedBy tool: String) throws -> [String]? {
        guard let ids else { return nil }
        let missing = ids.filter { id in !all.contains { $0.id == id } }
        guard missing.isEmpty else {
            throw CalendarToolError.notFound("No such id: \(missing.joined(separator: ", ")). Ids come from \(tool).")
        }
        return ids
    }

    private func target(_ id: String?, fallback: String?, in all: [CalendarInfo], listedBy tool: String) throws -> CalendarInfo {
        guard let wanted = id ?? fallback else {
            throw CalendarToolError.notFound("This Mac has no default here. Pass an id from \(tool).")
        }
        guard let info = all.first(where: { $0.id == wanted }) else {
            throw CalendarToolError.notFound("No such id: \(wanted). Ids come from \(tool).")
        }
        guard info.writable else {
            throw CalendarToolError(code: "not_editable", message: "\"\(clip(info.title, maxTitleLength))\" is read-only.")
        }
        return info
    }

    // MARK: Events

    private func calendarEvents(_ raw: [String: Any]) throws -> [String: Any] {
        let args = try CalendarArguments(raw, allowed: ["start", "end", "query", "calendar_ids", "limit", "full_notes"])
        let start = clock.bound(try clock.parse(args.requiredString("start"), "start"), isEnd: false)
        let lastMoment = try clock.parse(args.requiredString("end"), "end")
        let end = clock.bound(lastMoment, isEnd: true)
        guard end > start else { throw CalendarToolError.invalid("\"end\" must be after \"start\".") }
        guard let latest = clock.calendar.date(byAdding: .day, value: maxRangeDays, to: start), clock.bound(lastMoment, isEnd: false) <= latest else {
            throw CalendarToolError.invalid("The range may be at most \(maxRangeDays) days.")
        }
        let query = try args.nonEmptyString("query")
        let limit = try args.int("limit", min: 1) ?? calendarDefaultLimit
        let fullNotes = try args.bool("full_notes") ?? false
        let ids = try args.strings("calendar_ids")
        try requireAccess(.events)

        let calendars = store.eventCalendars()
        let chosen = try select(ids, from: calendars, listedBy: "calendar_list")
            ?? calendars.filter { !$0.systemGenerated }.map(\.id)
        let found = chosen.isEmpty ? [] : store.events(from: start, to: end, calendarIDs: chosen)
            // EventKit also returns events that only touch the edge of the range.
            .filter { $0.start < end && ($0.end > start || $0.start >= start) }
            .filter { matches(query, [$0.title, $0.location, $0.notes]) }
            .sorted { ($0.start, $0.allDay ? 0 : 1, $0.title) < ($1.start, $1.allDay ? 0 : 1, $1.title) }
        let (page, rest) = cut(found, limit)
        return ["events": page.map { describe($0, calendars, fullNotes: fullNotes) },
                "more_matches": rest, "time_zone": clock.timeZone.identifier]
    }

    private func startText(_ event: EventRecord) -> String {
        event.allDay ? clock.dayText(event.start) : clock.timeText(event.start)
    }

    private func endText(_ event: EventRecord) -> String {
        event.allDay ? clock.dayText(clock.lastDay(start: event.start, end: event.end)) : clock.timeText(event.end)
    }

    private func describe(_ event: EventRecord, _ calendars: [CalendarInfo], fullNotes: Bool) -> [String: Any] {
        var out: [String: Any] = [
            "id": event.id, "occurrence_start": startText(event), "title": clip(event.title, maxTitleLength),
            "start": startText(event), "end": endText(event), "all_day": event.allDay,
            "calendar": clip(calendars.first { $0.id == event.calendarID }?.title ?? "", maxTitleLength)
        ]
        if let location = event.location, !location.isEmpty { out["location"] = clip(location, maxNotesLength) }
        if let notes = event.notes, !notes.isEmpty { out["notes"] = clip(notes, fullNotes ? maxFullNotesLength : maxNotesLength) }
        if event.recurring { out["recurring"] = true }
        if event.attendeeCount > 0 {
            out["attendee_count"] = event.attendeeCount
            out["organizer_is_owner"] = event.organizerIsOwner ?? false
        }
        if let reply = event.ownerReply { out["owner_reply"] = reply }
        if event.canceled { out["canceled"] = true }
        return out
    }

    /// What create and update hand back: enough to find the event again.
    private func receipt(_ event: EventRecord, _ calendars: [CalendarInfo], status: String) -> [String: Any] {
        ["status": status, "id": event.id, "occurrence_start": startText(event), "end": endText(event),
         "title": clip(event.title, maxTitleLength),
         "calendar": clip(calendars.first { $0.id == event.calendarID }?.title ?? "", maxTitleLength)]
    }

    private func eventWhen(start: CalendarMoment, end: CalendarMoment?) throws -> EventChanges.When {
        switch (start, end) {
        case (.day(let first), nil):
            return .init(start: first, end: clock.endOfDay(first), allDay: true)
        case (.day(let first), .day(let last)?):
            guard last >= first else { throw CalendarToolError.invalid("\"end\" is before \"start\".") }
            return .init(start: first, end: clock.endOfDay(last), allDay: true)
        case (.time(let from), .time(let to)?):
            guard to >= from else { throw CalendarToolError.invalid("\"end\" is before \"start\".") }
            return .init(start: from, end: to, allDay: false)
        case (.time, nil):
            throw CalendarToolError.invalid("\"end\" is required when \"start\" has a time.")
        default:
            throw CalendarToolError.invalid("\"start\" and \"end\" must both be dates (all-day) or both have a time.")
        }
    }

    private func eventCreate(_ raw: [String: Any]) throws -> [String: Any] {
        let args = try CalendarArguments(raw, allowed: ["title", "start", "end", "calendar_id", "location", "notes", "alert_minutes_before"])
        let title = try args.requiredString("title")
        let when = try eventWhen(start: clock.parse(args.requiredString("start"), "start"),
                                 end: args.string("end").map { try clock.parse($0, "end") })
        let calendarID = try args.nonEmptyString("calendar_id")
        let location = try args.string("location"), notes = try args.string("notes")
        let alert = try args.int("alert_minutes_before", min: 0)
        try requireAccess(.events)

        let calendars = store.eventCalendars()
        let calendar = try target(calendarID, fallback: store.defaultEventCalendarID(), in: calendars, listedBy: "calendar_list")
        let event = try store.createEvent(title: title, when: when, calendarID: calendar.id,
                                          location: location, notes: notes, alertMinutesBefore: alert)
        return receipt(event, calendars, status: "created")
    }

    /// One occurrence: every occurrence of a recurring event shares an id, so the
    /// start decides. It has to match exactly; if the event moved since it was
    /// read, nothing is found and nothing is changed.
    private func findEvent(_ args: CalendarArguments) throws -> () throws -> EventRecord {
        let id = try args.requiredString("id")
        let moment = try clock.parse(args.requiredString("occurrence_start"), "occurrence_start")
        return {
            let start = clock.bound(moment, isEnd: false)
            let nearby = store.events(from: start.addingTimeInterval(-86_400), to: start.addingTimeInterval(2 * 86_400),
                                      calendarIDs: store.eventCalendars().map(\.id))
            let match = nearby.first { event in
                guard event.id == id else { return false }
                switch moment {
                case .day(let day): return event.allDay && clock.calendar.isDate(event.start, inSameDayAs: day)
                case .time(let time): return !event.allDay && abs(event.start.timeIntervalSince(time)) < 1
                }
            }
            guard let match else {
                throw CalendarToolError.notFound("No event with that id starts at that occurrence_start. Read it again with calendar_events; nothing was changed.")
            }
            return match
        }
    }

    private func requireWritable(_ event: EventRecord, _ calendars: [CalendarInfo]) throws {
        guard calendars.first(where: { $0.id == event.calendarID })?.writable == true else {
            throw CalendarToolError(code: "not_editable", message: "That event is in a read-only calendar.")
        }
    }

    private func confirmation(_ action: String, _ target: [String: Any], span: EventSpan? = nil) -> [String: Any] {
        var out: [String: Any] = [
            "status": "confirmation_required", "executed": false, "action": action, "target": target,
            "next": "Nothing was changed. Show the owner this item; call again with confirm: true only after they say yes to it."
        ]
        if let span { out["applies_to"] = span == .this ? "this occurrence only" : "this and all later occurrences" }
        return out
    }

    private func preview(_ event: EventRecord, _ calendars: [CalendarInfo]) -> [String: Any] {
        var out: [String: Any] = ["title": clip(event.title, maxTitleLength), "start": startText(event), "end": endText(event),
                                  "calendar": clip(calendars.first { $0.id == event.calendarID }?.title ?? "", maxTitleLength)]
        if event.attendeeCount > 0 {
            out["attendee_count"] = event.attendeeCount
            out["organizer_is_owner"] = event.organizerIsOwner ?? false
        }
        return out
    }

    private func eventUpdate(_ raw: [String: Any]) throws -> [String: Any] {
        let args = try CalendarArguments(raw, allowed: ["id", "occurrence_start", "span", "title", "start", "end", "location", "notes", "confirm"])
        let find = try findEvent(args)
        let span = try args.choice("span", [EventSpan.this, .future]) ?? .this
        let confirmed = try args.bool("confirm") ?? false
        var changes = EventChanges()
        changes.title = try args.nonEmptyString("title")
        changes.location = try args.string("location")
        changes.notes = try args.string("notes")
        let start = try args.string("start").map { try clock.parse($0, "start") }
        let end = try args.string("end").map { try clock.parse($0, "end") }
        guard !changes.isEmpty || start != nil || end != nil else {
            throw CalendarToolError.invalid("Nothing to change: pass at least one of title, start, end, location, notes.")
        }
        try requireAccess(.events)

        let event = try find()
        let calendars = store.eventCalendars()
        try requireWritable(event, calendars)
        try requireReadableNotes(event.notes, replacedBy: changes.notes)
        if start != nil || end != nil { changes.when = try moved(event, start: start, end: end) }
        // Someone else's invitation. No known organizer counts as someone else.
        if event.attendeeCount > 0, event.organizerIsOwner != true, !confirmed {
            return confirmation("update", preview(event, calendars), span: event.recurring ? span : nil)
        }
        let updated = try store.updateEvent(event, changes, span: event.recurring ? span : .this)
        return receipt(updated, calendars, status: "updated")
    }

    /// New times for an event; moving only the start keeps the length.
    private func moved(_ event: EventRecord, start: CalendarMoment?, end: CalendarMoment?) throws -> EventChanges.When {
        let oldStart: CalendarMoment = event.allDay ? .day(clock.calendar.startOfDay(for: event.start)) : .time(event.start)
        if end != nil { return try eventWhen(start: start ?? oldStart, end: end) }
        switch start ?? oldStart {
        case .time(let time) where !event.allDay:
            return .init(start: time, end: time.addingTimeInterval(event.end.timeIntervalSince(event.start)), allDay: false)
        case .day(let day) where event.allDay:
            let days = clock.calendar.dateComponents([.day], from: clock.calendar.startOfDay(for: event.start),
                                                     to: clock.lastDay(start: event.start, end: event.end)).day ?? 0
            let last = clock.calendar.date(byAdding: .day, value: days, to: day) ?? day
            return .init(start: day, end: clock.endOfDay(last), allDay: true)
        case let changedKind:
            return try eventWhen(start: changedKind, end: nil)
        }
    }

    private func eventDelete(_ raw: [String: Any]) throws -> [String: Any] {
        let args = try CalendarArguments(raw, allowed: ["id", "occurrence_start", "span", "confirm"])
        let find = try findEvent(args)
        let span = try args.choice("span", [EventSpan.this, .future]) ?? .this
        let confirmed = try args.bool("confirm") ?? false
        try requireAccess(.events)

        let event = try find()
        let calendars = store.eventCalendars()
        try requireWritable(event, calendars)
        let target = preview(event, calendars)
        guard confirmed else { return confirmation("delete", target, span: event.recurring ? span : nil) }
        try store.deleteEvent(event, span: event.recurring ? span : .this)
        return ["status": "deleted", "target": target]
    }

    // MARK: Reminders

    private enum ReminderStatus: String { case open, completed }

    private func dueText(_ due: ReminderDue) -> String {
        switch due {
        case .day(let day): return clock.dayText(day)
        case .time(let time): return clock.timeText(time)
        }
    }

    private func describe(_ reminder: ReminderRecord, _ lists: [CalendarInfo], fullNotes: Bool) -> [String: Any] {
        var out: [String: Any] = ["id": reminder.id, "title": clip(reminder.title, maxTitleLength), "completed": reminder.completed,
                                  "list": clip(lists.first { $0.id == reminder.listID }?.title ?? "", maxTitleLength)]
        if let due = reminder.due { out["due"] = dueText(due) }
        let priority = ReminderPriority(value: reminder.priority)
        if priority != .none { out["priority"] = priority.rawValue }
        if let notes = reminder.notes, !notes.isEmpty { out["notes"] = clip(notes, fullNotes ? maxFullNotesLength : maxNotesLength) }
        if let at = reminder.completedAt { out["completed_at"] = clock.timeText(at) }
        if reminder.recurring { out["recurring"] = true }
        return out
    }

    private func reminderSearch(_ raw: [String: Any]) throws -> [String: Any] {
        let args = try CalendarArguments(raw, allowed: ["status", "start", "end", "query", "list_ids", "limit", "full_notes"])
        let completed = try args.choice("status", [ReminderStatus.open, .completed]) == .completed
        let start = try args.string("start").map { clock.bound(try clock.parse($0, "start"), isEnd: false) }
        let end = try args.string("end").map { clock.bound(try clock.parse($0, "end"), isEnd: true) }
        if let start, let end, end <= start { throw CalendarToolError.invalid("\"end\" must be after \"start\".") }
        let query = try args.nonEmptyString("query")
        let limit = try args.int("limit", min: 1) ?? calendarDefaultLimit
        let fullNotes = try args.bool("full_notes") ?? false
        let ids = try args.strings("list_ids")
        try requireAccess(.reminders)

        let lists = store.reminderLists()
        let chosen = try select(ids, from: lists, listedBy: "reminder_lists") ?? lists.map(\.id)
        let all = chosen.isEmpty ? [] : try store.reminders(completed: completed, listIDs: chosen)
        func key(_ reminder: ReminderRecord) -> Date? { completed ? reminder.completedAt : reminder.due?.date }
        let found = all.filter { reminder in
            if start != nil || end != nil {
                guard let at = key(reminder) else { return false }
                if let start, at < start { return false }
                if let end, at >= end { return false }
            }
            return matches(query, [reminder.title, reminder.notes])
        }.sorted { a, b in
            switch (key(a), key(b)) {
            case let (x?, y?) where x != y: return completed ? x > y : x < y
            case (_?, nil): return true
            case (nil, _?): return false
            default: return a.title < b.title
            }
        }
        let (page, rest) = cut(found, limit)
        return ["reminders": page.map { describe($0, lists, fullNotes: fullNotes) },
                "more_matches": rest, "time_zone": clock.timeZone.identifier]
    }

    private func parseDue(_ text: String) throws -> ReminderDue {
        switch try clock.parse(text, "due") {
        case .day(let day): return .day(day)
        case .time(let time): return .time(time)
        }
    }

    private func reminderCreate(_ raw: [String: Any]) throws -> [String: Any] {
        let args = try CalendarArguments(raw, allowed: ["title", "due", "list_id", "priority", "notes"])
        var fields = ReminderChanges()
        fields.title = try args.requiredString("title")
        fields.due = try args.string("due").map { .set(try parseDue($0)) }
        fields.priority = try args.choice("priority", ReminderPriority.allCases)?.value
        fields.notes = try args.string("notes")
        let listID = try args.nonEmptyString("list_id")
        try requireAccess(.reminders)

        let lists = store.reminderLists()
        let list = try target(listID, fallback: store.defaultReminderListID(), in: lists, listedBy: "reminder_lists")
        let reminder = try store.createReminder(fields, listID: list.id)
        return describe(reminder, lists, fullNotes: false).merging(["status": "created"]) { $1 }
    }

    private func findReminder(_ id: String, _ lists: [CalendarInfo]) throws -> ReminderRecord {
        guard let reminder = store.reminder(id: id) else {
            throw CalendarToolError.notFound("No reminder with that id. Find it again with reminder_search; nothing was changed.")
        }
        guard lists.first(where: { $0.id == reminder.listID })?.writable == true else {
            throw CalendarToolError(code: "not_editable", message: "That reminder is in a read-only list.")
        }
        return reminder
    }

    private func reminderUpdate(_ raw: [String: Any]) throws -> [String: Any] {
        let args = try CalendarArguments(raw, allowed: ["id", "title", "due", "priority", "notes", "completed", "list_id"])
        let id = try args.requiredString("id")
        var changes = ReminderChanges()
        changes.title = try args.nonEmptyString("title")
        changes.due = try args.string("due").map { $0.isEmpty ? .clear : .set(try parseDue($0)) }
        changes.priority = try args.choice("priority", ReminderPriority.allCases)?.value
        changes.notes = try args.string("notes")
        changes.completed = try args.bool("completed")
        changes.listID = try args.nonEmptyString("list_id")
        guard !changes.isEmpty else {
            throw CalendarToolError.invalid("Nothing to change: pass at least one of title, due, priority, notes, completed, list_id.")
        }
        try requireAccess(.reminders)

        let lists = store.reminderLists()
        let reminder = try findReminder(id, lists)
        try requireReadableNotes(reminder.notes, replacedBy: changes.notes)
        if let listID = changes.listID { _ = try target(listID, fallback: nil, in: lists, listedBy: "reminder_lists") }
        if case .clear? = changes.due, reminder.recurring {
            throw CalendarToolError.invalid("A repeating reminder needs a due date.")
        }
        let updated = try store.updateReminder(reminder, changes)
        return describe(updated, lists, fullNotes: false).merging(["status": "updated"]) { $1 }
    }

    private func reminderDelete(_ raw: [String: Any]) throws -> [String: Any] {
        let args = try CalendarArguments(raw, allowed: ["id", "confirm"])
        let id = try args.requiredString("id")
        let confirmed = try args.bool("confirm") ?? false
        try requireAccess(.reminders)

        let lists = store.reminderLists()
        let reminder = try findReminder(id, lists)
        var target: [String: Any] = ["title": clip(reminder.title, maxTitleLength),
                                     "list": clip(lists.first { $0.id == reminder.listID }?.title ?? "", maxTitleLength)]
        if let due = reminder.due { target["due"] = dueText(due) }
        if reminder.recurring { target["recurring"] = true }
        guard confirmed else { return confirmation("delete", target) }
        try store.deleteReminder(reminder)
        return ["status": "deleted", "target": target]
    }

    // MARK: Shared

    /// Notes are replaced whole, so a caller who can't have read all of them
    /// would drop the rest without knowing. Clearing them is a clear choice.
    private func requireReadableNotes(_ old: String?, replacedBy new: String?) throws {
        guard let old, let new, !new.isEmpty, old.count > maxFullNotesLength else { return }
        throw CalendarToolError(code: "not_editable", message: "The notes are \(old.count) characters, more than full_notes returns, so replacing them would lose text. The owner can edit them in the app. Nothing was changed.")
    }

    private func clip(_ text: String, _ length: Int) -> String {
        text.count > length ? text.prefix(length) + "..." : text
    }

    private func cut<T>(_ items: [T], _ limit: Int) -> ([T], Int) {
        let page = items.prefix(min(limit, calendarMaxLimit))
        return (Array(page), items.count - page.count)
    }

    private func matches(_ query: String?, _ fields: [String?]) -> Bool {
        guard let query else { return true }
        return fields.contains { $0?.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
    }
}
