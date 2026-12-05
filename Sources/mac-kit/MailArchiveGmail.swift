import Foundation

// MARK: mail_archive, Gmail path — observe in the Envelope Index, act by id
//
// Archiving a Gmail message means dropping its INBOX label: delete the INBOX
// copy (Mail.app routes it to Trash) and copy the Trash copy into All Mail
// (see the mail_archive notes in MailTools.swift for why a plain move is a
// server-side no-op).
//
// "Where is the message now?" used to be answered inside the JXA script with
// `mailbox.messages.whose({messageId: …})`. On All Mail that is a linear scan
// in Mail.app: 42 seconds for ~42,600 messages (measured 2026-11-26), against
// a 50s per-message budget, so every archive timed out — and a script killed
// between the delete and the refile leaves mail in Trash or quarantined in
// "Recovered Messages". The same question is an indexed lookup in the
// Envelope Index, so:
//
//   • every observation is ONE read-only SQL statement over the message's
//     copies (messages.message_id is the Message-ID hash), split per mailbox
//     and matched by fingerprint (Message-ID + Date header). For Gmail,
//     "in INBOX" is a row in the `labels` table on the All Mail row;
//   • Mail.app is only asked to act, in two short calls: delete the caller's
//     exact row from INBOX, then copy the new Trash row to All Mail. Each
//     call finds its message with `whose({id: …})` in INBOX / Trash — small
//     mailboxes, and (unlike byId) a lookup that fails when the message is
//     not in that mailbox — and checks its Message-ID and Date before acting.
//     Nothing ever searches All Mail through Mail.app.
//
// The verdict is unchanged in meaning: OK only when this run's delete and
// refile both returned, the index shows exactly one All Mail copy created by
// the refile (ROWID above the watermark), and nothing in INBOX, Trash or a
// new Recovered copy. "Not (yet) visible anywhere" is never success.
//
// Mail.app applies a move to its local index first and to the server
// afterwards, so a local row proves nothing by itself. Observed 2026-11-27:
// a refile issued as soon as the Trash row appeared looked archived in the
// index for ~15s (new All Mail row, no INBOX label, empty Trash), then
// Mail.app gave up on the server move and dropped the copy into "Recovered
// Messages". A row the server has acknowledged carries its IMAP UID in
// messages.remote_id (every settled All Mail row has one; quarantined rows
// never do). So both steps wait for that acknowledgement:
//   • the Trash copy is only refiled once it has a UID (the server finished
//     the INBOX -> Trash move; moving it earlier is what failed above);
//   • "archived" only counts once the new All Mail copy has a UID, and that
//     state has held unchanged for `stableGap` seconds.
//
// The Trash row's UID is not enough, though: it comes from the COPYUID of
// the delete, which Mail.app reads on its All Mail connection. The refile
// is issued on Mail.app's *Trash* connection, and Gmail silently ignores a
// UID COPY for a UID that session has not been told about yet. Mail.app's
// own log of the two failures after #3 (2026-11-28 and 2026-11-29) shows
// exactly that: the refile went out 1.9s and 3.6s after the message reached
// Trash, before the Trash session had seen it (no EXISTS, no re-SELECT);
// Gmail answered `OK` with no COPYUID; Mail.app logged "Locally added 1
// messages (no UIDPlus)", created a UID-less All Mail row, still sent
// STORE \Deleted + UID EXPUNGE to Trash, and 11-23s later its All Mail check
// found the row had no server copy ("Moving 1 invalid messages to Recovered
// Mail"). Depending on whether the Trash session had caught up by the
// EXPUNGE, the message either stayed in Gmail's Trash (11-29) or was
// expunged from Gmail altogether, the quarantined local copy being the only
// one left (11-28). The refile that worked that morning went out 6.3s
// after, once the Trash session had re-selected Trash.
//
// Waiting does not fix that (#4 tried; measured 2026-12-01): Gmail often
// pushes nothing to the idle Trash session for minutes, and delivers the
// pending EXISTS only in the response to the next command — the COPY itself,
// which it has already evaluated against the stale view (Blue Bottle, row
// 51283: refile 27s after the copy, `* EXISTS 93` arrived with the bare OK,
// and the EXPUNGE that followed deleted the message from Gmail). So:
//
//   • Before refiling, mail_archive asks Mail.app to synchronize the account.
//     That re-selects Trash on a fresh connection, which sees the message,
//     and Mail.app's later commands on Trash go out on it. The Trash
//     mailbox's alleged_change_identifier (the HIGHESTMODSEQ Mail.app last
//     synced Trash to) changes when that SELECT completes; the refile waits
//     for that (about 3s), or `trashSyncWindow`.
//   • The refile is a COPY, not a move: `duplicate` to All Mail. On Gmail,
//     copying a message out of Trash into All Mail un-trashes it (Gmail
//     itself expunges it from Trash), so a COPY that works is the whole
//     archive — and a COPY Gmail ignores changes nothing on the server:
//     Mail.app sends no STORE \Deleted / EXPUNGE after a duplicate, so the
//     message simply stays in Trash. Whether it worked is visible at once:
//     the new All Mail row carries the COPYUID's UID within a second, or it
//     never gets one.
//   • An ignored COPY leaves a UID-less local All Mail row (Mail.app later
//     moves it into "Recovered Messages" as an invalid message; it is not a
//     server copy). The run then synchronizes again and copies once more. An
//     archive that only worked on the second COPY is reported as HEALED,
//     naming the stale local row it left.
//
// Nothing is ever uploaded from "Recovered Messages": a message missing from
// the local index is not missing from Gmail. On 2026-12-01 (Starbucks, row
// 51292) Gmail answered the delete's COPY with a COPYUID whose destination
// UID was 0 and moved nothing — the message never left INBOX — while
// Mail.app's index briefly showed it nowhere; #4's repair uploaded the
// quarantined copy and Gmail ended up with two.
//
// A UID is only a server acknowledgement when it is a real IMAP UID
// (1 ... 2^32-2). Mail.app stores Gmail's "UID 0" as 4294967295 (-1 as an
// unsigned 32-bit value), which is no acknowledgement at all.
//
// Between the delete and the COPY the message is in Gmail's Trash. A run that
// ends there (the acknowledged Trash row did not show up within
// `arrivalWindow`, or the process was killed) leaves a record, and the next
// mail_archive call finishes the archive: see MailArchivePending.swift.

