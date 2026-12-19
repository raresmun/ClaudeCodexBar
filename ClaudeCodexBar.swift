// ClaudeCodexBar: shows how much of your weekly Claude and Codex limits you've used, in the menu bar, next to the
// Mac's CPU temperature and memory use.
// It asks the official `claude` and `codex` CLIs (which handle their own sign-in) every 5 minutes. When the Claude
// desktop app is signed in to a different account than the CLI, it shows that account from the desktop app's record.
import AppKit
import Compression
import CryptoKit
import IOKit
import ServiceManagement
import UserNotifications
import zlib

struct Failure: Error {
    let message: String
    var discardPrevious = false
}

struct Window {
    let percent: Int
    let resetsAt: Date?
}

struct Reading {
    let week: Window
    let session: Window?  // 5-hour limit, when the service reports one
    var at = Date()  // when the numbers were measured
    var account: String?  // the organization the numbers belong to, when known
    var fromDesktop = false  // read from the Claude desktop app's record instead of asked from the CLI
    var models: [(name: String, week: Window)] = []  // weekly limits for one model, such as Fable, when the service reports them
    var email: String?  // the Claude desktop account's email, when a claude login's .claude.json records that account
}

final class Source {
    let name: String
    let logo: NSImage
    let tint: NSColor?  // the tool's own color, for its logo in the dropdown and its number in the menu bar
    let fetch: () throws -> Reading
    var reading: Reading?  // last good value; kept when a refresh fails
    var error: String?
    var busy = false
    /// The number may be out of date: the last check failed, or it was measured over half an hour ago.
    var stale: Bool { error != nil || reading.map { Date().timeIntervalSince($0.at) > 30 * 60 } ?? false }

    init(_ name: String, logo: String, tint: NSColor?, _ fetch: @escaping () throws -> Reading) {
        self.name = name
        self.logo = NSImage(named: logo) ?? NSImage()  // icons/*.pdf, copied into the app by build.sh
        self.logo.isTemplate = true  // drawn in `tint` in the dropdown
        self.tint = tint
        self.fetch = fetch
    }
}

let home = FileManager.default.homeDirectoryForCurrentUser.path

// Fixed, minimal environment for the CLIs, so they behave the same however this app was launched.
let childEnvironment = [
    "HOME": home,
    "USER": NSUserName(),
    "LOGNAME": NSUserName(),
    "PATH": "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin",  // npm-installed CLIs need `node`
    "LANG": "en_US.UTF-8",
    "TMPDIR": NSTemporaryDirectory(),
    // No update checks or telemetry from 288 polls a day. Not CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC: that also
    // skips the usage request, and Claude Code then silently returns its last saved reading.
    "DISABLE_AUTOUPDATER": "1",
    "DISABLE_TELEMETRY": "1",
    "DISABLE_ERROR_REPORTING": "1",
]

func findTool(_ name: String) -> String? {
    ["\(home)/.local/bin/\(name)", "/opt/homebrew/bin/\(name)", "/usr/local/bin/\(name)"]
        .first { FileManager.default.isExecutableFile(atPath: $0) }
}

/// Runs a CLI, writes `messages` to its stdin as JSON lines, and returns the first stdout JSON line
/// that `isAnswer` accepts. Stdin stays open until then: both CLIs quit without replying if it closes early.
func ask(_ tool: String, _ arguments: [String], environment: [String: String] = [:], messages: [[String: Any]],
         isAnswer: ([String: Any]) -> Bool) throws -> [String: Any] {
    guard let path = findTool(tool) else { throw Failure(message: "\(tool) CLI not found") }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: path)
    process.arguments = arguments
    process.environment = childEnvironment.merging(environment) { $1 }
    process.currentDirectoryURL = URL(fileURLWithPath: NSTemporaryDirectory())
    let input = Pipe(), output = Pipe()
    process.standardInput = input
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    try process.run()

    let timeout = DispatchWorkItem { process.terminate() }  // a hung CLI must not block later refreshes
    DispatchQueue.global().asyncAfter(deadline: .now() + 40, execute: timeout)
    defer {
        timeout.cancel()
        try? input.fileHandleForWriting.close()
        let deadline = Date() + 3  // give it a moment to exit on its own
        while process.isRunning && Date() < deadline { usleep(100_000) }
        if process.isRunning { process.terminate() }
        process.waitUntilExit()
    }

    for message in messages {
        try input.fileHandleForWriting.write(contentsOf: JSONSerialization.data(withJSONObject: message) + [0x0A])
    }
    var buffer = Data()
    while true {
        let chunk = output.fileHandleForReading.availableData
        if chunk.isEmpty { break }
        buffer.append(chunk)
        while let newline = buffer.firstIndex(of: 0x0A) {
            let line = buffer[..<newline]
            buffer.removeSubrange(...newline)
            if let json = try? JSONSerialization.jsonObject(with: line) as? [String: Any], isAnswer(json) {
                return json
            }
        }
    }
    throw Failure(message: "no reply from \(tool)")
}

/// A login of the `claude` CLI: the folder it keeps its settings in (nil for the normal one) and the organization
/// it is signed in to.
typealias ClaudeLogin = (folder: String?, organization: String)

/// The Claude desktop app and the `claude` CLI can be signed in to different accounts, and the CLI can hold a login
/// for each. With Claude desktop on the Mac this follows the account the desktop app is on: it asks the login for
/// that account, and without one it shows what the desktop app recorded. Without Claude desktop it asks the normal login.
func fetchClaude() throws -> Reading {
    let logins = claudeLogins(), normal = logins.first { $0.folder == nil }
    guard let desktop = claudeDesktop() else { return try askClaude(normal) }
    var reading: Reading
    if let login = logins.first(where: { $0.organization == desktop.organization }) {
        do { reading = try askClaude(login) }
        catch {
            guard let recorded = desktop.reading else {
                throw Failure(message: (error as? Failure)?.message ?? error.localizedDescription, discardPrevious: true)
            }
            reading = recorded
        }
    } else {
        // Never substitute another account's percentage, even briefly during an account switch.
        guard let recorded = desktop.reading else {
            throw Failure(message: "Open Claude’s menu bar icon to load this account’s weekly usage.", discardPrevious: true)
        }
        reading = recorded
    }
    reading.email = desktopEmail(account: desktop.account, organization: desktop.organization, profiles: claudeProfiles())
    return reading
}

