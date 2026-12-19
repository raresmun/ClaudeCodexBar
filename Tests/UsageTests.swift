import Foundation
import CryptoKit
import zlib

// A synthetic Chromium Simple Cache v5 entry. No Desktop files or account access.
private func little<T: FixedWidthInteger>(_ n: T) -> Data {
    withUnsafeBytes(of: n.littleEndian) { Data($0) }
}

private func footer(_ stream: Data, metadata: Bool = false) -> Data {
    let crc = stream.withUnsafeBytes { crc32(0, $0.bindMemory(to: UInt8.self).baseAddress, uInt(stream.count)) }
    return little(UInt64(0xf4fa6f45970d41d8)) + little(UInt32(metadata ? 3 : 1)) + little(UInt32(crc))
        + little(UInt32(metadata ? stream.count : 0)) + little(UInt32(0))
}

private func writeEntry(_ cache: URL, _ org: String, _ body: Data, time: String = "17:41:15",
                        query: String = "via=plan&pace=1", encoding: String = "identity") throws -> URL {
    let key = Data("1/0/https://claude.ai/api/organizations/\(org)/usage?\(query)".utf8)
    let name = Insecure.SHA1.hash(data: key).prefix(8).reversed().map { String(format: "%02x", $0) }.joined()
    let url = cache.appendingPathComponent(name + "_0")
    let meta = Data(("HTTP/1.1 200 OK\0date:Tue, 15 Dec 2026 \(time) GMT\0"
                     + "content-type:application/json\0content-encoding:\(encoding)\0\0").utf8)
    var entry = little(UInt64(0xfcfb6d1ba7725c30)) + little(UInt32(5)) + little(UInt32(key.count)) + Data(count: 8)
    entry += key + body + footer(body)
    entry += meta + Data(SHA256.hash(data: key)) + footer(meta, metadata: true)
    try entry.write(to: url)
    return url
}