let gmailInboxPath = "INBOX"
let gmailAllMailName = "All Mail"
let gmailTrashName = "Trash"

/// The index ROWIDs and Mail.app identities of one Gmail account's mailboxes.
struct GmailArchiveBoxes: Equatable {
    let inbox: Int64
    let allMail: Int64
    let trash: Int64
    /// "Recovered Messages (<account>)" — a local mailbox Mail.app only
    /// creates once it quarantines something, possibly in the middle of a
    /// run, so it is recognised by name in every observation rather than
    /// resolved to a ROWID up front.
    let recoveredName: String
    let accountUUID: String     // == Mail.app account id
    let inboxPath: String       // full paths, == Mail.app mailbox paths
    let allMailPath: String
    let trashPath: String
}

/// Pick the account's INBOX, All Mail and Trash out of the index's mailbox
/// list. Each must exist exactly once, or the job is refused.
func gmailArchivePickBoxes(mailboxes: [(rowID: Int64, url: String)], accountUUID: String,
                            accountName: String) throws -> GmailArchiveBoxes {
    var inbox: [(Int64, String)] = [], allMail: [(Int64, String)] = [], trash: [(Int64, String)] = []
    for box in mailboxes {
        guard box.url.hasPrefix("imap://"), URL(string: box.url)?.host == accountUUID,
              let path = MailStore.mailboxPath(fromURL: box.url) else { continue }
        let name = MailStore.mailboxName(fromURL: box.url)
        if path == gmailInboxPath { inbox.append((box.rowID, path)) }
        if name == gmailAllMailName { allMail.append((box.rowID, path)) }
        if name == gmailTrashName { trash.append((box.rowID, path)) }
    }
    guard inbox.count == 1, allMail.count == 1, trash.count == 1 else {
        throw ToolError("need exactly one INBOX, All Mail and Trash for account \(accountName) in the mail index "
            + "(found \(inbox.count), \(allMail.count) and \(trash.count)) — nothing was changed")
    }
    return GmailArchiveBoxes(inbox: inbox[0].0, allMail: allMail[0].0, trash: trash[0].0,
                             recoveredName: "Recovered Messages (\(accountName))",
                             accountUUID: accountUUID, inboxPath: inbox[0].1, allMailPath: allMail[0].1,
                             trashPath: trash[0].1)
}

extension MailStore {
    func gmailArchiveBoxes(account: MailAccount) throws -> GmailArchiveBoxes {
        let rows = try db.query("SELECT ROWID, url FROM mailboxes").compactMap { row -> (rowID: Int64, url: String)? in
            guard let rowID = row[0].intValue, let url = row[1].stringValue else { return nil }
            return (rowID: rowID, url: url)
        }
        return try gmailArchivePickBoxes(mailboxes: rows, accountUUID: account.uuid, accountName: account.name)
    }

    /// messages.message_id (the Message-ID hash) of one row.
    func messageHash(id: Int64) throws -> Int64? {
        try db.query("SELECT message_id FROM messages WHERE ROWID = ? LIMIT 1", [.int(id)])
            .first?.first?.intValue
    }
}

/// Fingerprint-matching ROWIDs per place, read from the Envelope Index.
/// nil means that lookup failed (or a Date was unreadable).
struct GmailArchiveState: Equatable {
    var inbox: [Int64]?
    var allMail: [Int64]?
    var trash: [Int64]?
    var recovered: [Int64]?
    /// The All Mail / Trash matches the server has acknowledged (the row has
    /// an IMAP UID in remote_id). A row without one exists only locally so far.
    var synced: [Int64]? = []
    /// Matches in any other mailbox (Spam, Sent, Important, ...): a server
    /// copy the four places above do not cover.
    var elsewhere: [Int64]? = []

    static let unreadable = GmailArchiveState(inbox: nil, allMail: nil, trash: nil, recovered: nil, synced: nil, elsewhere: nil)

    var summary: String {
        func f(_ ids: [Int64]?) -> String {
            guard let ids else { return "?" }
            return ids.isEmpty ? "0" : "\(ids.count) [\(ids.map(String.init).joined(separator: ","))]"
        }
        return "(inbox=\(f(inbox)) allMail=\(f(allMail)) trash=\(f(trash)) recovered=\(f(recovered)) server-confirmed=\(f(synced))\(elsewhere == [] ? "" : " elsewhere=\(f(elsewhere))"))"
    }
}

/// The one statement an observation runs: every copy of the message (same
/// Message-ID hash) in any mailbox, with whether it carries the INBOX label
/// and its mailbox's URL (which is how the quarantine is recognised).
/// One statement reads one snapshot, so the places can never be stitched
/// together from different moments of Mail.app's writes.
let gmailArchiveObserveSQL = """
SELECT m.ROWID, m.mailbox, m.date_sent, m.deleted, m.remote_id,
       EXISTS (SELECT 1 FROM labels l WHERE l.message_id = m.ROWID AND l.mailbox_id = ?),
       (SELECT b.url FROM mailboxes b WHERE b.ROWID = m.mailbox)
FROM messages m
WHERE m.message_id = ?
"""

struct GmailArchiveRow: Equatable {
    let id: Int64
    let mailbox: Int64
    let ds: Int64?
    let deleted: Bool
    /// The server has acknowledged this row (remote_id, its IMAP UID, is set).
    let synced: Bool
    let inboxLabel: Bool
    /// The row sits in the account's "Recovered Messages" quarantine.
    let recovered: Bool
}

/// Is this mailbox URL the local quarantine named `name`?
func gmailArchiveIsRecovered(mailboxURL url: String?, name: String) -> Bool {
    guard let url, url.hasPrefix("local://") else { return false }
    return MailStore.mailboxName(fromURL: url) == name
}