/// The folders the CLI keeps logins in: nil for the normal one, and every ~/.claude-<name>.
func claudeFolders() -> [String?] {
    let names = (try? FileManager.default.contentsOfDirectory(atPath: home)) ?? []
    return [nil] + names.filter { $0.hasPrefix(".claude-") }.sorted().map { home + "/" + $0 }
}

/// The CLI's logins: the normal one, and one for every folder ~/.claude-<name> that holds another, made by running
/// `CLAUDE_CONFIG_DIR=~/.claude-<name> claude` and then /login. `claude auth status` says which organization each
/// login belongs to. The organization in .claude.json can name a different account than the login holds, likely
/// written by Claude desktop's Code sessions, which share ~/.claude.json.
func claudeLogins() -> [ClaudeLogin] {
    claudeFolders().compactMap { folder -> ClaudeLogin? in
        guard FileManager.default.fileExists(atPath: (folder ?? home) + "/.claude.json"),
              let organization = claudeLoginOrganization(claudeAuthStatus(folder)) else { return nil }
        return (folder, organization)
    }
}

/// The account each login's .claude.json records: {"accountUuid", "organizationUuid", "emailAddress", ...}.
func claudeProfiles() -> [[String: Any]] {
    claudeFolders().compactMap { folder in
        guard let data = FileManager.default.contents(atPath: (folder ?? home) + "/.claude.json"),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return json["oauthAccount"] as? [String: Any]
    }
}

/// The email of the account Claude desktop is on. A .claude.json can record another account than its login holds,
/// but the account, organization and email it records belong together, so one that records the desktop's account in
/// the desktop's organization names its email. Otherwise nil: no email is better than another account's.
func desktopEmail(account: String?, organization: String, profiles: [[String: Any]]) -> String? {
    guard let account else { return nil }
    return profiles.first {
        ($0["accountUuid"] as? String)?.lowercased() == account && ($0["organizationUuid"] as? String)?.lowercased() == organization
    }?["emailAddress"] as? String
}

/// `claude auth status --json` gives the organization of the login it holds as storedLoginOrganizationUuid. Its orgId
/// comes from .claude.json, so a login without the former is left out rather than matched to the wrong account.
func claudeLoginOrganization(_ status: [String: Any]?) -> String? {
    guard status?["loggedIn"] as? Bool == true,
          let organization = status?["storedLoginOrganizationUuid"] as? String else { return nil }
    return organization.lowercased()
}

/// Runs `claude auth status --json` for the login in `folder` (nil for the normal one). It prints indented JSON over
/// several lines, so this reads all of it instead of a line at a time as `ask` does.
func claudeAuthStatus(_ folder: String?) -> [String: Any]? {
    guard let path = findTool("claude") else { return nil }
    let process = Process(), output = Pipe()
    process.executableURL = URL(fileURLWithPath: path)
    process.arguments = ["auth", "status", "--json"]
    process.environment = childEnvironment.merging(folder.map { ["CLAUDE_CONFIG_DIR": $0] } ?? [:]) { $1 }
    process.currentDirectoryURL = URL(fileURLWithPath: NSTemporaryDirectory())
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    guard (try? process.run()) != nil else { return nil }
    let timeout = DispatchWorkItem { process.terminate() }  // a hung CLI must not block later refreshes
    DispatchQueue.global().asyncAfter(deadline: .now() + 10, execute: timeout)
    defer { timeout.cancel() }
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
}

/// Asks `claude`, signed in as `login`, for its limits. A nil login is the normal one when its account can't be read.
func askClaude(_ login: ClaudeLogin?) throws -> Reading {
    let reply = try ask("claude", ["-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
                                   // don't save a session or start your hooks, plugins and MCP servers
                                   "--no-session-persistence", "--setting-sources", "", "--strict-mcp-config"],
                        environment: login?.folder.map { ["CLAUDE_CONFIG_DIR": $0] } ?? [:],
                        messages: [["type": "control_request", "request_id": "init", "request": ["subtype": "initialize"]],
                                   ["type": "control_request", "request_id": "usage", "request": ["subtype": "get_usage"]]],
                        isAnswer: { ($0["response"] as? [String: Any])?["request_id"] as? String == "usage" })
    let response = reply["response"] as? [String: Any] ?? [:]
    guard let usage = response["response"] as? [String: Any] else {
        throw Failure(message: response["error"] as? String ?? "unexpected reply from claude")
    }
    guard let limits = usage["rate_limits"] as? [String: Any],
          let reading = claudeReading(limits, account: login?.organization) else {
        throw Failure(message: "no weekly limit reported (is claude signed in to a Claude plan?)")
    }
    return reading
}

/// Desktop and the CLI report the same limits. Keep Desktop's original response time across checks.
func claudeReading(_ limits: [String: Any], account: String?, measuredAt: Date? = nil, now: Date = Date()) -> Reading? {
    guard let week = claudeWindow(limits["seven_day"]) else { return nil }
    var session = claudeWindow(limits["five_hour"])
    if let at = measuredAt {
        let age = now.timeIntervalSince(at)
        guard age >= 0, age < 7 * 86400 else { return nil }
        if age >= 5 * 3600 || (session?.resetsAt ?? .distantFuture) <= now { session = nil }
    }
    // Next to the overall limits there is a list with every limit, where one for a single model looks like
    // {"kind": "weekly_scoped", "percent": 13, "resets_at": "...", "scope": {"model": {"display_name": "Fable"}}}.
    let models = (limits["limits"] as? [[String: Any]] ?? []).compactMap { limit -> (name: String, week: Window)? in
        guard limit["kind"] as? String == "weekly_scoped", let used = claudePercent(limit["percent"]),
              let model = (limit["scope"] as? [String: Any])?["model"] as? [String: Any],
              let name = model["display_name"] as? String else { return nil }
        let reset = parseISODate(limit["resets_at"] as? String)
        guard measuredAt == nil || (reset ?? .distantFuture) > now else { return nil }
        return (name, Window(percent: used, resetsAt: reset))
    }
    return Reading(week: week, session: session, at: measuredAt ?? now, account: account,
                   fromDesktop: measuredAt != nil, models: models)
}

