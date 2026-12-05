import Foundation

// MARK: mail_archive, Gmail path — unfinished archives are written down and finished later
//
// A Gmail archive is two server hops through Trash (see MailArchiveGmail.swift):
// delete the INBOX copy, then copy the Trash copy into All Mail. Between the
// two the message is, on Gmail, a deleted message — and Gmail empties Trash
// after 30 days. Until 2026-12-05 nothing came back for a message whose first
// hop outlasted the run:
//
//   2026-12-05 (row 50908): Mail.app's All Mail connection was slow for
//   minutes. `UID COPY 60482 Trash` went out 24s after the delete and Gmail
//   answered `NO System Error (Failure)` 59s later — having moved the message
//   anyway. Mail.app dropped its own UID-less Trash row and learned of the
//   real one (Trash UID 10298) from the Trash session 87s after the delete.
//   The run had stopped waiting at 45s and reported UNKNOWN; the message
//   stayed in Gmail's Trash, in no other mailbox.
//
// So, besides waiting longer (`arrivalWindow`), every Gmail archive is
// recorded in ~/.mac-kit/mail-archive-pending.json BEFORE its delete is
// issued, and the record is only removed once the archive is confirmed (or
// the delete was refused without changing anything). Whatever cuts a run
// short — the window, a killed osascript, a killed mac-kit, a client that
// stopped waiting — leaves the record behind, and the next mail_archive call
// starts by going through the records:
//
//   • the message is now in Trash only, as one server-acknowledged row
//     created after the record's watermark: finish the archive (synchronize,
//     COPY into All Mail, confirm) — the same code the run itself uses.
//     Reported as HEALED;
//   • the index shows it archived after all: nothing to finish, the record
//     goes;
//   • it is in INBOX (Gmail never moved it: the "UID 0" answer): the record
//     goes too, but only once it is `gmailArchivePendingInboxGrace` old — a
//     delete whose Mail.app call hung can still land after a look that shows
//     INBOX, and must find its record;
//   • anything else (not visible yet, a local-only row, several copies, an
//     unreadable index): the record stays and nothing is touched.
//
// Only recorded fingerprints (Message-ID hash + Date, the rule every other
// check uses) are ever copied out of Trash. A fingerprint alone would also
// match a message the archive did complete for and the user deleted later
// (the record can outlive a completed archive: the process died before
// removing it, or the delete call timed out and the run ended UNKNOWN). So
// once a run has seen its acknowledged Trash row it writes that row's Trash
// UID into the record, and from then on only that UID is ever copied: a later
// deletion by the user gets a new Trash UID, which ends the record instead.
// What is left is one narrow case, accepted: a run that never saw its Trash
// row (no UID recorded), whose message bounced back to INBOX and was deleted
// by the user before the next mail_archive call, ends up archived in All Mail
// instead of in Trash.
//
// A resume that issues its COPY and still cannot confirm the archive keeps the
// record, counts the attempt and — like any unconfirmed archive — keeps the
// rest of that call's batch from being attempted. After
// `gmailArchiveResumeMaxAttempts` such attempts the record is only reported,
// no longer acted on. A record that still cannot be finished after
// `gmailArchivePendingMaxAge` (twice Gmail's 30-day Trash retention, since a
// delete queued offline can land long after it was recorded) is dropped,
// unless the index still shows a Trash row for it or cannot be read.
//
// Only one mail_archive call runs at a time on the machine
// (`mailArchiveExclusive`), so no two calls act on the same record. Beyond
// that the file is shared by every mac-kit process: each change holds an exclusive
// lock on a sibling .lock file for its whole read-modify-write, a record is
// never written over (a second archive of a message whose record is still
// there is refused before it deletes anything), and a decision made on a
// record is only ever applied to that very record.

/// One archive whose delete was (or was about to be) issued and whose
/// confirmation has not been seen.
struct GmailArchivePendingRecord: Codable, Equatable {
    /// The INBOX row the caller asked to archive (gone once the delete lands).
    var originalID: Int64
    /// RFC Message-ID header, and its hash in messages.message_id.
    var messageID: String
    var messageHash: Int64
    /// Date header, seconds; with the hash, the fingerprint.
    var dateSent: Int64
    var accountUUID: String
    /// Largest messages.ROWID before the delete: this archive's Trash arrival
    /// and All Mail copy are above it.
    var watermark: Int64
    /// When the record was written (seconds since 1970).
    var recordedAt: TimeInterval
    /// Resumes that issued a COPY without ending in a confirmed archive.
    var attempts: Int = 0
    /// The IMAP UID, in Trash, of the row this archive's delete produced —
    /// set once the run has seen it acknowledged. nil: never seen.
    var trashUID: Int64?
    /// When a COPY of that row was last about to be issued (seconds since
    /// 1970), by the run or by a resume. nil: never.
    var lastCopyAt: TimeInterval?