/// Split one snapshot's rows into the per-place fingerprint matches. A row
/// counts as "in INBOX" when it carries the INBOX label or sits in the INBOX
/// mailbox itself. Rows flagged deleted still count for INBOX, Trash and
/// Recovered (still there, being conservative) but never as "in All Mail".
/// A place whose rows include an unreadable Date fails closed (nil).
func gmailArchivePartition(_ rows: [GmailArchiveRow], boxes: GmailArchiveBoxes, dateSent: Int64?) -> GmailArchiveState {
    func pick(_ keep: (GmailArchiveRow) -> Bool) -> [Int64]? {
        mailFingerprintFilter(rows.filter(keep).map { (id: $0.id, ds: $0.ds) }, ds: dateSent)
    }
    return GmailArchiveState(
        inbox: pick { $0.inboxLabel || $0.mailbox == boxes.inbox },
        allMail: pick { $0.mailbox == boxes.allMail && !$0.deleted },
        trash: pick { $0.mailbox == boxes.trash },
        recovered: pick { $0.recovered },
        synced: pick { $0.synced && !$0.recovered && (($0.mailbox == boxes.allMail && !$0.deleted) || $0.mailbox == boxes.trash) },
        elsewhere: pick { !$0.recovered && ![boxes.inbox, boxes.allMail, boxes.trash].contains($0.mailbox) && !$0.inboxLabel })
}

/// One observation = one query = one snapshot. Unreadable when it fails.
func gmailArchiveObserve(db: ReadOnlyDB, boxes: GmailArchiveBoxes, messageHash: Int64, dateSent: Int64?) -> GmailArchiveState {
    guard let raw = try? db.query(gmailArchiveObserveSQL, [.int(boxes.inbox), .int(messageHash)]) else {
        return .unreadable
    }
    var rows: [GmailArchiveRow] = []
    for row in raw {
        guard let id = row[0].intValue, let box = row[1].intValue else { return .unreadable }
        rows.append(GmailArchiveRow(id: id, mailbox: box, ds: row[2].intValue,
                                    deleted: (row[3].intValue ?? 0) != 0, synced: gmailArchiveValidUID(row[4].intValue),
                                    inboxLabel: (row[5].intValue ?? 0) != 0,
                                    recovered: gmailArchiveIsRecovered(mailboxURL: row[6].stringValue,
                                                                       name: boxes.recoveredName)))
    }
    return gmailArchivePartition(rows, boxes: boxes, dateSent: dateSent)
}

// MARK: Criterion (target state reached, not symptom gone)

enum GmailArchivePrecheck: Equatable {
    case proceed, notInInbox, ambiguous, unknown
}

/// May we delete at all? Only the caller's exact row, only when it is in
/// INBOX, is the sole INBOX copy with its fingerprint, and Trash holds no copy
/// (a Trash copy next to an INBOX one means the local index is already
/// stale, and the archive could never end cleanly).
func gmailArchivePrecheck(id: Int64, state: GmailArchiveState) -> GmailArchivePrecheck {
    guard let inbox = state.inbox, let trash = state.trash, state.allMail != nil, state.recovered != nil,
          state.synced != nil else {
        return .unknown
    }
    if !inbox.contains(id) { return .notInInbox }
    if inbox.count > 1 || !trash.isEmpty { return .ambiguous }
    return .proceed
}

/// Copies created after the watermark was read. ROWIDs only grow, so
/// anything at or below it predates this run and is never touched.
func gmailArchiveNewCopies(_ ids: [Int64]?, watermark: Int64) -> [Int64]? {
    ids.map { $0.filter { $0 > watermark } }
}

enum GmailArchiveVerdict: String, Equatable {
    case archived, inbox, trash, recovered, missing, ambiguous, unknown
}

/// Has the message reached the target state — in All Mail, not in INBOX, not
/// in Trash? A copy in both All Mail and Trash is "ambiguous": Gmail cannot
/// hold one message in both, so the local index is stale and neither claim
/// holds. Several matches in one place is also "ambiguous". A failed lookup
/// is "unknown". In none of INBOX / All Mail / Trash is "recovered" when the
/// quarantine has it and "missing" otherwise. Only "archived" can be success.
func gmailArchiveVerdict(_ state: GmailArchiveState) -> GmailArchiveVerdict {
    guard let inbox = state.inbox, let allMail = state.allMail, let trash = state.trash,
          let recovered = state.recovered, state.synced != nil else { return .unknown }
    if inbox.count > 1 || allMail.count > 1 || trash.count > 1 { return .ambiguous }
    if !inbox.isEmpty { return .inbox }
    if !allMail.isEmpty && !trash.isEmpty { return .ambiguous }
    if !allMail.isEmpty { return .archived }
    if !trash.isEmpty { return .trash }
    return recovered.isEmpty ? .missing : .recovered
}

/// What a Mail.app call reported. Only `.done` can lead to OK.
enum GmailArchiveStep: Equatable {
    case done                      // the delete / move returned normally
    case notAttempted(String)      // refused before acting — nothing was changed by this call
    case indeterminate(String)     // threw or timed out — it may or may not have acted
}

/// Success needs this run's delete AND refile to have returned, and the
/// result to be a single All Mail copy created by that refile which the
/// server has acknowledged (a local-only row is "unknown": Mail.app may yet
/// fail the server move and quarantine it). In Gmail an
/// INBOX message is always in All Mail too, so "INBOX gone + All Mail
/// present" alone can be a delete that has not reached Trash yet: that is
/// "unknown", never "archived". A copy this run left in Recovered Messages
/// is never success either.
func gmailArchiveOutcome(deleted: GmailArchiveStep, refiled: GmailArchiveStep?, watermark: Int64,
                         state: GmailArchiveState) -> GmailArchiveVerdict {
    guard deleted == .done, refiled == .done else { return .unknown }
    let verdict = gmailArchiveVerdict(state)
    guard verdict == .archived else { return verdict }
    guard let fresh = gmailArchiveNewCopies(state.allMail, watermark: watermark), fresh.count == 1,
          let synced = state.synced, synced.contains(fresh[0]) else { return .unknown }
    guard let strays = gmailArchiveNewCopies(state.recovered, watermark: watermark) else { return .unknown }
    return strays.isEmpty ? .archived : .recovered
}