func claudePercent(_ value: Any?) -> Int? {
    guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
          number.doubleValue >= 0 else { return nil }
    return Int(exactly: number.doubleValue.rounded())
}

/// Claude reports each limit as {"utilization": 88, "resets_at": "2026-10-01T22:59:59.579+00:00"}.
func claudeWindow(_ value: Any?) -> Window? {
    guard let limit = value as? [String: Any], let used = claudePercent(limit["utilization"]) else { return nil }
    return Window(percent: used, resetsAt: parseISODate(limit["resets_at"] as? String))
}

/// The tray stops writing history when it hasn't been opened recently. The sidebar can still be
/// updating independently. Look up only the active organization's usage entries, never scan the cache.
func desktopUsageCache(directory: URL, organization: String, now: Date, history: Reading? = nil) -> Reading? {
    guard UUID(uuidString: organization) != nil else { return history }
    let base = "1/0/https://claude.ai/api/organizations/\(organization)/usage"
    let queries = ["?via=plan&pace=1", "?cedar_ember=1&skip_spend=1", "", "?skip_spend=1"]
    let responses = queries.compactMap { query -> Reading? in
        let key = Data((base + query).utf8)
        // Chromium Simple Cache names are the first 8 bytes of the SHA-1 digest, little-endian.
        let name = Insecure.SHA1.hash(data: key).prefix(8).reversed().map { String(format: "%02x", $0) }.joined() + "_0"
        guard let file = try? FileHandle(forReadingFrom: directory.appendingPathComponent(name)) else { return nil }
        defer { try? file.close() }
        guard let bytes = try? file.read(upToCount: 256 * 1024), bytes.count < 256 * 1024,
              let (limits, at) = cachedUsageResponse(bytes, key: key) else { return nil }
        return claudeReading(limits, account: organization, measuredAt: at, now: now)
    }
    // History has no reset times. Once a response confirms a reset, older samples from either
    // source belong to the previous week, even when they were written less than seven days ago.
    let reset = responses.compactMap { $0.week.resetsAt }.filter { $0 <= now }.max() ?? .distantPast
    var newest = responses.filter { $0.at >= reset && ($0.week.resetsAt ?? .distantFuture) > now }.max { $0.at < $1.at }
    if let history, history.at >= reset, history.at > (newest?.at ?? .distantPast) { newest = history }
    return newest
}

/// Simple Cache v5: header, key, body, footer, response metadata, SHA256(key), footer.
/// Verify both streams so a partial write or a different cache format is simply a cache miss.
private func cachedUsageResponse(_ data: Data, key: Data) -> ([String: Any], Date)? {
    let start = 24 + key.count, end = data.count - 24
    guard end > start + 24 + 32 else { return nil }
    func word(_ offset: Int) -> Int {
        Int(data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self) }.littleEndian)
    }
    func magic(_ offset: Int) -> UInt64 {
        data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt64.self) }.littleEndian
    }
    func valid(_ stream: Data, footer: Int, flags: Int) -> Bool {
        guard magic(footer) == 0xf4fa6f45970d41d8, word(footer + 8) == flags else { return false }
        let crc = stream.withUnsafeBytes { crc32(0, $0.bindMemory(to: Bytef.self).baseAddress, uInt($0.count)) }
        return crc == word(footer + 12)
    }
    guard magic(0) == 0xfcfb6d1ba7725c30, word(8) == 5, word(12) == key.count,
          data[24..<start] == key, data[(end - 32)..<end].elementsEqual(SHA256.hash(data: key)) else { return nil }
    let metaStart = end - 32 - word(end + 16), bodyEnd = metaStart - 24
    guard bodyEnd > start else { return nil }
    let metadata = data[metaStart..<(end - 32)], body = data[start..<bodyEnd]
    guard valid(metadata, footer: end, flags: 3), valid(body, footer: bodyEnd, flags: 1) else { return nil }

    // Use the server's timestamp. A cache hit or a file copied today isn't a new measurement.
    let fields = metadata.split(separator: 0)
    func header(_ name: String) -> String? {
        guard let field = fields.first(where: { $0.starts(with: name.utf8) }) else { return nil }
        return String(decoding: field.dropFirst(name.utf8.count), as: UTF8.self).trimmingCharacters(in: .whitespaces)
    }
    let format = DateFormatter()
    format.locale = Locale(identifier: "en_US_POSIX")
    format.timeZone = TimeZone(secondsFromGMT: 0)
    format.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
    guard let date = header("date:"), let at = format.date(from: date),
          let decoded = usageBody(body, encoding: header("content-encoding:")),
          let json = try? JSONSerialization.jsonObject(with: decoded) as? [String: Any] else { return nil }
    return (json, at)
}

/// Desktop normally stores zstd. Use the local Homebrew library when available. Bound the decoded
/// size and fall back to history for an unavailable decoder, an unknown encoding or invalid data.
private func usageBody(_ body: Data, encoding: String?) -> Data? {
    guard let encoding, encoding != "identity" else { return body }
    var buffer = [UInt8](repeating: 0, count: 128 * 1024)
    let count = body.withUnsafeBytes { source -> Int in
        guard let input = source.bindMemory(to: UInt8.self).baseAddress else { return 0 }
        if encoding == "br" {
            return compression_decode_buffer(&buffer, buffer.count, input, source.count, nil, COMPRESSION_BROTLI)
        }
        guard encoding == "zstd" else { return 0 }
        typealias Decode = @convention(c) (UnsafeMutableRawPointer, Int, UnsafeRawPointer, Int) -> Int
        guard let library = dlopen("/opt/homebrew/lib/libzstd.1.dylib", RTLD_LOCAL | RTLD_LAZY)
                         ?? dlopen("/usr/local/lib/libzstd.1.dylib", RTLD_LOCAL | RTLD_LAZY) else { return 0 }
        defer { dlclose(library) }
        guard let symbol = dlsym(library, "ZSTD_decompress") else { return 0 }
        let decode = unsafeBitCast(symbol, to: Decode.self)
        return decode(&buffer, buffer.count, input, source.count)
    }
    guard count > 0, count < buffer.count else { return nil }
    return Data(buffer.prefix(count))
}

