import AppKit
import ArgumentParser
import Foundation

// MARK: - mac-kit Helper.app: who holds the calendar permission
//
// macOS files a privacy permission under the *responsible* process. For an MCP
// server that is whatever started it (node, a terminal, an editor), not
// mac-kit, and a host without the usage strings can't even ask. So everything
// that touches EventKit runs in a small signed app holding a copy of this same
// binary (scripts/install-helper.sh), started through LaunchServices, which
// makes it responsible for itself.
//
// One launch per call: the caller listens on a unix socket in a private
// temporary directory, the helper connects, gets one JSON request, writes one
// JSON reply and exits. The caller never waits for a permission prompt: tools
// only ever read the authorization status.

let calendarHelperBundleID = "io.github.clawcrab.mac-kit.helper"
/// Raise when a request or reply changes, or a tool's rules do: an installed
/// helper from before the change then says so instead of doing the old thing.
let calendarHelperProtocol = 1
private let reinstall = "Run scripts/install-helper.sh from the mac-kit checkout."

/// This binary, as something to paste into a shell.
private var executableForShell: String {
    let path = Bundle.main.executablePath ?? "mac-kit"
    return path.contains(" ") ? "\"\(path)\"" : path
}

func calendarHelperURL() -> URL {
    if let path = ProcessInfo.processInfo.environment["MAC_KIT_HELPER"], !path.isEmpty {
        return URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
    }
    return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications/mac-kit Helper.app")
}

// MARK: - Socket plumbing

private struct SocketError: Error, CustomStringConvertible {
    let description: String
    init(_ call: String) { description = "\(call): \(String(cString: strerror(errno)))" }
}

/// A connected or listening unix stream socket. Every wait has a deadline.
final class UnixSocket {
    private let fd: Int32

    private init(fd: Int32) {
        self.fd = fd
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
    }

    deinit { close(fd) }

    private static func open(_ path: String, _ call: String,
                             _ action: (Int32, UnsafePointer<sockaddr>, socklen_t) -> Int32) throws -> UnixSocket {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw SocketError("socket") }
        let result = UnixSocket(fd: fd)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8) + [0]
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else {
            errno = ENAMETOOLONG
            throw SocketError(call)
        }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        let status = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { action(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard status == 0 else { throw SocketError(call) }
        return result
    }

    static func listen(at path: String) throws -> UnixSocket {
        let result = try open(path, "bind") { Darwin.bind($0, $1, $2) }
        guard Darwin.listen(result.fd, 1) == 0 else { throw SocketError("listen") }
        return result
    }

    static func connect(to path: String) throws -> UnixSocket {
        try open(path, "connect") { Darwin.connect($0, $1, $2) }
    }

    /// False when the deadline passes first.
    private func ready(_ events: Int32, by deadline: Date) -> Bool {
        while true {
            let left = deadline.timeIntervalSinceNow
            guard left > 0 else { return false }
            var poller = pollfd(fd: fd, events: Int16(events), revents: 0)
            let count = poll(&poller, 1, Int32(min(left * 1000 + 1, 60_000)))
            if count > 0 { return true }
            if count < 0, errno != EINTR { return false }
        }
    }

    func accept(by deadline: Date) -> UnixSocket? {
        guard ready(POLLIN, by: deadline) else { return nil }
        let peer = Darwin.accept(fd, nil, nil)
        return peer < 0 ? nil : UnixSocket(fd: peer)
    }

    /// Writes one message and closes the sending side, which is what ends it.
    func send(_ data: Data, by deadline: Date) -> Bool {
        var rest = data[...]
        while !rest.isEmpty {
            guard ready(POLLOUT, by: deadline) else { return false }
            let count = rest.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, min($0.count, 4096), MSG_DONTWAIT) }
            if count < 0 {
                if errno == EAGAIN || errno == EINTR { continue }
                return false
            }
            rest = rest.dropFirst(count)
        }
        return shutdown(fd, SHUT_WR) == 0
    }

    /// Reads until the other side closes; nil on timeout or error.
    func receive(by deadline: Date) -> Data? {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            guard ready(POLLIN, by: deadline) else { return nil }
            let count = read(fd, &buffer, buffer.count)
            if count == 0 { return data }
            if count < 0 {
                if errno == EINTR || errno == EAGAIN { continue }
                return nil
            }
            data.append(contentsOf: buffer[..<count])
        }
    }
}

// MARK: - Caller side

/// Starts the helper at `app`; the closure reports a failed launch.
typealias CalendarHelperLauncher = (_ app: URL, _ socketPath: String, _ failed: @escaping (String) -> Void) -> Void

private func launchCalendarHelper(_ app: URL, _ socketPath: String, _ failed: @escaping (String) -> Void) {
    let configuration = NSWorkspace.OpenConfiguration()
    configuration.arguments = ["helper", "--socket", socketPath]
    configuration.createsNewApplicationInstance = true
    configuration.activates = false
    configuration.addsToRecentItems = false
    configuration.promptsUserIfNeeded = false
    NSWorkspace.shared.openApplication(at: app, configuration: configuration) { _, error in
        if let error { failed(error.localizedDescription) }
    }
}