/// The outcome over the observations taken after the refile (`at` = seconds
/// since it returned). "archived" only stands once the latest state has been
/// observed unchanged for at least `stableGap` seconds; seen for less, it is
/// "unknown". Every other outcome is judged on the latest observation.
func gmailArchiveStableOutcome(deleted: GmailArchiveStep, refiled: GmailArchiveStep?, watermark: Int64,
                               observations: [(at: TimeInterval, state: GmailArchiveState)],
                               stableGap: TimeInterval) -> GmailArchiveVerdict {
    guard let last = observations.last else { return .unknown }
    let outcome = gmailArchiveOutcome(deleted: deleted, refiled: refiled, watermark: watermark, state: last.state)
    guard outcome == .archived else { return outcome }
    var since = last.at
    for observation in observations.reversed() {
        guard observation.state == last.state else { break }
        since = observation.at
    }
    return last.at - since >= stableGap ? .archived : .unknown
}

// MARK: Mail.app calls (act only; never observe)

/// One action on one message. `op` is "delete" (the INBOX row) or "refile"
/// (the Trash row, moved to All Mail). Output: "DONE", "SKIP\t<reason>"
/// (nothing was called) or "ERR\t<error>" (the call threw — may have acted).
///
/// The account is pinned by id and each mailbox by its full path — the same
/// identities the index check uses — and each must match exactly once. The
/// message is found by `whose({id: …})` in the source mailbox (INBOX or
/// Trash; Mail.app ids are Envelope Index ROWIDs) and must carry the
/// expected Message-ID and Date, or nothing is done. Before a delete, Trash
/// (`checkPath`) must hold no copy with this Message-ID as far as Mail.app
/// itself can see — a copy the index has not caught up with yet could
/// otherwise be mistaken for this delete's arrival. That is the one
/// Message-ID search left, and it only ever runs on Trash.
func gmailArchiveActionScript(jobJSON json: String) -> String {
    return """
    function run() {
      const Mail = Application('Mail');
      const job = JSON.parse(\(jsLiteral(json)));
      if (job.op !== 'delete' && job.op !== 'refile') return 'SKIP\\tunknown op';
      function fullPath(m) {
        const parts = [String(m.name())];
        let c = m;
        for (let d = 0; d < 8; d++) {
          let p, cls = '';
          try { p = c.container(); cls = String(p.properties().pcls); } catch (e) { break; }
          if (cls !== 'mailbox' && cls !== 'container') break;
          parts.unshift(String(p.name()));
          c = p;
        }
        return parts.join('/');
      }
      let target = null, dest = null;
      try {
        const accts = Mail.accounts.whose({id: job.accountId});
        if (accts.length !== 1) return 'SKIP\\t' + accts.length + ' accounts with id ' + job.accountId + ' (need exactly 1)';
        const mbs = accts[0].mailboxes;
        const srcs = [], dests = [], checks = [];
        for (let i = 0; i < mbs.length; i++) {
          let path = null;
          try { path = fullPath(mbs[i]); } catch (e) {}
          if (path === null) return 'SKIP\\tcould not read a mailbox path on account ' + job.accountId;
          if (path === job.srcPath) srcs.push(mbs[i]);
          if (job.op === 'refile' && path === job.destPath) dests.push(mbs[i]);
          if (job.op === 'delete' && path === job.checkPath) checks.push(mbs[i]);
        }
        if (srcs.length !== 1) return 'SKIP\\t' + srcs.length + ' mailboxes at "' + job.srcPath + '" (need exactly 1)';
        if (job.op === 'refile') {
          if (dests.length !== 1) return 'SKIP\\t' + dests.length + ' mailboxes at "' + job.destPath + '" (need exactly 1)';
          dest = dests[0];
        }
        const found = srcs[0].messages.whose({id: job.id});
        if (found.length !== 1) return 'SKIP\\tMail.app sees ' + found.length + ' messages with id ' + job.id + ' in ' + job.srcPath;
        target = found[0];
        if (Number(target.id()) !== job.id) return 'SKIP\\tMail.app returned a different message for id ' + job.id;
        if (String(target.messageId()) !== job.mid) return 'SKIP\\tmessage ' + job.id + ' does not carry the expected Message-ID in Mail.app';
        const sec = Math.floor(target.dateSent().getTime() / 1000);
        if (isNaN(sec) || Math.abs(sec - job.ds) > 1) return 'SKIP\\tmessage ' + job.id + ' does not carry the expected Date in Mail.app';
        if (job.op === 'delete') {
          if (checks.length !== 1) return 'SKIP\\t' + checks.length + ' mailboxes at "' + job.checkPath + '" (need exactly 1)';
          const stale = checks[0].messages.whose({messageId: job.mid}).length;
          if (stale !== 0) return 'SKIP\\tMail.app already shows ' + stale + ' message(s) with this Message-ID in ' + job.checkPath;
        }
      } catch (e) {
        return 'SKIP\\tlookup failed: ' + e;
      }
      try {
        if (job.op === 'delete') Mail.delete(target);
        else Mail.duplicate(target, {to: dest});   // COPY only: see the header
      } catch (e) {
        return 'ERR\\t' + e;
      }
      return 'DONE';
    }
    """
}

/// Map the action script's output line to a step.
func gmailArchiveStep(fromScriptOutput raw: String) -> GmailArchiveStep {
    let parts = raw.components(separatedBy: "\t")
    let detail = parts.dropFirst().joined(separator: "\t")
    switch parts.first {
    case "DONE" where parts.count == 1: return .done
    case "SKIP": return .notAttempted(detail.isEmpty ? "Mail.app refused" : detail)
    case "ERR": return .indeterminate("Mail.app raised (\(detail))")
    default: return .indeterminate("unexpected reply from Mail.app: \(raw.prefix(200))")
    }
}