/// Use the active organization even if the tray's last sample predates an account switch.
/// Older Desktop versions without lastActiveOrgUuid can identify the account from recent history.
func claudeDesktop(directory: URL = URL(fileURLWithPath: home + "/Library/Application Support/Claude"),
                   now: Date = Date()) -> (organization: String, account: String?, reading: Reading?)? {
    func json(_ name: String) -> [String: Any]? {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent(name)) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }
    let config = json("config.json")
    let active = (config?["lastActiveOrgUuid"] as? String)?.lowercased()
    let samples = json("plan-usage-history.json")?["samples"] as? [[String: Any]] ?? []
    let recent = samples.compactMap { sample -> (org: String, at: Date, usage: [String: Any])? in
        guard let org = (sample["org"] as? String)?.lowercased(), !org.isEmpty,
              let millis = sample["t"] as? Double else { return nil }
        let at = Date(timeIntervalSince1970: millis / 1000), age = now.timeIntervalSince(at)
        guard age >= 0, age < 7 * 86400 else { return nil }
        return (org, at, sample["u"] as? [String: Any] ?? [:])
    }
    // A sample with only a session limit still identifies the account that produced it.
    guard let org = active ?? recent.max(by: { $0.at < $1.at })?.org else { return nil }
    let history = recent.compactMap { sample -> Reading? in
        guard sample.org == org, let week = claudePercent(sample.usage["sd"]) else { return nil }
        let session = now.timeIntervalSince(sample.at) < 5 * 3600 ? claudePercent(sample.usage["fh"]) : nil
        return Reading(week: Window(percent: week, resetsAt: nil),
                       session: session.map { Window(percent: $0, resetsAt: nil) },
                       at: sample.at, account: org, fromDesktop: true)
    }.max { $0.at < $1.at }
    return (org, (config?["lastKnownAccountUuid"] as? String)?.lowercased(),
            desktopUsageCache(directory: directory.appendingPathComponent("Cache/Cache_Data"),
                              organization: org, now: now, history: history))
}

func fetchCodex() throws -> Reading {
    let reply = try ask("codex", ["app-server"],
                        messages: [["id": 1, "method": "initialize", "params": ["clientInfo": ["name": "claudecodexbar", "version": "1.0"]]],
                                   ["method": "initialized"],
                                   ["id": 2, "method": "account/rateLimits/read", "params": ["excludeResetCreditDetails": true]]],
                        isAnswer: { $0["id"] as? Int == 2 })
    if let error = reply["error"] as? [String: Any] {
        throw Failure(message: error["message"] as? String ?? "error from codex")
    }
    // Limits come as "primary" and "secondary" in an order that depends on the plan, so find them by length.
    let limits = (reply["result"] as? [String: Any])?["rateLimits"] as? [String: Any] ?? [:]
    let windows = ["primary", "secondary"].compactMap { limits[$0] as? [String: Any] }
    func window(minutes: Int) -> Window? {
        guard let limit = windows.first(where: { $0["windowDurationMins"] as? Int == minutes }),
              let used = limit["usedPercent"] as? Int else { return nil }
        return Window(percent: used, resetsAt: (limit["resetsAt"] as? Double).map(Date.init(timeIntervalSince1970:)))
    }
    guard let week = window(minutes: 7 * 24 * 60) else {
        throw Failure(message: "no weekly limit reported (is codex signed in with ChatGPT?)")
    }
    return Reading(week: week, session: window(minutes: 5 * 60))  // Codex has a 5-hour limit only on some plans and days
}