/// Sends one request to the helper and returns its reply.
func askCalendarHelper(_ request: [String: Any], changesData: Bool, replyTimeout: TimeInterval = 30, connectTimeout: TimeInterval = 15,
                       app: URL = calendarHelperURL(),
                       launch: CalendarHelperLauncher = launchCalendarHelper) throws -> [String: Any] {
    guard FileManager.default.fileExists(atPath: app.path) else {
        throw CalendarToolError(code: "helper_not_installed", message: "Calendar and reminder tools need mac-kit Helper, which is not at \(app.path). \(reinstall) Then run `\(executableForShell) permissions request`.")
    }
    func failure(_ message: String) -> CalendarToolError { .init(code: "helper_failed", message: message) }

    // mkdtemp makes the directory 0700: only this user can reach the socket.
    var template = Array((NSTemporaryDirectory() as NSString).appendingPathComponent("mk-XXXXXX").utf8CString)
    guard mkdtemp(&template) != nil else { throw failure("No temporary directory: \(String(cString: strerror(errno)))") }
    let directory = String(cString: template)
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let path = directory + "/s"

    let peer: UnixSocket
    do {
        let listener = try UnixSocket.listen(at: path)
        let launchError = LaunchError()
        launch(app, path) { launchError.set($0) }
        // Short waits, so a refused launch is reported at once. The error gets
        // one more wait: a helper that already connected wins.
        let deadline = Date().addingTimeInterval(connectTimeout)
        var connected: UnixSocket?
        while connected == nil, Date() < deadline {
            let error = launchError.value
            connected = listener.accept(by: min(deadline, Date().addingTimeInterval(0.25)))
            if connected == nil, let error { throw failure("mac-kit Helper did not start (\(error)). Nothing was changed. \(reinstall)") }
        }
        // The listener closes here: a helper that shows up later finds no
        // socket and exits without doing anything.
        guard let connected else { throw failure("mac-kit Helper did not start within \(Int(connectTimeout)) seconds. Nothing was changed.") }
        peer = connected
    } catch let error as SocketError {
        throw failure("Could not talk to mac-kit Helper (\(error)). Nothing was changed.")
    }

    let body = try JSONSerialization.data(withJSONObject: request.merging(
        ["protocol": calendarHelperProtocol, "caller": executableForShell, "timeout": replyTimeout]) { $1 })
    let deadline = Date().addingTimeInterval(replyTimeout)
    guard peer.send(body, by: deadline), let data = peer.receive(by: deadline),
          let reply = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
        throw CalendarToolError(code: "timeout", message: changesData
            ? "mac-kit Helper gave no answer. The change may or may not have been made: look it up before trying again."
            : "mac-kit Helper gave no answer. Try again.")
    }
    if let error = reply["error"] as? [String: Any] {
        throw CalendarToolError(code: error["code"] as? String ?? "failed", message: error["message"] as? String ?? "")
    }
    return reply
}

private final class LaunchError {
    private let lock = NSLock()
    private var message: String?
    var value: String? { lock.lock(); defer { lock.unlock() }; return message }
    func set(_ text: String) { lock.lock(); message = text; lock.unlock() }
}

/// An MCP result for one calendar or reminder tool: JSON either way.
func calendarToolResult(_ name: String, _ args: [String: Any]) -> [String: Any] {
    func result(_ text: String, isError: Bool) -> [String: Any] {
        ["content": [["type": "text", "text": text]], "isError": isError]
    }
    do {
        let reply = try askCalendarHelper(["tool": name, "args": args], changesData: CalendarTools.writeTools.contains(name))
        return result(calendarJSON(reply["result"] as? [String: Any] ?? [:]), isError: false)
    } catch let error as CalendarToolError {
        return result(error.json, isError: true)
    } catch {
        return result(CalendarToolError(code: "failed", message: error.localizedDescription).json, isError: true)
    }
}

// MARK: - Helper side

private func speaksSameProtocol(_ request: [String: Any]) -> Bool {
    (request["protocol"] as? NSNumber)?.intValue == calendarHelperProtocol
}

/// Answers one request. Everything but the prompts, so self-test can run it.
func calendarHelperReply(_ request: [String: Any], store: CalendarStore) -> [String: Any] {
    func reply(_ error: CalendarToolError) -> [String: Any] { ["error": ["code": error.code, "message": error.message]] }
    guard speaksSameProtocol(request) else {
        return reply(.init(code: "helper_outdated", message: "mac-kit Helper and mac-kit are from different versions. Nothing was changed. \(reinstall)"))
    }
    guard let tool = request["tool"] as? String else {
        return ["access": Dictionary(uniqueKeysWithValues: CalendarDomain.allCases.map { ($0.rawValue, store.access($0).rawValue) })]
    }
    do {
        return ["result": try CalendarTools(store: store, executable: request["caller"] as? String ?? "mac-kit")
            .call(tool, request["args"] as? [String: Any] ?? [:])]
    } catch let error as CalendarToolError {
        return reply(error)
    } catch {
        return reply(.init(code: "failed", message: error.localizedDescription))
    }
}