// MARK: The run

/// Waiting budgets, in seconds. A normal archive takes a few seconds; the
/// windows only matter when Mail.app or its index is slow.
struct GmailArchiveTiming {
    var poll: TimeInterval = 0.5
    /// How long to wait for the deleted message to show up in Trash with the
    /// server's acknowledgement. This is time spent polling the index, not a
    /// Mail.app call, so `gmailArchiveCallTimeout` does not bound it. It has
    /// to cover a slow Gmail: on 2026-12-05 the acknowledged Trash row
    /// appeared 87s after the delete (Mail.app's own command timeout is
    /// about 60s, after a 24s wait to leave IDLE). A run that still gives up
    /// leaves its record for the next call (MailArchivePending.swift).
    var arrivalWindow: TimeInterval = 150
    /// How long to wait, after the refile, for the index to show a
    /// server-acknowledged "archived".
    var settleWindow: TimeInterval = 45
    /// How long the archived state must hold unchanged before it counts.
    var stableGap: TimeInterval = 2
    /// How long to keep retrying a refile Mail.app refused without acting
    /// (its scripting model can lag the index).
    var refileWindow: TimeInterval = 20
    /// How long to wait, after asking Mail.app to synchronize, for Trash to
    /// be re-selected (the Trash mark to change) before copying anyway.
    var trashSyncWindow: TimeInterval = 30
    /// How long a COPY gets to show its UID on the new All Mail row before it
    /// counts as ignored by Gmail.
    var copyWindow: TimeInterval = 10
    /// COPY attempts in all (each after a fresh synchronize).
    var copyAttempts: Int = 2
}

/// Has Mail.app re-selected Trash since it was asked to synchronize?
/// `markBefore` is the Trash mailbox's alleged_change_identifier read just
/// before the request; ready once a readable, non-zero mark differs from it.
func gmailArchiveTrashResynced(markBefore: String?, markNow: String?) -> Bool {
    guard let markNow = gmailArchiveValidMark(markNow) else { return false }
    return markNow != markBefore
}

/// Everything the run touches, injectable so self-test can drive it.
struct GmailArchiveEnv {
    var watermark: () -> Int64?
    var observe: () -> GmailArchiveState
    var delete: () -> GmailArchiveStep
    var refile: (_ trashID: Int64) -> GmailArchiveStep
    /// The Trash mailbox's alleged_change_identifier (nil when unreadable).
    var trashMark: () -> String? = { nil }
    /// Ask Mail.app to synchronize the account (re-selects Trash).
    var syncTrash: () -> Void = {}
    /// Write down, before the delete, that this message is being archived
    /// (the argument is the run's watermark). nil when it is written down;
    /// otherwise why not, and the run then deletes nothing.
    var recordPending: (_ watermark: Int64) -> String? = { _ in nil }
    /// The archive is confirmed, or the delete changed nothing: forget it.
    /// False when the record could not be removed.
    var clearPending: () -> Bool = { true }
    /// The run has seen its acknowledged Trash row: note its Trash UID in the
    /// record, so that only this message-in-Trash is ever finished later.
    /// False when that failed: the run then copies nothing.
    var notePendingTrashUID: (_ uid: Int64) -> Bool = { _ in true }
    /// The IMAP UID (messages.remote_id) of a row, when it is a real one.
    var rowUID: (_ rowID: Int64) -> Int64? = { _ in nil }
    var now: () -> TimeInterval
    var sleep: (TimeInterval) -> Void
}

/// Is this messages.remote_id a real IMAP UID the server handed out?
/// nil = not acknowledged yet; 0 and 4294967295 (Gmail's "UID 0" as Mail.app
/// stores it) = acknowledged with no usable UID.
func gmailArchiveValidUID(_ remoteID: Int64?) -> Bool {
    guard let remoteID else { return false }
    return remoteID >= 1 && remoteID < 4_294_967_295
}

/// A Trash mark that can be compared: readable, non-empty, not Mail.app's "0".
func gmailArchiveValidMark(_ mark: String?) -> String? {
    guard let mark, !mark.isEmpty, mark != "0" else { return nil }
    return mark
}

/// After an ignored COPY and a working one: has the message reached the
/// target state? Exactly one All Mail copy created by this run that the
/// server acknowledged and nothing in INBOX or Trash. That copy came from
/// one COPY; each other COPY (`ignored` = COPYs made - 1) can have left one
/// local-only row — a UID-less All Mail row, which Mail.app later moves into
/// Recovered Messages — so at most that many such rows are allowed, and
/// returned to be reported. Anything more is not this case.
func gmailArchiveRetriedOutcome(state: GmailArchiveState, watermark: Int64,
                                ignored: Int) -> (archived: Bool, leftovers: [Int64]) {
    guard let inbox = state.inbox, let allMail = state.allMail, let trash = state.trash,
          let recovered = state.recovered, let synced = state.synced,
          let fresh = gmailArchiveNewCopies(allMail, watermark: watermark) else { return (false, []) }
    let real = fresh.filter { synced.contains($0) }
    let localOnly = fresh.filter { !synced.contains($0) } + recovered.filter { $0 > watermark }
    let ok = inbox.isEmpty && trash.isEmpty && real.count == 1 && allMail.count == fresh.count
        && localOnly.count <= ignored
    return (ok, localOnly)
}

struct GmailArchiveResult: Equatable {
    let status: MailArchiveStatus
    let message: String
    /// The message was (or may have been) deleted from INBOX and the run did
    /// not end in a confirmed archive: the caller must not delete anything
    /// else. Whatever went wrong — Mail.app stuck, the server not answering —
    /// would most likely strand the next message in Trash too.
    var stopBatch = false
}

