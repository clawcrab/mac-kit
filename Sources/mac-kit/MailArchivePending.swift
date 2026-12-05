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
//   • it is back in INBOX (Gmail never moved it: the "UID 0" answer), or the
//     index shows it archived after all: nothing to finish, the record goes;
//   • anything else (not visible yet, a local-only row, several copies, an
//     unreadable index): the record stays and nothing is touched.
//
// Only recorded fingerprints (Message-ID hash + Date, the rule every other
// check uses) are ever copied out of Trash, so mail the user deleted is not
// brought back. One narrow exception is accepted: a message that mail_archive
// was asked to archive, that bounced back to INBOX, and that the user then
// deleted by hand before the next mail_archive call ends up archived in All
// Mail instead of in Trash.
//
// A resume that issues its COPY and still cannot confirm the archive keeps the
// record, counts the attempt and — like any unconfirmed archive — keeps the
// rest of that call's batch from being attempted. After
// `gmailArchiveResumeMaxAttempts` such attempts the record is only reported,
// no longer acted on. Records older than Gmail's 30-day Trash retention are
// dropped.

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

    func sameMessage(as other: GmailArchivePendingRecord) -> Bool {
        accountUUID == other.accountUUID && messageHash == other.messageHash && dateSent == other.dateSent
    }
}

/// Gmail empties Trash after 30 days: an older record can no longer be finished.
let gmailArchivePendingMaxAge: TimeInterval = 30 * 24 * 3600
/// Resumes that may issue a COPY for one record.
let gmailArchiveResumeMaxAttempts = 3

/// The records file. Every change is read-modify-write of the whole file,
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

    /// Add a record, replacing an older one for the same message.
    func add(_ record: GmailArchivePendingRecord) throws {
        var records = try load().filter { !$0.sameMessage(as: record) }
        records.append(record)
        try save(records)
    }

    /// Remove the record for this message, if there is one.
    func remove(_ record: GmailArchivePendingRecord) throws {
        let records = try load()
        let kept = records.filter { !$0.sameMessage(as: record) }
        if kept.count != records.count { try save(kept) }
    }

    /// Replace the record for this message (attempt count).
    func update(_ record: GmailArchivePendingRecord) throws {
        var records = try load()
        guard let index = records.firstIndex(where: { $0.sameMessage(as: record) }) else { return }
        records[index] = record
        try save(records)
    }
}