/// What mac-kit Helper.app runs. Started by `askCalendarHelper`, never by hand.
struct HelperCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "helper", abstract: "Internal: answer one request inside mac-kit Helper.app.", shouldDisplay: false)

    @Option var socket: String

    func run() async throws {
        // Outside the app, EventKit would answer for (and ask in the name of)
        // whichever process started this one.
        guard Bundle.main.bundleIdentifier == calendarHelperBundleID else {
            throw ValidationError("helper only runs inside mac-kit Helper.app.")
        }
        let peer = try UnixSocket.connect(to: socket)
        guard let data = peer.receive(by: Date().addingTimeInterval(10)),
              let request = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
        // Gone before the caller stops waiting, so a stalled call can't make its
        // change after the caller has been told to check and try again.
        let timeout = (request["timeout"] as? NSNumber)?.doubleValue ?? 30
        DispatchQueue.global().asyncAfter(deadline: .now() + max(timeout * 0.9, timeout - 3)) { _exit(1) }
        let store = EventKitStore()
        var failures: [String: String] = [:]
        if request["request_access"] as? Bool == true, speaksSameProtocol(request) {
            for domain in CalendarDomain.allCases where [.notDetermined, .writeOnly].contains(store.access(domain)) {
                do { try await store.requestAccess(domain) } catch { failures[domain.rawValue] = error.localizedDescription }
            }
        }
        // Off the cooperative pool: fetching reminders blocks until they arrive.
        var reply = await withCheckedContinuation { done in
            DispatchQueue.global().async { done.resume(returning: calendarHelperReply(request, store: store)) }
        }
        if !failures.isEmpty { reply["failures"] = failures }
        _ = peer.send(try JSONSerialization.data(withJSONObject: reply), by: Date().addingTimeInterval(10))
    }
}

// MARK: - mac-kit permissions

struct PermissionsCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "permissions",
        abstract: "Calendar and Reminders access, held by mac-kit Helper.app.",
        subcommands: [PermissionsStatus.self, PermissionsRequest.self]
    )
}

private func printAccess(_ reply: [String: Any]) -> Bool {
    let access = reply["access"] as? [String: String] ?? [:]
    let failures = reply["failures"] as? [String: String] ?? [:]
    for domain in CalendarDomain.allCases {
        let status = access[domain.rawValue] ?? "unknown"
        print("\(domain.settingsPane): \(status)")
        if let failure = failures[domain.rawValue] { print("  macOS said: \(failure)") }
        switch status {
        case CalendarAccess.full.rawValue: break
        case CalendarAccess.notDetermined.rawValue: print("  Next: run `mac-kit permissions request` and click Allow in the prompt.")
        default: print("  Next: System Settings > Privacy & Security > \(domain.settingsPane) > give \"mac-kit Helper\" full access.")
        }
    }
    return CalendarDomain.allCases.allSatisfy { access[$0.rawValue] == CalendarAccess.full.rawValue }
}

private func permissions(_ request: [String: Any], replyTimeout: TimeInterval) throws {
    do {
        let reply = try askCalendarHelper(request, changesData: false, replyTimeout: replyTimeout)
        guard printAccess(reply) else { throw ExitCode.failure }
    } catch let error as CalendarToolError {
        FileHandle.standardError.write(Data("\(error.code): \(error.message)\n".utf8))
        throw ExitCode.failure
    }
}

struct PermissionsStatus: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "status", abstract: "Show the current access. Never prompts.")

    func run() throws { try permissions([:], replyTimeout: 30) }
}

struct PermissionsRequest: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "request",
        abstract: "Ask macOS for Calendar and Reminders access: up to two system prompts, answered by the person at this Mac."
    )

    func run() throws {
        FileHandle.standardError.write(Data("Waiting up to 5 minutes for the macOS prompts (\"mac-kit Helper\" would like full access to…).\n".utf8))
        try permissions(["request_access": true], replyTimeout: 300)
    }
}

// MARK: - mac-kit call

struct CallCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "call",
        abstract: "Call any MCP tool by name and print its result, e.g. mac-kit call calendar_list."
    )

    @Argument(help: "Tool name")
    var tool: String

    @Argument(help: "Arguments as a JSON object")
    var arguments: String = "{}"

    func run() async throws {
        guard let args = (try? JSONSerialization.jsonObject(with: Data(arguments.utf8))) as? [String: Any] else {
            throw ValidationError("Arguments must be a JSON object, e.g. '{\"limit\": 3}'.")
        }
        let result = await MCPServer().callTool(params: ["name": tool, "arguments": args])
        let content = result["content"] as? [[String: Any]] ?? []
        print(content.compactMap { $0["text"] as? String }.joined(separator: "\n"))
        if result["isError"] as? Bool == true { throw ExitCode.failure }
    }
}