func parseISODate(_ string: String?) -> Date? {
    // Claude sends microseconds, which ISO8601DateFormatter can't parse, and its reset times land just
    // either side of the minute (22:59:59.9 or 23:00:00.1), so drop the fraction and round to the minute.
    guard let string, let date = ISO8601DateFormatter().date(
        from: string.replacingOccurrences(of: #"\.\d+"#, with: "", options: .regularExpression)) else { return nil }
    return Date(timeIntervalSince1970: (date.timeIntervalSince1970 / 60).rounded() * 60)
}

/// The Mac's own readings for the menu bar: the hottest CPU core, from the sensor chip (SMC), and the memory in use.
final class Sensors {
    private var connection: io_connect_t = 0
    private var coreKeys: [UInt32] = []  // the chip's key for each CPU core's temperature
    private let host = mach_host_self()

    init() {
        #if arch(arm64)  // an Intel Mac names its sensors differently, so there the temperature is left out
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard service != 0, IOServiceOpen(service, mach_task_self_, 0, &connection) == kIOReturnSuccess,
              let total = call(key: 0x234B_4559, size: 4, command: 5) else { return }  // "#KEY": how many keys the chip has
        let count = total[48..<52].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        // The chip has a few thousand keys and which ones exist depends on the Mac, so look once for the core
        // temperatures: 4-byte floats named Tp.., Te.. and Tf.. .
        for index in 0..<count {
            guard let found = call(command: 8, index: index) else { continue }
            let key = word(found, 0), prefixes: [UInt32] = [0x5470, 0x5465, 0x5466]  // "Tp", "Te", "Tf"
            guard prefixes.contains(key >> 16), let info = call(key: key, command: 9),
                  word(info, 28) == 4, word(info, 32) == 0x666C_7420 else { continue }  // 4 bytes of type "flt "
            coreKeys.append(key)
        }
        #endif
    }

    /// One request to the chip. A request and its reply are 80 bytes: the key at 0, its value's size at 28 and type
    /// at 32, the result at 40, the command at 42 (5 reads a value, 8 a key by index, 9 a key's size and type), the
    /// index at 44 and the value from 48.
    private func call(key: UInt32 = 0, size: UInt32 = 0, command: UInt8, index: UInt32 = 0) -> [UInt8]? {
        var input = [UInt8](repeating: 0, count: 80), output = [UInt8](repeating: 0, count: 80), length = 80
        for (value, offset) in [(key, 0), (size, 28), (index, 44)] {
            withUnsafeBytes(of: value) { input.replaceSubrange(offset..<offset + 4, with: $0) }
        }
        input[42] = command
        guard IOConnectCallStructMethod(connection, 2, input, 80, &output, &length) == kIOReturnSuccess, output[40] == 0 else { return nil }
        return output
    }

    private func word(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        bytes[offset..<offset + 4].withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
    }

    /// The hottest CPU core in °C, or nil on a Mac without core temperatures this knows how to find.
    func cpuTemperature() -> Int? {
        var hottest: Float?
        for key in coreKeys {
            guard let reply = call(key: key, size: 4, command: 5) else { continue }
            let value = reply[48..<52].withUnsafeBytes { $0.loadUnaligned(as: Float.self) }
            if value > 0, value < 150, value > hottest ?? 0 { hottest = value }  // a sensor that is off reads 0 or nonsense
        }
        return hottest.map { Int($0.rounded()) }
    }

    /// The memory in use, in bytes: app memory, wired and compressed. Files the system only caches don't count.
    func memoryUsed() -> UInt64? {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { host_statistics64(host, HOST_VM_INFO64, $0, &count) }
        }
        guard result == KERN_SUCCESS else { return nil }
        var pages = -Int64(stats.purgeable_count) - Int64(stats.external_page_count)
        for part in [stats.active_count, stats.inactive_count, stats.speculative_count, stats.wire_count, stats.compressor_page_count] {
            pages += Int64(part)
        }
        return UInt64(max(pages, 0)) * UInt64(vm_kernel_page_size)
    }

    func memoryPercent() -> Int? {
        memoryUsed().map { Int((Double($0) / Double(ProcessInfo.processInfo.physicalMemory) * 100).rounded()) }
    }

    /// The apps using the most memory, biggest first. A helper process counts toward the app it lives inside, and
    /// processes that belong to the system or to another user can't be read, so they are left out.
    func topMemoryApps(_ limit: Int) -> [(name: String, bytes: UInt64)] {
        var pids = [pid_t](repeating: 0, count: 8192), path = [CChar](repeating: 0, count: 4096)
        let count = Int(proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size)))
        var totals: [String: UInt64] = [:]
        for pid in pids.prefix(max(count, 0)) {
            var usage = rusage_info_v4()
            let read = withUnsafeMutablePointer(to: &usage) {
                $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
            }
            guard read == 0, proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { continue }
            // ".../Google Chrome.app/Contents/Frameworks/.../Google Chrome Helper.app/..." counts as "Google Chrome".
            let parts = String(cString: path).split(separator: "/")
            let name = parts.first { $0.hasSuffix(".app") }.map { String($0.dropLast(4)) } ?? String(parts.last ?? "")
            totals[name, default: 0] += usage.ri_phys_footprint
        }
        return totals.sorted { $0.value > $1.value }.prefix(limit).map { (name: $0.key, bytes: $0.value) }
    }
}

/// What the menu bar shows. Kept to compare with the next one, so an unchanged bar isn't drawn again.
struct Bar: Equatable {
    struct Item: Equatable {
        var logo: NSImage?
        var value: String
        var color: NSColor?  // nil for the menu bar's own text color
    }
    var items: [Item]
    var awake: Bool  // a cup in front while the Mac is kept awake
    var dark: Bool  // the menu bar's own text is light. The image has colors in it, so it can't be a template that follows by itself.
}

/// Each item's logo followed by its value, on one line.
func barImage(_ bar: Bar) -> NSImage {
    let font: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .medium)]
    let logoSize: CGFloat = 15, logoGap: CGFloat = 3, itemGap: CGFloat = 9, height: CGFloat = 22
    let cup = bar.awake ? NSImage(systemSymbolName: "cup.and.saucer.fill", accessibilityDescription: nil)?
        .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 12, weight: .semibold)) : nil
    let cupWidth = cup.map { $0.size.width + itemGap } ?? 0
    let widths = bar.items.map {
        ($0.logo == nil ? 0 : logoSize + logoGap) + ($0.value as NSString).size(withAttributes: font).width.rounded(.up)
    }
    let size = NSSize(width: cupWidth + widths.reduce(0, +) + itemGap * CGFloat(bar.items.count - 1), height: height)
    return NSImage(size: size, flipped: false) { _ in
        func recolor(_ rect: NSRect, _ color: NSColor?) {  // everything is drawn black first
            (color ?? (bar.dark ? .white : .black)).setFill()
            rect.fill(using: .sourceIn)
        }
        if let cup {
            let rect = NSRect(x: 0, y: (height - cup.size.height) / 2, width: cup.size.width, height: cup.size.height)
            cup.draw(in: rect)
            recolor(rect, nil)
        }
        var x = cupWidth
        for (item, width) in zip(bar.items, widths) {
            var textX = x
            if let logo = item.logo {
                let scale = min(logoSize / logo.size.width, logoSize / logo.size.height)  // the tools' logos are square, symbols aren't
                let fitted = NSSize(width: logo.size.width * scale, height: logo.size.height * scale)
                logo.draw(in: NSRect(x: x + (logoSize - fitted.width) / 2, y: (height - fitted.height) / 2,
                                     width: fitted.width, height: fitted.height))
                textX += logoSize + logoGap
            }
            let value = item.value as NSString
            value.draw(at: NSPoint(x: textX, y: (height - value.size(withAttributes: font).height) / 2), withAttributes: font)
            recolor(NSRect(x: x, y: 0, width: width, height: height), item.color)
            x += width + itemGap
        }
        return true
    }
}

