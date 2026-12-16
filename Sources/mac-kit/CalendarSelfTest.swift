import EventKit
import Foundation

// MARK: - Checks for the calendar and reminder tools
//
// Everything runs against FakeCalendarStore. The EventKit checks at the end use
// one unsaved EKReminder; nothing here reads or writes the owner's data.

private final class FakeCalendarStore: CalendarStore {
    var accessByDomain: [CalendarDomain: CalendarAccess] = [.events: .full, .reminders: .full]
    var calendarInfos: [CalendarInfo] = []
    var listInfos: [CalendarInfo] = []
    var eventRecords: [EventRecord] = []
    var reminderRecords: [ReminderRecord] = []
    /// Every write, in words.
    var log: [String] = []
    var lastWhen: EventChanges.When?
    var lastReminder: ReminderChanges?
    var lastAlert: Int?

    func access(_ domain: CalendarDomain) -> CalendarAccess { accessByDomain[domain]! }
    func eventCalendars() -> [CalendarInfo] { calendarInfos }
    func defaultEventCalendarID() -> String? { "home" }
    func events(from start: Date, to end: Date, calendarIDs: [String]) -> [EventRecord] {
        // Like EventKit: touching the edge counts, order is not promised.
        eventRecords.filter { calendarIDs.contains($0.calendarID) && $0.start <= end && $0.end >= start }.reversed()
    }
    func createEvent(title: String, when: EventChanges.When, calendarID: String,
                     location: String?, notes: String?, alertMinutesBefore: Int?) throws -> EventRecord {
        log.append("create \(title) in \(calendarID)")
        lastWhen = when
        lastAlert = alertMinutesBefore
        return EventRecord(id: "new", title: title, start: when.start, end: when.end, allDay: when.allDay, calendarID: calendarID)
    }
    func updateEvent(_ event: EventRecord, _ changes: EventChanges, span: EventSpan) throws -> EventRecord {
        log.append("update \(event.id) \(span.rawValue)")
        lastWhen = changes.when
        var new = event
        if let title = changes.title { new.title = title }
        if let when = changes.when { new.start = when.start; new.end = when.end; new.allDay = when.allDay }
        return new
    }
    func deleteEvent(_ event: EventRecord, span: EventSpan) throws {
        log.append("delete \(event.id) \(event.title) \(span.rawValue)")
    }
    func reminderLists() -> [CalendarInfo] { listInfos }
    func defaultReminderListID() -> String? { "todo" }
    func reminders(completed: Bool, listIDs: [String]) throws -> [ReminderRecord] {
        reminderRecords.filter { $0.completed == completed && listIDs.contains($0.listID) }
    }
    func reminder(id: String) -> ReminderRecord? { reminderRecords.first { $0.id == id } }
    func createReminder(_ fields: ReminderChanges, listID: String) throws -> ReminderRecord {
        log.append("create \(fields.title ?? "") in \(listID)")
        lastReminder = fields
        return ReminderRecord(id: "new", title: fields.title ?? "", listID: listID)
    }
    func updateReminder(_ reminder: ReminderRecord, _ changes: ReminderChanges) throws -> ReminderRecord {
        log.append("update \(reminder.id)")
        lastReminder = changes
        return reminder
    }
    func deleteReminder(_ reminder: ReminderRecord) throws { log.append("delete \(reminder.id)") }
}

