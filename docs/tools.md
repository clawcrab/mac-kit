# mac-kit tools reference

Full notes on every MCP tool: arguments, results, and how the trickier tools work inside. The [README](../README.md#mcp-server) has the one-line summary of each; the MCP tool descriptions themselves are kept short and only say what a caller needs.

## `map_search`

**Arguments:** `query` (required), `near`, `limit` (default 5)

POIs with name, address, coordinates, phone/URL, distance from `near`

Uses MapKit's `MKLocalSearch`.

## `map_geocode`

**Arguments:** `query` OR `lat` + `lon`

Normalized address + coordinates

Uses `CLGeocoder`: pass either `query` (forward) or `lat` + `lon` (reverse).

## `map_eta`

**Arguments:** `from`, `to` (required), `transport` (default driving)

Best route ETA/distance/first steps + alternative routes

Uses `MKDirections`. Transit returns an ETA only, no steps.

## `safari_open`

**Arguments:** `url` (required)

Final URL + title + readyState after load

Requires Safari's "Allow JavaScript from Apple Events" developer setting (see [Safari automation](../README.md#safari-automation)). Waits up to 15s for the page to load; https:// is assumed if the URL has no scheme.

## `safari_snapshot`

**Arguments:** —

Interactive elements with refs: `[e12] link "48 comments" (...)`

## `safari_click`

**Arguments:** `ref` (required)

ok + post-click readyState/title/URL

The click is synthetic (dispatched by JavaScript in the page).

## `safari_fill`

**Arguments:** `ref`, `text` (required)

ok (value set, input/change dispatched)

## `safari_read`

**Arguments:** —

Title + URL + page text (~8000 chars)

## `safari_js`

**Arguments:** `script` (required)

Result of evaluating the script in the page

## `vision_ocr`

**Arguments:** `path` (required), `languages` (default `["zh-Hans","en-US"]`)

Recognized text lines in reading order with confidence

Uses Vision's `VNRecognizeTextRequest` in accurate mode; no network, no permissions needed.

## `mail_unread`

**Arguments:** `account`, `limit` (default 20)

Unread messages, newest first: `[id] date subject / from (account / mailbox)`

## `mail_search`

**Arguments:** `query` (required), `account`, `mailbox`, `since`, `limit` (default 20)

Matching messages in the same shape, with ids for `mail_read`

## `mail_read`

**Arguments:** `id` (required)

Headers (from/to/cc/date/subject/mailbox) + text body (~6000 chars)

## `mail_send`

**Arguments:** `to`, `subject`, `body` (required), `from_account`, `cc`, `bcc`, `attachments[]` (absolute paths, `~` expanded)

Send confirmation (sends immediately via Mail.app). `from_account` is validated against the mounted accounts and resolved to the exact address — Mail's raw `sender` property silently falls back to the default account, this tool errors instead (listing accounts; ambiguous duplicate names error too). Attachment paths are checked on disk before composing; any bad path aborts with nothing sent

## `mail_archive`

**Arguments:** `id` or `ids[]` (from `mail_search`/`mail_unread`)

Takes messages out of the inbox. Standard IMAP (iCloud/custom domains): moves INBOX → Archive. Gmail: removes the INBOX label (a plain move to All Mail is a server-side no-op, so it deletes the INBOX copy then refiles the new Trash copy into All Mail — both real IMAP moves; the message ends up archived in All Mail). Reports the resulting state per id: `OK`, `HEALED` (Gmail, see below), `ERROR`, `AMBIGUOUS` (Mail.app's local index contradicts itself, e.g. copies in both All Mail and Trash) or `UNKNOWN` (the index could not be read, a Mail.app call failed or timed out, or the index did not show a confirmed archive in time). Only `OK` is success.

For Gmail, where the message is gets read from Mail.app's local Envelope Index (read-only, one SQL snapshot per look, Message-ID + Date fingerprint) — never by searching All Mail through Mail.app, which takes ~40s on a large mailbox; Mail.app is only asked to delete the requested row from INBOX and to move the resulting Trash row, each found by id and checked against its Message-ID and Date. Mail.app applies a move locally first and on the server afterwards, so both steps wait for the server's acknowledgement (the row's IMAP UID, `messages.remote_id`): the Trash copy is only refiled once it has one (refiling a local-only Trash row is what lands mail in "Recovered Messages"), and `OK` requires that both calls returned and that the index shows exactly one All Mail copy created by this run that has one, nothing in INBOX or Trash and no new copy in "Recovered Messages", unchanged for 2s.

The UID alone is not enough before the refile: Mail.app issues it on its Trash IMAP session, and Gmail silently ignores a `UID COPY` for a message that session has not been told about yet (it often pushes nothing to an idle session for minutes). So mail_archive asks Mail.app to synchronize the account after the Trash copy appears, waits until Trash has been re-selected (the Trash mailbox's `alleged_change_identifier` changed; about 3s), and then **copies** (`duplicate`) the Trash row into All Mail instead of moving it: on Gmail that un-trashes the message, and a COPY Gmail ignores deletes nothing (a move would be followed by an EXPUNGE that can delete the message from Gmail — which happened on 2026-11-28 and 2026-12-01). A COPY that gets no UID back was ignored; the run synchronizes and copies once more, and an archive that only worked on the second COPY is reported as `HEALED` (never `OK`), naming the local-only row the ignored COPY left (Mail.app moves it into "Recovered Messages"; it is not a server copy). Nothing is ever uploaded from "Recovered Messages": a message missing from the local index is not missing from Gmail. A UID only counts as the server's acknowledgement when it is a real IMAP UID: Mail.app stores Gmail's "UID 0" as 4294967295. A healthy archive takes about 12s per message.

Between the delete and the COPY the message is in Gmail's Trash, which Gmail empties after 30 days, so an archive must not be abandoned there. The run waits up to 150s for the server-acknowledged Trash row (on 2026-12-05 Gmail answered the delete's `UID COPY … Trash` with `NO System Error (Failure)` after 59s, moved the message anyway, and the acknowledged row appeared 87s after the delete; a local-only row next to an acknowledged one is waited out). And every Gmail archive is written to `~/.mac-kit/mail-archive-pending.json` **before** its delete and removed only once the archive is confirmed (or the delete was refused without changing anything): whatever cuts a run short — the window, a killed call — leaves the record, and each `mail_archive` call starts by going through the records. A recorded message that is now in Trash only, as one server-acknowledged row newer than the record, is copied into All Mail and confirmed like any archive (`[pending <id>] HEALED`); one that is already archived loses its record, and so does one that is in INBOX (Gmail never moved it) once the record is an hour old (a hung delete can still land before that); anything else is left untouched and listed as `PENDING`. A finish that issues its COPY and cannot be confirmed is counted (three attempts per record), reported, and keeps that call's own ids from being attempted. Only recorded fingerprints are ever copied out of Trash, and once a run has seen its acknowledged Trash row the record carries that row's Trash UID and only that UID is ever copied — a message whose archive completed and that the user deleted later has a new Trash UID, which ends the record instead of bringing the message back. A record that still cannot be finished after 60 days is dropped, unless the index still shows a Trash row for it. While a record exists, a second archive of the same message is refused before it deletes anything (the first delete may still land). A resume never issues a COPY within 10 minutes of the last one for that record (a timed-out Mail.app call can still be carried out).

Only one `mail_archive` call runs at a time on the machine (`~/.mac-kit/mail-archive.lock`), and the records file is changed under its own lock. A records file that cannot be read is never overwritten: it is reported, and Gmail archives are refused until it is fixed or removed.

A message that ends up only in "Recovered Messages" is an `ERROR`: check Gmail first, then use `mail_rescue_recovered` if it really is gone. Once a message has been taken out of INBOX without ending in a clean, confirmed archive (anything but `OK`), the rest of a batch is not attempted (Gmail messages run first, so that includes the batch's standard IMAP messages). A message with no Date in the index is refused. Reversible — never deletes

### Result lines

One line per requested id, `[id] STATUS — explanation`, under a header such as `Archived 1 of 1 message(s):`. The explanation is short for `OK`; the other statuses say what was seen and what to check.

| Status | Meaning | What to do |
| --- | --- | --- |
| `OK` | Archived and confirmed (Gmail: the local index shows exactly one server-acknowledged All Mail copy, nothing in INBOX or Trash). The only clean success. | Nothing. |
| `HEALED` | Gmail only: Gmail ignored the first copy out of Trash and the second worked; the message is in All Mail. The line names the local-only row the ignored copy left (not a server copy). | Nothing for this message; the rest of the batch is not attempted (Mail.app's Trash session is lagging). |
| `ERROR` | Refused before anything was changed (e.g. not in INBOX — it may already be archived; no Message-ID yet), or the archive went wrong: ended up only in "Recovered Messages", left in Trash, or gone from every mailbox in the local index (state unknown). | Read the line and check Gmail. For Recovered Messages: check Gmail first, then `mail_rescue_recovered`. |
| `AMBIGUOUS` | Mail.app's local index contradicts itself. | Check in Gmail before retrying. |
| `UNKNOWN` | State could not be determined, or the message was refused or not attempted (an earlier message in the batch left INBOX without `OK`, or an earlier unfinished archive could not be finished cleanly). "Nothing was changed" in the line means it was never touched. | Check in Gmail / `mail_search` for an All Mail copy before retrying. |

Lines for earlier unfinished Gmail archives come first, under their own heading, as `[pending <original id>] STATUS`: `HEALED` (finished now, in All Mail), `PENDING` (not finished, nothing touched: either left for a later call — not in a state that can be finished yet, or not looked at because an earlier record did not finish cleanly — or, after three attempts, no longer retried: the line says to move it out of Gmail's Trash by hand), `DROPPED` (the record was given up because it outlived Gmail's Trash retention), `UNKNOWN`/`ERROR`/`AMBIGUOUS` after "tried to finish" (a finish was attempted and not confirmed), or `UNKNOWN` when a record or the records file could not be looked at. This call's own ids are not attempted after a finish that was attempted and not confirmed, or one that only worked on a second COPY (`HEALED`); a `PENDING` line or a record that could not be looked at does not stop them.

## `mail_rescue_recovered`

**Arguments:** dry run: optional `since`, `subject`, `limit` (default 50), `id`; apply: `apply: true` + `id` + `message_id` only

Lists what Mail.app dumped into the local "Recovered Messages (Google)" mailbox (e.g. after a timed-out `mail_archive`) with each message's id, Message-ID and whether it is eligible to move (and why not). With `apply: true` it moves **exactly one** message, the one named by `id`, back to `[Gmail]/All Mail` — only if that row still carries the `message_id` the dry run printed (otherwise: "id no longer refers to that message, run the dry run again"); `apply` without both is rejected, and a non-integer `id` is an error, never truncated. Dry run by default. Never deletes, never touches INBOX, Trash or any other message; a message already in All Mail or with a Trash copy is not eligible.

The Mail.app account is matched by id and All Mail by full path `[Gmail]/All Mail`, the same identities the index check uses.

Judged from the local Envelope Index afterwards by Message-ID + Date, one SQL snapshot per look: `MOVED_LOCALLY` (gone from Recovered, exactly one new All Mail copy, nothing in Trash — the same state on two looks at least 5s apart; **the local index shows it in All Mail; this does not mean the Gmail server has synced it**), `STILL_IN_RECOVERED` (with the reason), or `UNKNOWN` (anything else, including a timed-out move or a state that did not settle within 30s)

## `notes_list`

**Arguments:** `query`, `limit` (default 20)

Note metadata only (never bodies): name, folder (null for shared notes), modified, hasAttachments, id. Newest first

## `notes_read`

**Arguments:** `name` or `id`

HTML body + plaintext + hasAttachments + `revision` (SHA-256 of body). Errors listing candidate ids if several notes share the name

## `notes_append`

**Arguments:** `name`/`id`, `content`, `expected_revision` (required)

Appends to the end of the note under the CAS/attachment/backup rails; returns the new revision

Plain text is entity-escaped and wrapped in `<div>`s; an HTML fragment is inserted as is. Errors: `REVISION_MISMATCH` (the note changed since the `notes_read` that gave `expected_revision`; nothing written — re-read and retry), `HAS_ATTACHMENTS` (a body write would destroy them; there is no force flag). The previous body is backed up to `~/.mac-kit/notes-backups/` before writing. No delete verb exists; to change existing text use `notes_edit`.

## `notes_edit`

**Arguments:** `name`/`id`, `old_string`, `new_string`, `expected_revision` (required)

Exact-string edit of the body HTML; `old_string` must occur exactly once (`NO_MATCH`/`AMBIGUOUS` otherwise). Same rails as append; returns the new revision

`old_string` is matched against the raw HTML body, tags included — `notes_read` first and copy exact HTML context. `new_string` is inserted verbatim. Zero matches → `NO_MATCH`; several → `AMBIGUOUS`; nothing is written in either case. Same rails as `notes_append` (`REVISION_MISMATCH`, `HAS_ATTACHMENTS`, backup).

## `notes_create`

**Arguments:** `title`, `content` (required), `folder` (default "Notes")

Creates a new note (never touches existing ones); returns name, id, revision