let menuWidth: CGFloat = 290
let resetFormat: DateFormatter = { let f = DateFormatter(); f.setLocalizedDateFormatFromTemplate("EEEjmm"); return f }()
let timeFormat: DateFormatter = { let f = DateFormatter(); f.timeStyle = .short; return f }()
let countdownFormat: DateComponentsFormatter = {
    let f = DateComponentsFormatter()
    f.unitsStyle = .abbreviated
    f.allowedUnits = [.day, .hour, .minute]
    f.maximumUnitCount = 2
    return f
}()

func countdown(to date: Date) -> String {
    countdownFormat.string(from: max(0, date.timeIntervalSinceNow)) ?? ""
}

/// The time, with the weekday in front when it isn't today.
func asOf(_ date: Date) -> String {
    (Calendar.current.isDateInToday(date) ? timeFormat : resetFormat).string(from: date)
}

/// Posts a notification when a limit has risen past 80% or 95% since the last reading.
func notifyIfCrossed(_ limit: String, from old: Window?, to new: Window?) {
    guard let old, let new, [80, 95].contains(where: { old.percent < $0 && new.percent >= $0 }) else { return }
    let content = UNMutableNotificationContent()
    content.title = "\(limit) at \(new.percent)%"
    if let resets = new.resetsAt { content.body = "Resets in \(countdown(to: resets))." }
    UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
}

/// The red for a number that is over its limit, #D70015. It is deeper than the system's red, which next to Claude's
/// orange is hard to tell apart.
let deepRed = NSColor(srgbRed: 0xD7 / 255, green: 0, blue: 0x15 / 255, alpha: 1)

/// Green, then yellow, orange and red as usage gets closer to the limit.
func levelColor(_ percent: Int) -> NSColor {
    switch percent {
    case ..<50: return .systemGreen
    case ..<75: return .systemYellow
    case ..<90: return .systemOrange
    default: return deepRed
    }
}

// The dropdown is built from plain AppKit views, each time it opens.

func font(_ size: CGFloat, _ weight: NSFont.Weight = .regular, rounded: Bool = false) -> NSFont {
    let font = NSFont.monospacedDigitSystemFont(ofSize: size, weight: weight)  // digits of equal width
    guard rounded, let descriptor = font.fontDescriptor.withDesign(.rounded) else { return font }
    return NSFont(descriptor: descriptor, size: size) ?? font
}

/// A line of text. With `wrapAt`, a long one continues on the next line at that width.
func label(_ string: String, _ font: NSFont, _ color: NSColor = .secondaryLabelColor, wrapAt width: CGFloat? = nil) -> NSTextField {
    let field = width == nil ? NSTextField(labelWithString: string) : NSTextField(wrappingLabelWithString: string)
    field.font = font
    field.textColor = color
    field.isSelectable = false
    if let width { field.preferredMaxLayoutWidth = width }
    return field
}

func symbol(_ name: String, _ size: CGFloat, _ weight: NSFont.Weight, _ tint: NSColor) -> NSImageView {
    let view = NSImageView(image: NSImage(systemSymbolName: name, accessibilityDescription: nil)?
        .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: size, weight: weight)) ?? NSImage())
    view.contentTintColor = tint
    return view
}

/// Views side by side. A nil in the list is a gap that takes all the spare width.
func row(_ views: [NSView?], spacing: CGFloat = 5, alignment: NSLayoutConstraint.Attribute = .centerY) -> NSStackView {
    let stack = NSStackView(views: views.map { view in
        if let view { return view }
        let gap = NSView()
        gap.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
        return gap
    })
    stack.spacing = spacing
    stack.alignment = alignment
    return stack
}

/// Views above each other, each as wide as the column, with `inset` of space around them.
func column(_ views: [NSView], spacing: CGFloat, inset: NSEdgeInsets = NSEdgeInsetsZero) -> NSStackView {
    let stack = NSStackView(views: views)
    stack.orientation = .vertical
    stack.alignment = .leading
    stack.spacing = spacing
    stack.edgeInsets = inset
    for view in views {
        view.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -inset.left - inset.right).isActive = true
    }
    return stack
}

/// A view that draws itself with `paint`.
final class Drawing: NSView {
    let paint: (NSRect) -> Void

    init(_ paint: @escaping (NSRect) -> Void) {
        self.paint = paint
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        paint(bounds)
    }
}

/// A capsule filled to `percent`, colored by how close it is to the limit.
func levelBar(_ percent: Int, height: CGFloat) -> NSView {
    let bar = Drawing { bounds in
        NSColor.quaternaryLabelColor.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: height / 2, yRadius: height / 2).fill()
        levelColor(percent).setFill()
        let filled = NSRect(x: 0, y: 0, width: bounds.width * CGFloat(min(percent, 100)) / 100, height: bounds.height)
        NSBezierPath(roundedRect: filled, xRadius: height / 2, yRadius: height / 2).fill()
    }
    bar.heightAnchor.constraint(equalToConstant: height).isActive = true
    return bar
}

/// A card's top line: an icon, a title over a subtitle, and a big value at the right.
func heading(_ icon: NSView, _ title: String, _ subtitle: String, _ value: String) -> NSView {
    icon.widthAnchor.constraint(equalToConstant: 22).isActive = true
    icon.heightAnchor.constraint(equalToConstant: 22).isActive = true
    return row([icon, column([label(title, font(13, .semibold), .labelColor), label(subtitle, font(11))], spacing: 1),
                nil, label(value, font(22, .bold, rounded: true), .labelColor)], spacing: 10)
}

/// A smaller line inside a card: a symbol, a name, an optional note, and a value at the right.
func detail(_ symbolName: String, _ name: String, note: String? = nil, _ value: String) -> NSView {
    let note = note.map { label($0, font(11)) }
    note?.lineBreakMode = .byTruncatingTail
    note?.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)  // gives way when the line is full
    return row([symbol(symbolName, 10, .semibold, .secondaryLabelColor), label(name, font(11, .medium), .labelColor)]
               + (note.map { [$0] } ?? []) + [nil, label(value, font(13, .semibold, rounded: true), .labelColor)])
}