    func sameMessage(as other: GmailArchivePendingRecord) -> Bool {
        accountUUID == other.accountUUID && messageHash == other.messageHash && dateSent == other.dateSent
    }

    /// The very record `other` was read as (not a newer one for the same
    /// message): what a decision made on `other` may be applied to.
    func sameRecord(as other: GmailArchivePendingRecord) -> Bool {
        sameMessage(as: other) && recordedAt == other.recordedAt && watermark == other.watermark
    }
}

/// Gmail empties Trash 30 days after the message got there, which can be
/// well after the record was written (a delete queued while offline): a
/// record is given up on after twice that.
let gmailArchivePendingMaxAge: TimeInterval = 60 * 24 * 3600
/// How long after a COPY was issued before a resume may issue another. A
/// Mail.app call that timed out (or whose caller was killed) can still be
/// carried out by Mail.app afterwards; a resume that follows at once would
/// copy the same Trash row a second time.
let gmailArchiveResumeCopyGap: TimeInterval = 600
/// How old a record must be before "the message is in INBOX" ends it. Mail.app
/// gives up on a server command after about a minute; an hour leaves room
/// for a hung Mail.app call whose delete lands late.
let gmailArchivePendingInboxGrace: TimeInterval = 3600
/// Resumes that may issue a COPY for one record.
let gmailArchiveResumeMaxAttempts = 3

/// The records file. Every change is a read-modify-write of the whole file
/// under an exclusive lock (other mac-kit processes use the same file),
/// written atomically. A missing file is an empty list; a file that cannot be
/// read or decoded throws — never treated as empty, or its records would be
/// overwritten.
struct GmailArchivePendingStore {
    let url: URL

