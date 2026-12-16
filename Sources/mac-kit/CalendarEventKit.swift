import EventKit
import Foundation

// MARK: - EventKit behind the CalendarStore protocol
//
// Only ever runs inside the helper app (see CalendarHelper.swift): macOS files
// the permission under that app, and no other process may read the data.

/// @unchecked: the helper answers one request, one step after another.
final class EventKitStore: CalendarStore, @unchecked Sendable {
    let store = EKEventStore()

    // MARK: Access

    private static func type(_ domain: CalendarDomain) -> EKEntityType { domain == .events ? .event : .reminder }

    func access(_ domain: CalendarDomain) -> CalendarAccess {
        let status = EKEventStore.authorizationStatus(for: Self.type(domain))
        if #available(macOS 14.0, *), status == .writeOnly { return .writeOnly }
        switch status {
        case .notDetermined: return .notDetermined
        case .restricted: return .restricted
        case .denied: return .denied
        default: return .full // .authorized, which macOS 14 renamed .fullAccess
        }
    }

    /// Shows the system prompt if macOS still has a question to ask. Only
    /// `mac-kit permissions request` gets here, never a tool call.
    func requestAccess(_ domain: CalendarDomain) async throws {
        if #available(macOS 14.0, *) {
            switch domain {
            case .events: _ = try await store.requestFullAccessToEvents()
            case .reminders: _ = try await store.requestFullAccessToReminders()
            }
        } else {
            _ = try await store.requestAccess(to: Self.type(domain))
        }
    }

    // MARK: Calendars

    private func info(_ calendar: EKCalendar) -> CalendarInfo {
        CalendarInfo(id: calendar.calendarIdentifier, title: calendar.title, source: calendar.source?.title ?? "",
                     writable: calendar.allowsContentModifications,
                     systemGenerated: Self.isSystemGenerated(calendar))
    }

    /// EventKit knows which calendars it fills itself but doesn't publish the
    /// flags, so they are only read when they exist, with the title as fallback.
    private static func isSystemGenerated(_ calendar: EKCalendar) -> Bool {
        for flag in ["isSuggestedEventCalendar", "isNaturalLanguageSuggestedEventCalendar"]
        where calendar.responds(to: NSSelectorFromString(flag)) {
            if (calendar.value(forKey: flag) as? Bool) == true { return true }
        }
        return isSystemGeneratedCalendarTitle(calendar.title)
    }

    private func calendars(_ ids: [String], _ type: EKEntityType) -> [EKCalendar] {
        store.calendars(for: type).filter { ids.contains($0.calendarIdentifier) }
    }

    private func calendar(_ id: String, _ type: EKEntityType) throws -> EKCalendar {
        guard let calendar = calendars([id], type).first else { throw CalendarToolError.notFound("No such id: \(id).") }
        return calendar
    }

    func eventCalendars() -> [CalendarInfo] { store.calendars(for: .event).map(info) }
    func defaultEventCalendarID() -> String? { store.defaultCalendarForNewEvents?.calendarIdentifier }
    func reminderLists() -> [CalendarInfo] { store.calendars(for: .reminder).map(info) }
    func defaultReminderListID() -> String? { store.defaultCalendarForNewReminders()?.calendarIdentifier }

    // MARK: Events

    private func record(_ event: EKEvent) -> EventRecord {
        let attendees = event.attendees ?? []
        var reply: String?
        switch attendees.first(where: \.isCurrentUser)?.participantStatus {
        case .declined: reply = "declined"
        case .tentative: reply = "tentative"
        case .pending: reply = "pending"
        default: break
        }
        return EventRecord(
            id: event.eventIdentifier ?? "", title: event.title ?? "",
            start: event.startDate, end: event.endDate, allDay: event.isAllDay,
            calendarID: event.calendar?.calendarIdentifier ?? "",
            location: event.location, notes: event.notes,
            recurring: event.hasRecurrenceRules || event.isDetached,
            attendeeCount: attendees.count, organizerIsOwner: event.organizer?.isCurrentUser,
            ownerReply: reply, canceled: event.status == .canceled, handle: event)
    }

    func events(from start: Date, to end: Date, calendarIDs: [String]) -> [EventRecord] {
        // An empty (or nil) calendar list would mean "every calendar" to EventKit.
        let chosen = calendars(calendarIDs, .event)
        guard !chosen.isEmpty else { return [] }
        return store.events(matching: store.predicateForEvents(withStart: start, end: end, calendars: chosen)).map(record)
    }

    private func apply(_ when: EventChanges.When, to event: EKEvent) {
        event.isAllDay = when.allDay
        event.startDate = when.start
        event.endDate = when.end
    }

    /// Saving an event that has no changes returns NO without an error, which
    /// Swift turns into a thrown placeholder. The event is as asked: no failure.
    static func ignoringNoChange(_ save: () throws -> Void) throws {
        do { try save() } catch where (error as NSError).domain == "Foundation._GenericObjCError" {}
    }

    private func item<T>(_ handle: AnyObject?) throws -> T {
        guard let item = handle as? T else { throw CalendarToolError(code: "failed", message: "Lost track of that item; nothing was changed.") }
        return item
    }

    func createEvent(title: String, when: EventChanges.When, calendarID: String,
                     location: String?, notes: String?, alertMinutesBefore: Int?) throws -> EventRecord {
        let event = EKEvent(eventStore: store)
        event.calendar = try calendar(calendarID, .event)
        event.title = title
        apply(when, to: event)
        event.location = location
        event.notes = notes
        if let minutes = alertMinutesBefore { event.addAlarm(EKAlarm(relativeOffset: -60 * Double(minutes))) }
        try store.save(event, span: .thisEvent, commit: true)
        return record(event)
    }

    func updateEvent(_ target: EventRecord, _ changes: EventChanges, span: EventSpan) throws -> EventRecord {
        let event: EKEvent = try item(target.handle)
        if let title = changes.title { event.title = title }
        if let when = changes.when { apply(when, to: event) }
        if let location = changes.location { event.location = location.isEmpty ? nil : location }
        if let notes = changes.notes { event.notes = notes.isEmpty ? nil : notes }
        try Self.ignoringNoChange { try store.save(event, span: span == .this ? .thisEvent : .futureEvents, commit: true) }
        return record(event)
    }

    func deleteEvent(_ target: EventRecord, span: EventSpan) throws {
        let event: EKEvent = try item(target.handle)
        try store.remove(event, span: span == .this ? .thisEvent : .futureEvents, commit: true)
    }

    // MARK: Reminders

    private static var gregorian: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        return calendar
    }

    /// A start or due date, in mac-kit's terms.
    private static func due(_ components: DateComponents?) -> ReminderDue? {
        guard var fields = components else { return nil }
        var calendar = gregorian
        let hasTime = fields.hour != nil
        // A due day is that day wherever the Mac is; a due time is an instant.
        if hasTime, let zone = fields.timeZone { calendar.timeZone = zone }
        fields.calendar = nil
        fields.timeZone = nil
        guard let date = calendar.date(from: fields) else { return nil }
        return hasTime ? .time(date) : .day(calendar.startOfDay(for: date))
    }

    private static func components(_ due: ReminderDue) -> DateComponents {
        let calendar = gregorian
        switch due {
        case .day(let day):
            var fields = calendar.dateComponents([.year, .month, .day], from: day)
            fields.calendar = calendar
            return fields
        case .time(let time):
            var fields = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: time)
            fields.calendar = calendar
            fields.timeZone = calendar.timeZone
            return fields
        }
    }

    func record(_ reminder: EKReminder) -> ReminderRecord {
        ReminderRecord(id: reminder.calendarItemIdentifier, title: reminder.title ?? "",
                       listID: reminder.calendar?.calendarIdentifier ?? "",
                       due: Self.due(reminder.dueDateComponents), priority: reminder.priority, notes: reminder.notes,
                       completed: reminder.isCompleted, completedAt: reminder.completionDate,
                       recurring: reminder.hasRecurrenceRules, handle: reminder)
    }

    func reminders(completed: Bool, listIDs: [String]) throws -> [ReminderRecord] {
        let chosen = calendars(listIDs, .reminder)
        guard !chosen.isEmpty else { return [] }
        let predicate = completed
            ? store.predicateForCompletedReminders(withCompletionDateStarting: nil, ending: nil, calendars: chosen)
            : store.predicateForIncompleteReminders(withDueDateStarting: nil, ending: nil, calendars: chosen)
        let done = DispatchSemaphore(value: 0)
        var found: [EKReminder]?
        let request = store.fetchReminders(matching: predicate) { found = $0; done.signal() }
        guard done.wait(timeout: .now() + 20) == .success else {
            store.cancelFetchRequest(request)
            throw CalendarToolError(code: "timeout", message: "Reminders did not answer within 20 seconds. Try again.")
        }
        guard let found else { throw CalendarToolError(code: "failed", message: "Reminders could not be read.") }
        return found.map(record)
    }

    func reminder(id: String) -> ReminderRecord? {
        (store.calendarItem(withIdentifier: id) as? EKReminder).map(record)
    }

    func apply(_ changes: ReminderChanges, to reminder: EKReminder) throws {
        if let title = changes.title { reminder.title = title }
        if let priority = changes.priority { reminder.priority = priority }
        if let notes = changes.notes { reminder.notes = notes.isEmpty ? nil : notes }
        if let listID = changes.listID { reminder.calendar = try calendar(listID, .reminder) }
        if let change = changes.due {
            moveAlerts(of: reminder, to: change)
            moveStart(of: reminder, to: change)
            switch change {
            case .clear:
                reminder.dueDateComponents = nil
            case .set(let due):
                // A start later than the new due date would be refused.
                reminder.dueDateComponents = Self.components(due)
            }
        }
        if let completed = changes.completed, completed != reminder.isCompleted { reminder.isCompleted = completed }
    }

    /// A due time has an alert at that time; other alerts the owner set keep
    /// their distance to it. Without a due time there are no time alerts.
    /// Location alerts always stay.
    private func moveAlerts(of reminder: EKReminder, to change: ReminderChanges.DueChange) {
        let timeAlerts = (reminder.alarms ?? []).filter { $0.structuredLocation == nil }
        guard case .set(.time(let new)) = change else { return timeAlerts.forEach(reminder.removeAlarm) }
        if case .time(let old)? = Self.due(reminder.dueDateComponents) {
            for alarm in timeAlerts {
                guard let date = alarm.absoluteDate else { continue } // relative ones move by themselves
                let moved = EKAlarm(absoluteDate: new.addingTimeInterval(date.timeIntervalSince(old)))
                // copy() drops these. Setting one also decides the kind of alert.
                if let sound = alarm.soundName { moved.soundName = sound }
                if let address = alarm.emailAddress { moved.emailAddress = address }
                reminder.removeAlarm(alarm)
                reminder.addAlarm(moved)
            }
        }
        let alreadySet = (reminder.alarms ?? []).contains { alarm in alarm.absoluteDate.map { abs($0.timeIntervalSince(new)) < 1 } ?? false }
        if !alreadySet { reminder.addAlarm(EKAlarm(absoluteDate: new)) }
    }

    /// A start equal to the due date (how iOS saves them) follows it. Any other
    /// start stays, but never after the due date, and with a time only if the
    /// due date has one: EventKit has a single all-day flag for both.
    private func moveStart(of reminder: EKReminder, to change: ReminderChanges.DueChange) {
        guard let start = Self.due(reminder.startDateComponents) else { return }
        let followsDue = start == Self.due(reminder.dueDateComponents)
        switch change {
        case .clear:
            if followsDue { reminder.startDateComponents = nil }
        case .set(let due):
            let date = followsDue ? due.date : min(start.date, due.date)
            if case .time = due { reminder.startDateComponents = Self.components(.time(date)) }
            else { reminder.startDateComponents = Self.components(.day(date)) }
        }
    }

    func createReminder(_ fields: ReminderChanges, listID: String) throws -> ReminderRecord {
        let reminder = EKReminder(eventStore: store)
        reminder.calendar = try calendar(listID, .reminder)
        try apply(fields, to: reminder)
        try store.save(reminder, commit: true)
        return record(reminder)
    }

    func updateReminder(_ target: ReminderRecord, _ changes: ReminderChanges) throws -> ReminderRecord {
        let reminder: EKReminder = try item(target.handle)
        try apply(changes, to: reminder)
        try store.save(reminder, commit: true)
        return record(reminder)
    }

    func deleteReminder(_ target: ReminderRecord) throws {
        let reminder: EKReminder = try item(target.handle)
        try store.remove(reminder, commit: true)
    }
}