/// One more limit inside a card, in a rounded, faintly tinted box: its name, when it resets, its percentage and a bar.
func limitPanel(_ symbolName: String, _ name: String, _ limit: Window) -> NSView {
    let panel = Drawing { bounds in
        NSColor.labelColor.withAlphaComponent(0.06).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8).fill()
    }
    let content = column([detail(symbolName, name, note: limit.resetsAt.map { "· resets in \(countdown(to: $0))" }, "\(limit.percent)%"),
                          levelBar(limit.percent, height: 4)],
                         spacing: 6, inset: NSEdgeInsets(top: 8, left: 10, bottom: 8, right: 10))
    content.translatesAutoresizingMaskIntoConstraints = false
    panel.addSubview(content)
    NSLayoutConstraint.activate([
        content.topAnchor.constraint(equalTo: panel.topAnchor), content.bottomAnchor.constraint(equalTo: panel.bottomAnchor),
        content.leadingAnchor.constraint(equalTo: panel.leadingAnchor), content.trailingAnchor.constraint(equalTo: panel.trailingAnchor)])
    return panel
}

func card(_ rows: [NSView]) -> NSView {
    column(rows, spacing: 8, inset: NSEdgeInsets(top: 10, left: 14, bottom: 10, right: 14))
}

/// One tool in the dropdown: logo, name, weekly percentage with a bar colored by how close it is to the limit,
/// the reset time, and the 5-hour session limit when the service reports one.
func usageCard(_ source: Source) -> NSView {
    let week = source.reading?.week
    let logo = NSImageView(image: source.logo)
    logo.contentTintColor = source.tint ?? .labelColor
    logo.imageScaling = .scaleProportionallyUpOrDown
    var rows = [heading(logo, source.name, "Weekly limit", week.map { "\($0.percent)%" } ?? "–"), levelBar(week?.percent ?? 0, height: 6)]
    if let resets = week?.resetsAt {
        rows.append(label("Resets in \(countdown(to: resets)) · \(resetFormat.string(from: resets))", font(11)))
    }
    if let email = source.reading?.email {
        rows.append(label("Claude Desktop account: \(email)", font(11)))
    }
    if let reading = source.reading, reading.fromDesktop {
        rows.append(label("Claude Desktop · as of \(asOf(reading.at))", font(11)))
        if source.stale {
            rows.append(label("Right-click Claude’s own menu bar icon to refresh usage, then choose Refresh Now here.", font(11), wrapAt: menuWidth - 28))
        }
    } else if source.reading == nil && source.error == nil {
        rows.append(label("Checking…", font(11)))
    }
    if let session = source.reading?.session {
        rows.append(limitPanel("clock", "5-hour session", session))
    }
    for model in source.reading?.models ?? [] {
        rows.append(limitPanel("sparkles", "\(model.name) limit", model.week))
    }
    if let error = source.error {
        rows.append(row([symbol("exclamationmark.triangle.fill", 11, .regular, .systemOrange),
                         label(error + (source.reading.map { " · last updated \(asOf($0.at))" } ?? ""), font(11), .systemOrange,
                               wrapAt: menuWidth - 50)], alignment: .top))
    }
    return card(rows)
}

/// The Mac in the dropdown: the memory in use, the apps using the most of it, and the CPU temperature.
func systemCard(_ sensors: Sensors) -> NSView? {
    guard let used = sensors.memoryUsed(), let percent = sensors.memoryPercent() else { return nil }
    let size = { (bytes: UInt64) in ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .memory) }
    let apps = sensors.topMemoryApps(5).map { app -> NSView in
        let name = label(app.name, font(11), .labelColor)
        name.lineBreakMode = .byTruncatingTail
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)  // a long name gives way to the size
        return row([name, nil, label(size(app.bytes), font(11))])
    }
    var rows = [heading(symbol("memorychip", 15, .regular, .labelColor), "Memory",
                        "\(size(used)) of \(size(ProcessInfo.processInfo.physicalMemory)) used", "\(percent)%"),
                levelBar(percent, height: 6), column(apps, spacing: 3)]
    if let temperature = sensors.cpuTemperature() {
        rows.append(detail("thermometer.medium", "CPU temperature", "\(temperature)°"))
    }
    return card(rows)
}

/// A menu item showing `view`, as wide as the menu.
func menuItem(_ view: NSView) -> NSMenuItem {
    view.widthAnchor.constraint(equalToConstant: menuWidth).isActive = true
    view.frame.size = view.fittingSize
    let item = NSMenuItem()
    item.view = view
    return item
}