    static var standard: GmailArchivePendingStore {
        GmailArchivePendingStore(url: FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".mac-kit/mail-archive-pending.json"))
    }

    func load() throws -> [GmailArchivePendingRecord] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        let data = try Data(contentsOf: url)
        if data.isEmpty { return [] }
        return try JSONDecoder().decode([GmailArchivePendingRecord].self, from: data)
    }

    private func save(_ records: [GmailArchivePendingRecord]) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(records).write(to: url, options: .atomic)
    }

    /// Run `body` holding the exclusive lock (blocks while another process has it).
    private func locked<T>(_ body: () throws -> T) throws -> T {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fd = open(url.path + ".lock", O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else { throw ToolError("could not open the lock file for \(url.path) (errno \(errno))") }
        defer { close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { throw ToolError("could not lock \(url.path) (errno \(errno))") }
        defer { flock(fd, LOCK_UN) }
        return try body()
    }

    /// Add a record. Returns the record already there for the same message
    /// instead — and adds nothing — when there is one: an unfinished archive
    /// is never written over (its delete may still be on its way).
    func add(_ record: GmailArchivePendingRecord) throws -> GmailArchivePendingRecord? {
        try locked {
            var records = try load()
            if let existing = records.first(where: { $0.sameMessage(as: record) }) { return existing }
            records.append(record)
            try save(records)
            return nil
        }
    }

    /// Remove exactly this record (not a newer one for the same message).
    /// A record that is no longer there is not an error.
    func remove(_ record: GmailArchivePendingRecord) throws {
        try locked {
            let records = try load()
            let kept = records.filter { !$0.sameRecord(as: record) }
            if kept.count != records.count { try save(kept) }
        }
    }

    /// Change exactly this record in place. False when it is no longer there.
    @discardableResult
    func update(_ record: GmailArchivePendingRecord, _ change: (inout GmailArchivePendingRecord) -> Void) throws -> Bool {
        try locked {
            var records = try load()
            guard let index = records.firstIndex(where: { $0.sameRecord(as: record) }) else { return false }
            change(&records[index])
            try save(records)
            return true
        }
    }
}

/// Run `body` while holding the machine-wide mail_archive lock (an exclusive
/// flock on `lockURL`; blocks while another call holds it). One mail_archive
/// call at a time, across every mac-kit process: two calls going through the
/// same records could otherwise both copy the same Trash row, or one could
/// drop a record the other is acting on — and two archives interleaving their
/// deletes and COPYs in Mail.app is nothing the index checks were built for.
func mailArchiveExclusive<T>(lockURL: URL = FileManager.default.homeDirectoryForCurrentUser
                                 .appendingPathComponent(".mac-kit/mail-archive.lock"),
                             _ body: () throws -> T) throws -> T {
    try FileManager.default.createDirectory(at: lockURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    let fd = open(lockURL.path, O_CREAT | O_RDWR, 0o600)
    guard fd >= 0 else { throw ToolError("could not open the mail_archive lock \(lockURL.path) (errno \(errno)) — nothing was changed") }
    defer { close(fd) }
    guard flock(fd, LOCK_EX) == 0 else { throw ToolError("could not take the mail_archive lock \(lockURL.path) (errno \(errno)) — nothing was changed") }
    defer { flock(fd, LOCK_UN) }
    return try body()
}

/// The record-keeping a run does around its delete (GmailArchiveEnv's
/// `recordPending` / `clearPending` / `notePendingTrashUID`), on `store`.
/// `record` returns nil when the record is on disk, else why not — including
/// that an earlier archive of the same message is still unfinished. `clear`
/// and `noteTrashUID` act on the record this run wrote, and only on it.
func gmailArchivePendingHooks(store: GmailArchivePendingStore, originalID: Int64, messageID: String,
                              messageHash: Int64, dateSent: Int64, accountUUID: String,
                              now: @escaping () -> TimeInterval = { Date().timeIntervalSince1970 })
    -> (record: (Int64) -> String?, clear: () -> Bool, noteTrashUID: (Int64) -> Bool) {
    var written: GmailArchivePendingRecord?
    return (
        record: { watermark in
            let record = GmailArchivePendingRecord(originalID: originalID, messageID: messageID, messageHash: messageHash,
                                                   dateSent: dateSent, accountUUID: accountUUID, watermark: watermark,
                                                   recordedAt: now())
            do {
                if let existing = try store.add(record) {
                    return "an earlier archive of this message (recorded \(Int(now() - existing.recordedAt))s ago, as message \(existing.originalID)) is still unfinished, and its delete may yet reach Gmail; mail_archive goes through unfinished archives at the start of every call and drops this one once the message has been back in INBOX for \(Int(gmailArchivePendingInboxGrace / 60)) minutes"
                }
                written = record
                return nil
            } catch {
                return "could not write the unfinished-archive record \(store.url.path) (\(error)), and without it a message left in Trash would never be picked up again"
            }
        },
        clear: {
            guard let record = written else { return true }
            return (try? store.remove(record)) != nil
        },
        noteTrashUID: { uid in
            guard let record = written else { return false }
            return (try? store.update(record) { $0.trashUID = uid; $0.lastCopyAt = now() }) == true
        })
}

/// What to do about one record, given where the index shows its message now.
enum GmailArchiveResumePlan: Equatable {
    /// In Trash only, as this one server-acknowledged row: finish the archive.
    case refile(Int64)
    /// Nothing left to finish; the record can go.
    case drop(String)
    /// Not (yet) a state that can be finished safely; touch nothing.
    case keep(String)
}

/// `trashUID` is the record's (nil: its run never saw the Trash row), `age`
/// the record's age in seconds, `uidOfRow` the IMAP UID of a Trash row.
func gmailArchiveResumePlan(state: GmailArchiveState, watermark: Int64, trashUID: Int64? = nil,
                            age: TimeInterval = gmailArchivePendingInboxGrace,
                            uidOfRow: (Int64) -> Int64? = { _ in nil }) -> GmailArchiveResumePlan {
    guard let inbox = state.inbox, let allMail = state.allMail, let trash = state.trash,
          let recovered = state.recovered, let synced = state.synced, let elsewhere = state.elsewhere else {
        return .keep("the mail index could not be read for this message")
    }
    let freshAllMail = allMail.filter { $0 > watermark }
    let freshRecovered = recovered.filter { $0 > watermark }
    if !inbox.isEmpty && trash.isEmpty {
        // A delete whose Mail.app call hung can still land after this look.
        if age < gmailArchivePendingInboxGrace {
            return .keep("the message is in INBOX, and the record is too recent to rule out a delete that is still on its way")
        }
        return .drop("the message is in INBOX: Gmail never moved it, or it was moved back. Nothing to finish; archive it again if it should go")
    }
    if inbox.isEmpty && trash.isEmpty && allMail.count == 1 && freshAllMail.count == 1
        && synced.contains(freshAllMail[0]) && freshRecovered.isEmpty {
        return .drop("the mail index shows it archived after all (one server-confirmed copy in All Mail, none in INBOX or Trash)")
    }
    if inbox.isEmpty && allMail.isEmpty && trash.count == 1 && trash[0] > watermark && synced.contains(trash[0])
        && freshRecovered.isEmpty && elsewhere.isEmpty {
        // The run saw its Trash row: only that very message-in-Trash (same
        // Trash UID) is its unfinished archive. Another UID means it left
        // Trash since and was deleted again — by the user.
        if let trashUID {
            guard let now = uidOfRow(trash[0]) else {
                return .keep("could not read the Trash row's UID to compare it with the recorded one")
            }
            guard now == trashUID else {
                return .drop("the Trash copy (UID \(now)) is not the one this archive left there (UID \(trashUID)): the message left Trash and was deleted again since. Not touched")
            }
        }
        return .refile(trash[0])
    }
    return .keep("not in a state that can be finished safely yet")
}

/// The outcome for one record.
struct GmailArchiveResumeResult: Equatable {
    /// HEALED (the archive was finished), UNKNOWN / ERROR / AMBIGUOUS (a
    /// finish was attempted and not confirmed), or nil when nothing was done.
    var status: MailArchiveStatus?
    var message: String
    /// The record is finished with and can be removed.
    var drop: Bool
    /// A COPY was issued without ending in a confirmed archive.
    var attempted: Bool = false
    /// Dropped only because the record outlived Gmail's Trash retention.
    var expired: Bool = false
    /// Like an archive that is not a clean OK, this keeps the call's own
    /// batch from being attempted.
    var stopBatch: Bool = false
}

/// Look at one record and, when its message sits in Trash waiting, finish the
/// archive. `env` is the message's environment (its delete is never called).
/// `pin` writes a Trash UID into the stored record (false when that failed).
func gmailArchiveResume(record: GmailArchivePendingRecord, env: GmailArchiveEnv, now: TimeInterval,
                        timing: GmailArchiveTiming = GmailArchiveTiming(),
                        pin: (_ trashUID: Int64) -> Bool) -> GmailArchiveResumeResult {
    let state = env.observe()
    switch gmailArchiveResumePlan(state: state, watermark: record.watermark, trashUID: record.trashUID,
                                  age: now - record.recordedAt, uidOfRow: env.rowUID) {
    case .drop(let reason):
        return GmailArchiveResumeResult(status: nil, message: "\(reason) \(state.summary)", drop: true)
    case .keep(let reason):
        // Given up on with age — but not while the index still shows a
        // Trash row for it, or cannot say.
        if now - record.recordedAt > gmailArchivePendingMaxAge, state.trash == [], state.inbox != nil,
           state.allMail != nil, state.recovered != nil, state.synced != nil, state.elsewhere != nil {
            return GmailArchiveResumeResult(status: nil, message: "\(reason), and the record is \(Int(gmailArchivePendingMaxAge / 86400)) days old, past Gmail's Trash retention — giving up on it \(state.summary)", drop: true, expired: true)
        }
        return GmailArchiveResumeResult(status: nil, message: "\(reason) — left as it is, will look again on the next mail_archive call; check in Gmail (INBOX and Trash) if this persists \(state.summary)", drop: false)
    case .refile(let trashID):
        if record.attempts >= gmailArchiveResumeMaxAttempts {
            return GmailArchiveResumeResult(status: nil, message: "still in Trash (row \(trashID)) after \(record.attempts) attempts to copy it into All Mail — no longer retried; move it out of Gmail's Trash by hand \(state.summary)", drop: false)
        }
        // The Trash UID goes into the record before anything is copied: should
        // this call die after its COPY, the record must not match a later
        // deletion of the (then archived) message by the user.
        // An earlier COPY of this row may still be on its way in Mail.app
        // (its call timed out or its caller was killed): not yet.
        if let last = record.lastCopyAt, now - last < gmailArchiveResumeCopyGap, now >= last {
            return GmailArchiveResumeResult(status: nil, message: "still in Trash (row \(trashID)); a COPY into All Mail was issued \(Int(now - last))s ago and may still be in progress in Mail.app — not copying again within \(Int(gmailArchiveResumeCopyGap / 60)) minutes \(state.summary)", drop: false)
        }
        // The Trash UID (and the time) go into the record before anything is
        // copied — also when the record already has the UID, for the time.
        guard let uid = env.rowUID(trashID), pin(uid) else {
            return GmailArchiveResumeResult(status: nil, message: "in Trash (row \(trashID)) and ready to be finished, but its Trash UID could not be read or written into the record first — nothing was copied \(state.summary)", drop: false)
        }
        let result = gmailArchiveRefileAndSettle(trashID: trashID, watermark: record.watermark, deleted: .done,
                                                 env: env, timing: timing)
        switch result.status {
        case .ok:
            return GmailArchiveResumeResult(status: .healed, message: "an earlier mail_archive call deleted this message from INBOX and did not get to copy it out of Trash; finished now: Trash row \(trashID) copied into All Mail, server-confirmed, nothing left in INBOX or Trash", drop: true)
        case .healed:
            // Archived, but only by a second COPY: Mail.app's Trash session is
            // not keeping up, so nothing more is copied in this call.
            return GmailArchiveResumeResult(status: .healed, message: "an earlier mail_archive call left this message in Trash; finished now — \(result.message)", drop: true, stopBatch: true)
        default:
            return GmailArchiveResumeResult(status: result.status, message: "tried to finish an earlier archive left in Trash (row \(trashID)): \(result.message)", drop: false, attempted: true, stopBatch: true)
        }
    }
}

/// What going through the records produced.
struct GmailArchiveResumeReport: Equatable {
    /// One line per record that is worth telling the caller about.
    var lines: [String] = []
    /// Set when a finish was attempted and was not a clean, confirmed archive:
    /// the call's own batch must not be attempted (the text says why).
    var blocked: String?
}

/// Go through every record: finish what can be finished, drop what is done,
/// leave the rest. `makeEnv` builds the environment for a record's message,
/// or throws when it cannot (account gone, index unreadable).
/// `now` is read afresh for every record (finishing one can take minutes).
func gmailArchiveResumeAll(store: GmailArchivePendingStore, now clock: () -> TimeInterval,
                           timing: GmailArchiveTiming = GmailArchiveTiming(),
                           makeEnv: (GmailArchivePendingRecord) throws -> GmailArchiveEnv) -> GmailArchiveResumeReport {
    var report = GmailArchiveResumeReport()
    let records: [GmailArchivePendingRecord]
    do {
        records = try store.load()
    } catch {
        report.lines.append("  [pending] UNKNOWN — the unfinished-archive records at \(store.url.path) could not be read (\(error)); earlier archives left in Trash are not being finished, and no new Gmail archive can be recorded until the file is fixed or removed")
        return report
    }
    for record in records {
        let now = clock()
        let label = "  [pending \(record.originalID)]"
        // A finish that was not clean means Mail.app or Gmail is not well:
        // nothing else is copied in this call.
        if report.blocked != nil {
            report.lines.append("\(label) PENDING — not looked at in this call: the unfinished archive before it did not finish cleanly")
            continue
        }
        let env: GmailArchiveEnv
        do {
            env = try makeEnv(record)
        } catch {
            report.lines.append("\(label) UNKNOWN — unfinished archive of \(record.messageID): \(error); its record is kept (remove it from \(store.url.path) by hand if the account is gone for good)")
            continue
        }
        let result = gmailArchiveResume(record: record, env: env, now: now, timing: timing) { uid in
            (try? store.update(record) { $0.trashUID = uid; $0.lastCopyAt = clock() }) == true
        }
        var note = ""
        if result.drop {
            if (try? store.remove(record)) == nil {
                note = " (its record could not be removed from \(store.url.path) and will be looked at again by the next call)"
            }
        } else if result.attempted {
            try? store.update(record) { $0.attempts += 1 }
        }
        if result.stopBatch {
            report.blocked = result.status == .healed
                ? "an earlier archive left in Trash (message \(record.originalID)) was only finished by a second COPY"
                : "an earlier archive left in Trash (message \(record.originalID)) could not be finished in this call"
        }
        if let status = result.status {
            report.lines.append("\(label) \(status.rawValue) — \(record.messageID): \(result.message)\(note)")
        } else if !result.drop {
            report.lines.append("\(label) PENDING — \(record.messageID): \(result.message)")
        }
        // A record dropped without anything done (back in INBOX, already
        // archived) is not worth a line; one that expired is.
        else if result.expired {
            report.lines.append("\(label) DROPPED — \(record.messageID): \(result.message)\(note)")
        } else if !note.isEmpty {
            report.lines.append("\(label) UNKNOWN — \(record.messageID): \(result.message)\(note)")
        }
    }
    return report
}
