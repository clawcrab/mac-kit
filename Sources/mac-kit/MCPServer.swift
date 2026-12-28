import Foundation

/// Minimal MCP server over stdio: newline-delimited JSON-RPC 2.0.
/// Implements initialize, ping, tools/list, tools/call.
struct MCPServer {
    static let serverName = "mac-kit"
    static let serverVersion = "0.1.0"
    static let protocolVersion = "2024-11-05"

    static let toolDefinitions: [[String: Any]] = [
        [
            "name": "map_search",
            "description": "Natural-language point-of-interest search via Apple Maps (MKLocalSearch). Returns names, addresses, coordinates, phone/URL when available.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "query": [
                        "type": "string",
                        "description": "Natural-language search, e.g. \"coffee\" or \"sushi restaurants\""
                    ],
                    "near": [
                        "type": "string",
                        "description": "Optional place/address to bias results toward, e.g. \"Union Square San Francisco\""
                    ],
                    "limit": [
                        "type": "integer",
                        "description": "Max results (default 5)"
                    ]
                ],
                "required": ["query"]
            ]
        ],
        [
            "name": "map_geocode",
            "description": "Forward geocoding (address string -> coordinates) or reverse geocoding (lat/lon -> address) via CLGeocoder. Provide either query, or lat and lon.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "query": [
                        "type": "string",
                        "description": "Address or place string to forward-geocode"
                    ],
                    "lat": ["type": "number", "description": "Latitude for reverse geocoding"],
                    "lon": ["type": "number", "description": "Longitude for reverse geocoding"]
                ]
            ]
        ],
        [
            "name": "map_eta",
            "description": "Travel time and route between two places via Apple Maps. Driving ETA includes current traffic, or predicted traffic with depart. Returns the best route plus alternatives; format=json or legs (several at once) return JSON.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "from": ["type": "string", "description": "Origin: address, place name, or \"lat,lon\""],
                    "to": ["type": "string", "description": "Destination: address, place name, or \"lat,lon\""],
                    "transport": [
                        "type": "string",
                        "enum": ["driving", "walking", "transit"],
                        "description": "Transport mode (default driving). Transit returns ETA only, no steps."
                    ],
                    "depart": ["type": "string", "description": "Departure time, ISO 8601 (2027-03-14T09:00:00-07:00, or 2027-03-14 09:00 local). Default now."],
                    "format": ["type": "string", "enum": ["text", "json"], "description": "json: minutes, miles, both ends with coordinates (default text)"],
                    "legs": [
                        "type": "array",
                        "description": "Several legs in one call, instead of from/to: [{from, to, transport?, depart?}]. Answers JSON, one entry per leg, each ok or with its error.",
                        "items": ["type": "object"]
                    ]
                ]
            ]
        ],
        [
            "name": "safari_open",
            "description": "Open a URL in Safari (reuses the front window) and wait up to 15s for it to load. Returns final URL, title and readyState. Needs Safari's \"Allow JavaScript from Apple Events\" setting.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "url": [
                        "type": "string",
                        "description": "URL to open; https:// is assumed if no scheme is given"
                    ]
                ],
                "required": ["url"]
            ]
        ],
        [
            "name": "safari_snapshot",
            "description": "List the interactive elements of Safari's front page, one `[ref] role \"name\" (extra)` line each, max 150. Refs (e0, e1, ...) are for safari_click/safari_fill and stay valid until the next snapshot.",
            "inputSchema": [
                "type": "object",
                "properties": [String: Any]()
            ]
        ],
        [
            "name": "safari_click",
            "description": "Click an element by snapshot ref. Returns ok plus readyState/title/URL afterwards; re-run safari_snapshot if the page navigated.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "ref": [
                        "type": "string",
                        "description": "Element ref from the latest safari_snapshot, e.g. \"e12\""
                    ]
                ],
                "required": ["ref"]
            ]
        ],
        [
            "name": "safari_fill",
            "description": "Fill an input, textarea or contenteditable by snapshot ref (fires input/change events; does not submit).",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "ref": [
                        "type": "string",
                        "description": "Element ref from the latest safari_snapshot, e.g. \"e3\""
                    ],
                    "text": [
                        "type": "string",
                        "description": "Text to fill in"
                    ]
                ],
                "required": ["ref", "text"]
            ]
        ],
        [
            "name": "safari_read",
            "description": "Read Safari's front page as text: title, URL, and body innerText (truncated to ~8000 chars).",
            "inputSchema": [
                "type": "object",
                "properties": [String: Any]()
            ]
        ],
        [
            "name": "safari_js",
            "description": "Run raw JavaScript in Safari's front page and return the result as a string. Escape hatch for anything the other safari_* tools don't cover.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "script": [
                        "type": "string",
                        "description": "JavaScript source to evaluate in the page"
                    ]
                ],
                "required": ["script"]
            ]
        ],
        [
            "name": "vision_ocr",
            "description": "OCR a local image (PNG/JPEG/HEIC/TIFF) with Apple's on-device Vision. Returns text lines in reading order with per-line confidence. Offline, no permissions needed.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "path": [
                        "type": "string",
                        "description": "Path to the image file (~ is expanded)"
                    ],
                    "languages": [
                        "type": "array",
                        "items": ["type": "string"],
                        "description": "Recognition language hints, e.g. [\"zh-Hans\", \"en-US\"] (the default)"
                    ]
                ],
                "required": ["path"]
            ]
        ],
        [
            "name": "mail_unread",
            "description": "List unread messages from Mail.app's local index, newest first, all accounts or one. Skips Junk/Trash/Spam; for Gmail only messages still in INBOX. Each line starts with [id] for mail_read.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "account": [
                        "type": "string",
                        "description": "Optional account filter: account name (e.g. \"Google\", \"iCloud\") or an email address on the account"
                    ],
                    "limit": ["type": "integer", "description": "Max results (default 20)"]
                ]
            ]
        ],
        [
            "name": "mail_search",
            "description": "Search Mail.app's local index by subject or sender name/address (case-insensitive substring), newest first. Lines show date, from, subject, account/mailbox and [id] for mail_read.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "query": [
                        "type": "string",
                        "description": "Text matched against subject and sender name/address"
                    ],
                    "account": [
                        "type": "string",
                        "description": "Optional account filter (name or address)"
                    ],
                    "mailbox": [
                        "type": "string",
                        "description": "Optional mailbox name filter, e.g. \"INBOX\" or \"Archive\" (matches Gmail labels too)"
                    ],
                    "since": [
                        "type": "string",
                        "description": "Optional ISO date; only messages received on/after it, e.g. \"2026-06-01\""
                    ],
                    "limit": ["type": "integer", "description": "Max results (default 20)"]
                ],
                "required": ["query"]
            ]
        ],
        [
            "name": "mail_read",
            "description": "Read one message by id: headers (from/to/cc/date/subject/mailbox) plus text body, truncated to ~6000 chars. If Mail.app hasn't downloaded the body yet, returns metadata with a note.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "id": ["type": "integer", "description": "Message id from mail_search or mail_unread"]
                ],
                "required": ["id"]
            ]
        ],
        [
            "name": "mail_send",
            "description": "Send an email through Mail.app immediately (no draft). from_account picks the sending account by name or address; without it Mail's default account is used. A from_account that matches no account, or a name shared by several accounts, is an error listing the accounts: it never silently sends from another address. Any missing attachment path aborts the send. Needs Automation permission for Mail.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "to": ["type": "string", "description": "Recipient address(es), comma-separated"],
                    "subject": ["type": "string", "description": "Subject line"],
                    "body": ["type": "string", "description": "Plain-text body"],
                    "from_account": [
                        "type": "string",
                        "description": "Optional sending account: name (e.g. \"Google\") or an address on it. No match: error listing accounts. Several accounts with that name: error, pass an address. Never falls back silently."
                    ],
                    "cc": ["type": "string", "description": "Cc address(es), comma-separated"],
                    "bcc": ["type": "string", "description": "Bcc address(es), comma-separated"],
                    "attachments": [
                        "type": "array",
                        "items": ["type": "string"],
                        "description": "Optional absolute file paths to attach (~ is expanded). Any missing path aborts the send, listing it."
                    ]
                ],
                "required": ["to", "subject", "body"]
            ]
        ],
        [
            "name": "notes_list",
            "description": "List Apple Notes metadata, never bodies: name, folder (null for shared notes), modification date, hasAttachments, id (for notes_read). Optional case-insensitive name filter; newest first.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "query": [
                        "type": "string",
                        "description": "Optional case-insensitive substring matched against note names"
                    ],
                    "limit": ["type": "integer", "description": "Max results (default 20)"]
                ]
            ]
        ],
        [
            "name": "notes_read",
            "description": "Read one note by exact name or id. Returns the HTML body, a plaintext rendering, hasAttachments and revision (pass it as expected_revision to notes_append/notes_edit). Several notes with that name: errors listing their ids; pass id. Read-only.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "name": ["type": "string", "description": "Exact note name"],
                    "id": ["type": "string", "description": "Note id from notes_list (disambiguates duplicate names)"]
                ]
            ]
        ],
        [
            "name": "notes_append",
            "description": "Append content (HTML fragment, or plain text which is escaped) to the end of an existing note. expected_revision from a fresh notes_read is required: if the note changed, nothing is written (REVISION_MISMATCH: re-read and retry). Notes with attachments are refused (HAS_ATTACHMENTS, no override). The old body is backed up to ~/.mac-kit/notes-backups/. Returns the new revision. To change existing text use notes_edit.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "name": ["type": "string", "description": "Exact note name (or pass \"id\")"],
                    "id": ["type": "string", "description": "Note id from notes_list/notes_read"],
                    "content": [
                        "type": "string",
                        "description": "HTML fragment or plain text to append"
                    ],
                    "expected_revision": [
                        "type": "string",
                        "description": "Revision hash from a fresh notes_read of this note (64-char hex)"
                    ]
                ],
                "required": ["content", "expected_revision"]
            ]
        ],
        [
            "name": "notes_edit",
            "description": "Replace old_string with new_string in a note's raw HTML body (tags included: copy it from notes_read). old_string must occur exactly once, else NO_MATCH or AMBIGUOUS (add context) and nothing is written. expected_revision from a fresh notes_read is required (REVISION_MISMATCH: re-read and retry). Notes with attachments are refused (HAS_ATTACHMENTS, no override). The old body is backed up to ~/.mac-kit/notes-backups/. Returns the new revision.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "name": ["type": "string", "description": "Exact note name (or pass \"id\")"],
                    "id": ["type": "string", "description": "Note id from notes_list/notes_read"],
                    "old_string": [
                        "type": "string",
                        "description": "Exact substring of the current body HTML to replace — must occur exactly once"
                    ],
                    "new_string": [
                        "type": "string",
                        "description": "Replacement HTML/text (raw — inserted verbatim into the body HTML)"
                    ],
                    "expected_revision": [
                        "type": "string",
                        "description": "Revision hash from a fresh notes_read of this note (64-char hex)"
                    ]
                ],
                "required": ["old_string", "new_string", "expected_revision"]
            ]
        ],
        [
            "name": "notes_create",
            "description": "Create a new note with a title and content (HTML fragment, or plain text which is escaped) in a folder (default \"Notes\"). Never touches existing notes. Returns the new note's name, id and revision.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "title": ["type": "string", "description": "Note title (becomes the first line / display name)"],
                    "content": ["type": "string", "description": "Note content: HTML fragment or plain text"],
                    "folder": ["type": "string", "description": "Target folder name (default \"Notes\")"]
                ],
                "required": ["title", "content"]
            ]
        ],
        [
            "name": "mail_archive",
            "description": "Archive messages out of INBOX (Gmail: into All Mail). Reversible, never deletes. ids from mail_search/mail_unread; calls run one at a time, ~12s per Gmail message. Per-id status: OK is the only clean success (Gmail: Mail.app's local index shows one server-acknowledged copy, in All Mail only). HEALED (Gmail) = archived after a repair; the leftover row it names is local-only. ERROR/AMBIGUOUS/UNKNOWN = refused untouched or not confirmed (see the line): check Gmail (mail_search for an All Mail copy) before retrying. Once a Gmail message has left INBOX without OK (HEALED included), the rest of the batch is not attempted (left untouched). Each call first tries to finish earlier interrupted Gmail archives ([pending <id>] lines, listed first; PENDING = not finished, may need a hand fix); if a finish is attempted and not clean, this call's ids are not attempted. Stuck in Recovered Messages = ERROR: check Gmail, then mail_rescue_recovered.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "id": [
                        "type": "integer",
                        "description": "A single message id from mail_search/mail_unread"
                    ],
                    "ids": [
                        "type": "array",
                        "items": ["type": "integer"],
                        "description": "Multiple message ids to archive in one call (batch)"
                    ]
                ]
            ]
        ],
        [
            "name": "mail_rescue_recovered",
            "description": "Gmail messages Mail.app quarantined in the local \"Recovered Messages (Google)\" mailbox (e.g. after a mail_archive timeout). Default is a dry run that moves nothing: lists id, Message-ID, date, subject and whether each is eligible to move (and why not). apply: true moves exactly one message, named by id plus the message_id the dry run printed, back to All Mail. Never deletes. Result: MOVED_LOCALLY (the local index shows it in All Mail; Gmail may not have synced yet), STILL_IN_RECOVERED (with the reason) or UNKNOWN.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "id": ["type": "integer", "description": "Message id from the dry run. Required with apply: true (the one message to move); in a dry run, lists just that message"],
                    "message_id": ["type": "string", "description": "Required with apply: true — the Message-ID the dry run printed for this id. If the id now refers to a different message, nothing is moved"],
                    "apply": ["type": "boolean", "description": "true to move the one message named by id (default false = dry run)"],
                    "since": ["type": "string", "description": "Dry run only: messages received on/after this ISO date, e.g. \"2026-11-01\""],
                    "subject": ["type": "string", "description": "Dry run only: case-insensitive substring the subject must contain"],
                    "limit": ["type": "integer", "description": "Dry run only: max messages to list (default 50, at least 1)"]
                ]
            ]
        ]
    ] + calendarToolDefinitions

    func run() async {
        do {
            for try await line in FileHandle.standardInput.bytes.lines {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.isEmpty { continue }
                await handleLine(trimmed)
            }
        } catch {
            FileHandle.standardError.write(Data("mac-kit: stdin read error: \(error)\n".utf8))
        }
    }

    private func handleLine(_ line: String) async {
        guard
            let data = line.data(using: .utf8),
            let message = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else {
            send(errorResponse(id: NSNull(), code: -32700, message: "Parse error"))
            return
        }

        let id = message["id"]
        let method = message["method"] as? String ?? ""
        let params = message["params"] as? [String: Any] ?? [:]

        // Notifications (no id) get no response.
        guard let id else { return }

        switch method {
        case "initialize":
            let clientProtocol = params["protocolVersion"] as? String ?? Self.protocolVersion
            send(resultResponse(id: id, result: [
                "protocolVersion": clientProtocol,
                "capabilities": ["tools": [String: Any]()],
                "serverInfo": ["name": Self.serverName, "version": Self.serverVersion]
            ]))
        case "ping":
            send(resultResponse(id: id, result: [String: Any]()))
        case "tools/list":
            send(resultResponse(id: id, result: ["tools": Self.toolDefinitions]))
        case "tools/call":
            let result = await callTool(params: params)
            send(resultResponse(id: id, result: result))
        default:
            send(errorResponse(id: id, code: -32601, message: "Method not found: \(method)"))
        }
    }

    func callTool(params: [String: Any]) async -> [String: Any] {
        let name = params["name"] as? String ?? ""
        let args = params["arguments"] as? [String: Any] ?? [:]
        // Their results and errors are JSON, made by mac-kit Helper.app.
        if CalendarTools.toolNames.contains(name) { return calendarToolResult(name, args) }
        do {
            let text: String
            switch name {
            case "map_search":
                guard let query = args["query"] as? String, !query.isEmpty else {
                    throw ToolError("map_search requires \"query\"")
                }
                let near = args["near"] as? String
                let limit = (args["limit"] as? NSNumber)?.intValue ?? 5
                text = try await searchText(query: query, near: near, limit: limit)
            case "map_geocode":
                let query = args["query"] as? String
                let lat = (args["lat"] as? NSNumber)?.doubleValue
                let lon = (args["lon"] as? NSNumber)?.doubleValue
                text = try await geocodeText(query: query, lat: lat, lon: lon)
            case "map_eta":
                if let legs = args["legs"], !(legs is NSNull) {
                    text = await etaBatchJSONText(try parseEtaLegs(legs))
                    break
                }
                guard let from = args["from"] as? String, !from.isEmpty,
                      let to = args["to"] as? String, !to.isEmpty else {
                    throw ToolError("map_eta requires \"from\" and \"to\" (or \"legs\")")
                }
                let transport = args["transport"] as? String ?? "driving"
                let depart = try optionalString(args["depart"], "depart").map { try parseDepart($0) }
                if try optionalString(args["format"], "format")?.lowercased() == "json" {
                    text = try await etaJSONText(for: EtaQuery(from: from, to: to, transport: transport, depart: depart))
                } else {
                    text = try await etaText(from: from, to: to, transport: transport, depart: depart)
                }
            case "safari_open":
                guard let url = args["url"] as? String, !url.isEmpty else {
                    throw ToolError("safari_open requires \"url\"")
                }
                text = try safariOpenText(url: url)
            case "safari_snapshot":
                text = try safariSnapshotText()
            case "safari_click":
                guard let ref = args["ref"] as? String, !ref.isEmpty else {
                    throw ToolError("safari_click requires \"ref\"")
                }
                text = try safariClickText(ref: ref)
            case "safari_fill":
                guard let ref = args["ref"] as? String, !ref.isEmpty else {
                    throw ToolError("safari_fill requires \"ref\"")
                }
                guard let fillText = args["text"] as? String else {
                    throw ToolError("safari_fill requires \"text\"")
                }
                text = try safariFillText(ref: ref, text: fillText)
            case "safari_read":
                text = try safariReadText()
            case "safari_js":
                guard let script = args["script"] as? String, !script.isEmpty else {
                    throw ToolError("safari_js requires \"script\"")
                }
                text = try safariJSText(script: script)
            case "vision_ocr":
                guard let path = args["path"] as? String, !path.isEmpty else {
                    throw ToolError("vision_ocr requires \"path\"")
                }
                let languages = args["languages"] as? [String] ?? defaultOCRLanguages
                text = try ocrText(path: path, languages: languages)
            case "mail_unread":
                let account = args["account"] as? String
                let limit = (args["limit"] as? NSNumber)?.intValue ?? 20
                text = try mailUnreadText(account: account, limit: limit)
            case "mail_search":
                guard let query = args["query"] as? String, !query.isEmpty else {
                    throw ToolError("mail_search requires \"query\"")
                }
                text = try mailSearchText(
                    query: query,
                    account: args["account"] as? String,
                    mailbox: args["mailbox"] as? String,
                    since: args["since"] as? String,
                    limit: (args["limit"] as? NSNumber)?.intValue ?? 20
                )
            case "mail_read":
                guard let id = (args["id"] as? NSNumber)?.int64Value else {
                    throw ToolError("mail_read requires numeric \"id\" from mail_search/mail_unread")
                }
                text = try mailReadText(id: id)
            case "mail_send":
                guard let to = args["to"] as? String, !to.isEmpty else {
                    throw ToolError("mail_send requires \"to\"")
                }
                guard let subject = args["subject"] as? String else {
                    throw ToolError("mail_send requires \"subject\"")
                }
                guard let body = args["body"] as? String else {
                    throw ToolError("mail_send requires \"body\"")
                }
                // A present-but-malformed "attachments" value must be a hard
                // error: treating it as absent would silently send WITHOUT the
                // requested attachments.
                var attachments: [String] = []
                if let rawAttachments = args["attachments"], !(rawAttachments is NSNull) {
                    guard let array = rawAttachments as? [Any] else {
                        throw ToolError("mail_send \"attachments\" must be an array of path strings — nothing sent")
                    }
                    for element in array {
                        guard let path = element as? String else {
                            throw ToolError("mail_send \"attachments\" must be an array of path strings — nothing sent")
                        }
                        attachments.append(path)
                    }
                }
                text = try mailSendText(
                    to: to, subject: subject, body: body,
                    fromAccount: args["from_account"] as? String,
                    cc: args["cc"] as? String,
                    bcc: args["bcc"] as? String,
                    attachments: attachments
                )
            case "notes_list":
                let query = args["query"] as? String
                let limit = (args["limit"] as? NSNumber)?.intValue ?? 20
                text = try notesListText(query: query, limit: limit)
            case "notes_read":
                let noteName = args["name"] as? String
                let noteId = args["id"] as? String
                guard noteName?.isEmpty == false || noteId?.isEmpty == false else {
                    throw ToolError("notes_read requires \"name\" or \"id\"")
                }
                text = try notesReadText(name: noteName, id: noteId)
            case "notes_append":
                let noteName = args["name"] as? String
                let noteId = args["id"] as? String
                guard noteName?.isEmpty == false || noteId?.isEmpty == false else {
                    throw ToolError("notes_append requires \"name\" or \"id\"")
                }
                guard let content = args["content"] as? String, !content.isEmpty else {
                    throw ToolError("notes_append requires \"content\"")
                }
                guard let expected = args["expected_revision"] as? String, !expected.isEmpty else {
                    throw ToolError("notes_append requires \"expected_revision\" from a fresh notes_read (CAS guard)")
                }
                text = try notesAppendText(name: noteName, id: noteId,
                                           content: content, expectedRevision: expected)
            case "notes_edit":
                let noteName = args["name"] as? String
                let noteId = args["id"] as? String
                guard noteName?.isEmpty == false || noteId?.isEmpty == false else {
                    throw ToolError("notes_edit requires \"name\" or \"id\"")
                }
                guard let oldString = args["old_string"] as? String, !oldString.isEmpty else {
                    throw ToolError("notes_edit requires \"old_string\"")
                }
                guard let newString = args["new_string"] as? String else {
                    throw ToolError("notes_edit requires \"new_string\" (may be an empty string)")
                }
                guard let expected = args["expected_revision"] as? String, !expected.isEmpty else {
                    throw ToolError("notes_edit requires \"expected_revision\" from a fresh notes_read (CAS guard)")
                }
                text = try notesEditText(name: noteName, id: noteId, oldString: oldString,
                                         newString: newString, expectedRevision: expected)
            case "notes_create":
                guard let title = args["title"] as? String, !title.isEmpty else {
                    throw ToolError("notes_create requires \"title\"")
                }
                guard let content = args["content"] as? String else {
                    throw ToolError("notes_create requires \"content\" (may be an empty string)")
                }
                text = try notesCreateText(title: title, content: content,
                                           folder: args["folder"] as? String)
            case "mail_archive":
                var ids: [Int64] = []
                if let single = (args["id"] as? NSNumber)?.int64Value { ids.append(single) }
                if let array = args["ids"] as? [Any] {
                    for value in array {
                        if let number = (value as? NSNumber)?.int64Value { ids.append(number) }
                    }
                }
                guard !ids.isEmpty else {
                    throw ToolError("mail_archive requires \"id\" or \"ids\" (message ids from mail_search/mail_unread)")
                }
                text = try mailArchiveText(ids: ids)
            case "mail_rescue_recovered":
                text = try mailRescueRecoveredText(
                    apply: (args["apply"] as? Bool) ?? false,
                    id: try strictInt64Argument(args["id"], name: "id"),
                    messageID: args["message_id"] as? String,
                    since: args["since"] as? String,
                    subject: args["subject"] as? String,
                    limit: (args["limit"] as? NSNumber)?.intValue
                )
            default:
                throw ToolError("Unknown tool: \(name)")
            }
            return [
                "content": [["type": "text", "text": text]],
                "isError": false
            ]
        } catch {
            return [
                "content": [["type": "text", "text": "Error: \(error)"]],
                "isError": true
            ]
        }
    }

    // MARK: - JSON-RPC plumbing

    private func resultResponse(id: Any, result: [String: Any]) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id, "result": result]
    }

    private func errorResponse(id: Any, code: Int, message: String) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]]
    }

    private func send(_ object: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: object) else {
            FileHandle.standardError.write(Data("mac-kit: failed to serialize response\n".utf8))
            return
        }
        var output = data
        output.append(0x0A) // newline-delimited framing
        FileHandle.standardOutput.write(output)
    }
}