func runUsageTests() {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let cache = root.appendingPathComponent("Cache/Cache_Data")
    let org = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa", other = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb"
    let now = ISO8601DateFormatter().date(from: "2026-12-15T17:45:00Z")!
    func cached() -> Reading? { desktopUsageCache(directory: cache, organization: org, now: now) }
    func desktop() -> Reading? { claudeDesktop(directory: root, now: now)?.reading }
    func sample(_ id: String, _ age: Int, _ weekly: Int) -> [String: Any] {
        ["org": id, "t": Int(now.timeIntervalSince1970 - Double(age)) * 1000, "u": ["sd": weekly, "fh": 15]]
    }
    func history(_ samples: [[String: Any]]) throws {
        try JSONSerialization.data(withJSONObject: ["version": 2, "samples": samples])
            .write(to: root.appendingPathComponent("plan-usage-history.json"))
    }
    let body = Data("""
        {"seven_day":{"utilization":32,"resets_at":"2026-12-17T23:00:00.102154+00:00"},
         "five_hour":{"utilization":21,"resets_at":"2026-12-15T21:00:00Z"},
         "limits":[{"kind":"weekly_scoped","percent":26,"scope":{"model":{"display_name":"Fable"}},
                    "resets_at":"2026-12-17T23:00:00Z"}]}
        """.utf8)
    do {
        try fm.createDirectory(at: cache, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        try JSONSerialization.data(withJSONObject: ["lastActiveOrgUuid": org]).write(to: root.appendingPathComponent("config.json"))
        try history([sample(other, 30, 93), sample(org, 11 * 3600, 12), sample(org, 12 * 3600, 8)])
        assert(desktop()?.week.percent == 12 && desktop()?.session == nil, "Newest active account history, expired session")
        let file = try writeEntry(cache, org, body)
        let reading = desktop()
        assert(reading?.week.percent == 32 && reading?.account == org && reading?.fromDesktop == true)
        assert(reading?.at == now - 225, "Use response date, not file or refresh time")
        assert(reading?.week.resetsAt != nil && reading?.session?.percent == 21 && reading?.models.first?.week.percent == 26)
        assert(desktopUsageCache(directory: cache, organization: other, now: now) == nil)
        assert(desktopUsageCache(directory: cache, organization: org, now: now + 5 * 3600)?.session == nil)
        assert(desktopUsageCache(directory: cache, organization: org, now: now + 3 * 86400) == nil, "Weekly reset already passed")
        assert(claudeDesktop(directory: root, now: now + 3 * 86400)?.reading == nil, "Do not revive pre-reset history")
        assert(desktopUsageCache(directory: cache, organization: org, now: now - 3600) == nil, "Future response")

        try history([sample(org, 30, 37)])
        assert(desktop()?.week.percent == 37, "Fresher history wins")
        let second = try writeEntry(cache, org, body, time: "17:43:00", query: "cedar_ember=1&skip_spend=1")
        assert(cached()?.at == now - 120, "Newest cache entry wins")
        try Data([0, 1, 2]).write(to: second)
        assert(cached()?.at == now - 225, "Ignore a truncated write")
        var corrupt = try Data(contentsOf: file)
        corrupt[corrupt.range(of: body)!.lowerBound + 1] ^= 1
        try corrupt.write(to: file)
        assert(cached() == nil && desktop()?.week.percent == 37, "Fallback on corrupt data")
        try history([sample(other, 20, 93), sample(org, -3600, 88)])
        assert(desktop() == nil, "No cross-account or future readings")
        try fm.removeItem(at: root.appendingPathComponent("config.json"))
        var partial = sample(other, 10, 0)
        partial["u"] = ["fh": 15]
        try history([sample(org, 60, 32), partial])
        assert(claudeDesktop(directory: root, now: now)?.organization == other && desktop() == nil,
               "Infer the correct account even when the most recent sample has no weekly number")
        assert(claudeLoginOrganization(["loggedIn": true, "orgId": org, "storedLoginOrganizationUuid": other.uppercased()]) == other,
               "A login's own organization, not the one .claude.json names")
        assert(claudeLoginOrganization(["loggedIn": true, "orgId": org]) == nil, "Unknown login organization")
        assert(claudeLoginOrganization(["loggedIn": false, "storedLoginOrganizationUuid": org]) == nil, "Signed out")

        let account = "cccccccc-cccc-4ccc-8ccc-cccccccccccc", otherAccount = "dddddddd-dddd-4ddd-8ddd-dddddddddddd"
        let profiles: [[String: Any]] = [["accountUuid": otherAccount, "organizationUuid": other, "emailAddress": "b@example.com"],
                                         ["accountUuid": account.uppercased(), "organizationUuid": org, "emailAddress": "a@example.com"]]
        assert(desktopEmail(account: account, organization: org, profiles: profiles) == "a@example.com", "The desktop account's email")
        assert(desktopEmail(account: account, organization: other, profiles: profiles) == nil, "Same account, other organization")
        assert(desktopEmail(account: otherAccount, organization: org, profiles: profiles) == nil, "Same organization, other account")
        assert(desktopEmail(account: nil, organization: org, profiles: profiles) == nil, "Desktop account unknown")

        if let zstd = ["/opt/homebrew/bin/zstd", "/usr/local/bin/zstd"].first(where: fm.isExecutableFile) {
            let process = Process(), input = Pipe(), output = Pipe()
            process.executableURL = URL(fileURLWithPath: zstd)
            process.arguments = ["-qc"]
            process.standardInput = input
            process.standardOutput = output
            try process.run()
            try input.fileHandleForWriting.write(contentsOf: body)
            try input.fileHandleForWriting.close()
            let compressed = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            assert(process.terminationStatus == 0)
            _ = try writeEntry(cache, org, compressed, encoding: "zstd")
            assert(cached()?.week.percent == 32, "Zstandard-compressed response")
        }
        print("Desktop usage tests passed")
    } catch { fatalError("Fixture setup failed: \(error)") }
}
