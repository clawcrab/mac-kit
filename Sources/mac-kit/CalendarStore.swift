import Foundation

// MARK: - What the calendar/reminder tools need from a store
//
// The tools' rules (argument checks, occurrence lookup, confirmations, limits)
// live in CalendarTools.swift and only see this protocol. EventKitStore is the
// real one; self-test injects a fake, so no check ever touches real data.

enum CalendarDomain: String, CaseIterable {
    case events, reminders

    /// Pane name under System Settings > Privacy & Security.
    var settingsPane: String { self == .events ? "Calendars" : "Reminders" }
}

enum CalendarAccess: String {
    case full
    case writeOnly = "write_only"
    case notDetermined = "not_determined"
    case denied
    case restricted
}

/// An event calendar or a reminder list.
struct CalendarInfo {
    var id: String
    var title: String
    var source: String
    var writable: Bool
    /// Filled by macOS itself ("Found in Mail", Siri suggestions), not by the owner.
    var systemGenerated = false
}

struct EventRecord {
    var id: String
    var title: String
    var start: Date
    /// All-day events: any moment on the last day, or the midnight ending it.
    var end: Date
    var allDay: Bool
    var calendarID: String
    var location: String?
    var notes: String?
    var recurring = false
    var attendeeCount = 0
    /// nil when the event has no organizer.
    var organizerIsOwner: Bool?
    /// The owner's own reply to an invitation, when it isn't a plain yes.
    var ownerReply: String?
    var canceled = false
    /// The store's own object for this occurrence.
    var handle: AnyObject?
}

struct EventChanges {
    struct When { var start: Date; var end: Date; var allDay: Bool }
    var title: String?
    var when: When?
    /// "" clears.
    var location: String?
    var notes: String?
    var isEmpty: Bool { title == nil && when == nil && location == nil && notes == nil }
}

enum EventSpan: String { case this, future }

enum ReminderDue: Equatable {
    /// Midnight, local time, of a day with no time set.
    case day(Date)
    case time(Date)

    var date: Date { switch self { case .day(let d), .time(let d): return d } }
}

struct ReminderRecord {
    var id: String
    var title: String
    var listID: String
    var due: ReminderDue?
    /// EventKit's scale: 0 none, 1-4 high, 5 medium, 6-9 low.
    var priority = 0
    var notes: String?
    var completed = false
    var completedAt: Date?
    var recurring = false
    var handle: AnyObject?
}

struct ReminderChanges {
    enum DueChange { case clear, set(ReminderDue) }
    var title: String?
    /// Also decides the alert: a time sets one, a day or `clear` removes it.
    var due: DueChange?
    var priority: Int?
    /// "" clears.
    var notes: String?
    var completed: Bool?
    var listID: String?
    var isEmpty: Bool {
        title == nil && due == nil && priority == nil && notes == nil && completed == nil && listID == nil
    }
}

protocol CalendarStore {
    /// Never prompts.
    func access(_ domain: CalendarDomain) -> CalendarAccess

    func eventCalendars() -> [CalendarInfo]
    func defaultEventCalendarID() -> String?
    /// Occurrences overlapping start..<end, recurring events expanded.
    func events(from start: Date, to end: Date, calendarIDs: [String]) -> [EventRecord]
    func createEvent(title: String, when: EventChanges.When, calendarID: String,
                     location: String?, notes: String?, alertMinutesBefore: Int?) throws -> EventRecord
    func updateEvent(_ event: EventRecord, _ changes: EventChanges, span: EventSpan) throws -> EventRecord
    func deleteEvent(_ event: EventRecord, span: EventSpan) throws

    func reminderLists() -> [CalendarInfo]
    func defaultReminderListID() -> String?
    func reminders(completed: Bool, listIDs: [String]) throws -> [ReminderRecord]
    func reminder(id: String) -> ReminderRecord?
    func createReminder(_ fields: ReminderChanges, listID: String) throws -> ReminderRecord
    func updateReminder(_ reminder: ReminderRecord, _ changes: ReminderChanges) throws -> ReminderRecord
    func deleteReminder(_ reminder: ReminderRecord) throws
}

/// Titles macOS gives the calendars it fills itself. EventKitStore asks EventKit
/// first; this is the fallback. Quote marks are ignored when comparing.
func isSystemGeneratedCalendarTitle(_ title: String) -> Bool {
    let plain = title.filter { !"\"“”「」『』 ".contains($0) }.lowercased()
    if ["siri建议", "siri建議", "sirisuggestions"].contains(plain) { return true }
    if plain.hasPrefix("sirifoundin") { return true }
    let places = ["mail", "naturallanguage", "messages", "wallet"]
    if places.contains(where: { plain == "foundin\($0)" }) { return true }
    let hans = ["邮件", "自然语言", "信息", "钱包"], hant = ["郵件", "自然語言", "訊息", "錢包"]
    return hans.contains { plain == "在\($0)中找到" } || hant.contains { plain == "在\($0)中找到" }
}
