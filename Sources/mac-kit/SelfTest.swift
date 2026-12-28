import ArgumentParser
import CoreLocation
import Foundation
import JavaScriptCore
import SQLite3

// MARK: - Self-test harness
//
// This machine's toolchain is Command Line Tools-only: neither XCTest nor
// swift-testing ships with it, so `swift test` cannot link a test bundle.
// Instead the unit checks for the pure Notes helpers (revision hashing, HTML
// wrapping/escaping, backup-path sanitization, exact-string edit semantics,
// and JXA string-literal construction) live behind `mac-kit self-test`:
// zero test-infra dependencies, runs anywhere the binary builds, exits
// nonzero on any failure so CI can gate on it. Live Notes.app checks are NOT
// here — they need a logged-in session and a TCC Automation grant.

struct SelfTestCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "self-test",
        abstract: "Run built-in unit checks for the pure helpers (no app automation, CI-safe)."
    )

    func run() throws {
        let t = SelfTestRun()

        // MARK: sha256Hex (the notes revision hash)

        // A slow-but-successful Mail.app COPY must not be cut off and reported
        // UNKNOWN: 30s did that in daily sweeps.
        t.equal(gmailArchiveCallTimeout >= 60, true, "gmail archive: one Mail.app call may run at least 60s")
        t.equal(sha256Hex(""),
                "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
                "sha256Hex empty string")
        t.equal(sha256Hex("hello"),
                "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824",
                "sha256Hex known vector")
        t.check(sha256Hex("真机自测 ✅") == sha256Hex("真机自测 ✅"), "sha256Hex unicode stable")
        t.check(sha256Hex("真机自测") != sha256Hex("真机自测 "), "sha256Hex trailing space changes hash")
        let hash = sha256Hex("MacKit")
        t.check(hash == hash.lowercased() && hash.count == 64 && hash.allSatisfy { $0.isHexDigit },
                "sha256Hex lowercase 64-char hex")

        // MARK: HTML detection heuristic

        t.check(notesLooksLikeHTML("<div>hi</div>"), "looksLikeHTML div")
        t.check(notesLooksLikeHTML("text with <b>bold</b>"), "looksLikeHTML inline tag")
        t.check(notesLooksLikeHTML("</div>"), "looksLikeHTML closing tag")
        t.check(notesLooksLikeHTML("<!-- comment -->"), "looksLikeHTML comment")
        t.check(!notesLooksLikeHTML("plain text"), "looksLikeHTML plain")
        t.check(!notesLooksLikeHTML("a < b and b > c"), "looksLikeHTML '< ' not tag-shaped")
        t.check(!notesLooksLikeHTML("1 <2"), "looksLikeHTML digit after < not a tag")

        // MARK: Entity escaping

        t.equal(escapeHTMLText("a & b < c > d \"e\""), "a &amp; b &lt; c &gt; d &quot;e&quot;",
                "escapeHTMLText all entities")
        t.equal(escapeHTMLText("&lt;"), "&amp;lt;", "escapeHTMLText no double-escape (& first)")

        // MARK: Fragment building

        t.equal(notesHTMLFragment(from: "hello"), "<div>hello</div>", "fragment wraps plain text")
        t.equal(notesHTMLFragment(from: "a & b > c"), "<div>a &amp; b &gt; c</div>",
                "fragment escapes plain text")
        t.equal(notesHTMLFragment(from: "line1\n\nline2"),
                "<div>line1</div><div><br></div><div>line2</div>",
                "fragment multiline with blank line")
        t.equal(notesHTMLFragment(from: "a\r\nb"), "<div>a</div><div>b</div>",
                "fragment normalizes CRLF")
        let html = "<div>already <b>html</b> &amp; entities</div>"
        t.equal(notesHTMLFragment(from: html), html, "fragment passes HTML through")

        // MARK: Fragment merging (Notes shatters headings/styled runs)

        t.equal(notesMergeAdjacentFragments("<b><h1>A</h1></b><b><h1>B</h1></b>"),
                "<b><h1>AB</h1></b>", "merge: the canonical shattered-h1 case")
        t.equal(notesMergeAdjacentFragments("<b><h2>西北雨林</h2></b><b><h2> + </h2></b><b><h2>黄石秋色</h2></b>"),
                "<b><h2>西北雨林 + 黄石秋色</h2></b>", "merge: h2 fragments with CJK")
        t.equal(notesMergeAdjacentFragments("<b><h1>A</h1></b><b><h1>B</h1></b><b><h1>C</h1></b>"),
                "<b><h1>ABC</h1></b>", "merge: triple fragments reach fixpoint")
        t.equal(notesMergeAdjacentFragments(
                    "<div><b><h1>🗺️</h1></b><b><h1> 15</h1></b><b><h1>天环美硬核路书</h1></b></div>"),
                "<div><b><h1>🗺️ 15天环美硬核路书</h1></b></div>",
                "merge: real damaged-note heading line")
        t.equal(notesMergeAdjacentFragments("<b>America the Beautiful </b><b>国家公园年票（</b><b>$80</b><b>）</b>"),
                "<b>America the Beautiful 国家公园年票（$80）</b>", "merge: plain bold runs")
        t.equal(notesMergeAdjacentFragments(
                    "<span style=\"font-size: 24px\">A</span><span style=\"font-size: 24px\">B</span>"),
                "<span style=\"font-size: 24px\">AB</span>", "merge: identical-style spans")
        let differentSpans = "<span style=\"color: red\">A</span><span style=\"color: blue\">B</span>"
        t.equal(notesMergeAdjacentFragments(differentSpans), differentSpans,
                "merge: NON-identical span styles are not merged")
        let intervening = "<b>A</b>x<b>B</b>"
        t.equal(notesMergeAdjacentFragments(intervening), intervening,
                "merge: intervening text blocks the seam")
        let divs = "<div>a</div><div>b</div>"
        t.equal(notesMergeAdjacentFragments(divs), divs,
                "merge: adjacent divs are real lines, never merged")
        let spaced = "<b>A</b> <b>B</b>"
        t.equal(notesMergeAdjacentFragments(spaced), spaced,
                "merge: whitespace at the seam is significant, not merged")
        t.equal(notesMergeAdjacentFragments("plain text, no tags"), "plain text, no tags",
                "merge: plain text untouched")
        let sample = "<div><b><h1>🗺️</h1></b><b><h1> 15</h1></b></div><div><b>x</b><b>y</b></div>"
        t.equal(notesMergeAdjacentFragments(notesMergeAdjacentFragments(sample)),
                notesMergeAdjacentFragments(sample), "merge: idempotent")
        t.equal(notesMergeAdjacentFragments(
                    "<span title=\"a>b\">X</span><span title=\"a>b\">Y</span>"),
                "<span title=\"a>b\">XY</span>",
                "merge: quoted > inside attr parsed correctly, merges cleanly")
        let quotedDiffer = "<span title=\"a>b\">X</span><span title=\"a>c\">Y</span>"
        t.equal(notesMergeAdjacentFragments(quotedDiffer), quotedDiffer,
                "merge: quoted > attrs that differ are not merged, not corrupted")
        let entityFusion = "<b>&</b><b>nbsp;</b>"
        t.equal(notesMergeAdjacentFragments(entityFusion), entityFusion,
                "merge: refuses seam that would fuse & + nbsp; into an entity")
        let entitySplit = "<b>x&am</b><b>p;y</b>"
        t.equal(notesMergeAdjacentFragments(entitySplit), entitySplit,
                "merge: refuses seam ending in partial entity name")
        t.equal(notesMergeAdjacentFragments("<b>x&amp;</b><b>y</b>"),
                "<b>x&amp;y</b>",
                "merge: COMPLETE entity (&amp; ends with ;) still merges")
        t.check(notesEndsWithIncompleteEntity("&"), "entity guard: bare &")
        t.check(notesEndsWithIncompleteEntity("x&nb"), "entity guard: partial name")
        t.check(notesEndsWithIncompleteEntity("x&#160"), "entity guard: partial numeric")
        t.check(!notesEndsWithIncompleteEntity("x&amp;"), "entity guard: complete entity ok")
        t.check(!notesEndsWithIncompleteEntity("plain"), "entity guard: plain text ok")
        t.check(!notesEndsWithIncompleteEntity(""), "entity guard: empty ok")

        // MARK: Backup filename sanitization

        t.equal(notesBackupStem("Claw Shared note"), "Claw_Shared_note", "backup stem spaces")
        t.equal(notesBackupStem("../etc/passwd; rm -rf /"), "etc_passwd_rm_-rf",
                "backup stem strips path/shell chars")
        t.equal(notesBackupStem("  a///b  "), "a_b", "backup stem collapses runs")
        t.equal(notesBackupStem("...hidden"), "hidden", "backup stem no hidden files")
        t.equal(notesBackupStem("购物清单 2026"), "购物清单_2026", "backup stem keeps unicode alphanumerics")
        t.equal(notesBackupStem("!!!"), "note", "backup stem never empty")
        t.equal(notesBackupStem(""), "note", "backup stem empty input")
        t.check(notesBackupStem(String(repeating: "x", count: 300)).count <= 80,
                "backup stem capped at 80")
        t.equal(notesBackupFileName(noteName: "Claw Shared note", unixMillis: 1_752_000_000_123, nonce: "ab12"),
                "Claw_Shared_note-1752000000123-ab12.html", "backup file name format (ms + nonce)")
        t.equal(notesBackupFileName(noteName: "Claw Shared note", unixMillis: 1_752_000_000_123,
                                    nonce: "ab12", attempt: 2),
                "Claw_Shared_note-1752000000123-ab12-2.html", "backup file name collision suffix")
        t.check(notesBackupFileName(noteName: "n", unixMillis: 1, nonce: "0000")
                != notesBackupFileName(noteName: "n", unixMillis: 1, nonce: "0000", attempt: 1),
                "backup collision retry changes the name")

        // MARK: notes_edit exact-string semantics

        t.equal(try? notesApplyUniqueEdit(body: "<div>alpha</div><div>beta</div>",
                                          oldString: "beta", newString: "gamma"),
                "<div>alpha</div><div>gamma</div>", "edit replaces unique match")
        t.throwsError(matching: { $0.hasPrefix("NO_MATCH") }, "edit NO_MATCH on zero occurrences") {
            _ = try notesApplyUniqueEdit(body: "<div>a</div>", oldString: "zzz", newString: "y")
        }
        t.throwsError(matching: { $0.contains("AMBIGUOUS") && $0.contains("3 times") },
                      "edit AMBIGUOUS with count") {
            _ = try notesApplyUniqueEdit(body: "<div>x</div><div>x</div><div>x</div>",
                                         oldString: "<div>x</div>", newString: "y")
        }
        t.throwsError(matching: { $0.contains("occurs 2 times") },
                      "edit counts OVERLAPPING occurrences (aaa contains aa twice)") {
            _ = try notesApplyUniqueEdit(body: "aaa", oldString: "aa", newString: "b")
        }
        t.throwsError(matching: { $0.contains("occurs 3 times") },
                      "edit overlapping count on aaaa/aa is 3") {
            _ = try notesApplyUniqueEdit(body: "aaaa", oldString: "aa", newString: "b")
        }
        t.equal(try? notesApplyUniqueEdit(body: "<div>keep drop</div>",
                                          oldString: " drop", newString: ""),
                "<div>keep</div>", "edit with empty replacement deletes text")

        // MARK: Attachment rail (fail CLOSED)

        t.check(notesAttachmentRailError(count: 0) == nil, "attachment rail passes on verified zero")
        t.check(notesAttachmentRailError(count: 2)?.hasPrefix("HAS_ATTACHMENTS") == true,
                "attachment rail refuses on attachments present")
        t.check(notesAttachmentRailError(count: -1)?.hasPrefix("ATTACHMENT_CHECK_FAILED") == true,
                "attachment rail fails CLOSED when the check itself errored")
        t.check(notesAttachmentRailError(count: -1) != notesAttachmentRailError(count: 2),
                "attachment rail refusal codes are distinct")

        // MARK: Post-write result shape (never error after a completed mutation)

        let okResult = notesMutationResultText(headline: "Appended to \"n\".",
                                               oldRevision: "aa", newBody: "<div>x</div>",
                                               backupPath: "/tmp/b.html")
        t.check(okResult.contains("New revision: \(sha256Hex("<div>x</div>"))"),
                "mutation result carries new revision when re-read worked")
        t.check(!okResult.contains("WRITE_OK_REVISION_UNKNOWN"),
                "mutation result has no warning when re-read worked")
        let degradedResult = notesMutationResultText(headline: "Appended to \"n\".",
                                                     oldRevision: "aa", newBody: nil,
                                                     backupPath: "/tmp/b.html")
        t.check(degradedResult.hasPrefix("Appended to"),
                "mutation result is still SUCCESS when post-write re-read failed")
        t.check(degradedResult.contains("WRITE_OK_REVISION_UNKNOWN"),
                "mutation result flags unknown revision after failed re-read")

        // MARK: Mutation-execution death (unknowable write state)

        let unknownState = notesTimeoutUnknownStateMessage(action: "write")
        t.check(unknownState.hasPrefix("TIMEOUT_UNKNOWN_STATE"),
                "unknown-state message carries the TIMEOUT_UNKNOWN_STATE code")
        t.check(unknownState.contains("may or may not have applied")
                && unknownState.contains("notes_read"),
                "unknown-state message says to inspect before retrying")
        t.check(notesTimeoutUnknownStateMessage(action: "create").contains("the create"),
                "unknown-state message names the interrupted action")

        // MARK: Failure-origin classification (dead process vs completed refusal)

        t.check(notesMutationFailureMessage(
                    for: NotesProcessDied("osascript timed out after 90s"), action: "write")
                .hasPrefix("TIMEOUT_UNKNOWN_STATE"),
                "dead mutation process maps to TIMEOUT_UNKNOWN_STATE")
        t.check(notesMutationFailureMessage(
                    for: NotesProcessDied("Unexpected response from Notes.app: garbage"), action: "write")
                .hasPrefix("TIMEOUT_UNKNOWN_STATE"),
                "unparseable mutation output maps to TIMEOUT_UNKNOWN_STATE")
        t.equal(notesMutationFailureMessage(
                    for: ToolError("cannot read note body: AppleEvent timed out"), action: "write"),
                "cannot read note body: AppleEvent timed out",
                "completed pre-write refusal containing 'timed out' stays precise")
        t.equal(notesMutationFailureMessage(
                    for: ToolError("cannot list Notes folders: timed out"), action: "create"),
                "cannot list Notes folders: timed out",
                "completed create refusal containing 'timed out' stays precise")
        t.check(!notesMutationFailureMessage(
                    for: ToolError("REVISION_MISMATCH: note changed since read; re-read and retry"),
                    action: "write")
                .contains("TIMEOUT_UNKNOWN_STATE"),
                "structured CAS conflict never remapped to unknown state")

        // MARK: JXA string-literal construction (injection safety)
        //
        // Every dynamic value crossing into JXA source is embedded via
        // jsLiteral (a JSON string literal — a strict subset of a JS string
        // literal), so note names/bodies/content can never terminate their
        // string context.

        t.equal(jsLiteral(#"a"b\c"#), #""a\"b\\c""#, "jsLiteral quotes and backslashes")
        let newlineLiteral = jsLiteral("line1\nline2")
        t.check(newlineLiteral == #""line1\nline2""# && !newlineLiteral.contains("\n"),
                "jsLiteral newlines stay escaped")
        let hostile = jsLiteral(#"'); Notes.notes[0].delete(); ('"#)
        var escaped = false
        var breakout = false
        for character in hostile.dropFirst().dropLast() {
            if character == "\"" && !escaped { breakout = true }
            escaped = (character == "\\") && !escaped
        }
        t.check(hostile.hasPrefix("\"") && hostile.hasSuffix("\"") && !breakout,
                "jsLiteral hostile string cannot escape quotes")
        let nasty = "\"\\\n\t\u{2028}\u{2029}真机 ✅ </script>"
        let decoded = (try? JSONSerialization.jsonObject(
            with: Data(jsLiteral(nasty).utf8), options: [.fragmentsAllowed])) as? String
        t.equal(decoded, nasty, "jsLiteral lossless round-trip (CAS body comparison relies on this)")

        // MARK: mail_send attachment path normalization

        t.equal(mailAttachmentAbsolutePath("/tmp/a.png", home: "/Users/x"), "/tmp/a.png",
                "attachment path absolute passes through")
        t.equal(mailAttachmentAbsolutePath("~/a.png", home: "/Users/x"), "/Users/x/a.png",
                "attachment path tilde expands")
        t.equal(mailAttachmentAbsolutePath("~", home: "/Users/x"), "/Users/x",
                "attachment path bare tilde expands")
        t.check(mailAttachmentAbsolutePath("a.png", home: "/Users/x") == nil,
                "attachment path relative rejected")
        t.check(mailAttachmentAbsolutePath("~user/a.png", home: "/Users/x") == nil,
                "attachment path other-user tilde rejected")
        t.equal(mailAttachmentAbsolutePath("/tmp/trailing space.png ", home: "/Users/x"),
                "/tmp/trailing space.png ",
                "attachment path bytes untouched (no trim of trailing space)")

        // MARK: mail_send sender resolution (silent-fallback trap guard)

        let accounts = [
            MailSendAccount(name: "iCloud", fullName: "Jane Appleseed",
                            emails: ["a@me.com", "a@icloud.com"]),
            MailSendAccount(name: "Google", fullName: "Jane Appleseed",
                            emails: ["a@gmail.com"]),
            MailSendAccount(name: "Empty", fullName: "Jane Appleseed", emails: [])
        ]
        t.equal(resolveMailSender(accounts: accounts, query: "a@icloud.com"),
                .resolved("Jane Appleseed <a@icloud.com>"),
                "sender resolves to EXACT matched address, not the account's first")
        t.equal(resolveMailSender(accounts: accounts, query: "A@GMAIL.COM"),
                .resolved("Jane Appleseed <a@gmail.com>"),
                "sender address match is case-insensitive")
        t.equal(resolveMailSender(accounts: accounts, query: "google"),
                .resolved("Jane Appleseed <a@gmail.com>"),
                "sender name match resolves to primary address")
        switch resolveMailSender(accounts: accounts, query: "bogus-account") {
        case .resolved: t.check(false, "sender bogus query must fail")
        case .failed(let message):
            t.check(message.contains("no Mail account matches") && message.contains("a@gmail.com")
                        && message.contains("nothing sent"),
                    "sender no-match error lists accounts and confirms nothing sent")
        }
        let dupAccounts = accounts + [
            MailSendAccount(name: "Google", fullName: "Other Persona", emails: ["b@gmail.com"])
        ]
        switch resolveMailSender(accounts: dupAccounts, query: "Google") {
        case .resolved: t.check(false, "sender ambiguous name must fail")
        case .failed(let message):
            t.check(message.contains("ambiguous") && message.contains("a@gmail.com")
                        && message.contains("b@gmail.com") && message.contains("address"),
                    "sender ambiguous-name error lists all candidates and asks for an address")
        }
        t.equal(resolveMailSender(accounts: dupAccounts, query: "b@gmail.com"),
                .resolved("Other Persona <b@gmail.com>"),
                "sender exact address disambiguates duplicate account names")
        switch resolveMailSender(accounts: accounts, query: "Empty") {
        case .resolved: t.check(false, "sender addressless account must fail")
        case .failed(let message):
            t.check(message.contains("no email addresses"),
                    "sender addressless-account error explains the problem")
        }
        t.equal(resolveMailSender(accounts: [MailSendAccount(name: "X", fullName: "",
                                                             emails: ["x@y.z"])],
                                  query: "x@y.z"),
                .resolved("x@y.z"),
                "sender without fullName is the bare address")

        // MARK: mail_archive Gmail criterion (target state reached, not symptom gone)
        //
        // State arguments are the Envelope Index ROWIDs of the
        // fingerprint-matching copies per place. Row 500 is the caller's
        // message; the watermark is 500, so copies this run creates are 501+.

        // Unless `local` names them, every All Mail / Trash copy is
        // server-acknowledged (has a UID), as settled rows are.
        func gs(_ inbox: [Int64]?, _ allMail: [Int64]?, _ trash: [Int64]?, _ recovered: [Int64]? = [],
                local: [Int64] = []) -> GmailArchiveState {
            GmailArchiveState(inbox: inbox, allMail: allMail, trash: trash, recovered: recovered,
                              synced: ((allMail ?? []) + (trash ?? [])).filter { !local.contains($0) })
        }
        t.equal(gmailArchiveVerdict(gs([], [500], [])), .archived, "gmail verdict: in All Mail only is archived")
        t.equal(gmailArchiveVerdict(gs([500], [500], [])), .inbox,
                "gmail verdict: INBOX label still present is not archived")
        t.equal(gmailArchiveVerdict(gs([], [], [501])), .trash, "gmail verdict: Trash only is left in Trash")
        t.equal(gmailArchiveVerdict(gs([], [], [])), .missing,
                "gmail verdict: nowhere is not archived (the old else-OK bug)")
        t.equal(gmailArchiveVerdict(gs([], [], [], [502])), .recovered,
                "gmail verdict: only in Recovered Messages is not archived")
        t.equal(gmailArchiveVerdict(gs([], [502], [501])), .ambiguous,
                "gmail verdict: copies in both All Mail and Trash are ambiguous (All Mail newer)")
        t.equal(gmailArchiveVerdict(gs([], [500], [501])), .ambiguous,
                "gmail verdict: copies in both All Mail and Trash are ambiguous (Trash newer)")
        t.equal(gmailArchiveVerdict(gs([], [500, 503], [])), .ambiguous,
                "gmail verdict: two fingerprint matches in All Mail are ambiguous")
        t.equal(gmailArchiveVerdict(gs([], [], [501, 502])), .ambiguous,
                "gmail verdict: two fingerprint matches in Trash are ambiguous")
        t.equal(gmailArchiveVerdict(gs([500, 503], [500, 503], [])), .ambiguous,
                "gmail verdict: two fingerprint matches in INBOX are ambiguous")
        t.equal(gmailArchiveVerdict(gs([], nil, [])), .unknown,
                "gmail verdict: a failed All Mail lookup is unknown, not missing")
        t.equal(gmailArchiveVerdict(gs(nil, [500], [])), .unknown,
                "gmail verdict: a failed INBOX lookup is unknown, not archived")
        t.equal(gmailArchiveVerdict(gs([], [500], nil)), .unknown,
                "gmail verdict: a failed Trash lookup is unknown, not archived")
        t.equal(gmailArchiveVerdict(gs([], [500], [], nil)), .unknown,
                "gmail verdict: a failed Recovered lookup is unknown, not archived")
        t.equal(gmailArchiveVerdict(.unreadable), .unknown, "gmail verdict: no state is unknown")
        t.equal(gmailArchiveVerdict(GmailArchiveState(inbox: [], allMail: [500], trash: [], recovered: [], synced: nil)), .unknown,
                "gmail verdict: unreadable server acknowledgement is unknown")

        // Fingerprint (Message-ID + Date), the JS twin the rescue script runs
        // in Mail.app: fail closed when a Date is unreadable.
        let js = JSContext()!
        if #available(macOS 13.3, *) { js.isInspectable = false }
        js.evaluateScript(mailFingerprintJS)
        func evalJS(_ expr: String) -> String {
            js.evaluateScript("JSON.stringify(\(expr))")?.toString() ?? "<nil>"
        }
        t.equal(evalJS("fingerprintFilter([{id: 1, ds: 1000}, {id: 2, ds: 5000}], 1000)"), "[1]",
                "fingerprint: same Message-ID, different Date is a different message")
        t.equal(evalJS("fingerprintFilter([{id: 1, ds: 1001}], 1000)"), "[1]",
                "fingerprint: one second of Date skew still matches")
        t.equal(evalJS("fingerprintFilter([{id: 1, ds: 1002}], 1000)"), "[]",
                "fingerprint: two seconds apart is a different message")
        t.equal(evalJS("fingerprintFilter([{id: 1, ds: 1000}, {id: 2, ds: null}], 1000)"), "null",
                "fingerprint: a candidate whose Date can't be read fails the lookup")
        t.equal(evalJS("fingerprintFilter([{id: 1, ds: 1000}], -1)"), "null",
                "fingerprint: no Date for the target fails the lookup (no Message-ID-only fallback)")
        t.equal(evalJS("fingerprintFilter([{id: 1, ds: 1000}], null)"), "null",
                "fingerprint: null target Date fails the lookup")
        t.equal(evalJS("fingerprintFilter([], 1000)"), "[]", "fingerprint: no candidates is empty")
        t.check(js.exception == nil, "fingerprint: JS evaluated without exceptions")

        // Pre-check before anything is deleted: the caller's exact row must be
        // in INBOX, alone, with nothing in Trash.
        t.equal(gmailArchivePrecheck(id: 500, state: gs([500], [500], [])), .proceed,
                "precheck: the requested row in INBOX with a clean Trash baseline proceeds")
        t.equal(gmailArchivePrecheck(id: 500, state: gs([503], [500, 503], [])), .notInInbox,
                "precheck: requested row not in INBOX refuses even if another fingerprint match is")
        t.equal(gmailArchivePrecheck(id: 500, state: gs([], [500], [])), .notInInbox,
                "precheck: an already archived message is not touched")
        t.equal(gmailArchivePrecheck(id: 500, state: gs([500, 503], [500, 503], [])), .ambiguous,
                "precheck: a second INBOX fingerprint match refuses")
        t.equal(gmailArchivePrecheck(id: 500, state: gs([500], [500], [480])), .ambiguous,
                "precheck: a Trash copy already present refuses")
        t.equal(gmailArchivePrecheck(id: 500, state: gs([500], [500], nil)), .unknown,
                "precheck: failed Trash baseline aborts before deleting")
        t.equal(gmailArchivePrecheck(id: 500, state: gs(nil, [500], [])), .unknown,
                "precheck: failed INBOX lookup aborts")
        t.equal(gmailArchivePrecheck(id: 500, state: .unreadable), .unknown,
                "precheck: an unreadable index aborts")

        // Watermark: only copies created after the run started are ours.
        t.equal(gmailArchiveNewCopies([480, 501, 502], watermark: 500), [501, 502],
                "watermark: copies at or below the watermark are pre-existing")
        t.equal(gmailArchiveNewCopies([500], watermark: 500), [], "watermark: equal to the watermark is pre-existing")
        t.equal(gmailArchiveNewCopies(nil, watermark: 500), nil, "watermark: failed lookup stays failed")

        // Outcome: OK only when this run's delete and refile both returned and
        // the result is a single All Mail copy created by the refile.
        func outcome(_ deleted: GmailArchiveStep, _ refiled: GmailArchiveStep?, _ state: GmailArchiveState) -> GmailArchiveVerdict {
            gmailArchiveOutcome(deleted: deleted, refiled: refiled, watermark: 500, state: state)
        }
        t.equal(outcome(.done, .done, gs([], [502], [])), .archived,
                "outcome: deleted, refiled, new All Mail copy only is archived")
        t.equal(outcome(.done, nil, gs([], [500], [])), .unknown,
                "outcome: INBOX gone + All Mail present without a refile is unknown, not OK")
        t.equal(outcome(.done, .notAttempted("refused"), gs([], [502], [])), .unknown,
                "outcome: a refused refile is never OK")
        t.equal(outcome(.done, .indeterminate("timed out"), gs([], [502], [])), .unknown,
                "outcome: a timed-out refile is unknown even when the index looks archived")
        t.equal(outcome(.indeterminate("timed out"), .done, gs([], [502], [])), .unknown,
                "outcome: a timed-out delete is unknown even when the index looks archived")
        t.equal(outcome(.done, .done, gs([], [500], [])), .unknown,
                "outcome: the only All Mail copy predates the run (refile not landed) is unknown")
        t.equal(outcome(.done, .done, gs([], [502], [501])), .ambiguous,
                "outcome: Trash copy still listed after refile is ambiguous")
        t.equal(outcome(.done, .done, gs([], [], [501])), .trash, "outcome: refile did not take is left in Trash")
        t.equal(outcome(.done, .done, gs([500], [500], [])), .inbox, "outcome: still in INBOX is still in INBOX")
        t.equal(outcome(.done, .done, gs([], [502], [], local: [502])), .unknown,
                "outcome: a new All Mail row the server has not acknowledged is unknown, not OK (the 2026-11-27 false OK)")
        t.equal(outcome(.done, .done, gs([], [], [])), .missing,
                "outcome: gone from every mailbox is missing, never OK")
        t.equal(outcome(.done, .done, gs([], [], [], [502])), .recovered,
                "outcome: only in Recovered Messages is never OK")
        t.equal(outcome(.done, .done, gs([], [502], [], [503])), .recovered,
                "outcome: an All Mail copy plus a new Recovered copy is not OK")
        t.equal(outcome(.done, .done, gs([], [502], [], [480])), .archived,
                "outcome: a Recovered copy that predates the run does not block a clean archive")
        t.equal(outcome(.done, .done, gs([], [502], [], nil)), .unknown,
                "outcome: an unreadable Recovered lookup is unknown")

        // Stability: "archived" must hold unchanged for stableGap seconds.
        func stable(_ obs: [(TimeInterval, GmailArchiveState)]) -> GmailArchiveVerdict {
            gmailArchiveStableOutcome(deleted: .done, refiled: .done, watermark: 500,
                                      observations: obs.map { (at: $0.0, state: $0.1) }, stableGap: 2)
        }
        let archivedState = gs([], [502], [])
        t.equal(stable([(0, archivedState)]), .unknown, "stable: archived seen once is not confirmed")
        t.equal(stable([(0, archivedState), (1.5, archivedState)]), .unknown,
                "stable: archived for under stableGap is not confirmed")
        t.equal(stable([(0, archivedState), (1, archivedState), (2, archivedState)]), .archived,
                "stable: archived unchanged for stableGap is archived")
        t.equal(stable([(0, gs([], [502], [501])), (1, archivedState), (3, archivedState)]), .archived,
                "stable: a transient All Mail + Trash state that settles is archived")
        t.equal(stable([(0, archivedState), (2, archivedState), (2.5, gs([], [503], []))]), .unknown,
                "stable: a different All Mail copy restarts the clock")
        t.equal(stable([(0, archivedState), (2, archivedState), (2.5, gs([502], [502], []))]), .inbox,
                "stable: archived, then the INBOX label comes back, is still in INBOX")
        t.equal(stable([]), .unknown, "stable: no observation is unknown")

        // Swift side: a Gmail job without a Date in the index is refused up front.
        t.check(mailArchiveRefusal(gmail: true, dateSent: nil, watermark: 60_000) != nil,
                "refusal: Gmail job with no Date is refused")
        t.check(mailArchiveRefusal(gmail: true, dateSent: -5, watermark: 60_000) != nil,
                "refusal: Gmail job with a negative Date is refused")
        t.check(mailArchiveRefusal(gmail: true, dateSent: 1_795_000_000, watermark: 60_000) == nil,
                "refusal: Gmail job with a Date proceeds")
        t.check(mailArchiveRefusal(gmail: false, dateSent: nil, watermark: 60_000) == nil,
                "refusal: standard IMAP job does not need a Date")
        t.check(mailArchiveRefusal(gmail: true, dateSent: 1_795_000_000, watermark: nil) != nil,
                "refusal: Gmail job without an index watermark is refused")
        t.check(mailArchiveRefusal(gmail: false, dateSent: nil, watermark: nil) == nil,
                "refusal: standard IMAP job does not need a watermark")
        t.equal(MailArchiveStatus(token: "OK"), .ok, "status: OK token is success")
        t.equal(MailArchiveStatus(token: "AMBIGUOUS"), .ambiguous, "status: AMBIGUOUS is its own status")
        t.equal(MailArchiveStatus(token: "UNKNOWN"), .unknown, "status: UNKNOWN is its own status")
        t.equal(MailArchiveStatus(token: "ERR"), .error, "status: ERR is an error")
        t.equal(MailArchiveStatus(token: "garbage"), .error, "status: unrecognised token is never success")

        // Action script replies: only a clean DONE is a completed call.
        t.equal(gmailArchiveStep(fromScriptOutput: "DONE"), .done, "archive reply: DONE")
        t.equal(gmailArchiveStep(fromScriptOutput: "SKIP\tnot there"), .notAttempted("not there"),
                "archive reply: SKIP is not attempted")
        t.check(gmailArchiveStep(fromScriptOutput: "ERR\t-1728") != .done, "archive reply: ERR is not done")
        t.check(gmailArchiveStep(fromScriptOutput: "") != .done, "archive reply: empty is not done")
        t.check(gmailArchiveStep(fromScriptOutput: "DONE\textra") != .done, "archive reply: DONE with a tail is not done")
        t.check(gmailArchiveStep(fromScriptOutput: "DONE?") != .done, "archive reply: garbage is not done")

        // The scripts must at least parse; JXA would otherwise fail every
        // archive at run time. Parse only: each is wrapped in a function that
        // is never called.
        func parses(_ script: String) -> String? {
            let parser = JSContext()!
            parser.evaluateScript("var parsed = typeof (function () {\n" + script + "\n; return run; })")
            return parser.exception?.toString()
        }
        let script = mailArchiveScript(jobsJSON: "[]")
        t.check(parses(script) == nil, "mail_archive script parses (\(parses(script) ?? "ok"))")
        t.check(!script.contains("Mail.delete") && !script.contains("All Mail"),
                "mail_archive script is the standard IMAP path only")
        let actionScript = gmailArchiveActionScript(jobJSON: "{}")
        t.check(parses(actionScript) == nil, "gmail archive action script parses (\(parses(actionScript) ?? "ok"))")
        // The regression this guards: a `whose({messageId: …})` over All Mail
        // takes ~42s in Mail.app. The Gmail path may only look a message up by
        // id, in the source mailbox, and never observes through Mail.app.
        t.equal(actionScript.components(separatedBy: "messageId:").count - 1, 1,
                "gmail archive action script has exactly one Message-ID search")
        t.check(actionScript.contains("checks[0].messages.whose({messageId: job.mid})")
                    && actionScript.contains("job.op === 'delete' && path === job.checkPath")
                    && !actionScript.contains("byId"),
                "gmail archive action script's Message-ID search is the Trash baseline before a delete (and no unscoped byId)")
        t.check(actionScript.contains("srcs[0].messages.whose({id: job.id})"),
                "gmail archive action script finds its message by id in the source mailbox")
        t.check(actionScript.contains("Mail.accounts.whose({id: job.accountId})")
                    && actionScript.contains("path === job.srcPath") && actionScript.contains("path === job.destPath"),
                "gmail archive action script pins the account by id and mailboxes by full path")
        t.check(actionScript.contains("!== job.mid") && actionScript.contains("sec - job.ds"),
                "gmail archive action script verifies Message-ID and Date before acting")

        // Mailbox identities from the index (the real layout of a Gmail account).
        let gmailUUID = "A4273468-266C-4001-B575-AE2F5FFF0D66"
        let indexBoxes: [(rowID: Int64, url: String)] = [
            (9, "imap://21419702-19F5-49EE-8611-B22AE82BBCD0/INBOX"),
            (15, "imap://\(gmailUUID)/%5BGmail%5D/All%20Mail"),
            (16, "imap://\(gmailUUID)/INBOX"),
            (21, "imap://\(gmailUUID)/%5BGmail%5D/Trash"),
            (22, "imap://\(gmailUUID)/%5BGmail%5D/Spam"),
            (23, "local://4123F0A9-0805-4EE4-B823-16835711F233/Recovered%20Messages%20(Google)")
        ]
        let picked = try? gmailArchivePickBoxes(mailboxes: indexBoxes, accountUUID: gmailUUID, accountName: "Google")
        t.equal(picked, GmailArchiveBoxes(inbox: 16, allMail: 15, trash: 21, recoveredName: "Recovered Messages (Google)", accountUUID: gmailUUID,
                                          inboxPath: "INBOX", allMailPath: "[Gmail]/All Mail", trashPath: "[Gmail]/Trash"),
                "archive boxes: INBOX, All Mail, Trash and the quarantine of the right account")
        t.equal(try? gmailArchivePickBoxes(mailboxes: indexBoxes.filter { $0.rowID != 23 }, accountUUID: gmailUUID,
                                           accountName: "Google"), picked,
                "archive boxes: no quarantine mailbox yet is fine")
        t.check(gmailArchiveIsRecovered(mailboxURL: indexBoxes[5].url, name: "Recovered Messages (Google)")
                    && !gmailArchiveIsRecovered(mailboxURL: indexBoxes[5].url, name: "Recovered Messages (iCloud)")
                    && !gmailArchiveIsRecovered(mailboxURL: "imap://\(gmailUUID)/Recovered%20Messages%20(Google)", name: "Recovered Messages (Google)")
                    && !gmailArchiveIsRecovered(mailboxURL: nil, name: "Recovered Messages (Google)"),
                "archive boxes: the quarantine is the local mailbox with this account's name only")
        t.check((try? gmailArchivePickBoxes(mailboxes: indexBoxes.filter { $0.rowID != 21 }, accountUUID: gmailUUID,
                                            accountName: "Google")) == nil,
                "archive boxes: no Trash refuses")
        t.check((try? gmailArchivePickBoxes(mailboxes: indexBoxes + [(30, "imap://\(gmailUUID)/Old/All%20Mail")],
                                            accountUUID: gmailUUID, accountName: "Google")) == nil,
                "archive boxes: two All Mail mailboxes refuse")

        // One observation = one statement, on a fixture index with the real
        // shape: a Gmail INBOX message is an All Mail row plus an INBOX label.
        // (Recovered=23, All Mail=15, Trash=21, INBOX=16.)
        let archiveFixture = NSTemporaryDirectory() + "mac-kit-selftest-archive-\(getpid()).sqlite"
        try? FileManager.default.removeItem(atPath: archiveFixture)
        var archiveWriter: OpaquePointer?
        if sqlite3_open(archiveFixture, &archiveWriter) == SQLITE_OK {
            sqlite3_exec(archiveWriter, """
                CREATE TABLE messages (ROWID INTEGER PRIMARY KEY, message_id INTEGER, mailbox INTEGER,
                                       date_sent INTEGER, deleted INTEGER, remote_id INTEGER);
                CREATE TABLE labels (message_id INTEGER, mailbox_id INTEGER, PRIMARY KEY(message_id, mailbox_id)) WITHOUT ROWID;
                CREATE TABLE mailboxes (ROWID INTEGER PRIMARY KEY, url TEXT);
                INSERT INTO mailboxes VALUES (15, 'imap://A4273468-266C-4001-B575-AE2F5FFF0D66/%5BGmail%5D/All%20Mail');
                INSERT INTO mailboxes VALUES (16, 'imap://A4273468-266C-4001-B575-AE2F5FFF0D66/INBOX');
                INSERT INTO mailboxes VALUES (21, 'imap://A4273468-266C-4001-B575-AE2F5FFF0D66/%5BGmail%5D/Trash');
                INSERT INTO mailboxes VALUES (22, 'imap://A4273468-266C-4001-B575-AE2F5FFF0D66/%5BGmail%5D/Spam');
                INSERT INTO mailboxes VALUES (23, 'local://4123F0A9-0805-4EE4-B823-16835711F233/Recovered%20Messages%20(Google)');
                -- 77: in INBOX (All Mail row 500 + INBOX label); 505 is another mail reusing the Message-ID.
                INSERT INTO messages VALUES (500, 77, 15, 1000, 0, 6000);
                INSERT INTO labels VALUES (500, 16);
                INSERT INTO labels VALUES (500, 17);
                INSERT INTO messages VALUES (505, 77, 15, 9000, 0, 6001);
                INSERT INTO labels VALUES (505, 16);
                -- 78: archived cleanly (one All Mail row, no INBOX label).
                INSERT INTO messages VALUES (510, 78, 15, 1000, 0, 6002);
                -- 79: only in Recovered Messages.
                INSERT INTO messages VALUES (520, 79, 23, 1000, 0, NULL);
                -- 80: mid-refile: All Mail and Trash both listed, plus a deleted All Mail row.
                INSERT INTO messages VALUES (530, 80, 15, 1000, 1, 6003);
                INSERT INTO messages VALUES (531, 80, 21, 1000, 0, 901);
                INSERT INTO messages VALUES (532, 80, 15, 1001, 0, NULL);
                -- 81: a row with no Date.
                INSERT INTO messages VALUES (540, 81, 15, NULL, 0, 6004);
                -- 82: only in Spam (not a place the archive knows).
                INSERT INTO messages VALUES (550, 82, 22, 1000, 0, 77);
                -- 83: refiled to All Mail, but a copy also sits in a quarantine mailbox
                -- that did not exist when the run's mailboxes were resolved (ROWID 40).
                INSERT INTO mailboxes VALUES (40, 'local://4123F0A9-0805-4EE4-B823-16835711F233/Recovered%20Messages%20(Google)');
                INSERT INTO messages VALUES (560, 83, 15, 1000, 0, 6005);
                INSERT INTO messages VALUES (561, 83, 40, 1000, 0, NULL);
                -- 84: Gmail answered the delete's COPY with destination UID 0, which
                -- Mail.app stores as 4294967295 (2026-12-01, row 51292); 571 got UID 0.
                INSERT INTO messages VALUES (570, 84, 21, 1000, 0, 4294967295);
                INSERT INTO messages VALUES (571, 84, 15, 1000, 0, 0);
                """, nil, nil, nil)
        }
        sqlite3_close(archiveWriter)
        if let picked, let fixtureDB = try? ReadOnlyDB(path: archiveFixture) {
            func look(_ hash: Int64) -> GmailArchiveState {
                gmailArchiveObserve(db: fixtureDB, boxes: picked, messageHash: hash, dateSent: 1000)
            }
            let before = fixtureDB.queryCount
            t.equal(look(77), gs([500], [500], []),
                    "index: an INBOX message is its All Mail row carrying the INBOX label (other Date ignored)")
            t.equal(fixtureDB.queryCount - before, 1, "index: one observation runs exactly one statement")
            t.equal(look(78), gs([], [510], []), "index: an archived message is in All Mail without the INBOX label")
            t.equal(look(80), gs([], [532], [531], local: [532]),
                    "index: All Mail + Trash are both reported, a deleted All Mail row is not, and a row without a UID is local-only")
            t.equal(look(81), GmailArchiveState(inbox: [], allMail: nil, trash: [], recovered: [], synced: nil),
                    "index: an unreadable Date fails that place closed")
            t.equal(look(84), gs([], [571], [570], local: [570, 571]),
                    "index: a Trash/All Mail row whose UID is 4294967295 or 0 is not server-acknowledged")
            t.check(!gmailArchiveValidUID(nil) && !gmailArchiveValidUID(0) && !gmailArchiveValidUID(4_294_967_295)
                        && !gmailArchiveValidUID(-1) && gmailArchiveValidUID(1) && gmailArchiveValidUID(60778),
                    "index: only 1 ... 2^32-2 is a real IMAP UID")
            var otherBox = gs([], [], [])
            otherBox.elsewhere = [550]
            t.equal(look(82), otherBox, "index: a copy in some other mailbox is in none of the four places, only `elsewhere`")
            t.equal(look(4242), gs([], [], []), "index: an unknown message is nowhere")
            t.equal(look(83), gs([], [560], [], [561]),
                    "index: a quarantine mailbox created after the mailboxes were resolved is still seen")
            t.equal(gmailArchiveOutcome(deleted: .done, refiled: .done, watermark: 500, state: look(83)), .recovered,
                    "index: a new All Mail copy plus a copy in a just-created quarantine is not OK")
            // The rollback guard: a message that sits ONLY in Recovered
            // Messages must never come out as OK, whatever Mail.app returned.
            let onlyRecovered = look(79)
            t.equal(onlyRecovered, gs([], [], [], [520]), "index: a quarantined message is seen in Recovered only")
            t.check(gmailArchiveOutcome(deleted: .done, refiled: .done, watermark: 500, state: onlyRecovered) != .archived,
                    "index: only in Recovered Messages is not archived")
            let unusedClock = { TimeInterval(0) }
            var deletes = 0
            let quarantined = gmailArchiveRun(id: 520, env: GmailArchiveEnv(
                watermark: { 500 }, observe: { look(79) }, delete: { deletes += 1; return .done },
                refile: { _ in .done }, now: unusedClock, sleep: { _ in }))
            t.check(quarantined.status != .ok && deletes == 0,
                    "index: mail_archive on a message only in Recovered Messages reports \(quarantined.status.rawValue), not OK, and deletes nothing")
        } else {
            t.check(false, "index: archive fixture could not be opened")
        }
        try? FileManager.default.removeItem(atPath: archiveFixture)

        // The whole run against a simulated index. `world` says what the index
        // shows `sinceDelete` / `sinceRefile` seconds after each call returned
        // (nil = that call has not happened). The clock only moves in sleep().
        struct ArchiveSim {
            var result: GmailArchiveResult
            var refiledIDs: [Int64]
            var deletes: Int
            var elapsed: TimeInterval
            /// Seconds after the delete returned at which each COPY was issued.
            var refiledAt: [TimeInterval] = []
            /// Seconds after the delete returned at which each synchronize was asked for.
            var syncedAt: [TimeInterval] = []
            /// Calls to the unfinished-archive record: written / removed.
            var recorded = 0
            var cleared = 0
            /// Trash UIDs the run noted in its record (a row's UID is its id + 7000).
            var notedUIDs: [Int64] = []
            /// A record was written and not removed: the next call would resume.
            var pendingLeft: Bool { recorded > cleared }
        }
        /// The simulated clock. Mail.app re-selects Trash `syncLag` seconds
        /// after each synchronize: the Trash mark is 100 + 10 per completed one.
        struct SimClock {
            var deletedAt: TimeInterval?
            var refiles: [TimeInterval] = []
            var syncs: [TimeInterval] = []
        }
        func simulateFull(delete: GmailArchiveStep = .done, refile: GmailArchiveStep = .done, watermark: Int64? = 500,
                          refileScript: (() -> GmailArchiveStep)? = nil, syncWorks: Bool = true, syncLag: TimeInterval = 2,
                          timing: GmailArchiveTiming = GmailArchiveTiming(), recordWorks: Bool = true, pinWorks: Bool = true,
                          world: @escaping (_ now: TimeInterval, _ times: SimClock) -> GmailArchiveState) -> ArchiveSim {
            var clock: TimeInterval = 0
            var times = SimClock()
            var refiledIDs: [Int64] = []
            var deletes = 0
            var recorded = 0, cleared = 0
            var notedUIDs: [Int64] = []
            let env = GmailArchiveEnv(
                watermark: { watermark },
                observe: { world(clock, times) },
                delete: { deletes += 1; if delete != .notAttempted("refused") { times.deletedAt = clock }; return delete },
                refile: { id in
                    refiledIDs.append(id)
                    let step = refileScript?() ?? refile
                    if step == .done { times.refiles.append(clock) }
                    return step
                },
                trashMark: { String(100 + 10 * (syncWorks ? times.syncs.filter { clock - $0 >= syncLag }.count : 0)) },
                syncTrash: { if syncWorks { times.syncs.append(clock) } },
                recordPending: { _ in
                    // The record must be on disk before the delete goes out.
                    if recordWorks && deletes == 0 { recorded += 1 }
                    return recordWorks ? nil : "the record could not be written"
                },
                clearPending: { cleared += 1; return true },
                notePendingTrashUID: { uid in
                    if pinWorks && refiledIDs.isEmpty { notedUIDs.append(uid) }   // before any COPY
                    return pinWorks
                },
                rowUID: { $0 + 7000 },
                now: { clock },
                sleep: { clock += $0 })
            let result = gmailArchiveRun(id: 500, env: env, timing: timing)
            let d = times.deletedAt ?? 0
            return ArchiveSim(result: result, refiledIDs: refiledIDs, deletes: deletes, elapsed: clock,
                              refiledAt: times.refiles.map { $0 - d }, syncedAt: times.syncs.map { $0 - d },
                              recorded: recorded, cleared: cleared, notedUIDs: notedUIDs)
        }
        /// The simple form: the world as a function of the time since the
        /// delete and since the (latest) COPY returned.
        func simulate(delete: GmailArchiveStep = .done, refile: GmailArchiveStep = .done, watermark: Int64? = 500,
                      refileScript: (() -> GmailArchiveStep)? = nil,
                      world: @escaping (_ sinceDelete: TimeInterval?, _ sinceRefile: TimeInterval?) -> GmailArchiveState) -> ArchiveSim {
            simulateFull(delete: delete, refile: refile, watermark: watermark, refileScript: refileScript) { now, times in
                world(times.deletedAt.map { now - $0 }, times.refiles.last.map { now - $0 })
            }
        }
        let inInbox = gs([500], [500], [])
        // Mail.app writes the index late: the Trash copy shows up 2s after the
        // delete, the COPY 3s after it is issued (passing through All Mail + Trash).
        func healthy(_ sinceDelete: TimeInterval?, _ sinceRefile: TimeInterval?) -> GmailArchiveState {
            if let sinceRefile {
                if sinceRefile < 2 { return gs([], [], [501]) }
                if sinceRefile < 3 { return gs([], [502], [501]) }
                return gs([], [502], [])
            }
            if let sinceDelete { return sinceDelete < 2 ? gs([], [500], []) : gs([], [], [501]) }
            return inInbox
        }
        let good = simulate(world: healthy)
        t.equal(good.result.status, .ok, "run: delete, Trash arrival, synchronize, COPY, settled index is OK (\(good.result.message))")
        t.equal(good.refiledIDs, [501], "run: the COPY takes exactly this run's Trash copy")
        t.check(good.elapsed >= 8 && good.elapsed <= 10,
                "run: a healthy archive copies once Trash is re-selected and ends once the state has held 2s (took \(good.elapsed)s)")
        t.check(good.syncedAt.count == 1 && good.refiledAt.count == 1 && good.syncedAt[0] >= 2
                    && good.refiledAt[0] >= good.syncedAt[0] + 2,
                "run: Mail.app is asked to synchronize after the Trash arrival, and the COPY waits for Trash to be re-selected (sync \(good.syncedAt), COPY \(good.refiledAt))")

        // MARK: the stale Trash session (2026-11-28/29, 2026-12-01 Blue Bottle)
        //
        // Gmail ignores a COPY the Trash session was not told about: the new All
        // Mail row never gets a UID, Mail.app quarantines it ~11s later, and the
        // message stays in Gmail's Trash (a COPY never deletes anything). A COPY
        // after a completed synchronize (Trash re-selected) works.
        func staleTrash(firstCopyIgnored: Bool = false, allIgnored: Bool = false) -> (TimeInterval, SimClock) -> GmailArchiveState {
            { now, times in
                guard let d = times.deletedAt else { return inInbox }
                guard !times.refiles.isEmpty else { return now - d < 2 ? gs([], [500], []) : gs([], [], [501]) }
                func works(_ i: Int) -> Bool {
                    if allIgnored || (firstCopyIgnored && i == 0) { return false }
                    let at = times.refiles[i]
                    return times.syncs.contains { $0 >= d + 2 && at - $0 >= 2 }   // re-selected after the arrival
                }
                var phantoms: [Int64] = [], recovered: [Int64] = []
                for i in times.refiles.indices where !works(i) {
                    let since = now - times.refiles[i]
                    if since < 11 { phantoms.append(502 + Int64(i)) } else { recovered.append(510 + Int64(i)) }
                }
                if let i = times.refiles.indices.first(where: works) {
                    let since = now - times.refiles[i]
                    let real: Int64 = 520
                    let trash: [Int64] = since < 1 ? [501] : []
                    return GmailArchiveState(inbox: [], allMail: (phantoms + [real]).sorted(), trash: trash,
                                             recovered: recovered, synced: [real] + trash)
                }
                return GmailArchiveState(inbox: [], allMail: phantoms, trash: [501], recovered: recovered, synced: [501])
            }
        }
        let fresh = simulateFull(world: staleTrash())
        t.equal(fresh.result.status, .ok, "stale Trash: synchronize first, then one COPY works: OK (\(fresh.result.message))")
        t.equal(fresh.refiledIDs, [501], "stale Trash: one COPY")
        // Without the synchronize (Mail.app's Trash session never re-selects) the COPY is ignored.
        let noSync = simulateFull(syncWorks: false, world: staleTrash())
        t.check(noSync.result.status != .ok && noSync.result.status != .healed,
                "stale Trash: when Trash is never re-selected every COPY is ignored, never OK (\(noSync.result.status.rawValue))")
        t.check(noSync.refiledAt.first.map { $0 >= 2 + GmailArchiveTiming().trashSyncWindow } ?? false,
                "stale Trash: without a re-select the COPY still waits trashSyncWindow (\(noSync.refiledAt)s)")
        t.check(noSync.result.message.contains("nothing was deleted") && noSync.result.message.contains("Trash"),
                "stale Trash: ...and says the message is still in Gmail's Trash, nothing deleted (\(noSync.result.message))")
        // The first COPY is ignored even after the synchronize; the second works.
        let secondWorks = simulateFull(world: staleTrash(firstCopyIgnored: true))
        t.equal(secondWorks.result.status, .healed,
                "stale Trash: archived only by the second COPY is HEALED, not OK (\(secondWorks.result.message))")
        t.equal(secondWorks.refiledIDs, [501, 501], "stale Trash: the second COPY takes the same Trash row")
        t.equal(secondWorks.syncedAt.count, 2, "stale Trash: each COPY follows its own synchronize")
        t.check(secondWorks.result.message.contains("local-only")
                    && (secondWorks.result.message.contains("502") || secondWorks.result.message.contains("510")),
                "stale Trash: the ignored COPY's local-only row is named, as not a server copy")
        t.check(secondWorks.result.stopBatch, "stale Trash: a HEALED archive stops the rest of the batch")
        let allIgnored = simulateFull(world: staleTrash(allIgnored: true))
        t.equal(allIgnored.result.status, .error, "stale Trash: every COPY ignored is an ERROR")
        t.equal(allIgnored.refiledIDs, [501, 501], "stale Trash: no more than copyAttempts COPYs")
        t.check(allIgnored.result.message.contains("still be in Gmail's Trash"),
                "stale Trash: ...saying where the message is (\(allIgnored.result.message))")
        // A COPY Gmail did take, but whose UID shows up in the index only after
        // copyWindow: the look after the next synchronize sees it, so there is
        // no second COPY.
        let lateAck = simulateFull { now, times in
            guard let d = times.deletedAt else { return inInbox }
            guard let first = times.refiles.first else { return now - d < 2 ? gs([], [500], []) : gs([], [], [501]) }
            let since = now - first
            if since < 11 { return gs([], [520], [501], local: [520]) }
            return since < 11.5 ? gs([], [520], [501]) : gs([], [520], [])
        }
        t.equal(lateAck.refiledIDs, [501], "late ack: no second COPY once the first shows its UID (\(lateAck.result.message))")
        t.check(lateAck.result.status == .healed || lateAck.result.status == .ok,
                "late ack: archived (\(lateAck.result.status.rawValue))")
        // The ignored COPY's row is quarantined before the run looks at it.
        let quickQuarantine = simulateFull { now, times in
            guard let d = times.deletedAt else { return inInbox }
            guard let first = times.refiles.first else { return now - d < 2 ? gs([], [500], []) : gs([], [], [501]) }
            let recovered: [Int64] = now - first < 5 ? [] : [510]
            if times.refiles.count < 2 {
                return GmailArchiveState(inbox: [], allMail: now - first < 5 ? [502] : [], trash: [501],
                                         recovered: recovered, synced: [501])
            }
            let since = now - times.refiles[1]
            return since < 1 ? GmailArchiveState(inbox: [], allMail: [520], trash: [501], recovered: recovered, synced: [520, 501])
                             : gs([], [520], [], recovered)
        }
        t.equal(quickQuarantine.result.status, .healed,
                "stale Trash: a second COPY that works is HEALED even when the first one's row was already quarantined (\(quickQuarantine.result.message))")
        t.check(quickQuarantine.result.message.contains("510"), "stale Trash: ...naming the quarantined row")
        // More quarantined rows than ignored COPYs is not this case.
        let extraStray = simulateFull { now, times in
            guard let d = times.deletedAt else { return inInbox }
            guard let first = times.refiles.first else { return now - d < 2 ? gs([], [500], []) : gs([], [], [501]) }
            if times.refiles.count < 2 {
                return GmailArchiveState(inbox: [], allMail: [], trash: [501], recovered: now - first < 5 ? [] : [510], synced: [501])
            }
            return now - times.refiles[1] < 1 ? GmailArchiveState(inbox: [], allMail: [520], trash: [501], recovered: [510, 511], synced: [520, 501])
                                               : gs([], [520], [], [510, 511])
        }
        t.check(extraStray.result.status != .ok && extraStray.result.status != .healed,
                "stale Trash: two quarantined rows after one ignored COPY is neither OK nor HEALED (\(extraStray.result.status.rawValue))")
        // The first COPY landed but its UID shows up only after the second COPY's
        // window; the second (made while the index still listed the Trash row)
        // was ignored and left one local-only row. One leftover is HEALED; a
        // second one is more than the one COPY that did not land can explain.
        func veryLateAck(extraStray: Bool) -> (TimeInterval, SimClock) -> GmailArchiveState {
            { now, times in
                guard let d = times.deletedAt else { return inInbox }
                guard let first = times.refiles.first else { return now - d < 2 ? gs([], [500], []) : gs([], [], [501]) }
                let acked = now - first >= 30
                var allMail: [Int64] = [520], recovered: [Int64] = []
                if times.refiles.count >= 2 {
                    if now - times.refiles[1] < 11 { allMail.append(530) } else { recovered.append(531) }
                    if extraStray && now - times.refiles[1] >= 11 { recovered.append(532) }
                }
                return GmailArchiveState(inbox: [], allMail: allMail, trash: acked ? [] : [501], recovered: recovered,
                                         synced: acked ? [520] : [501])
            }
        }
        let lateOne = simulateFull(world: veryLateAck(extraStray: false))
        t.equal(lateOne.refiledIDs, [501, 501], "very late ack: two COPYs were made")
        t.equal(lateOne.result.status, .healed, "very late ack: one leftover row is HEALED (\(lateOne.result.message))")
        let lateTwo = simulateFull(world: veryLateAck(extraStray: true))
        t.check(lateTwo.result.status != .ok && lateTwo.result.status != .healed,
                "very late ack: two leftover rows after one COPY that did not land are neither OK nor HEALED (\(lateTwo.result.status.rawValue))")
        // The refile is a COPY: an ignored one cannot delete the message from Gmail.
        let actionScript0 = gmailArchiveActionScript(jobJSON: "{}")
        t.check(actionScript0.contains("Mail.duplicate(target, {to: dest})") && !actionScript0.contains("Mail.move("),
                "refile: Trash -> All Mail is a duplicate (COPY, no EXPUNGE), never a move")
        t.check(!gmailArchiveTrashResynced(markBefore: "100", markNow: "100")
                    && !gmailArchiveTrashResynced(markBefore: "100", markNow: "0")
                    && !gmailArchiveTrashResynced(markBefore: "100", markNow: nil)
                    && !gmailArchiveTrashResynced(markBefore: "100", markNow: "")
                    && gmailArchiveTrashResynced(markBefore: "100", markNow: "110")
                    && gmailArchiveTrashResynced(markBefore: nil, markNow: "110"),
                "sync: Trash counts as re-selected once a readable, non-zero mark differs from the one before")

        // 2026-12-01 (Starbucks): Gmail gave the delete's copy UID 0 and moved
        // nothing; Mail.app dropped its INBOX row, quarantined the rest, and only
        // a full re-sync ~2 min later brought the INBOX row back.
        let uidZero = simulateFull { now, times in
            guard let d = times.deletedAt else { return inInbox }
            let since = now - d
            if since < 1 { return gs([], [500], []) }
            if since < 40 { return gs([], [], [501], local: [501]) }   // UID 4294967295: not acknowledged
            if since < 110 { return gs([], [], [], [503]) }
            return gs([510], [510], [], [503])                          // the INBOX row is back
        }
        t.equal(uidZero.refiledIDs, [], "uid 0: a Trash copy without a real UID is never copied")
        t.check(uidZero.result.status != .ok && uidZero.result.status != .healed && uidZero.result.stopBatch,
                "uid 0: not OK, not HEALED, and the batch stops (\(uidZero.result.status.rawValue): \(uidZero.result.message))")

        // The 2026-11-27 false OK: the refile shows a clean local archive for
        // 15s — a new All Mail row the server never acknowledges — and then
        // Mail.app quarantines it.
        let falseArchive = simulate { sinceDelete, sinceRefile in
            if let sinceRefile { return sinceRefile < 15 ? gs([], [502], [], local: [502]) : gs([], [], [], [503]) }
            return healthy(sinceDelete, nil)
        }
        t.equal(falseArchive.result.status, .error,
                "run: a local-only archive that Mail.app later quarantines is an ERROR, never OK")
        let neverAcked = simulate { sinceDelete, sinceRefile in
            if sinceRefile != nil { return gs([], [502], [], local: [502]) }
            return healthy(sinceDelete, nil)
        }
        t.equal(neverAcked.result.status, .unknown,
                "run: an All Mail copy the server never acknowledges is UNKNOWN, not OK")
        // The Trash copy is only refiled once the server has acknowledged it.
        let slowTrash = simulate { sinceDelete, sinceRefile in
            if sinceRefile != nil || sinceDelete == nil { return healthy(sinceDelete, sinceRefile) }
            if sinceDelete! < 2 { return gs([], [500], []) }
            return sinceDelete! < 9 ? gs([], [], [501], local: [501]) : gs([], [], [501])
        }
        t.equal(slowTrash.result.status, .ok, "run: waits for the server to acknowledge the Trash copy, then archives")
        t.check(slowTrash.elapsed >= 9 + 5, "run: the refile is not issued before the Trash copy is acknowledged (took \(slowTrash.elapsed)s)")
        let trashNeverAcked = simulate { sinceDelete, _ in
            guard let sinceDelete else { return inInbox }
            return sinceDelete < 2 ? gs([], [500], []) : gs([], [], [501], local: [501])
        }
        t.equal(trashNeverAcked.refiledIDs, [], "run: a Trash copy the server never acknowledges is never refiled")
        t.equal(trashNeverAcked.result.status, .unknown, "run: an unacknowledged Trash copy is UNKNOWN (the server may not have it there)")
        t.check(trashNeverAcked.result.message.contains("Trash"), "run: ...and the result says where it is")

        let neverLands = simulate { sinceDelete, sinceRefile in
            if sinceRefile != nil { return gs([], [], []) }
            return healthy(sinceDelete, nil)
        }
        t.check(neverLands.result.status != .ok,
                "run: gone from every mailbox after the refile is \(neverLands.result.status.rawValue), never OK")
        let quarantine = simulate { sinceDelete, sinceRefile in
            if sinceRefile != nil { return gs([], [], [], [502]) }
            return healthy(sinceDelete, nil)
        }
        t.equal(quarantine.result.status, .error, "run: quarantined into Recovered Messages by the refile is an ERROR")
        t.check(quarantine.result.message.contains("Recovered Messages"), "run: the quarantine is named in the result")
        let lagging = simulate { sinceDelete, sinceRefile in
            if sinceRefile != nil { return gs([], [], [501]) }
            return healthy(sinceDelete, nil)
        }
        t.equal(lagging.result.status, .error, "run: an index that still shows Trash when the window ends is not OK")
        let staleAllMail = simulate { sinceDelete, sinceRefile in
            if sinceRefile != nil { return gs([], [500], []) }
            return healthy(sinceDelete, nil)
        }
        t.equal(staleAllMail.result.status, .unknown,
                "run: INBOX gone + the OLD All Mail row (no new copy) is UNKNOWN, not OK")
        let bounces = simulate { sinceDelete, sinceRefile in
            if let sinceRefile { return sinceRefile < 1.5 ? gs([], [502], []) : gs([502], [502], []) }
            return healthy(sinceDelete, nil)
        }
        t.equal(bounces.result.status, .error, "run: archived for a moment, then back in INBOX, is not OK")
        let noArrival = simulate { sinceDelete, _ in sinceDelete == nil ? inInbox : gs([], [500], []) }
        t.equal(noArrival.result.status, .unknown, "run: no Trash arrival is UNKNOWN (INBOX gone + All Mail present proves nothing)")
        t.equal(noArrival.refiledIDs, [], "run: nothing is refiled without a seen arrival")
        let oldTrashOnly = simulate { sinceDelete, _ in sinceDelete == nil ? inInbox : gs([], [], [480]) }
        t.equal(oldTrashOnly.refiledIDs, [], "run: a Trash copy that predates the run is never refiled")
        t.check(oldTrashOnly.result.status != .ok, "run: a pre-existing Trash copy is not an arrival")
        let twoArrivals = simulate { sinceDelete, _ in sinceDelete == nil ? inInbox : gs([], [], [501, 502]) }
        t.equal(twoArrivals.result.status, .ambiguous, "run: two new Trash copies are AMBIGUOUS")
        t.equal(twoArrivals.refiledIDs, [], "run: nothing is refiled when the arrival is ambiguous")

        let notInInboxEarly = simulate { _, _ in gs([], [500], []) }
        let deleteRefused = simulate(delete: .notAttempted("refused")) { _, _ in inInbox }
        t.equal(deleteRefused.result.status, .error, "run: a refused delete is an ERROR")
        t.check(deleteRefused.result.message.contains("nothing was changed") && deleteRefused.refiledIDs.isEmpty,
                "run: a refused delete changes nothing and refiles nothing")
        let deleteTimedOut = simulate(delete: .indeterminate("timed out"), world: healthy)
        t.equal(deleteTimedOut.result.status, .unknown, "run: a timed-out delete is UNKNOWN even when the index ends up archived")
        t.equal(deleteTimedOut.refiledIDs, [501], "run: a timed-out delete's Trash arrival is still refiled, not stranded")
        t.check(deleteTimedOut.result.stopBatch, "run: a timed-out delete stops the rest of the batch")
        let refileTimedOut = simulate(refile: .indeterminate("timed out")) { sinceDelete, _ in
            // the refile is never marked as returned, so model its effect by time since the delete
            guard let sinceDelete else { return inInbox }
            return sinceDelete < 2 ? gs([], [500], []) : (sinceDelete < 4 ? gs([], [], [501]) : gs([], [502], []))
        }
        t.equal(refileTimedOut.result.status, .unknown, "run: a timed-out refile is UNKNOWN even when the index ends up archived")
        t.check(refileTimedOut.result.stopBatch, "run: a timed-out refile stops the rest of the batch")
        let refileRefused = simulate(refile: .notAttempted("not found")) { sinceDelete, _ in healthy(sinceDelete, nil) }
        t.equal(refileRefused.result.status, .error, "run: a refused refile leaves it in Trash: ERROR")
        t.check(refileRefused.result.message.contains("Trash"), "run: a refused refile says the message is in Trash")
        t.check(refileRefused.refiledIDs.count >= 20 && Set(refileRefused.refiledIDs) == [501],
                "run: a refused refile is retried for the whole refile window, then given up (\(refileRefused.refiledIDs.count) tries)")
        t.check(refileRefused.result.stopBatch, "run: a message left in Trash stops the rest of the batch")
        // Mail.app's scripting model shows the Trash row only 6s after the index does.
        var refusals = 0
        let lateModel = simulate(refileScript: { refusals += 1; return refusals <= 6 ? .notAttempted("not found") : .done }, world: healthy)
        t.equal(lateModel.result.status, .ok, "run: a refile refused for a few seconds is retried until Mail.app sees the row")
        t.check(!good.result.stopBatch && !deleteRefused.result.stopBatch && !notInInboxEarly.result.stopBatch,
                "run: an OK, a refused delete and a not-in-INBOX message do not stop the batch")
        for (name, sim) in [("gone everywhere", neverLands), ("quarantined", quarantine), ("still in Trash", lagging),
                            ("no arrival", noArrival), ("two arrivals", twoArrivals), ("Trash never acknowledged", trashNeverAcked),
                            ("All Mail never acknowledged", neverAcked)] {
            t.check(sim.result.status != .ok && sim.result.stopBatch,
                    "run: \(name) — taken out of INBOX without a confirmed archive — stops the rest of the batch")
        }

        let notInInbox = simulate { _, _ in gs([], [500], []) }
        t.equal(notInInbox.result.status, .error, "run: a message that is not in INBOX is an ERROR")
        t.equal(notInInbox.deletes, 0, "run: nothing is deleted when the message is not in INBOX")
        let preTrash = simulate { _, _ in gs([500], [500], [480]) }
        t.equal(preTrash.result.status, .ambiguous, "run: a Trash copy before the run is AMBIGUOUS")
        t.equal(preTrash.deletes, 0, "run: nothing is deleted when the baseline is ambiguous")
        let unreadable = simulate { _, _ in .unreadable }
        t.equal(unreadable.result.status, .unknown, "run: an unreadable index is UNKNOWN")
        t.equal(unreadable.deletes, 0, "run: nothing is deleted when the index cannot be read")
        let noWatermark = simulate(watermark: nil, world: healthy)
        t.equal(noWatermark.result.status, .unknown, "run: no watermark is UNKNOWN")
        t.equal(noWatermark.deletes, 0, "run: nothing is deleted without a watermark")

        // MARK: the slow first hop (2026-12-05, row 50908) and unfinished archives
        //
        // Gmail took 59s to answer the delete's COPY with NO — and moved the
        // message anyway. Mail.app showed its own UID-less Trash row (501)
        // until then, dropped it, and learned of the real one (503) from the
        // Trash session 87s after the delete.
        func slowFirstHop(overlap: Bool) -> (TimeInterval, SimClock) -> GmailArchiveState {
            { now, times in
                guard let d = times.deletedAt else { return inInbox }
                if let copied = times.refiles.last {
                    return now - copied < 1 ? gs([], [504], [503]) : gs([], [504], [])
                }
                let since = now - d
                if since < 2 { return gs([], [500], []) }
                if since < 85 { return gs([], [500], [501], local: [501]) }
                if since < 87 { return gs([], [500], []) }
                // The stale local row can still be listed when the real one arrives.
                if overlap && since < 90 { return gs([], [], [501, 503], local: [501]) }
                return gs([], [], [503])
            }
        }
        let slowHop = simulateFull(world: slowFirstHop(overlap: false))
        t.equal(slowHop.result.status, .ok,
                "slow first hop: a Trash row acknowledged 87s after the delete is still copied into All Mail (\(slowHop.result.message))")
        t.equal(slowHop.refiledIDs, [503], "slow first hop: the COPY takes the acknowledged row, not Mail.app's UID-less one")
        t.check(slowHop.refiledAt.first.map { $0 >= 87 } ?? false, "slow first hop: nothing is copied before the acknowledged row exists")
        t.check(GmailArchiveTiming().arrivalWindow >= 150, "slow first hop: the arrival window covers a 60s Mail.app command timeout plus the IDLE exit and the Trash sync")
        let slowHopOverlap = simulateFull(world: slowFirstHop(overlap: true))
        t.equal(slowHopOverlap.result.status, .ok,
                "slow first hop: a stale local-only row next to the acknowledged one is waited out, not AMBIGUOUS (\(slowHopOverlap.result.message))")
        t.equal(slowHopOverlap.refiledIDs, [503], "slow first hop: ...and only the acknowledged row is copied")
        let staleRowStays = simulateFull { now, times in
            guard let d = times.deletedAt else { return inInbox }
            return now - d < 2 ? gs([], [500], []) : gs([], [], [501, 503], local: [501])
        }
        t.equal(staleRowStays.result.status, .ambiguous, "slow first hop: two new Trash rows that never resolve to one are AMBIGUOUS")
        t.equal(staleRowStays.refiledIDs, [], "slow first hop: ...and nothing is copied")

        // Every run writes its record before the delete and removes it only
        // when the archive is confirmed or the delete changed nothing.
        t.check(good.recorded == 1 && !good.pendingLeft, "pending: a confirmed archive records before the delete and clears after")
        t.check(slowHop.recorded == 1 && !slowHop.pendingLeft, "pending: a slow but confirmed archive leaves no record")
        t.check(secondWorks.recorded == 1 && !secondWorks.pendingLeft, "pending: a HEALED archive leaves no record")
        t.check(deleteRefused.recorded == 1 && !deleteRefused.pendingLeft, "pending: a refused delete that changed nothing leaves no record")
        t.check(notInInbox.recorded == 0 && preTrash.recorded == 0 && unreadable.recorded == 0 && noWatermark.recorded == 0,
                "pending: a run refused at the precheck records nothing")
        for (name, sim) in [("Trash never acknowledged", trashNeverAcked), ("no arrival", noArrival), ("uid 0", uidZero),
                            ("every COPY ignored", allIgnored), ("COPY refused", refileRefused), ("COPY timed out", refileTimedOut),
                            ("delete timed out", deleteTimedOut), ("still in Trash", lagging), ("two arrivals", twoArrivals)] {
            t.check(sim.pendingLeft, "pending: \(name) — out of INBOX without a confirmed archive — leaves its record for the next call")
        }
        t.check(trashNeverAcked.result.message.contains("next mail_archive call"),
                "pending: a run that gives up waiting says the next call will finish it")
        t.check(good.notedUIDs == [7501] && slowHop.notedUIDs == [7503] && allIgnored.notedUIDs == [7501],
                "pending: once the acknowledged Trash row is seen, its Trash UID goes into the record before the COPY")
        t.check(trashNeverAcked.notedUIDs.isEmpty && uidZero.notedUIDs.isEmpty, "pending: no Trash UID is noted for a row the server never acknowledged")
        let cannotPin = simulateFull(pinWorks: false, world: staleTrash())
        t.check(cannotPin.refiledIDs.isEmpty && cannotPin.result.status == .unknown && cannotPin.result.stopBatch && cannotPin.pendingLeft,
                "pending: when the Trash UID cannot be written into the record nothing is copied, and the record stays for the next call (\(cannotPin.result.message))")
        let cannotRecord = simulateFull(recordWorks: false) { now, times in
            healthy(times.deletedAt.map { now - $0 }, times.refiles.last.map { now - $0 })
        }
        t.equal(cannotRecord.result.status, .error, "pending: when the record cannot be written the archive is refused")
        t.check(cannotRecord.deletes == 0 && cannotRecord.result.message.contains("nothing was changed") && !cannotRecord.result.stopBatch,
                "pending: ...before anything is deleted")

        // What a later call does with a record (watermark 500).
        t.equal(gmailArchiveResumePlan(state: gs([], [], [503]), watermark: 500), .refile(503),
                "resume plan: in Trash only, one acknowledged row of that run: finish it")
        func planKeeps(_ state: GmailArchiveState, _ label: String) {
            if case .keep = gmailArchiveResumePlan(state: state, watermark: 500) { t.check(true, label) } else { t.check(false, label) }
        }
        func planDrops(_ state: GmailArchiveState, _ label: String) {
            if case .drop = gmailArchiveResumePlan(state: state, watermark: 500) { t.check(true, label) } else { t.check(false, label) }
        }
        planKeeps(gs([], [], [501], local: [501]), "resume plan: a Trash row the server has not acknowledged is left alone")
        planKeeps(gs([], [], [480]), "resume plan: a Trash row older than the record is left alone")
        planKeeps(gs([], [], [501, 503]), "resume plan: two Trash rows are left alone")
        planKeeps(gs([], [500], [503]), "resume plan: a Trash row next to an All Mail row (index not settled) is left alone")
        planKeeps(gs([500], [500], [503]), "resume plan: a Trash row next to an INBOX row is left alone")
        planKeeps(gs([], [], [503], [505]), "resume plan: a Trash row next to a new Recovered Messages copy is left alone")
        planKeeps(GmailArchiveState(inbox: [], allMail: [], trash: [503], recovered: [], synced: [503], elsewhere: [507]),
                  "resume plan: a Trash row next to a copy in another mailbox is left alone")
        planKeeps(gs([], [], []), "resume plan: not visible anywhere (yet) is left alone")
        planKeeps(gs([], [500], []), "resume plan: only the old All Mail row (the delete has not shown yet) is left alone")
        planKeeps(gs([], [504], [], local: [504]), "resume plan: a local-only All Mail copy is not 'archived'")
        planKeeps(.unreadable, "resume plan: an unreadable index is left alone")
        planDrops(gs([510], [510], []), "resume plan: back in INBOX (Gmail never moved it) needs no finishing")
        if case .keep = gmailArchiveResumePlan(state: gs([500], [500], []), watermark: 500, age: gmailArchivePendingInboxGrace - 1) {
            t.check(true, "resume plan: in INBOX but recorded moments ago (the delete may still land) keeps the record")
        } else { t.check(false, "resume plan: in INBOX but recorded moments ago (the delete may still land) keeps the record") }
        // A record whose run saw its Trash row only ever matches that Trash UID.
        t.equal(gmailArchiveResumePlan(state: gs([], [], [503]), watermark: 500, trashUID: 7503, uidOfRow: { $0 + 7000 }), .refile(503),
                "resume plan: the Trash row with the recorded Trash UID is finished")
        if case .drop = gmailArchiveResumePlan(state: gs([], [], [530]), watermark: 500, trashUID: 7503, uidOfRow: { $0 + 7000 }) {
            t.check(true, "resume plan: a Trash row with another UID (archived, then deleted by the user) is never copied back, and ends the record")
        } else { t.check(false, "resume plan: a Trash row with another UID (archived, then deleted by the user) is never copied back, and ends the record") }
        if case .keep = gmailArchiveResumePlan(state: gs([], [], [503]), watermark: 500, trashUID: 7503, uidOfRow: { _ in nil }) {
            t.check(true, "resume plan: a Trash row whose UID cannot be read is left alone")
        } else { t.check(false, "resume plan: a Trash row whose UID cannot be read is left alone") }
        planDrops(gs([], [504], []), "resume plan: archived after all needs no finishing")

        // One record, resumed against a simulated index.
        func resumeSim(attempts: Int = 0, age: TimeInterval = 3600, refile: GmailArchiveStep = .done, trashUID: Int64? = nil,
                       pinWorks: Bool = true, uidReadable: Bool = true, lastCopyAgo: TimeInterval? = nil,
                       world: @escaping (_ sinceCopy: TimeInterval?) -> GmailArchiveState)
            -> (result: GmailArchiveResumeResult, refiledIDs: [Int64], deletes: Int, pinned: [Int64]) {
            var pinned: [Int64] = []
            var clock: TimeInterval = 0
            var copies: [TimeInterval] = [], syncs: [TimeInterval] = []
            var refiledIDs: [Int64] = []
            var deletes = 0
            let env = GmailArchiveEnv(
                watermark: { 900 }, observe: { world(copies.last.map { clock - $0 }) },
                delete: { deletes += 1; return .done },
                refile: { id in refiledIDs.append(id); if refile == .done { copies.append(clock) }; return refile },
                trashMark: { String(100 + 10 * syncs.filter { clock - $0 >= 2 }.count) },
                syncTrash: { syncs.append(clock) },
                rowUID: { uidReadable ? $0 + 7000 : nil },
                now: { clock }, sleep: { clock += $0 })
            let record = GmailArchivePendingRecord(originalID: 500, messageID: "<m@x>", messageHash: 77, dateSent: 1000,
                                                   accountUUID: "ACC", watermark: 500, recordedAt: 10_000 - age, attempts: attempts,
                                                   trashUID: trashUID, lastCopyAt: lastCopyAgo.map { 10_000 - $0 })
            let result = gmailArchiveResume(record: record, env: env, now: 10_000) { uid in
                if pinWorks && refiledIDs.isEmpty { pinned.append(uid) }   // before any COPY
                return pinWorks
            }
            return (result, refiledIDs, deletes, pinned)
        }
        func strandedThenCopied(_ sinceCopy: TimeInterval?) -> GmailArchiveState {
            guard let sinceCopy else { return gs([], [], [503]) }
            return sinceCopy < 1 ? gs([], [504], [503]) : gs([], [504], [])
        }
        let resumedOK = resumeSim(world: strandedThenCopied)
        t.equal(resumedOK.result.status, .healed, "resume: a message left in Trash is copied into All Mail and reported HEALED (\(resumedOK.result.message))")
        t.check(resumedOK.refiledIDs == [503] && resumedOK.deletes == 0 && resumedOK.result.drop,
                "resume: exactly the stranded Trash row is copied, nothing is deleted, and the record goes")
        t.equal(resumedOK.pinned, [7503], "resume: an unpinned record gets the Trash UID written into it before the COPY")
        let resumeCannotPin = resumeSim(pinWorks: false, world: strandedThenCopied)
        let resumeCannotReadUID = resumeSim(uidReadable: false, world: strandedThenCopied)
        t.check(resumeCannotPin.refiledIDs.isEmpty && !resumeCannotPin.result.drop && !resumeCannotPin.result.attempted
                    && resumeCannotReadUID.refiledIDs.isEmpty && !resumeCannotReadUID.result.drop,
                "resume: when the Trash UID cannot be read or written into the record first, nothing is copied and the record stays")
        let resumedStuck = resumeSim { _ in gs([], [], [503]) }
        t.check(resumedStuck.result.status != nil && resumedStuck.result.status != .healed && resumedStuck.result.status != .ok
                    && resumedStuck.result.attempted && !resumedStuck.result.drop,
                "resume: a COPY that does not end in a confirmed archive keeps the record and counts as an attempt (\(resumedStuck.result.message))")
        let resumedGivenUp = resumeSim(attempts: gmailArchiveResumeMaxAttempts) { _ in gs([], [], [503]) }
        t.check(resumedGivenUp.refiledIDs.isEmpty && !resumedGivenUp.result.drop && !resumedGivenUp.result.attempted,
                "resume: after \(gmailArchiveResumeMaxAttempts) failed attempts the record is reported, not acted on")
        let resumedWaiting = resumeSim { _ in gs([], [], [501], local: [501]) }
        t.check(resumedWaiting.refiledIDs.isEmpty && !resumedWaiting.result.drop && resumedWaiting.result.status == nil,
                "resume: an unacknowledged Trash row is not copied and the record stays")
        let resumedExpired = resumeSim(age: gmailArchivePendingMaxAge + 60) { _ in gs([], [], []) }
        t.check(resumedExpired.refiledIDs.isEmpty && resumedExpired.result.drop && resumedExpired.result.expired,
                "resume: a record older than Gmail's Trash retention that cannot be finished is dropped")
        let resumedOldButThere = resumeSim(age: gmailArchivePendingMaxAge + 60) { _ in gs([], [], [501], local: [501]) }
        t.check(!resumedOldButThere.result.drop, "resume: an old record whose message still shows a Trash row is not given up on")
        let resumedOldUnreadable = resumeSim(age: gmailArchivePendingMaxAge + 60) { _ in .unreadable }
        t.check(!resumedOldUnreadable.result.drop, "resume: an old record is not given up on while the index cannot be read")
        let resumedOldPartly = resumeSim(age: gmailArchivePendingMaxAge + 60) { _ in
            GmailArchiveState(inbox: nil, allMail: [], trash: [], recovered: [], synced: [], elsewhere: [])
        }
        t.check(!resumedOldPartly.result.drop, "resume: ...nor while any part of it (here INBOX) cannot be read")
        t.check(gmailArchivePendingMaxAge >= 60 * 86400, "resume: records are kept well past Gmail's 30-day Trash retention")
        // The archive completed, its record outlived it, and the user deleted the message later.
        let userDeleted = resumeSim(trashUID: 7503, world: { _ in gs([], [], [530]) })
        t.check(userDeleted.refiledIDs.isEmpty && userDeleted.result.drop && userDeleted.result.status == nil,
                "resume: a message the user deleted after its archive completed is not copied out of Trash")
        let sameUID = resumeSim(trashUID: 7503, world: strandedThenCopied)
        t.check(sameUID.result.status == .healed && sameUID.refiledIDs == [503] && sameUID.pinned == [7503],
                "resume: the Trash row with the recorded UID is finished, the COPY's time stamped into the record first")
        // A COPY issued moments ago (its Mail.app call timed out) may still be carried out.
        let copyInFlight = resumeSim(trashUID: 7503, lastCopyAgo: 30, world: strandedThenCopied)
        t.check(copyInFlight.refiledIDs.isEmpty && !copyInFlight.result.drop && !copyInFlight.result.attempted && !copyInFlight.result.stopBatch,
                "resume: no second COPY within \(Int(gmailArchiveResumeCopyGap))s of the last one; the record stays and the call is not blocked (\(copyInFlight.result.message))")
        let copyLongAgo = resumeSim(trashUID: 7503, lastCopyAgo: gmailArchiveResumeCopyGap + 1, world: strandedThenCopied)
        t.check(copyLongAgo.result.status == .healed && copyLongAgo.refiledIDs == [503], "resume: ...after that it is finished")
        let resumedRecent = resumeSim(age: 60) { _ in gs([500], [500], []) }
        t.check(!resumedRecent.result.drop && resumedRecent.refiledIDs.isEmpty, "resume: a minute-old record whose message shows in INBOX is kept")
        // Finished only by a second COPY: HEALED, and nothing more is copied in that call.
        var healCopies = 0, healClock: TimeInterval = 0
        let healEnv = GmailArchiveEnv(
            watermark: { 900 },
            observe: {
                healCopies == 0 ? gs([], [], [503])
                    : healCopies == 1 ? gs([], [504], [503], local: [504])
                    : GmailArchiveState(inbox: [], allMail: [504, 520], trash: [], recovered: [], synced: [520])
            },
            delete: { .done }, refile: { _ in healCopies += 1; return .done },
            rowUID: { $0 + 7000 },
            now: { healClock }, sleep: { healClock += $0 })
        let healRecord = GmailArchivePendingRecord(originalID: 500, messageID: "<m@x>", messageHash: 77, dateSent: 1000,
                                                   accountUUID: "ACC", watermark: 500, recordedAt: 0)
        let healedTwice = gmailArchiveResume(record: healRecord, env: healEnv, now: 7200) { _ in true }
        t.check(healedTwice.status == .healed && healedTwice.drop && healedTwice.stopBatch && healCopies == 2,
                "resume: finished only by a second COPY is HEALED and stops the call's batch (\(healedTwice.message))")
        t.check(!resumedOK.result.stopBatch && resumedStuck.result.stopBatch,
                "resume: a clean finish does not stop the batch; an unconfirmed one does")
        let resumedBack = resumeSim { _ in gs([510], [510], []) }
        t.check(resumedBack.refiledIDs.isEmpty && resumedBack.result.drop && resumedBack.result.status == nil,
                "resume: a message back in INBOX is not touched and its record goes")

        // The first COPY did land, but the index shows it late; meanwhile the
        // user deleted the message again (a new Trash row, another UID). The
        // second COPY must not take that row.
        var retargetCopies: [Int64] = [], retargetClock: TimeInterval = 0
        func retargetEnv(sameUID: Bool) -> GmailArchiveEnv {
            GmailArchiveEnv(
                watermark: { 900 },
                observe: { retargetCopies.isEmpty ? gs([], [], [503]) : gs([], [], [530]) },
                delete: { .done }, refile: { id in retargetCopies.append(id); return .done },
                rowUID: { sameUID ? 7503 : $0 + 7000 },
                now: { retargetClock }, sleep: { retargetClock += $0 })
        }
        let otherUID = gmailArchiveRefileAndSettle(trashID: 503, watermark: 500, deleted: .done, env: retargetEnv(sameUID: false),
                                                   timing: GmailArchiveTiming())
        t.check(retargetCopies == [503] && otherUID.status != .ok && otherUID.status != .healed,
                "second COPY: a new Trash row with another UID (a later deletion) is never copied (\(retargetCopies), \(otherUID.status.rawValue))")
        retargetCopies = []
        _ = gmailArchiveRefileAndSettle(trashID: 503, watermark: 500, deleted: .done, env: retargetEnv(sameUID: true),
                                        timing: GmailArchiveTiming())
        t.equal(retargetCopies, [503, 530], "second COPY: the same message-in-Trash re-listed under another ROWID (same UID) is still copied")

        // One mail_archive call at a time, across processes: an exclusive lock.
        let lockURL = URL(fileURLWithPath: NSTemporaryDirectory() + "mac-kit-selftest-lock-\(getpid())/archive.lock")
        let lockState = NSLock()
        var inside = 0, overlaps = 0, ran = 0
        DispatchQueue.concurrentPerform(iterations: 8) { _ in
            _ = try? mailArchiveExclusive(lockURL: lockURL) {
                lockState.lock(); inside += 1; if inside > 1 { overlaps += 1 }; ran += 1; lockState.unlock()
                Thread.sleep(forTimeInterval: 0.01)
                lockState.lock(); inside -= 1; lockState.unlock()
            }
        }
        t.check(ran == 8 && overlaps == 0, "lock: 8 concurrent mail_archive bodies run one at a time (\(ran) ran, \(overlaps) overlaps)")
        try? FileManager.default.removeItem(at: lockURL.deletingLastPathComponent())

        // The records file, and the whole cycle: a run that gives up leaves a
        // record; the next call finds the message in Trash and finishes.
        let pendingPath = NSTemporaryDirectory() + "mac-kit-selftest-pending-\(getpid())/pending.json"
        let pendingStore = GmailArchivePendingStore(url: URL(fileURLWithPath: pendingPath))
        try? FileManager.default.removeItem(atPath: pendingPath)
        t.equal((try? pendingStore.load()) ?? [GmailArchivePendingRecord(originalID: 0, messageID: "", messageHash: 0, dateSent: 0, accountUUID: "", watermark: 0, recordedAt: 0)], [],
                "pending store: a missing file is an empty list")
        let hooksA = gmailArchivePendingHooks(store: pendingStore, originalID: 500, messageID: "<a@x>", messageHash: 77,
                                              dateSent: 1000, accountUUID: "ACC", now: { 5000 })
        let hooksB = gmailArchivePendingHooks(store: pendingStore, originalID: 600, messageID: "<b@x>", messageHash: 88,
                                              dateSent: 2000, accountUUID: "ACC", now: { 5001 })
        t.check(hooksA.record(500) == nil && hooksB.record(650) == nil, "pending store: records are written")
        // A second archive of a message whose record is still there (its
        // delete may yet land) is refused, and must not clear that record.
        let hooksA2 = gmailArchivePendingHooks(store: pendingStore, originalID: 510, messageID: "<a@x>", messageHash: 77,
                                               dateSent: 1000, accountUUID: "ACC", now: { 5600 })
        let refusedAgain = hooksA2.record(510)
        t.check(refusedAgain?.contains("still unfinished") == true, "pending store: a second archive of a message with an unfinished one is refused (\(refusedAgain ?? "nil"))")
        t.check(hooksA2.clear() && !hooksA2.noteTrashUID(1), "pending store: ...and its hooks touch nothing")
        let stored = (try? pendingStore.load()) ?? []
        t.check(stored.count == 2 && stored.first { $0.messageHash == 77 }?.watermark == 500
                    && stored.first { $0.messageHash == 77 }?.recordedAt == 5000
                    && stored.first { $0.messageHash == 88 }?.messageID == "<b@x>",
                "pending store: one record per message; the first one is never written over")
        var retryDeletes = 0
        let retried = gmailArchiveRun(id: 500, env: GmailArchiveEnv(
            watermark: { 500 }, observe: { inInbox }, delete: { retryDeletes += 1; return .notAttempted("refused") },
            refile: { _ in .done }, recordPending: hooksA2.record, clearPending: hooksA2.clear,
            now: { 0 }, sleep: { _ in }))
        t.check(retried.status == .error && retryDeletes == 0 && ((try? pendingStore.load()) ?? []).count == 2,
                "pending store: a retry of that message deletes nothing and leaves the first record in place (\(retried.message))")
        // A decision made on a record is not applied to a newer record for the same message.
        if let old = stored.first(where: { $0.messageHash == 88 }) {
            var newer = old
            newer.recordedAt = 5900
            newer.watermark = 700
            try? pendingStore.remove(old)
            _ = try? pendingStore.add(newer)
            try? pendingStore.remove(old)
            let staleUpdate = (try? pendingStore.update(old) { $0.attempts = 9 }) ?? true
            let now88 = ((try? pendingStore.load()) ?? []).first { $0.messageHash == 88 }
            t.check(now88?.recordedAt == 5900 && now88?.attempts == 0 && !staleUpdate,
                    "pending store: removing or updating a record that was replaced since leaves the newer record alone")
            try? pendingStore.remove(newer)
            _ = hooksB.record(650)
        } else { t.check(false, "pending store: fixture record missing") }
        t.check(hooksA.noteTrashUID(7503), "pending store: the Trash UID is written")
        t.equal(((try? pendingStore.load()) ?? []).first { $0.messageHash == 77 }?.lastCopyAt, 5000,
                "pending store: ...with the time, since the run's COPY follows")
        t.check(((try? pendingStore.load()) ?? []).first { $0.messageHash == 77 }?.trashUID == 7503
                    && ((try? pendingStore.load()) ?? []).first { $0.messageHash == 88 }?.trashUID == nil,
                "pending store: the Trash UID is noted on that message's record only")
        t.check(hooksB.clear(), "pending store: clearing reports success")
        t.equal(((try? pendingStore.load()) ?? []).map(\.messageHash), [77], "pending store: clearing removes that message's record only")
        _ = hooksA.clear()
        // Writers in parallel (other mac-kit processes share the file) lose nothing.
        DispatchQueue.concurrentPerform(iterations: 24) { i in
            let hooks = gmailArchivePendingHooks(store: pendingStore, originalID: Int64(i), messageID: "<p\(i)@x>",
                                                 messageHash: Int64(1000 + i), dateSent: 1, accountUUID: "ACC")
            _ = hooks.record(1)
        }
        t.equal(((try? pendingStore.load()) ?? []).count, 24, "pending store: 24 concurrent writers leave 24 records")
        try? FileManager.default.removeItem(atPath: pendingPath)
        try? "not json".write(toFile: pendingPath, atomically: true, encoding: .utf8)
        t.check((try? pendingStore.load()) == nil && hooksA.record(500) != nil,
                "pending store: an undecodable file is an error, never an empty list, and nothing is recorded over it")
        t.equal((try? String(contentsOfFile: pendingPath, encoding: .utf8)) ?? "", "not json", "pending store: ...and the file is left as it was")
        let unreadableReport = gmailArchiveResumeAll(store: pendingStore, now: { 6000 }) { _ in throw ToolError("unused") }
        t.check(unreadableReport.blocked == nil && unreadableReport.lines.count == 1 && unreadableReport.lines[0].contains("could not be read"),
                "resume all: an unreadable records file is reported and does not block the call")
        try? FileManager.default.removeItem(atPath: pendingPath)

        // The 2026-12-05 run with the old 45s patience, then the next call.
        var cycleClock: TimeInterval = 0
        var cycleDeletedAt: TimeInterval?
        var cycleCopies: [TimeInterval] = [], cycleSyncs: [TimeInterval] = []
        var cycleRefiled: [Int64] = []
        var cycleUIDAtCopy: Int64?
        let cycleHooks = gmailArchivePendingHooks(store: pendingStore, originalID: 500, messageID: "<a@x>", messageHash: 77,
                                                  dateSent: 1000, accountUUID: "ACC", now: { 5000 })
        let cycleEnv = GmailArchiveEnv(
            watermark: { 500 },
            observe: {
                guard let d = cycleDeletedAt else { return inInbox }
                if let copied = cycleCopies.last { return cycleClock - copied < 1 ? gs([], [504], [503]) : gs([], [504], []) }
                let since = cycleClock - d
                if since < 2 { return gs([], [500], []) }
                if since < 85 { return gs([], [500], [501], local: [501]) }
                return since < 87 ? gs([], [500], []) : gs([], [], [503])
            },
            delete: { cycleDeletedAt = cycleClock; return .done },
            refile: { id in
                cycleUIDAtCopy = ((try? pendingStore.load()) ?? []).first?.trashUID
                cycleRefiled.append(id); cycleCopies.append(cycleClock); return .done
            },
            trashMark: { String(100 + 10 * cycleSyncs.filter { cycleClock - $0 >= 2 }.count) },
            syncTrash: { cycleSyncs.append(cycleClock) },
            recordPending: cycleHooks.record, clearPending: cycleHooks.clear,
            notePendingTrashUID: cycleHooks.noteTrashUID, rowUID: { $0 + 7000 },
            now: { cycleClock }, sleep: { cycleClock += $0 })
        var impatient = GmailArchiveTiming()
        impatient.arrivalWindow = 45
        let gaveUp = gmailArchiveRun(id: 500, env: cycleEnv, timing: impatient)
        t.check(gaveUp.status == .unknown && cycleRefiled.isEmpty && gaveUp.stopBatch,
                "cycle: a run that stops waiting before the Trash row is acknowledged is UNKNOWN and copies nothing")
        t.equal(((try? pendingStore.load()) ?? []).map(\.watermark), [500], "cycle: ...and its record is on disk")
        cycleClock += 3600   // the next call, an hour later: the message is in Trash, acknowledged
        var envsMade = 0
        let nextCall = gmailArchiveResumeAll(store: pendingStore, now: { 5000 + 3600 }) { record in
            envsMade += 1
            t.check(record.messageHash == 77 && record.dateSent == 1000 && record.accountUUID == "ACC" && record.originalID == 500,
                    "cycle: the next call gets the record's message identity back")
            return cycleEnv
        }
        t.check(envsMade == 1 && cycleRefiled == [503], "cycle: the next call copies the stranded Trash row into All Mail")
        t.equal(cycleUIDAtCopy, 7503, "cycle: ...with its Trash UID already in the stored record when the COPY goes out")
        t.check(nextCall.blocked == nil && nextCall.lines.count == 1 && nextCall.lines[0].contains("HEALED") && nextCall.lines[0].contains("<a@x>"),
                "cycle: ...reports it as HEALED, naming the message, and does not block the call's own batch (\(nextCall.lines))")
        t.equal((try? pendingStore.load())?.count ?? -1, 0, "cycle: ...and the record is gone")
        let nothingPending = gmailArchiveResumeAll(store: pendingStore, now: { 9000 }) { _ in throw ToolError("unused") }
        t.check(nothingPending.lines.isEmpty && nothingPending.blocked == nil, "resume all: with no records nothing is reported")

        // A finish that cannot be confirmed blocks the call and is counted;
        // records behind it are not looked at.
        _ = hooksA.record(500)
        _ = hooksB.record(650)
        var stuckClock: TimeInterval = 0
        var stuckCopies = 0
        func stuckEnv() -> GmailArchiveEnv {
            GmailArchiveEnv(watermark: { 900 }, observe: { gs([], [], [503]) }, delete: { .done },
                            refile: { _ in stuckCopies += 1; return .done }, rowUID: { $0 + 7000 },
                            now: { stuckClock }, sleep: { stuckClock += $0 })
        }
        var stuckEnvs = 0
        let stuckCall = gmailArchiveResumeAll(store: pendingStore, now: { 6000 + stuckClock + (stuckEnvs > 0 ? 900 : 0) }) { _ in stuckEnvs += 1; return stuckEnv() }
        t.check(stuckCall.blocked != nil && stuckEnvs == 1 && stuckCall.lines.count == 2,
                "resume all: an unconfirmed finish blocks the call's batch and the remaining records are not looked at (\(stuckCall.lines))")
        let afterStuck = (try? pendingStore.load()) ?? []
        t.check(afterStuck.count == 2 && afterStuck.first { $0.messageHash == 77 }?.attempts == 1
                    && afterStuck.first { $0.messageHash == 77 }?.trashUID == 7503
                    && afterStuck.first { $0.messageHash == 77 }?.lastCopyAt == 6900   // read when the COPY goes out, not when the call began
                    && afterStuck.first { $0.messageHash == 88 }?.attempts == 0,
                "resume all: ...the failed attempt is counted on its record, and both records stay")
        // A record whose account is gone is reported and kept; the next one is still looked at.
        var goneThenFine = 0
        let accountGone = gmailArchiveResumeAll(store: pendingStore, now: { 5001 + gmailArchivePendingInboxGrace }) { record in
            goneThenFine += 1
            if record.messageHash == 77 { throw ToolError("its Gmail account is no longer in the mail index") }
            return GmailArchiveEnv(watermark: { 900 }, observe: { gs([610], [610], []) }, delete: { .done },
                                   refile: { _ in .done }, now: { 0 }, sleep: { _ in })
        }
        t.check(goneThenFine == 2 && accountGone.blocked == nil && accountGone.lines.count == 1
                    && accountGone.lines[0].contains("no longer in the mail index"),
                "resume all: a record that cannot be looked at is reported and does not block (\(accountGone.lines))")
        t.equal(((try? pendingStore.load()) ?? []).map(\.messageHash), [77],
                "resume all: ...it stays, while a record whose message is back in INBOX goes without a line")
        // A record that should go but cannot be removed is said, not silent.
        let cannotRemove = gmailArchiveResumeAll(store: pendingStore, now: { 5001 + gmailArchivePendingInboxGrace }) { _ in
            try? "not json".write(toFile: pendingPath, atomically: true, encoding: .utf8)   // the file breaks after it was read
            return GmailArchiveEnv(watermark: { 900 }, observe: { gs([610], [610], []) }, delete: { .done },
                                   refile: { _ in .done }, now: { 0 }, sleep: { _ in })
        }
        t.check(cannotRemove.lines.count == 1 && cannotRemove.lines[0].contains("could not be removed"),
                "resume all: a record that is done with but cannot be removed is reported (\(cannotRemove.lines))")
        try? FileManager.default.removeItem(atPath: (pendingPath as NSString).deletingLastPathComponent)

        // MARK: mail_rescue_recovered (end state in the index, not the move call)
        //
        // State arguments are fingerprint-matching ROWIDs per mailbox. Row 500
        // sits in Recovered; the watermark is 600, so a copy created by the
        // move has a ROWID above 600.

        func st(_ recovered: [Int64]?, _ allMail: [Int64]?, _ trash: [Int64]?) -> RescueState {
            RescueState(recovered: recovered, allMail: allMail, trash: trash)
        }
        func rv(_ move: RescueMove, _ state: RescueState) -> RescueStatus {
            rescueVerdict(rowID: 500, watermark: 600, move: move, state: state).status
        }
        t.equal(rv(.moved, st([], [601], [])), .movedLocally,
                "rescue: gone from Recovered, one new All Mail copy, no Trash is OK")
        t.equal(rv(.moved, st([500], [], [])), .stillInRecovered,
                "rescue: move returned but still in Recovered is STILL_IN_RECOVERED")
        t.equal(rv(.moved, st([], [601], [602])), .unknown,
                "rescue: All Mail + Trash copy (the 50747/50748 state) is not OK")
        t.equal(rv(.moved, st([], [], [])), .unknown,
                "rescue: vanished from Recovered but not in All Mail is not OK")
        t.equal(rv(.moved, st([], [], [601])), .unknown,
                "rescue: landed in Trash only is not OK")
        t.equal(rv(.moved, st([500], [601], [])), .unknown,
                "rescue: copies in both Recovered and All Mail is unknown")
        t.equal(rv(.moved, st([], [601, 602], [])), .unknown,
                "rescue: two new All Mail copies is not OK")
        t.equal(rv(.moved, st([], [480], [])), .unknown,
                "rescue: an All Mail copy that predates the run is not proof of the move")
        t.equal(rv(.moved, st([], [480, 601], [])), .unknown,
                "rescue: old + new All Mail copies is not OK")
        t.equal(rv(.moved, st(nil, [601], [])), .unknown, "rescue: failed Recovered lookup is unknown")
        t.equal(rv(.moved, st([], nil, [])), .unknown, "rescue: failed All Mail lookup is unknown")
        t.equal(rv(.moved, st([], [601], nil)), .unknown, "rescue: failed Trash lookup is unknown")
        t.equal(rv(.indeterminate("osascript timed out"), st([], [601], [])), .unknown,
                "rescue: a timed-out move is UNKNOWN even when the index looks done")
        t.equal(rv(.indeterminate("Mail.move raised"), st([500], [], [])), .unknown,
                "rescue: a move that threw is UNKNOWN even when still in Recovered")
        t.equal(rv(.notAttempted("refused"), st([500], [], [])), .stillInRecovered,
                "rescue: refused before moving and unchanged is STILL_IN_RECOVERED")
        t.equal(rv(.notAttempted("already in All Mail"), st([500], [480], [])), .stillInRecovered,
                "rescue: refused because already in All Mail stays STILL_IN_RECOVERED")
        t.equal(rv(.notAttempted("refused"), st([], [601], [])), .unknown,
                "rescue: not attempted can never be OK")
        t.equal(rv(.notAttempted("refused"), st(nil, nil, nil)), .unknown,
                "rescue: not attempted with unreadable state is unknown")

        // Pre-check: only the sole fingerprint match in Recovered, nothing in
        // All Mail or Trash yet, with a watermark and a Date.
        func rp(_ state: RescueState, ds: Int64? = 1_795_000_000, wm: Int64? = 600,
                header: String? = "m77@example.com", expected: String? = nil) -> Bool {
            rescuePrecheck(rowID: 500, header: header, expectedMessageID: expected,
                           dateSent: ds, watermark: wm, state: state) == nil
        }
        t.check(rp(st([500], [], [])), "rescue precheck: sole Recovered copy proceeds")
        t.check(!rp(st([500], [480], [])), "rescue precheck: already in All Mail is not moved (no duplicate)")
        t.check(!rp(st([500], [], [480])), "rescue precheck: a Trash copy already present refuses")
        t.check(!rp(st([500, 501], [], [])), "rescue precheck: two Recovered fingerprint matches refuse")
        t.check(!rp(st([501], [], [])), "rescue precheck: row without its own fingerprint refuses")
        t.check(!rp(st([500], nil, [])), "rescue precheck: failed lookup refuses")
        t.check(!rp(st([500], [], []), ds: nil), "rescue precheck: no Date refuses")
        t.check(!rp(st([500], [], []), wm: nil), "rescue precheck: no watermark refuses")
        // Same eligibility in the dry run and apply: a row with no Message-ID
        // is never eligible (Mail.app could not find it by Message-ID).
        t.check(!rp(st([500], [], []), header: nil), "rescue precheck: no Message-ID is not eligible")
        t.check(!rp(st([500], [], []), header: "<>"), "rescue precheck: an empty Message-ID is not eligible")
        // apply: the id must still carry the Message-ID the dry run showed.
        t.check(rp(st([500], [], []), expected: "m77@example.com"), "rescue precheck: matching message_id proceeds")
        t.check(rp(st([500], [], []), expected: "<m77@example.com>"), "rescue precheck: message_id may keep its angle brackets")
        t.check(!rp(st([500], [], []), expected: "other@example.com"),
                "rescue precheck: an id that now belongs to another message is not moved")
        t.check(rescuePrecheck(rowID: 500, header: "m77@example.com", expectedMessageID: "other@example.com",
                               dateSent: 1_795_000_000, watermark: 600, state: st([500], [], []))?
                    .contains("no longer refers to that message") == true,
                "rescue precheck: a stale id says to run the dry run again")

        // Script reply parsing: only a clean MOVED is a completed move.
        t.equal(rescueMove(fromScriptOutput: "MOVED"), .moved, "rescue reply: MOVED")
        t.equal(rescueMove(fromScriptOutput: "SKIP\tnone"), .notAttempted("none"), "rescue reply: SKIP is not attempted")
        t.check(rescueMove(fromScriptOutput: "ERRMOVE\t-1728") != .moved, "rescue reply: ERRMOVE is not a move")
        t.check(rescueMove(fromScriptOutput: "") != .moved, "rescue reply: empty is not a move")
        t.check(rescueMove(fromScriptOutput: "MOVED?") != .moved, "rescue reply: garbage is not a move")

        // Swift fingerprint twin agrees with the JS one on the same vectors.
        let fpVectors: [([(id: Int64, ds: Int64?)], Int64?)] = [
            ([(1, 1000), (2, 5000)], 1000), ([(1, 1001)], 1000), ([(1, 1002)], 1000),
            ([(1, 1000), (2, nil)], 1000), ([(1, 1000)], -1), ([(1, 1000)], nil), ([], 1000)
        ]
        for (index, vector) in fpVectors.enumerated() {
            let swiftResult = mailFingerprintFilter(vector.0, ds: vector.1)
            let swiftJSON = swiftResult.map { "[" + $0.map(String.init).joined(separator: ",") + "]" } ?? "null"
            let candsJS = "[" + vector.0.map { "{id: \($0.id), ds: \($0.ds.map(String.init) ?? "null")}" }
                .joined(separator: ",") + "]"
            t.equal(swiftJSON, evalJS("fingerprintFilter(\(candsJS), \(vector.1.map(String.init) ?? "null"))"),
                    "fingerprint: Swift and JS agree on vector \(index)")
        }

        // Stability: after a completed move, OK needs the same OK state on the
        // last two observations, at least rescueStableGap seconds apart.
        let okState = st([], [601], [])
        func sv(_ obs: [(TimeInterval, RescueState)], _ move: RescueMove = .moved) -> RescueStatus {
            rescueStableVerdict(rowID: 500, watermark: 600, move: move,
                                observations: obs.map { (at: $0.0, state: $0.1) }).status
        }
        t.equal(sv([(0, okState), (5, okState)]), .movedLocally, "stable: same OK state twice 5s apart is OK")
        t.equal(sv([(0, okState)]), .unknown, "stable: OK seen once is not confirmed")
        t.equal(sv([(0, okState), (5, st([], [601], [602]))]), .unknown,
                "stable: matched once then changed (Trash copy appeared) is not OK")
        t.equal(sv([(0, okState), (5, st([500], [], []))]), .unknown,
                "stable: matched once then back in Recovered is not OK")
        t.equal(sv([(0, okState), (5, st([], [602], []))]), .unknown,
                "stable: OK twice but a different All Mail copy each time is not OK")
        t.equal(sv([(0, okState), (4.9, okState)]), .unknown, "stable: two OK looks under 5s apart is not OK")
        t.equal(sv([(0, okState), (5, okState), (10, st([], [], []))]), .unknown,
                "stable: confirmed OK that later changes is judged on the latest pair")
        t.equal(sv([(0, st([], [601], [602])), (5, okState), (10, okState)]), .movedLocally,
                "stable: a transient All Mail + Trash state that settles to OK is OK")
        t.equal(sv([(0, st([500], [], [])), (5, st([500], [], []))]), .stillInRecovered,
                "stable: still in Recovered on two looks is STILL_IN_RECOVERED")
        t.equal(sv([(0, st([500], [], [])), (5, okState)]), .unknown,
                "stable: just changed to OK on the last look is not confirmed")
        t.equal(sv([]), .unknown, "stable: no observation is unknown")
        t.equal(sv([(0, okState), (5, okState)], .indeterminate("timed out")), .unknown,
                "stable: a timed-out move stays UNKNOWN however stable the index is")
        t.equal(sv([(0, st([500], [], []))], .notAttempted("refused")), .stillInRecovered,
                "stable: a refused move needs one look only")

        // Requests: apply takes exactly one explicit id and nothing else;
        // nonsense limits are refused, not adjusted.
        func req(apply: Bool, id: Int64? = nil, mid: String? = "m77@example.com", since: String? = nil,
                 subject: String? = nil, limit: Int? = nil) -> RescueRequest? {
            try? rescueRequest(apply: apply, id: id, messageID: mid, since: since, subject: subject, limit: limit)
        }
        t.equal(req(apply: true, id: 500), .apply(id: 500, messageID: "m77@example.com"),
                "request: apply with an id and message_id moves just that id")
        t.equal(req(apply: true, id: 500, mid: nil), nil, "request: apply without message_id is rejected")
        t.equal(req(apply: true, id: 500, mid: " <> "), nil, "request: apply with an empty message_id is rejected")
        t.equal(req(apply: true), nil, "request: apply without an id is rejected")
        t.throwsError(matching: { $0.contains("explicit \"id\"") && $0.contains("nothing was moved") },
                      "request: apply without an id says why") {
            _ = try rescueRequest(apply: true, id: nil, messageID: "m77@example.com", since: nil, subject: nil, limit: nil)
        }
        t.equal(req(apply: true, id: 500, limit: 5), nil, "request: apply refuses a limit (no batches)")
        t.equal(req(apply: true, id: 500, since: "2026-11-01"), nil, "request: apply refuses since")
        t.equal(req(apply: true, id: 500, subject: "x"), nil, "request: apply refuses subject")
        t.equal(req(apply: false), .list(id: nil, since: nil, subject: nil, limit: 50), "request: dry run lists 50 by default")
        t.equal(req(apply: false, since: "2026-11-01", subject: "x", limit: 3),
                .list(id: nil, since: "2026-11-01", subject: "x", limit: 3), "request: dry run keeps its filters")
        t.equal(req(apply: false, limit: 0), nil, "request: limit 0 is refused, not turned into 1")
        t.equal(req(apply: false, limit: -2), nil, "request: negative limit is refused")

        // MCP integer arguments: exact integers only, never truncated.
        func intArg(_ json: String) -> String {
            let parsed = (try? JSONSerialization.jsonObject(with: Data("{\"id\": \(json)}".utf8))) as? [String: Any]
            do { return (try strictInt64Argument(parsed?["id"], name: "id")).map(String.init) ?? "absent" }
            catch { return "error" }
        }
        t.equal(intArg("50442"), "50442", "int arg: an integer passes through")
        t.equal(intArg("500.9"), "error", "int arg: 500.9 is rejected, not truncated to 500")
        t.equal(intArg("-0.5"), "error", "int arg: a fraction is rejected")
        t.equal(intArg("\"500\""), "error", "int arg: a string is rejected")
        t.equal(intArg("true"), "error", "int arg: a boolean is rejected")
        t.equal(intArg("1e30"), "error", "int arg: out of Int64 range is rejected")
        t.equal(intArg("9223372036854775808"), "error", "int arg: Int64.max + 1 is rejected")
        t.equal(intArg("9223372036854775807"), "9223372036854775807", "int arg: Int64.max passes")
        t.equal(intArg("null"), "absent", "int arg: null is absent")
        t.equal((try? strictInt64Argument(nil, name: "id")).map { $0.map(String.init) ?? "absent" }, "absent",
                "int arg: missing is absent")

        // ...and the MCP dispatch really uses it (dry run only: even a
        // regression here could at most list, never move).
        func dispatch(_ args: [String: Any]) -> (isError: Bool, text: String) {
            var reply: [String: Any] = [:]
            let done = DispatchSemaphore(value: 0)
            Task {
                reply = await MCPServer().callTool(params: ["name": "mail_rescue_recovered", "arguments": args])
                done.signal()
            }
            done.wait()
            let text = ((reply["content"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
            return ((reply["isError"] as? Bool) ?? false, text)
        }
        let fractional = dispatch(["id": NSNumber(value: 500.9), "apply": false])
        t.check(fractional.isError && fractional.text.contains("exact integer"),
                "mcp: id 500.9 is rejected by mail_rescue_recovered, not truncated")
        let stringID = dispatch(["id": "500", "apply": false])
        t.check(stringID.isError && stringID.text.contains("must be an integer"),
                "mcp: a string id is rejected by mail_rescue_recovered")

        // Local-only claim: the status name and message say so.
        t.equal(RescueStatus.movedLocally.rawValue, "MOVED_LOCALLY", "status: success is named MOVED_LOCALLY")
        t.check(rescueVerdict(rowID: 500, watermark: 600, move: .moved, state: okState).message
                    .contains("does not mean the Gmail server has synced"),
                "status: MOVED_LOCALLY says it is not proof of server sync")

        // One observation = one statement over all three mailboxes, on a
        // fixture index (Recovered=23, All Mail=15, Trash=21, INBOX=16).
        let fixture = NSTemporaryDirectory() + "mac-kit-selftest-\(getpid()).sqlite"
        try? FileManager.default.removeItem(atPath: fixture)
        var writer: OpaquePointer?
        if sqlite3_open(fixture, &writer) == SQLITE_OK {
            sqlite3_exec(writer, """
                CREATE TABLE messages (ROWID INTEGER PRIMARY KEY, message_id INTEGER, mailbox INTEGER,
                                       date_sent INTEGER, deleted INTEGER, subject INTEGER,
                                       sender INTEGER, date_received INTEGER);
                CREATE TABLE subjects (ROWID INTEGER PRIMARY KEY, subject TEXT);
                CREATE TABLE addresses (ROWID INTEGER PRIMARY KEY, address TEXT, comment TEXT);
                CREATE TABLE message_global_data (message_id INTEGER, message_id_header TEXT);
                INSERT INTO subjects VALUES (1, 'Cruise deals');
                INSERT INTO addresses VALUES (1, 'a@example.com', 'A');
                INSERT INTO message_global_data VALUES (77, '<m77@example.com>');
                INSERT INTO message_global_data VALUES (99, '<m99@example.com>');
                INSERT INTO messages VALUES (500, 77, 23, 1000, 0, 1, 1, 2000);
                INSERT INTO messages VALUES (510, 99, 23, 3000, 0, 1, 1, 4000);
                INSERT INTO messages VALUES (601, 77, 15, 1001, 0, 1, 1, 2000);
                INSERT INTO messages VALUES (602, 77, 15, 1000, 1, 1, 1, 2000);
                INSERT INTO messages VALUES (603, 77, 21, 5000, 0, 1, 1, 2000);
                INSERT INTO messages VALUES (604, 77, 16, 1000, 0, 1, 1, 2000);
                INSERT INTO messages VALUES (605, 88, 15, 1000, 0, 1, 1, 2000);
                """, nil, nil, nil)
        }
        sqlite3_close(writer)
        let fixtureBoxes = MailStore.RescueBoxes(recovered: 23, allMail: 15, trash: 21,
                                                 accountUUID: "X", allMailPath: rescueAllMailPath)
        if let fixtureDB = try? ReadOnlyDB(path: fixture) {
            let before = fixtureDB.queryCount
            let observed = rescueObserve(db: fixtureDB, boxes: fixtureBoxes, messageHash: 77, dateSent: 1000)
            t.equal(fixtureDB.queryCount - before, 1, "snapshot: one observation runs exactly one statement")
            t.equal(observed, st([500], [601], []),
                    "snapshot: rows split per mailbox (deleted All Mail copy, other Date, INBOX and other Message-IDs ignored)")
            // apply's lookup: only the named row, only from Recovered.
            let named = (try? rescueRecoveredRows(db: fixtureDB, box: 23, id: 500, limit: 1)) ?? []
            t.equal(named.map { $0.id }, [500], "apply lookup: returns only the named Recovered row")
            t.equal(named.first?.header, "m77@example.com", "apply lookup: carries its Message-ID")
            t.equal(((try? rescueRecoveredRows(db: fixtureDB, box: 23, id: 601, limit: 1)) ?? []).count, 0,
                    "apply lookup: an id outside Recovered is not found")
            t.equal(((try? rescueRecoveredRows(db: fixtureDB, box: 23, limit: 50)) ?? []).map { $0.id }, [510, 500],
                    "dry run lookup: lists every Recovered row, newest first")
        } else {
            t.check(false, "snapshot: fixture index could not be opened")
        }
        try? FileManager.default.removeItem(atPath: fixture)
        t.check(rescueObserveSQL.contains("mailbox IN (?, ?, ?)"), "snapshot: the observation SQL covers all three mailboxes")
        t.equal(rescuePartition([(id: 500, mailbox: 23, ds: nil, deleted: false)], boxes: fixtureBoxes, dateSent: 1000),
                st(nil, [], []), "partition: an unreadable Date fails only that mailbox closed")
        t.equal(rescuePartition([(id: 503, mailbox: 21, ds: 1000, deleted: true)], boxes: fixtureBoxes, dateSent: 1000),
                st([], [], [503]), "partition: a deleted Trash copy still counts")

        // Identity: the index-side path that the script is asked to match.
        t.equal(MailStore.mailboxPath(fromURL: "imap://A4273468-266C-4001-B575-AE2F5FFF0D66/%5BGmail%5D/All%20Mail"),
                "[Gmail]/All Mail", "mailbox path: full decoded path from the index URL")
        t.equal(MailStore.mailboxPath(fromURL: "imap://A4273468-266C-4001-B575-AE2F5FFF0D66/INBOX"), "INBOX",
                "mailbox path: top-level mailbox")

        // JXA pick inside Recovered.
        js.evaluateScript(rescuePickJS)
        t.equal(evalJS("rescuePick([{id: 500, ds: 1000}], 1000, 500)"), "\"ok\"", "rescue pick: sole match is the row")
        t.equal(evalJS("rescuePick([{id: 501, ds: 1000}], 1000, 500)"), "\"mismatch\"", "rescue pick: other row refuses")
        t.equal(evalJS("rescuePick([{id: 500, ds: 1000}, {id: 501, ds: 1000}], 1000, 500)"), "\"ambiguous\"",
                "rescue pick: two matches refuse")
        t.equal(evalJS("rescuePick([{id: 500, ds: 9000}], 1000, 500)"), "\"none\"", "rescue pick: wrong Date refuses")
        t.equal(evalJS("rescuePick([{id: 500, ds: null}], 1000, 500)"), "\"unknown\"", "rescue pick: unreadable Date refuses")

        let rescueScript = mailRescueScript(jobJSON: "{}")
        let rescueParser = JSContext()!
        rescueParser.evaluateScript("var parsed = typeof (function () {\n" + rescueScript + "\n; return run; })")
        t.check(rescueParser.exception == nil,
                "mail_rescue_recovered script parses (\(rescueParser.exception?.toString() ?? "ok"))")
        t.check(rescueScript.contains("function rescuePick(") && rescueScript.contains("function fingerprintFilter("),
                "mail_rescue_recovered script embeds the tested pick")
        t.check(!rescueScript.contains("Mail.delete") && !rescueScript.contains(".delete("),
                "mail_rescue_recovered script never deletes")
        t.check(rescueScript.contains("Mail.accounts.whose({id: job.accountId})")
                    && rescueScript.contains("path === job.allMailPath")
                    && !rescueScript.contains("job.account)") && !rescueScript.contains("=== 'All Mail'"),
                "mail_rescue_recovered script pins account by id and All Mail by full path, not by name")

        // MARK: MCP tool descriptions
        //
        // Every description is sent to the model on every session, so they stay
        // short (the long notes live in docs/tools.md) — but the constraints a
        // caller has to act on must stay in them.
        var toolDescriptions: [String: String] = [:]
        for tool in MCPServer.toolDefinitions {
            guard let name = tool["name"] as? String, let description = tool["description"] as? String else {
                t.check(false, "tool definition has a name and a description"); continue
            }
            toolDescriptions[name] = description
            let limit = name == "mail_archive" ? 950 : 550
            t.check(description.count <= limit, "\(name) description is at most \(limit) characters (is \(description.count))")
        }
        let requiredPhrases: [String: [String]] = [
            "mail_archive": ["never deletes", "OK is the only clean success", "HEALED", "UNKNOWN", "before retrying",
                             "rest of the batch is not attempted", "HEALED included", "if a finish is attempted and not clean", "[pending <id>]", "mail_rescue_recovered"],
            "mail_rescue_recovered": ["dry run", "moves nothing", "apply: true", "exactly one", "message_id",
                                      "MOVED_LOCALLY", "STILL_IN_RECOVERED", "UNKNOWN", "Never deletes"],
            "mail_send": ["from_account", "never silently sends from another address", "attachment path aborts"],
            "notes_append": ["expected_revision", "REVISION_MISMATCH", "HAS_ATTACHMENTS", "notes-backups"],
            "notes_edit": ["exactly once", "NO_MATCH", "AMBIGUOUS", "expected_revision", "REVISION_MISMATCH",
                           "HAS_ATTACHMENTS", "notes-backups"],
            "notes_read": ["revision", "expected_revision"],
            "calendar_list": [calendarDataWarning],
            "calendar_events": [calendarDataWarning, "more_matches", "system-generated"],
            "reminder_lists": [calendarDataWarning],
            "reminder_search": [calendarDataWarning, "more_matches"],
            "event_update": ["confirm: true", "only once the owner personally said yes"],
            "event_delete": ["confirm: true", "only once the owner personally said yes"],
            "reminder_delete": ["confirm: true", "only once the owner personally said yes"],
        ]
        for (name, phrases) in requiredPhrases {
            let description = toolDescriptions[name] ?? ""
            for phrase in phrases {
                t.check(description.contains(phrase), "\(name) description keeps \"\(phrase)\"")
            }
        }

        runCalendarSelfTests(t)

        // MARK: map_eta: coordinates, departure times, batch requests, JSON shape

        t.equal(parseLatLon("47.6205, -122.3493")?.longitude, -122.3493, "latlon: with a space")
        t.equal(parseLatLon("47.6205,-122.3493")?.latitude, 47.6205, "latlon: without a space")
        t.check(parseLatLon("100, 200") == nil, "latlon: whole numbers stay text")
        t.check(parseLatLon("91.5, 10.0") == nil, "latlon: latitude out of range")
        t.check(parseLatLon("400 Broad St, Seattle") == nil, "latlon: an address")
        t.check(parseLatLon("47.6, -122.3, 5.0") == nil, "latlon: three numbers")

        let pacific = TimeZone(identifier: "America/Los_Angeles")!
        let nineLocal = try parseDepart("2027-03-13T09:00:00-08:00")
        t.equal(try parseDepart("2027-03-13T17:00:00Z"), nineLocal, "depart: Z and an offset name the same moment")
        t.equal(try parseDepart("2027-03-13 09:00", zone: pacific), nineLocal, "depart: no zone is local time")
        t.equal(try parseDepart("2027-03-13T09:00", zone: pacific), nineLocal, "depart: T without seconds")
        t.equal(isoString(nineLocal, zone: pacific), "2027-03-13T09:00:00-08:00", "depart: written back with its offset")
        t.throwsError(matching: { $0.contains("ISO 8601") }, "depart: nonsense is refused") {
            _ = try parseDepart("tomorrow morning")
        }

        let legs = try parseEtaLegs([["from": "A", "to": "B"],
                                     ["from": "B", "to": "C", "transport": "Walking", "depart": "2027-03-13T09:00:00-08:00"]])
        t.equal(legs, [EtaQuery(from: "A", to: "B"),
                       EtaQuery(from: "B", to: "C", transport: "walking", depart: nineLocal)], "batch: legs read, driving by default")
        t.throwsError(matching: { $0.contains("legs[1]") }, "batch: a leg without an end names its index") {
            _ = try parseEtaLegs([["from": "A", "to": "B"], ["from": "B"]])
        }
        t.throwsError(matching: { $0.contains("non-empty") }, "batch: an empty list is refused") { _ = try parseEtaLegs([]) }
        t.throwsError(matching: { $0.contains("Unknown transport") }, "batch: an unknown transport is refused") {
            _ = try parseEtaLegs([["from": "A", "to": "B", "transport": "boat"]])
        }
        t.throwsError(matching: { $0.contains("At most") }, "batch: too many legs are refused") {
            _ = try parseEtaLegs(Array(repeating: ["from": "A", "to": "B"], count: etaBatchLimit + 1))
        }

        let here = etaPlaceJSON(query: "home", name: "", address: "", coordinate: CLLocationCoordinate2D(latitude: 47.620512, longitude: -122.349304))
        t.equal(etaJSONText(here), "{\"lat\":47.62051,\"lon\":-122.3493,\"query\":\"home\"}", "json: a bare coordinate has no name or address")
        let leg = etaLegJSON(from: here, to: here, transport: "driving", seconds: 2490, meters: 45_544.4,
                             traffic: "predicted", route: "CA-1 S", depart: nineLocal)
        t.equal(leg["minutes"] as? Double, 41.5, "json: minutes to one decimal")
        t.equal(leg["miles"] as? Double, 28.3, "json: miles")
        t.check(etaJSONText(leg).contains("\"miles\":28.3,\"minutes\":41.5,"), "json: numbers are written as they read")
        t.equal(leg["ok"] as? Bool, true, "json: ok")
        t.equal((leg["depart"] as? String).map { try? parseDepart($0) }, nineLocal, "json: departure echoed as the same moment")
        t.equal(try parseDepart("2027-03-13T09:00-08:00"), nineLocal, "depart: a zone without seconds")
        t.equal(try parseDepart(" 2027-03-13 09:00\n", zone: pacific), nineLocal, "depart: surrounding whitespace and newline")
        t.throwsError(matching: { $0.contains("legs[1]") && $0.contains("ISO 8601") }, "batch: a bad departure names its leg") {
            _ = try parseEtaLegs([["from": "A", "to": "B"], ["from": "B", "to": "C", "depart": "tomorrow"]])
        }
        t.throwsError(matching: { $0.contains("legs[0]") && $0.contains("\"depart\" must be text") }, "batch: a departure that is not text is refused") {
            _ = try parseEtaLegs([["from": "A", "to": "B", "depart": 1_800_000_000]])
        }
        t.throwsError(matching: { $0.contains("\"transport\" must be text") }, "batch: a transport that is not text is refused") {
            _ = try parseEtaLegs([["from": "A", "to": "B", "transport": 5]])
        }
        t.equal(try parseEtaLegs([["from": "A", "to": "B", "depart": NSNull(), "transport": NSNull()]]), [EtaQuery(from: "A", to: "B")],
                "batch: null means not given")
        t.equal(etaErrorText(ToolError("No route found")), "No route found", "error text: our own message as is")
        t.check(!etaErrorText(NSError(domain: "MKErrorDomain", code: 2, userInfo: ["dump": "GEOProblemDetail"])).contains("GEOProblemDetail"),
                "error text: a system error is not dumped")

        try t.finish()
    }
}

final class SelfTestRun {
    private var passed = 0
    private var failures: [String] = []

    func check(_ condition: Bool, _ label: String) {
        if condition { passed += 1 } else { failures.append(label) }
    }

    func equal<T: Equatable>(_ actual: T, _ expected: T, _ label: String) {
        if actual == expected {
            passed += 1
        } else {
            failures.append("\(label) — got \(actual), expected \(expected)")
        }
    }

    func throwsError(matching predicate: (String) -> Bool, _ label: String,
                     _ body: () throws -> Void) {
        do {
            try body()
            failures.append("\(label) — expected an error, none thrown")
        } catch {
            if predicate("\(error)") {
                passed += 1
            } else {
                failures.append("\(label) — wrong error: \(error)")
            }
        }
    }

    func finish() throws {
        if failures.isEmpty {
            print("self-test: \(passed) checks passed, 0 failed")
            return
        }
        print("self-test: \(passed) checks passed, \(failures.count) FAILED:")
        for failure in failures { print("  ✗ \(failure)") }
        throw ExitCode.failure
    }
}