func runCalendarSelfTests(_ t: SelfTestRun) {
    let zone = TimeZone(identifier: "America/Los_Angeles")!
    let clock = CalendarClock(timeZone: zone)
    let store = FakeCalendarStore()
    let tools = CalendarTools(store: store, timeZone: zone, executable: "/x/mac-kit")

    func at(_ text: String) -> Date {
        switch try? clock.parse(text, "t") {
        case .day(let date)?, .time(let date)?: return date
        case nil: t.check(false, "calendar test date \(text)"); return Date(timeIntervalSince1970: 0)
        }
    }
    func timed(_ id: String, _ title: String, _ start: String, _ end: String, in calendar: String = "home") -> EventRecord {
        EventRecord(id: id, title: title, start: at(start), end: at(end), allDay: false, calendarID: calendar)
    }
    func call(_ name: String, _ args: [String: Any] = [:]) -> [String: Any] {
        do { return try tools.call(name, args) }
        catch let error as CalendarToolError { return ["error": error.code, "message": error.message] }
        catch { return ["error": "\(error)"] }
    }
    func titles(_ result: [String: Any], _ key: String = "events") -> [String] {
        (result[key] as? [[String: Any]] ?? []).map { $0["title"] as? String ?? "" }
    }
    func fails(_ name: String, _ args: [String: Any], _ code: String, _ label: String) {
        let before = store.log
        t.equal(call(name, args)["error"] as? String, code, "calendar: \(label)")
        t.equal(store.log, before, "calendar: \(label) writes nothing")
    }

    // MARK: Times

    t.equal(at("2026-03-01T15:00:00-08:00").timeIntervalSince1970, 1_772_406_000, "calendar time: offset")
    t.equal(at("2026-03-01T23:00Z"), at("2026-03-01T15:00:00-08:00"), "calendar time: Z, no seconds")
    t.equal(at("2026-03-01T15:00:00.250-0800"), at("2026-03-01T15:00:00-08:00"), "calendar time: fraction, offset without colon")
    t.equal(clock.timeText(at("2026-07-01T22:00:00Z")), "2026-07-01T15:00:00-07:00", "calendar time: printed with the local offset")
    for bad in ["2026-03-01T15:00:00", "2026-02-30", "2026-13-01", "tomorrow", "2026-03-01T25:00:00Z", "2026-03-01T10:00:00+25:00", "2026-03-01 15:00"] {
        t.check((try? clock.parse(bad, "t")) == nil, "calendar time: rejects \(bad)")
    }
    t.equal(clock.endOfDay(at("2026-03-08")).timeIntervalSince(at("2026-03-08")), 23 * 3600 - 1, "calendar time: a DST day is 23 hours")

    // MARK: System calendars

    for title in ["Found in Mail", "Found in Natural Language", "Siri Suggestions", "Siri Found in Mail", "在“邮件”中找到", "在自然语言中找到", "Siri建议", "Siri 建议"] {
        t.check(isSystemGeneratedCalendarTitle(title), "calendar: \(title) is system-generated")
    }
    for title in ["Home", "Mail", "Lost and Found", "Found in translation"] {
        t.check(!isSystemGeneratedCalendarTitle(title), "calendar: \(title) is not system-generated")
    }

    store.calendarInfos = [
        .init(id: "home", title: "Home", source: "Cloud", writable: true),
        .init(id: "feed", title: "Feed", source: "Web", writable: false),
        .init(id: "found", title: "Found in Mail", source: "Other", writable: false, systemGenerated: true)
    ]
    var standups = (2...8).map { timed("standup", "Standup \($0)", "2026-03-0\($0)T09:00:00-08:00", "2026-03-0\($0)T09:15:00-08:00") }
    for index in standups.indices { standups[index].recurring = true }
    // March 8 is after the switch to daylight time.
    standups[6].start = at("2026-03-08T09:00:00-07:00"); standups[6].end = at("2026-03-08T09:15:00-07:00")
    var trip = EventRecord(id: "trip", title: "Trip", start: at("2026-03-03"), end: clock.endOfDay(at("2026-03-05")), allDay: true, calendarID: "home")
    trip.notes = String(repeating: "n", count: 400)
    var invite = timed("invite", "Review", "2026-03-04T13:00:00-08:00", "2026-03-04T14:00:00-08:00")
    invite.attendeeCount = 3; invite.organizerIsOwner = false; invite.ownerReply = "declined"
    var mine = timed("mine", "My meeting", "2026-03-04T15:00:00-08:00", "2026-03-04T16:00:00-08:00")
    mine.attendeeCount = 2; mine.organizerIsOwner = true
    var orphan = timed("orphan", "No organizer", "2026-03-04T17:00:00-08:00", "2026-03-04T18:00:00-08:00")
    orphan.attendeeCount = 2
    store.eventRecords = standups + [
        trip, invite, mine, orphan,
        timed("guess", "Guessed flight", "2026-03-04T08:00:00-08:00", "2026-03-04T10:00:00-08:00", in: "found"),
        timed("game", "Game", "2026-03-06T19:00:00-08:00", "2026-03-06T21:00:00-08:00", in: "feed")
    ]

    // MARK: Reading events

    let list = call("calendar_list")["calendars"] as? [[String: Any]] ?? []
    t.equal(list.compactMap { $0["system_generated"] as? Bool }, [true], "calendar_list marks system calendars only")

    let week = call("calendar_events", ["start": "2026-03-02", "end": "2026-03-08"])
    t.equal(titles(week), ["Standup 2", "Trip", "Standup 3", "Standup 4", "Review"], "calendar_events: each occurrence, in order, 5 by default")
    t.equal(week["more_matches"] as? Int, 7, "calendar_events counts the rest")
    let all = call("calendar_events", ["start": "2026-03-02", "end": "2026-03-08", "limit": 999])
    t.equal(titles(all).count, 12, "calendar_events: a date-only end includes that day")
    t.check(!titles(all).contains("Guessed flight"), "calendar_events leaves out system calendars")
    t.equal(titles(call("calendar_events", ["start": "2026-03-02", "end": "2026-03-08", "calendar_ids": ["found"]])), ["Guessed flight"],
            "calendar_events reads a system calendar when asked for by id")
    t.equal(titles(call("calendar_events", ["start": "2026-03-04T10:00:00-08:00", "end": "2026-03-04T13:00:00-08:00"])), ["Trip"],
            "calendar_events drops events that only touch the range")
    t.equal(titles(call("calendar_events", ["start": "2026-03-02", "end": "2026-03-08", "query": "REVIEW"])), ["Review"], "calendar_events query")
    let tripOut = (call("calendar_events", ["start": "2026-03-05", "end": "2026-03-05", "query": "trip"])["events"] as? [[String: Any]])?.first ?? [:]
    t.equal(tripOut["start"] as? String, "2026-03-03", "all-day events print dates")
    t.equal(tripOut["end"] as? String, "2026-03-05", "all-day end is the last day")
    t.equal((tripOut["notes"] as? String)?.count, 303, "long notes are cut")
    let fullTrip = (call("calendar_events", ["start": "2026-03-05", "end": "2026-03-05", "query": "trip", "full_notes": true])["events"] as? [[String: Any]])?.first ?? [:]
    t.equal((fullTrip["notes"] as? String)?.count, 400, "full_notes returns them whole")
    let reviewOut = (call("calendar_events", ["start": "2026-03-04", "end": "2026-03-04", "query": "review"])["events"] as? [[String: Any]])?.first ?? [:]
    t.equal(reviewOut["organizer_is_owner"] as? Bool, false, "events say who organizes")
    t.equal(reviewOut["owner_reply"] as? String, "declined", "events say the owner declined")
    store.calendarInfos = [store.calendarInfos[2]]
    t.equal(titles(call("calendar_events", ["start": "2026-03-02", "end": "2026-03-08"])), [], "calendar_events: only system calendars means no events")
    store.calendarInfos = [
        .init(id: "home", title: "Home", source: "Cloud", writable: true),
        .init(id: "feed", title: "Feed", source: "Web", writable: false),
        .init(id: "found", title: "Found in Mail", source: "Other", writable: false, systemGenerated: true)
    ]

    fails("calendar_events", ["start": "2026-03-02"], "invalid_args", "events without end")
    fails("calendar_events", ["start": "2026-03-02", "end": "2026-03-01"], "invalid_args", "events with end before start")
    t.check(call("calendar_events", ["start": "2026-01-01", "end": "2027-01-02"])["error"] == nil, "a range of 366 days is allowed")
    fails("calendar_events", ["start": "2026-01-01", "end": "2027-01-03"], "invalid_args", "events over more than a year")
    fails("calendar_events", ["start": "2026-03-02", "end": "2026-03-03", "calendar_ids": ["nope"]], "not_found", "unknown calendar")
    fails("calendar_events", ["start": "2026-03-02", "end": "2026-03-03", "limit": 0], "invalid_args", "limit 0")
    fails("calendar_events", ["start": "2026-03-02", "end": "2026-03-03", "calendar": "home"], "invalid_args", "misspelled argument")

    // MARK: Creating events

    t.equal(call("event_create", ["title": "Lunch", "start": "2026-03-04T12:00:00-08:00", "end": "2026-03-04T13:00:00-08:00", "alert_minutes_before": 10])["status"] as? String,
            "created", "event_create")
    t.equal(store.log.last, "create Lunch in home", "event_create uses the default calendar")
    t.equal(store.lastAlert, 10, "event_create passes the alert")
    let dayOff = call("event_create", ["title": "Off", "start": "2026-03-04"])
    t.equal(store.lastWhen?.allDay, true, "event_create: a date makes it all-day")
    t.equal(dayOff["end"] as? String, "2026-03-04", "event_create: one day by default")
    fails("event_create", ["title": "x", "start": "2026-03-04T12:00:00-08:00"], "invalid_args", "timed event without end")
    fails("event_create", ["title": "x", "start": "2026-03-04", "end": "2026-03-04T13:00:00-08:00"], "invalid_args", "date and time mixed")
    fails("event_create", ["title": "x", "start": "2026-03-04T12:00:00-08:00", "end": "2026-03-04T11:00:00-08:00"], "invalid_args", "end before start")
    fails("event_create", ["title": " ", "start": "2026-03-04"], "invalid_args", "blank title")
    fails("event_create", ["title": "x", "start": "2026-03-04", "calendar_id": "feed"], "not_editable", "read-only calendar")

    // MARK: Occurrences and spans

    let third: [String: Any] = ["id": "standup", "occurrence_start": "2026-03-04T09:00:00-08:00"]
    _ = call("event_update", third.merging(["title": "New"]) { $1 })
    t.equal(store.log.last, "update standup this", "event_update changes this occurrence by default")
    _ = call("event_update", third.merging(["title": "New", "span": "future"]) { $1 })
    t.equal(store.log.last, "update standup future", "event_update span future")
    _ = call("event_delete", third.merging(["confirm": true]) { $1 })
    t.equal(store.log.last, "delete standup Standup 4 this", "event_delete takes the occurrence named by its start")
    _ = call("event_delete", ["id": "standup", "occurrence_start": "2026-03-08T16:00:00Z", "confirm": true, "span": "future"])
    t.equal(store.log.last, "delete standup Standup 8 future", "occurrence_start is an instant, whatever its offset")
    fails("event_delete", ["id": "standup", "occurrence_start": "2026-03-04T09:30:00-08:00", "confirm": true], "not_found", "no occurrence at that time")
    fails("event_delete", ["id": "trip", "occurrence_start": "2026-03-03T00:00:00-08:00", "confirm": true], "not_found", "a time for an all-day event")
    fails("event_delete", ["id": "standup", "confirm": true], "invalid_args", "delete without occurrence_start")
    fails("event_update", third.merging(["title": "x", "span": "all"]) { $1 }, "invalid_args", "unknown span")
    fails("event_update", third, "invalid_args", "empty update")
    fails("event_update", ["id": "game", "occurrence_start": "2026-03-06T19:00:00-08:00", "title": "x"], "not_editable", "event in a read-only calendar")

    _ = call("event_update", third.merging(["start": "2026-03-04T11:00:00-08:00"]) { $1 })
    t.equal(store.lastWhen?.end, at("2026-03-04T11:15:00-08:00"), "moving the start keeps the length")
    let tripKey: [String: Any] = ["id": "trip", "occurrence_start": "2026-03-03"]
    let movedTrip = call("event_update", tripKey.merging(["start": "2026-03-07"]) { $1 })
    t.equal(movedTrip["end"] as? String, "2026-03-09", "moving an all-day event keeps its days, across DST")
    _ = call("event_update", tripKey.merging(["end": "2026-03-03"]) { $1 })
    t.equal(store.lastWhen?.start, at("2026-03-03"), "changing only the end keeps the start")
    fails("event_update", tripKey.merging(["start": "2026-03-07T10:00:00-08:00"]) { $1 }, "invalid_args", "all-day to timed without end")

    let tripIndex = store.eventRecords.firstIndex { $0.id == "trip" }!
    store.eventRecords[tripIndex].notes = String(repeating: "n", count: 5001)
    fails("event_update", tripKey.merging(["notes": "short"]) { $1 }, "not_editable", "replacing notes too long to read")
    t.equal(call("event_update", tripKey.merging(["notes": ""]) { $1 })["status"] as? String, "updated", "long notes can be cleared")

    // MARK: Confirmations

    func needsConfirm(_ name: String, _ args: [String: Any], title: String, _ label: String) {
        let before = store.log
        for confirm in [nil, false] as [Bool?] {
            let result = call(name, confirm.map { value in args.merging(["confirm": value]) { $1 } } ?? args)
            t.equal(result["status"] as? String, "confirmation_required", "\(label) asks first")
            t.equal(result["executed"] as? Bool, false, "\(label) says nothing ran")
            t.equal((result["target"] as? [String: Any])?["title"] as? String, title, "\(label) names the item")
        }
        for bad in ["true", 1] as [Any] {
            t.equal(call(name, args.merging(["confirm": bad]) { $1 })["error"] as? String, "invalid_args", "\(label) rejects confirm: \(bad)")
        }
        t.equal(store.log, before, "\(label) writes nothing unconfirmed")
        _ = call(name, args.merging(["confirm": true]) { $1 })
        t.equal(store.log.count, before.count + 1, "\(label) runs once confirmed")
    }
    let inviteKey: [String: Any] = ["id": "invite", "occurrence_start": "2026-03-04T13:00:00-08:00"]
    needsConfirm("event_delete", third, title: "Standup 4", "event_delete")
    needsConfirm("event_update", inviteKey.merging(["title": "x"]) { $1 }, title: "Review", "event_update of an invitation")
    needsConfirm("event_update", ["id": "orphan", "occurrence_start": "2026-03-04T17:00:00-08:00", "notes": ""], title: "No organizer",
                 "event_update without a known organizer")
    t.equal(call("event_update", ["id": "mine", "occurrence_start": "2026-03-04T15:00:00-08:00", "title": "x"])["status"] as? String,
            "updated", "the owner's own meeting needs no confirm")
    t.equal((call("event_delete", inviteKey)["target"] as? [String: Any])?["start"] as? String, "2026-03-04T13:00:00-08:00", "the preview has the time")
    t.equal(call("event_delete", third.merging(["span": "future"]) { $1 })["applies_to"] as? String, "this and all later occurrences", "the preview has the span")

    // MARK: Reminders

    store.listInfos = [.init(id: "todo", title: "To do", source: "Cloud", writable: true),
                       .init(id: "shared", title: "Shared", source: "Cloud", writable: false)]
    store.reminderRecords = [
        .init(id: "r1", title: "Undated", listID: "todo"),
        .init(id: "r2", title: "Timed", listID: "todo", due: .time(at("2026-03-04T10:00:00-08:00")), priority: 1),
        .init(id: "r3", title: "Day", listID: "todo", due: .day(at("2026-03-04")), notes: "milk"),
        .init(id: "r4", title: "Late", listID: "shared", due: .day(at("2026-02-01"))),
        .init(id: "r5", title: "Old", listID: "todo", completed: true, completedAt: at("2026-02-01T10:00:00-08:00")),
        .init(id: "r6", title: "Recent", listID: "todo", completed: true, completedAt: at("2026-03-01T10:00:00-08:00")),
        .init(id: "r7", title: "Weekly", listID: "todo", due: .day(at("2026-03-20")), recurring: true)
    ]
    func found(_ args: [String: Any]) -> [String] { titles(call("reminder_search", args), "reminders") }
    t.equal(found([:]), ["Late", "Day", "Timed", "Weekly", "Undated"], "reminder_search: open, soonest first, undated last")
    t.equal(found(["status": "completed"]), ["Recent", "Old"], "reminder_search: completed, latest first")
    t.equal(found(["end": "2026-03-04"]), ["Late", "Day", "Timed"], "reminder_search: end includes the day and what is overdue")
    t.equal(found(["start": "2026-03-04T09:00:00-08:00", "end": "2026-03-05"]), ["Timed"], "reminder_search: start")
    t.equal(found(["status": "completed", "start": "2026-03-01"]), ["Recent"], "reminder_search: completed by completion time")
    t.equal(found(["query": "MILK"]), ["Day"], "reminder_search: query looks in notes")
    t.equal(found(["list_ids": ["shared"]]), ["Late"], "reminder_search: list")
    t.equal(call("reminder_search", ["limit": 2])["more_matches"] as? Int, 3, "reminder_search counts the rest")
    let timedOut = (call("reminder_search", ["query": "timed"])["reminders"] as? [[String: Any]])?.first ?? [:]
    t.equal(timedOut["due"] as? String, "2026-03-04T10:00:00-08:00", "a due time prints as a time")
    t.equal(timedOut["priority"] as? String, "high", "priority by name")

    _ = call("reminder_create", ["title": "Call", "due": "2026-03-04", "priority": "low"])
    t.equal(store.log.last, "create Call in todo", "reminder_create uses the default list")
    if case .set(.day(let day))? = store.lastReminder?.due { t.equal(day, at("2026-03-04"), "a due date stays a date") }
    else { t.check(false, "a due date stays a date") }
    t.equal(store.lastReminder?.priority, 9, "reminder_create priority")
    _ = call("reminder_update", ["id": "r3", "due": "", "completed": true])
    if case .clear? = store.lastReminder?.due {} else { t.check(false, "an empty due clears it") }
    t.equal(store.lastReminder?.completed, true, "reminder_update completes")
    fails("reminder_update", ["id": "r3"], "invalid_args", "empty reminder update")
    fails("reminder_update", ["id": "r7", "due": ""], "invalid_args", "clearing a repeating reminder's due")
    fails("reminder_update", ["id": "r4", "title": "x"], "not_editable", "reminder in a read-only list")
    fails("reminder_update", ["id": "r3", "list_id": "shared"], "not_editable", "moving to a read-only list")
    fails("reminder_update", ["id": "zz", "title": "x"], "not_found", "unknown reminder")
    fails("reminder_create", ["title": "x", "due": "2026-03-04T10:00:00"], "invalid_args", "due time without offset")
    needsConfirm("reminder_delete", ["id": "r3"], title: "Day", "reminder_delete")

    // MARK: Permission errors

    let samples: [String: [String: Any]] = [
        "calendar_list": [:], "calendar_events": ["start": "2026-03-02", "end": "2026-03-03"],
        "event_create": ["title": "x", "start": "2026-03-04"], "event_update": third.merging(["title": "x"]) { $1 },
        "event_delete": third.merging(["confirm": true]) { $1 }, "reminder_lists": [:], "reminder_search": [:],
        "reminder_create": ["title": "x"], "reminder_update": ["id": "r3", "title": "x"], "reminder_delete": ["id": "r3", "confirm": true]
    ]
    t.equal(Set(samples.keys), CalendarTools.toolNames, "every calendar tool is checked without access")
    t.equal(Set(calendarToolDefinitions.compactMap { $0["name"] as? String }), CalendarTools.toolNames, "every calendar tool is listed")
    for (access, code) in [(.notDetermined, "permission_not_requested"), (.denied, "access_denied"), (.writeOnly, "access_denied"), (.restricted, "access_denied")] as [(CalendarAccess, String)] {
        store.accessByDomain = [.events: access, .reminders: access]
        for (name, args) in samples { fails(name, args, code, "\(name) with access \(access.rawValue)") }
    }
    store.accessByDomain = [.events: .notDetermined, .reminders: .full]
    t.check((call("calendar_list")["message"] as? String ?? "").contains("/x/mac-kit permissions request"), "the error names the command to run")
    t.check(call("reminder_lists")["error"] == nil, "calendar and reminder access are separate")
    store.accessByDomain[.events] = .full

    // MARK: Schemas match the argument checks

    for tool in calendarToolDefinitions {
        let name = tool["name"] as? String ?? ""
        let schema = tool["inputSchema"] as? [String: Any] ?? [:]
        let message = call(name, ["bogus": 1])["message"] as? String ?? ""
        let allowed = message.components(separatedBy: "Allowed: ").last?.dropLast().components(separatedBy: ", ").filter { !$0.isEmpty } ?? []
        t.equal(allowed, (schema["properties"] as? [String: Any] ?? [:]).keys.sorted(), "\(name) schema lists what it accepts")
    }

    // MARK: Talking to the helper

    /// Stands in for LaunchServices: runs `serve` on a connected socket.
    func launcher(_ serve: @escaping (UnixSocket) -> Void) -> CalendarHelperLauncher {
        { _, path, _ in
            DispatchQueue.global().async { if let peer = try? UnixSocket.connect(to: path) { serve(peer) } }
        }
    }
    func soon() -> Date { Date().addingTimeInterval(5) }
    func ask(_ request: [String: Any], writes: Bool = false, app: URL = URL(fileURLWithPath: "/"),
             _ launch: @escaping CalendarHelperLauncher) -> [String: Any] {
        do { return try askCalendarHelper(request, changesData: writes, replyTimeout: 1, connectTimeout: 1, app: app, launch: launch) }
        catch let error as CalendarToolError { return ["error": error.code, "message": error.message] }
        catch { return ["error": "\(error)"] }
    }
    let working = launcher { peer in
        guard let data = peer.receive(by: soon()),
              let request = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let reply = try? JSONSerialization.data(withJSONObject: calendarHelperReply(request, store: store)) else { return }
        _ = peer.send(reply, by: soon())
    }
    let answered = ask(["tool": "calendar_list", "args": [String: Any]()], working)
    t.equal(((answered["result"] as? [String: Any])?["calendars"] as? [Any])?.count, 3, "helper: a call goes through the socket")
    t.equal(ask(["tool": "calendar_events", "args": [String: Any]()], working)["error"] as? String, "invalid_args", "helper: tool errors come back")
    t.equal((ask([:], working)["access"] as? [String: String])?["events"], "full", "helper: status")
    let blob = String(repeating: "x", count: 300_000)
    let big = ask(["blob": blob], launcher { peer in if let data = peer.receive(by: soon()) { _ = peer.send(data, by: soon()) } })
    t.equal(big["blob"] as? String, blob, "helper: messages larger than a socket buffer arrive whole")
    let lost = ask(["tool": "event_create"], writes: true, launcher { peer in _ = peer.receive(by: soon()) })
    t.equal(lost["error"] as? String, "timeout", "helper: no reply is an error")
    t.check((lost["message"] as? String ?? "").contains("may or may not have been made"), "helper: a lost write is reported as unknown")
    t.equal(ask([:]) { _, _, failed in failed("nope") }["error"] as? String, "helper_failed", "helper: a refused launch is reported")
    t.equal(ask([:]) { _, _, _ in }["error"] as? String, "helper_failed", "helper: never connecting is reported, not waited for")
    t.equal(ask([:], app: URL(fileURLWithPath: "/nonexistent.app"), working)["error"] as? String, "helper_not_installed", "helper: missing app")
    t.equal((calendarHelperReply(["protocol": 0, "tool": "event_create"], store: store)["error"] as? [String: Any])?["code"] as? String,
            "helper_outdated", "helper: refuses another version")

    // MARK: Reminder alerts, on an unsaved EKReminder

    let eventKit = EventKitStore()
    let reminder = EKReminder(eventStore: eventKit.store)
    func setDue(_ due: ReminderChanges.DueChange) {
        var changes = ReminderChanges()
        changes.due = due
        do { try eventKit.apply(changes, to: reminder) } catch { t.check(false, "applying a due date: \(error)") }
    }
    let noon = Date(timeIntervalSince1970: 1_772_406_000)
    setDue(.set(.time(noon)))
    t.equal(reminder.alarms?.compactMap(\.absoluteDate) ?? [], [noon], "a due time sets one alert")
    t.equal(eventKit.record(reminder).due, .time(noon), "a due time reads back")
    setDue(.set(.time(noon.addingTimeInterval(3600))))
    t.equal(reminder.alarms?.compactMap(\.absoluteDate) ?? [], [noon.addingTimeInterval(3600)], "a new due time replaces the alert")
    // The owner's own alert, 30 minutes before.
    let own = EKAlarm(absoluteDate: noon.addingTimeInterval(1800))
    own.soundName = "Ping"
    reminder.addAlarm(own)
    setDue(.set(.time(noon)))
    t.equal(Set(reminder.alarms?.compactMap(\.absoluteDate) ?? []), [noon, noon.addingTimeInterval(-1800)], "other alerts keep their distance")
    t.equal(reminder.alarms?.compactMap(\.soundName) ?? [], ["Ping"], "and their sound")
    let today = CalendarClock(timeZone: .current).calendar.startOfDay(for: noon)
    setDue(.set(.day(today)))
    t.equal(reminder.alarms?.count ?? 0, 0, "a due date has no alert")
    t.equal(reminder.dueDateComponents?.hour, nil, "a due date has no hour")
    t.equal(eventKit.record(reminder).due, .day(today), "a due date reads back")
    let gregorian = CalendarClock(timeZone: .current).calendar
    func fields(_ date: Date) -> DateComponents { gregorian.dateComponents([.year, .month, .day], from: date) }
    func day(_ offset: Int) -> Date { gregorian.date(byAdding: .day, value: offset, to: today)! }
    reminder.startDateComponents = fields(day(-1))
    setDue(.set(.day(day(4))))
    t.equal(reminder.startDateComponents?.day, fields(day(-1)).day, "an earlier start date is left alone")
    setDue(.set(.day(day(-3))))
    t.equal(reminder.startDateComponents?.day, fields(day(-3)).day, "a start date after the new due date moves to it")
    setDue(.set(.time(noon)))
    t.equal(reminder.startDateComponents?.hour, gregorian.component(.hour, from: noon), "a start equal to the due date follows it, time included")
    reminder.startDateComponents = gregorian.dateComponents([.year, .month, .day, .hour, .minute], from: day(-1).addingTimeInterval(3600))
    setDue(.set(.day(day(1))))
    t.equal(reminder.startDateComponents?.day, fields(day(-1)).day, "an earlier start time keeps its day")
    t.equal(reminder.startDateComponents?.hour, nil, "and loses its time when the due date has none")
    setDue(.clear)
    t.equal(eventKit.record(reminder).due, nil, "clearing the due date")

    // What Swift throws for a NO without an error.
    let noChange = NSError(domain: "Foundation._GenericObjCError", code: 0)
    t.check((try? EventKitStore.ignoringNoChange { throw noChange }) != nil, "saving an unchanged event is no failure")
    t.check((try? EventKitStore.ignoringNoChange { throw NSError(domain: EKErrorDomain, code: 1) }) == nil, "a refused save is one")
}