/// The message for an end state that is not "archived".
func gmailArchiveFailure(_ verdict: GmailArchiveVerdict, state: GmailArchiveState, prefix: String) -> (MailArchiveStatus, String) {
    let s = state.summary
    switch verdict {
    case .archived, .unknown:
        return (.unknown, prefix + "the local mail index does not (yet) show a server-confirmed archive — state unknown, check in Gmail before retrying \(s)")
    case .ambiguous:
        return (.ambiguous, prefix + "the local mail index lists more than one copy (All Mail and Trash, or several in one mailbox) \(s); it may be stale; check in Gmail")
    case .inbox:
        return (.error, prefix + "still in INBOX \(s)")
    case .trash:
        return (.error, prefix + "left in Trash, not refiled to All Mail — recover from Gmail Trash \(s)")
    case .recovered:
        return (.error, prefix + "Mail.app put a copy in \"Recovered Messages\" — not archived; see mail_rescue_recovered \(s)")
    case .missing:
        return (.error, prefix + "not in INBOX, All Mail, Trash or Recovered Messages — state unknown, check in Gmail \(s)")
    }
}

/// Archive one Gmail message: precheck in the index, delete the INBOX row,
/// wait for this run's Trash copy, refile it, then judge the settled index.
func gmailArchiveRun(id: Int64, env: GmailArchiveEnv, timing: GmailArchiveTiming = GmailArchiveTiming()) -> GmailArchiveResult {
    // Read before anything runs: every copy Mail.app creates from here on has
    // a larger ROWID, which is how this run's Trash arrival and All Mail
    // refile are told from copies that were already there.
    guard let watermark = env.watermark() else {
        return GmailArchiveResult(status: .unknown, message: "could not read the mail index watermark — cannot tell this run's copies from older ones, not touching it")
    }
    let before = env.observe()
    switch gmailArchivePrecheck(id: id, state: before) {
    case .proceed:
        break
    case .unknown:
        return GmailArchiveResult(status: .unknown, message: "could not read the mail index for this message (or a Date) — nothing was changed \(before.summary)")
    case .notInInbox:
        return GmailArchiveResult(status: .error, message: "the requested message is not in INBOX — nothing was changed \(before.summary)")
    case .ambiguous:
        return GmailArchiveResult(status: .ambiguous, message: "before archiving: another INBOX copy with the same fingerprint, or a Trash copy already present \(before.summary); the local mail index may be stale; nothing was changed, check in Gmail")
    }

    // From the delete on, the message is in Gmail's Trash until the COPY
    // lands. Whatever ends this run early, the record lets the next
    // mail_archive call finish the archive (MailArchivePending.swift).
    if let refusal = env.recordPending(watermark) {
        return GmailArchiveResult(status: .error, message: "not archived: \(refusal) — nothing was changed")
    }
    let deleted = env.delete()                 // drops the INBOX label, lands in Trash
    if case .notAttempted(let reason) = deleted {
        let after = env.observe()
        if after == before {
            let cleared = env.clearPending()
            return GmailArchiveResult(status: .error, message: "not archived: \(reason) — nothing was changed"
                + (cleared ? "" : " (the unfinished-archive record in ~/.mac-kit/mail-archive-pending.json could not be removed; the next mail_archive calls go through it)"))
        }
        return GmailArchiveResult(status: .unknown, message: "not archived (\(reason)), but the mail index no longer looks as before \(after.summary) — check in Gmail", stopBatch: true)
    }

    // The delete settles asynchronously: the Trash copy takes a moment to
    // appear in the index, and longer to be acknowledged by the server. Only
    // a copy created after the watermark counts as this delete's arrival, and
    // it is only refiled once the server has acknowledged it — moving a
    // local-only Trash row is how mail ends up in Recovered Messages. Even
    // when the delete call itself failed or timed out the arrival is still watched for, because a message left in
    // Trash is the worse outcome — but such a run can no longer end in OK.
    var trashID: Int64?
    var state = before
    let deleteReturned = env.now()
    while true {
        state = env.observe()
        if let fresh = gmailArchiveNewCopies(state.trash, watermark: watermark) {
            if fresh.count == 1, state.synced?.contains(fresh[0]) == true {
                trashID = fresh[0]; break
            }
            // Two acknowledged arrivals cannot be told apart. A local-only
            // row next to an acknowledged one can be Mail.app's own UID-less
            // row not cleaned up yet after a failed COPY whose message Gmail
            // moved anyway (2026-12-05): keep looking until it is gone.
            if fresh.filter({ state.synced?.contains($0) == true }).count > 1 {
                return GmailArchiveResult(status: .ambiguous, message: "after deleting from INBOX: several new Trash copies carry this fingerprint — nothing was refiled, check in Gmail \(state.summary)", stopBatch: true)
            }
        }
        if env.now() - deleteReturned >= timing.arrivalWindow { break }
        env.sleep(timing.poll)
    }
    let later = " The archive is recorded as unfinished: the next mail_archive call copies the message into All Mail if it has turned up in Gmail's Trash by then."
    guard let trashID else {
        if let fresh = gmailArchiveNewCopies(state.trash, watermark: watermark), fresh.count > 1 {
            return GmailArchiveResult(status: .ambiguous, message: "after deleting from INBOX: several new Trash copies carry this fingerprint — nothing was refiled, check in Gmail \(state.summary)", stopBatch: true)
        }
        if case .indeterminate(let reason) = deleted {
            return GmailArchiveResult(status: .unknown, message: "the delete from INBOX failed or timed out (\(reason)) and no new Trash copy appeared within \(Int(timing.arrivalWindow))s — state unknown, check in Gmail before retrying \(state.summary).\(later)", stopBatch: true)
        }
        if gmailArchiveNewCopies(state.trash, watermark: watermark)?.count == 1 {
            return GmailArchiveResult(status: .unknown, message: "deleted from INBOX, but the server did not confirm the new Trash copy within \(Int(timing.arrivalWindow))s (offline or slow?), so it was not refiled — not archived; locally it is in Trash, on Gmail it may still be in INBOX or already in Trash, check in Gmail \(state.summary).\(later)", stopBatch: true)
        }
        return GmailArchiveResult(status: .unknown, message: "deleted from INBOX, but no new Trash copy was seen within \(Int(timing.arrivalWindow))s, so nothing was refiled — state unknown, check in Gmail before retrying \(state.summary).\(later)", stopBatch: true)
    }
    // From here on only this message-in-Trash is this archive's: a record
    // that outlives the run must not match a later deletion by the user.
    guard let uid = env.rowUID(trashID), env.notePendingTrashUID(uid) else {
        return GmailArchiveResult(status: .unknown, message: "deleted from INBOX and in Trash (row \(trashID)), but its Trash UID could not be read or written into the unfinished-archive record, so it was not copied into All Mail — not archived \(state.summary).\(later)", stopBatch: true)
    }
    let result = gmailArchiveRefileAndSettle(trashID: trashID, watermark: watermark, deleted: deleted, env: env, timing: timing)
    if result.status == .ok || result.status == .healed, !env.clearPending() {
        // Harmless for the mail (the record names the Trash UID this archive
        // has just emptied out of Trash, and the next call drops it), but said.
        return GmailArchiveResult(status: result.status, message: result.message + " (the unfinished-archive record in ~/.mac-kit/mail-archive-pending.json could not be removed; the next mail_archive call drops it)", stopBatch: result.stopBatch)
    }
    return result
}

