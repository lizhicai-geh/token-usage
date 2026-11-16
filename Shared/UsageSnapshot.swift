import Darwin
import Foundation

struct UsageSnapshot: Codable, Equatable, Sendable {
    var usage: AccountUsage?
    var fetchedAt: Date?
    var localToday: AccountUsage.DailyBucket?
    var localFetchedAt: Date?
    var accountUnavailable: Bool?
    var rateLimits: AccountRateLimits?
    var rateLimitsFetchedAt: Date?
    var rateLimitsUnavailable: Bool?

    static let widgetKind = "dev.codextoken.usage"
    static let refreshInterval: TimeInterval = 15 * 60

    func hasSameWidgetData(as other: Self) -> Bool {
        usage == other.usage && localToday == other.localToday &&
            (accountUnavailable == true) == (other.accountUnavailable == true) &&
            rateLimits == other.rateLimits &&
            (rateLimitsUnavailable == true) == (other.rateLimitsUnavailable == true)
    }

    static var directory: URL? {
        // Foundation returns the extension's sandbox home. Resolve the login
        // home so both processes address the same file.
        var record = passwd()
        var result: UnsafeMutablePointer<passwd>?
        var storage = [CChar](repeating: 0, count: 16_384)
        return storage.withUnsafeMutableBufferPointer { buffer in
            guard getpwuid_r(getuid(), &record, buffer.baseAddress, buffer.count, &result) == 0,
                  result != nil, let directory = record.pw_dir else { return nil }
            return URL(filePath: String(cString: directory), directoryHint: .isDirectory)
                .appending(path: "Library/Application Support/CodexTokenWidget", directoryHint: .isDirectory)
        }
    }

    static func load(in directory: URL? = Self.directory) -> Self? {
        guard let file = directory?.appending(path: "usage.json"),
              let data = try? Data(contentsOf: file) else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }

    func save(in directory: URL) throws {
        try JSONEncoder().encode(self).write(to: directory.appending(path: "usage.json"), options: .atomic)
    }
}