/// The record-keeping a run does around its delete (GmailArchiveEnv's
/// `recordPending` / `clearPending`), on `store`.
func gmailArchivePendingHooks(store: GmailArchivePendingStore, originalID: Int64, messageID: String,
                              messageHash: Int64, dateSent: Int64, accountUUID: String,
                              now: @escaping () -> TimeInterval = { Date().timeIntervalSince1970 })
    -> (record: (Int64) -> Bool, clear: () -> Void) {
    func make(_ watermark: Int64) -> GmailArchivePendingRecord {
        GmailArchivePendingRecord(originalID: originalID, messageID: messageID, messageHash: messageHash,
                                  dateSent: dateSent, accountUUID: accountUUID, watermark: watermark,
                                  recordedAt: now())
    }
    return (record: { watermark in (try? store.add(make(watermark))) != nil },
            clear: { try? store.remove(make(0)) })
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

func gmailArchiveResumePlan(state: GmailArchiveState, watermark: Int64) -> GmailArchiveResumePlan {
    guard let inbox = state.inbox, let allMail = state.allMail, let trash = state.trash,
          let recovered = state.recovered, let synced = state.synced, let elsewhere = state.elsewhere else {
        return .keep("the mail index could not be read for this message")
    }
    let freshAllMail = allMail.filter { $0 > watermark }
    let freshRecovered = recovered.filter { $0 > watermark }
    if !inbox.isEmpty && trash.isEmpty {
        return .drop("the message is in INBOX: Gmail never moved it, or it was moved back. Nothing to finish; archive it again if it should go")
    }
    if inbox.isEmpty && trash.isEmpty && allMail.count == 1 && freshAllMail.count == 1
        && synced.contains(freshAllMail[0]) && freshRecovered.isEmpty {
        return .drop("the mail index shows it archived after all (one server-confirmed copy in All Mail, none in INBOX or Trash)")
    }
    if inbox.isEmpty && allMail.isEmpty && trash.count == 1 && trash[0] > watermark && synced.contains(trash[0])
        && freshRecovered.isEmpty && elsewhere.isEmpty {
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
}

/// Look at one record and, when its message sits in Trash waiting, finish the
/// archive. `env` is the message's environment (its delete is never called).
func gmailArchiveResume(record: GmailArchivePendingRecord, env: GmailArchiveEnv, now: TimeInterval,
                        timing: GmailArchiveTiming = GmailArchiveTiming()) -> GmailArchiveResumeResult {
    let state = env.observe()
    switch gmailArchiveResumePlan(state: state, watermark: record.watermark) {
    case .drop(let reason):
        return GmailArchiveResumeResult(status: nil, message: "\(reason) \(state.summary)", drop: true)
    case .keep(let reason):
        if now - record.recordedAt > gmailArchivePendingMaxAge {
            return GmailArchiveResumeResult(status: nil, message: "\(reason), and the record is older than Gmail's 30-day Trash retention — giving up on it \(state.summary)", drop: true, expired: true)
        }
        return GmailArchiveResumeResult(status: nil, message: "\(reason) — left as it is, will look again on the next mail_archive call; check in Gmail (INBOX and Trash) if this persists \(state.summary)", drop: false)
    case .refile(let trashID):
        if record.attempts >= gmailArchiveResumeMaxAttempts {
            return GmailArchiveResumeResult(status: nil, message: "still in Trash (row \(trashID)) after \(record.attempts) attempts to copy it into All Mail — no longer retried; move it out of Gmail's Trash by hand \(state.summary)", drop: false)
        }
        let result = gmailArchiveRefileAndSettle(trashID: trashID, watermark: record.watermark, deleted: .done,
                                                 env: env, timing: timing)
        switch result.status {
        case .ok:
            return GmailArchiveResumeResult(status: .healed, message: "an earlier mail_archive call deleted this message from INBOX and did not get to copy it out of Trash; finished now: Trash row \(trashID) copied into All Mail, server-confirmed, nothing left in INBOX or Trash", drop: true)
        case .healed:
            return GmailArchiveResumeResult(status: .healed, message: "an earlier mail_archive call left this message in Trash; finished now — \(result.message)", drop: true)
        default:
            return GmailArchiveResumeResult(status: result.status, message: "tried to finish an earlier archive left in Trash (row \(trashID)): \(result.message)", drop: false, attempted: true)
        }
    }
}

/// What going through the records produced.
struct GmailArchiveResumeReport: Equatable {
    /// One line per record that is worth telling the caller about.
    var lines: [String] = []
    /// Set when a finish was attempted and not confirmed: the call's own
    /// batch must not be attempted (the text says why).
    var blocked: String?
}

/// Go through every record: finish what can be finished, drop what is done,
/// leave the rest. `makeEnv` builds the environment for a record's message,
/// or throws when it cannot (account gone, index unreadable).
func gmailArchiveResumeAll(store: GmailArchivePendingStore, now: TimeInterval,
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
        let label = "  [pending \(record.originalID)]"
        // A finish that could not be confirmed means Mail.app or Gmail is not
        // well: nothing else is copied in this call.
        if report.blocked != nil {
            report.lines.append("\(label) UNKNOWN — not looked at: an earlier unfinished archive could not be finished in this call")
            continue
        }
        let env: GmailArchiveEnv
        do {
            env = try makeEnv(record)
        } catch {
            let expired = now - record.recordedAt > gmailArchivePendingMaxAge
            if expired { try? store.remove(record) }
            report.lines.append("\(label) UNKNOWN — unfinished archive of \(record.messageID): \(error)\(expired ? "; the record is older than 30 days and was dropped" : "")")
            continue
        }
        let result = gmailArchiveResume(record: record, env: env, now: now, timing: timing)
        if result.drop {
            try? store.remove(record)
        } else if result.attempted {
            var counted = record
            counted.attempts += 1
            try? store.update(counted)
            report.blocked = "an earlier archive left in Trash (message \(record.originalID)) could not be finished in this call"
        }
        if let status = result.status {
            report.lines.append("\(label) \(status.rawValue) — \(record.messageID): \(result.message)")
        } else if !result.drop {
            report.lines.append("\(label) PENDING — \(record.messageID): \(result.message)")
        }
        // A record dropped without anything done (back in INBOX, already
        // archived) is not worth a line; one that expired is.
        else if result.expired {
            report.lines.append("\(label) DROPPED — \(record.messageID): \(result.message)")
        }
    }
    return report
}