/// The second hop, and the verdict: copy this run's acknowledged Trash row
/// into All Mail and judge the settled index. `deleted` is how the delete
/// call ended (only `.done` can lead to OK). Also used to finish an archive
/// an earlier call left in Trash (MailArchivePending.swift).
func gmailArchiveRefileAndSettle(trashID: Int64, watermark: Int64, deleted: GmailArchiveStep,
                                 env: GmailArchiveEnv, timing: GmailArchiveTiming) -> GmailArchiveResult {

    // Refile (see the header): synchronize so Trash is re-selected, then COPY
    // the Trash row into All Mail; a COPY that does not get its UID was
    // ignored by Gmail and changed nothing, so it is tried once more.
    func refileWithRetries(_ id: Int64) -> GmailArchiveStep {
        let started = env.now()
        var step = env.refile(id)
        while case .notAttempted = step, env.now() - started < timing.refileWindow {
            env.sleep(1)
            step = env.refile(id)
        }
        return step
    }
    var refiled = GmailArchiveStep.notAttempted("no COPY was issued")
    var phantoms: [Int64] = []
    var ignored = 0
    var copies = 0
    var target = trashID
    let targetUID = env.rowUID(trashID)
    while copies < max(1, timing.copyAttempts) {
        let markBefore = env.trashMark()
        env.syncTrash()
        let syncAsked = env.now()
        while !gmailArchiveTrashResynced(markBefore: markBefore, markNow: env.trashMark()),
              env.now() - syncAsked < timing.trashSyncWindow {
            env.sleep(timing.poll)
        }
        if copies > 0 {
            // Before copying again, look once more after the re-sync: if the
            // last COPY did reach Gmail after all, Trash no longer has it (or
            // All Mail shows its UID) and there is nothing to copy.
            let look = env.observe()
            guard let trash = gmailArchiveNewCopies(look.trash, watermark: watermark), trash == [target],
                  look.synced?.contains(target) == true,
                  let fresh = gmailArchiveNewCopies(look.allMail, watermark: watermark),
                  !fresh.contains(where: { look.synced?.contains($0) == true }) else { break }
        }
        copies += 1
        refiled = refileWithRetries(target)
        guard refiled == .done else { break }
        // Did Gmail take it? The new All Mail row gets the COPYUID's UID at once.
        let copied = env.now()
        var taken = false
        var look = env.observe()
        while true {
            if let fresh = gmailArchiveNewCopies(look.allMail, watermark: watermark), let synced = look.synced,
               fresh.contains(where: { synced.contains($0) }) { taken = true; break }
            if env.now() - copied >= timing.copyWindow { break }
            env.sleep(timing.poll)
            look = env.observe()
        }
        if taken { break }
        // Ignored: whatever new All Mail row it made is local-only.
        ignored += 1
        phantoms += (gmailArchiveNewCopies(look.allMail, watermark: watermark) ?? [])
            .filter { !phantoms.contains($0) && look.synced?.contains($0) != true }
        // The server copy must still be the one acknowledged Trash row of this run.
        // Should Mail.app have re-listed it under another ROWID, it must be the
        // same message-in-Trash (same Trash UID): a row with another UID is a
        // later deletion (the COPY did land, and the user deleted the message
        // again), which is not this run's to copy.
        guard let trash = gmailArchiveNewCopies(look.trash, watermark: watermark), trash.count == 1,
              look.synced?.contains(trash[0]) == true,
              trash[0] == target || (targetUID != nil && env.rowUID(trash[0]) == targetUID) else { break }
        target = trash[0]
    }

    // The COPY settles asynchronously too (Gmail un-trashes the message and
    // Mail.app drops its Trash row on the next Trash sync). Poll until the
    // target state has held for stableGap, or the window runs out.
    let refileReturned = env.now()
    var observations: [(at: TimeInterval, state: GmailArchiveState)] = []
    func outcome() -> GmailArchiveVerdict {
        if ignored > 0 {
            guard deleted == .done, refiled == .done, let last = observations.last,
                  gmailArchiveRetriedOutcome(state: last.state, watermark: watermark, ignored: copies - 1).archived
            else { return .unknown }
            var since = last.at
            for observation in observations.reversed() {
                guard observation.state == last.state else { break }
                since = observation.at
            }
            return last.at - since >= timing.stableGap ? .archived : .unknown
        }
        return gmailArchiveStableOutcome(deleted: deleted, refiled: refiled, watermark: watermark,
                                         observations: observations, stableGap: timing.stableGap)
    }
    while true {
        let at = env.now() - refileReturned
        observations.append((at: at, state: env.observe()))
        if outcome() == .archived { break }
        // A refused refile changed nothing: one look is enough.
        var limit = timing.settleWindow + timing.stableGap + timing.poll
        if case .notAttempted = refiled { limit = 0 }
        if at >= limit { break }
        env.sleep(timing.poll)
    }
    let final = observations[observations.count - 1].state
    if outcome() == .archived {
        if ignored == 0 {
            return GmailArchiveResult(status: .ok, message: "archived (INBOX label removed; copied out of Trash into All Mail)")
        }
        let leftovers = gmailArchiveRetriedOutcome(state: final, watermark: watermark, ignored: copies - 1).leftovers
        var message = "archived, but not cleanly: \(ignored) of the \(copies) COPYs out of Trash showed no UID within \(Int(timing.copyWindow))s and was taken for ignored by Gmail (Mail.app's Trash session had not seen the message yet; such a COPY changes nothing on the server). The index now shows one server-confirmed copy in All Mail and none in INBOX or Trash \(final.summary)"
        if !leftovers.isEmpty {
            message += ". The COPY taken for ignored left a local-only row (\(leftovers.map(String.init).joined(separator: ", "))) that Mail.app shows in All Mail or moves to \"Recovered Messages\"; it is not a server copy — delete it in Mail.app, do not rescue it"
        }
        return GmailArchiveResult(status: .healed, message: message, stopBatch: true)
    }

    var prefix = "after archive: "
    if case .indeterminate(let reason) = deleted {
        prefix = "the delete from INBOX failed or timed out (\(reason)); "
    } else if case .indeterminate(let reason) = refiled {
        prefix = "the COPY from Trash to All Mail failed or timed out (\(reason)); "
    } else if case .notAttempted(let reason) = refiled {
        prefix = "deleted from INBOX but the COPY from Trash was refused (\(reason)); "
    } else if ignored > 0 {
        prefix = "Gmail ignored \(copies == 1 ? "the COPY" : "all \(copies) COPYs") from Trash to All Mail (no UID came back; nothing was deleted, the message should still be in Gmail's Trash); "
    }
    if deleted != .done || refiled != .done || ignored > 0 {
        // An incomplete run is never judged better than what the index shows,
        // and never as success.
        let shown = gmailArchiveVerdict(final)
        if shown == .archived || shown == .unknown {
            return GmailArchiveResult(status: .unknown, message: prefix + "state unknown even if the mail index looks fine, check in Gmail before retrying \(final.summary)", stopBatch: true)
        }
        let (status, message) = gmailArchiveFailure(shown, state: final, prefix: prefix)
        return GmailArchiveResult(status: status, message: message, stopBatch: true)
    }
    let (status, message) = gmailArchiveFailure(outcome(), state: final, prefix: prefix)
    return GmailArchiveResult(status: status, message: message, stopBatch: true)
}