final class ClaudeCodexBar: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let sources = [Source("Claude", logo: "claude", tint: NSColor(srgbRed: 0xD9 / 255, green: 0x77 / 255, blue: 0x57 / 255, alpha: 1), fetchClaude),  // Claude's orange, #D97757
                   Source("Codex", logo: "openai", tint: nil, fetchCodex)]
    let sensors = Sensors()
    let memoryIcon = NSImage(systemSymbolName: "memorychip", accessibilityDescription: nil)?
        .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 12, weight: .medium))
    var caffeinate: Process?
    var appearanceObserver: NSKeyValueObservation?
    var timer: Timer?
    var checked = Date.distantPast  // when the usage check last started
    var shown: Bar?
    let showable = ["Claude", "Codex", "Temperature", "Memory"]  // each can be switched off under Show in Menu Bar

    func shows(_ name: String) -> Bool {
        !UserDefaults.standard.bool(forKey: "hide " + name)
    }

    @objc func toggleShown(_ item: NSMenuItem) {
        let hide = shows(item.title)
        guard !hide || showable.filter(shows).count > 1 else { return NSSound.beep() }  // an empty menu bar item can't be clicked
        UserDefaults.standard.set(hide, forKey: "hide " + item.title)
        resume()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert]) { _, _ in }
        // The menu bar's text flips between light and dark with the wallpaper; a colored image has to follow.
        appearanceObserver = statusItem.button?.observe(\.effectiveAppearance) { [weak self] _, _ in self?.renderBar() }
        statusItem.menu = NSMenu()
        statusItem.menu?.delegate = self  // filled in when it opens: see menuNeedsUpdate
        // Nobody sees the menu bar while the display is asleep, so everything stops until it wakes.
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(self, selector: #selector(pause), name: NSWorkspace.screensDidSleepNotification, object: nil)
        workspace.addObserver(self, selector: #selector(resume), name: NSWorkspace.screensDidWakeNotification, object: nil)
        if CommandLine.arguments.contains("--keep-awake") { toggleKeepAwake() }  // from build.sh, when it was on before the restart
        resume()
    }

    @objc func pause() {
        timer?.invalidate()
    }

    /// Every 5 seconds: the Mac's own readings, and the usage check when the last one is 5 minutes old.
    /// Once a minute is enough when neither of the Mac's readings is shown.
    @objc func resume() {
        let pace: TimeInterval = shows("Temperature") || shows("Memory") ? 5 : 60
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: pace, repeats: true) { [weak self] _ in self?.tick() }
        timer?.tolerance = pace / 5  // lets macOS run it together with other timers
        tick()
    }

    func tick() {
        if Date().timeIntervalSince(checked) >= 5 * 60 { refresh() }
        renderBar()
    }

    /// Keep Mac Awake: runs `caffeinate -dimsu` while on.
    @objc func toggleKeepAwake() {
        if caffeinate?.isRunning == true {
            caffeinate?.terminate()
            caffeinate = nil
        } else {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/caffeinate")
            // -w: caffeinate also stops by itself if this app quits or crashes
            process.arguments = ["-dimsu", "-w", String(ProcessInfo.processInfo.processIdentifier)]
            try? process.run()
            caffeinate = process
        }
        renderBar()
    }

    @objc func refresh() {
        checked = Date()
        for source in sources where !source.busy {
            source.busy = true
            DispatchQueue.global().async {
                let result = Result(catching: source.fetch)
                DispatchQueue.main.async {
                    source.busy = false
                    switch result {
                    case .success(let reading):
                        if let old = source.reading, old.account == reading.account {  // same account as before
                            notifyIfCrossed("\(source.name) weekly limit", from: old.week, to: reading.week)
                            notifyIfCrossed("\(source.name) 5-hour session", from: old.session, to: reading.session)
                        }
                        source.reading = reading
                        source.error = nil
                    case .failure(let error):
                        if (error as? Failure)?.discardPrevious == true { source.reading = nil }
                        source.error = (error as? Failure)?.message ?? error.localizedDescription
                    }
                    self.renderBar()
                }
            }
        }
    }

    func renderBar() {
        // Each tool's number in its own color, red from 90% as in the dropdown, and with a ? while it may be out of date.
        let tools = sources.filter { shows($0.name) }
        var items = tools.map { source in
            Bar.Item(logo: source.logo, value: source.reading.map { "\($0.week.percent)%" + (source.stale ? "?" : "") } ?? "–",
                     color: (source.reading?.week.percent ?? 0) >= 90 ? deepRed : source.tint)
        }
        var spoken = tools.map { "\($0.name) \($0.reading.map { "\($0.week.percent)%" } ?? "–")" + ($0.stale ? " (may be out of date)" : "") }
        // The Mac's own readings turn red too: the CPU from 95° and memory from 90%.
        if shows("Temperature"), let temperature = sensors.cpuTemperature() {
            items.append(Bar.Item(value: "\(temperature)°", color: temperature >= 95 ? deepRed : nil))
            spoken.append("CPU \(temperature) degrees")
        }
        if shows("Memory"), let memory = sensors.memoryPercent() {
            items.append(Bar.Item(logo: memoryIcon, value: "\(memory)%", color: memory >= 90 ? deepRed : nil))
            spoken.append("memory \(memory)% used")
        }
        if items.isEmpty { items = [Bar.Item(logo: sources[0].logo, value: "")] }  // e.g. only Temperature left, on a Mac without it
        let bar = Bar(items: items, awake: caffeinate?.isRunning == true,
                      dark: statusItem.button?.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua)
        guard bar != shown else { return }
        shown = bar
        statusItem.button?.image = barImage(bar)
        statusItem.button?.setAccessibilityLabel(  // the image has no text for VoiceOver
            spoken.joined(separator: ", ") + (bar.awake ? ", keeping your Mac awake" : ""))
    }

    /// The dropdown is built each time it opens, so nothing is spent on it while it is closed.
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        for source in sources {
            menu.addItem(menuItem(usageCard(source)))
        }
        if checked != .distantPast {
            menu.addItem(menuItem(column([label("Checked \(asOf(checked)) · checks every 5 minutes", font(11), .tertiaryLabelColor)],
                                         spacing: 0, inset: NSEdgeInsets(top: 0, left: 14, bottom: 6, right: 14))))
        }
        if let system = systemCard(sensors) {
            menu.addItem(.separator())
            menu.addItem(menuItem(system))
        }
        menu.addItem(.separator())
        menu.addItem(withTitle: "Refresh Now", action: #selector(refresh), keyEquivalent: "r").target = self
        let keepAwake = menu.addItem(withTitle: "Keep Mac Awake", action: #selector(toggleKeepAwake), keyEquivalent: "")
        keepAwake.target = self
        keepAwake.state = caffeinate?.isRunning == true ? .on : .off
        let show = menu.addItem(withTitle: "Show in Menu Bar", action: nil, keyEquivalent: "")
        show.submenu = NSMenu()
        for name in showable {
            let item = show.submenu?.addItem(withTitle: name, action: #selector(toggleShown), keyEquivalent: "")
            item?.target = self
            item?.state = shows(name) ? .on : .off
        }
        let openAtLogin = menu.addItem(withTitle: "Open at Login", action: #selector(toggleOpenAtLogin), keyEquivalent: "")
        openAtLogin.target = self
        openAtLogin.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(withTitle: "Quit ClaudeCodexBar", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    }

    @objc func toggleOpenAtLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            SMAppService.openSystemSettingsLoginItems()  // e.g. turned off in System Settings: let the user allow it there
        }
    }
}

#if USAGE_TESTS
runUsageTests()
#else
signal(SIGPIPE, SIG_IGN)  // a CLI that exits early must not take us down when we write to its stdin
let app = NSApplication.shared
let claudeCodexBar = ClaudeCodexBar()
app.delegate = claudeCodexBar
app.run()
#endif