/// The real environment for one message: index reads through `store`,
/// actions through osascript.
/// How long one Mail.app call (delete, refile COPY, synchronize) may run
/// before osascript is killed and the step counts as indeterminate. An
/// indeterminate step makes the whole message UNKNOWN even when the index
/// later shows it archived, so this has to cover a slow-but-successful call.
/// 30s did not: in two daily sweeps, two calls each ran past 30s, the
/// messages still ended up in All Mail, and each was reported UNKNOWN (which
/// also stops the batch).
let gmailArchiveCallTimeout: TimeInterval = 75

func gmailArchiveLiveEnv(id: Int64, messageID: String, messageHash: Int64, dateSent: Int64,
                         store: MailStore, boxes: GmailArchiveBoxes,
                         callTimeout: TimeInterval = gmailArchiveCallTimeout,
                         pending: GmailArchivePendingStore = .standard) -> GmailArchiveEnv {
    let hooks = gmailArchivePendingHooks(store: pending, originalID: id, messageID: messageID,
                                         messageHash: messageHash, dateSent: dateSent, accountUUID: boxes.accountUUID)
    func act(_ op: String, id target: Int64, src: String, dest: String? = nil, check: String? = nil) -> GmailArchiveStep {
        var job: [String: Any] = ["op": op, "id": target, "mid": messageID, "ds": dateSent,
                                  "accountId": boxes.accountUUID, "srcPath": src]
        if let dest { job["destPath"] = dest }
        if let check { job["checkPath"] = check }
        guard let data = try? JSONSerialization.data(withJSONObject: job) else {
            return .notAttempted("could not encode the request")
        }
        do {
            return gmailArchiveStep(fromScriptOutput: try runJXA(
                gmailArchiveActionScript(jobJSON: String(decoding: data, as: UTF8.self)), timeout: callTimeout))
        } catch {
            return .indeterminate("the Mail.app call failed or timed out (\(error))")
        }
    }
    return GmailArchiveEnv(
        watermark: { (try? store.maxMessageRowID()) ?? nil },
        observe: { gmailArchiveObserve(db: store.db, boxes: boxes, messageHash: messageHash, dateSent: dateSent) },
        delete: { act("delete", id: id, src: boxes.inboxPath, check: boxes.trashPath) },
        refile: { trashID in act("refile", id: trashID, src: boxes.trashPath, dest: boxes.allMailPath) },
        trashMark: {
            (try? store.db.query("SELECT alleged_change_identifier FROM mailboxes WHERE ROWID = ?", [.int(boxes.trash)]))?
                .first?.first?.stringValue
        },
        syncTrash: {
            _ = try? runJXA("""
                function run() {
                  const Mail = Application('Mail');
                  const accts = Mail.accounts.whose({id: \(jsLiteral(boxes.accountUUID))});
                  if (accts.length !== 1) return 'SKIP';
                  Mail.synchronize({with: accts[0]});
                  return 'DONE';
                }
                """, timeout: callTimeout)
        },
        recordPending: hooks.record,
        clearPending: hooks.clear,
        notePendingTrashUID: hooks.noteTrashUID,
        rowUID: { rowID in
            let uid = (try? store.db.query("SELECT remote_id FROM messages WHERE ROWID = ? LIMIT 1", [.int(rowID)]))?
                .first?.first?.intValue
            return gmailArchiveValidUID(uid) ? uid : nil
        },
        now: { Date().timeIntervalSinceReferenceDate },
        sleep: { Thread.sleep(forTimeInterval: $0) })
}
