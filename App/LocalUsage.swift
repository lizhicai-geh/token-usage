import CryptoKit
import Darwin
import Foundation

enum LocalUsage {
    private static let indexVersion = 2

    private static func codexHome(environment: [String: String]) -> URL {
        if let path = environment["CODEX_HOME"], path.hasPrefix("/") {
            return URL(filePath: path, directoryHint: .isDirectory)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appending(path: ".codex", directoryHint: .isDirectory)
    }

    static func readToday(environment: [String: String] = ProcessInfo.processInfo.environment) throws -> AccountUsage.DailyBucket? {
        try UsageStore.withLock("local-usage-index.lock") { directory in
            try readToday(
                codexHome: codexHome(environment: environment),
                indexFile: directory.appending(path: "local-usage-index.json"),
                date: .now, calendar: .localGregorian
            )
        }
    }

    static func readToday(codexHome: URL, indexFile: URL, date: Date, calendar: Calendar) throws -> AccountUsage.DailyBucket? {
        let start = calendar.startOfDay(for: date)
        let home = codexHome.standardizedFileURL.path
        let saved = (try? Data(contentsOf: indexFile)).flatMap { try? JSONDecoder().decode(Index.self, from: $0) }
        var index = Index(version: indexVersion, home: home, start: start)
        if let saved, saved.version == indexVersion, saved.home == home, saved.start == start {
            index = saved
        }

        for file in rollouts(in: codexHome, modifiedSince: start) {
            try index.readAppends(in: file, through: date)
        }

        let total = try index.total()
        if index != saved {
            try FileManager.default.createDirectory(
                at: indexFile.deletingLastPathComponent(),
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try JSONEncoder().encode(index).write(to: indexFile, options: .atomic)
        }
        return total.map { .init(startDate: calendar.usageDateKey(for: date), tokens: $0) }
    }

    private static func rollouts(in root: URL, modifiedSince date: Date) -> [URL] {
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .isRegularFileKey]
        return ["sessions", "archived_sessions"].flatMap { directory -> [URL] in
            let folder = root.appending(path: directory, directoryHint: .isDirectory)
            guard let entries = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles]) else {
                return []
            }
            return entries.compactMap { entry in
                guard let file = entry as? URL,
                      file.pathExtension == "jsonl",
                      file.lastPathComponent.hasPrefix("rollout-"),
                      let values = try? file.resourceValues(forKeys: keys),
                      values.isRegularFile == true,
                      let modified = values.contentModificationDate,
                      modified >= date else { return nil }
                return file
            }
        }
    }

    private struct Index: Codable, Equatable {
        private static let tokenMarker = Data("\"token_count\"".utf8)
        private static let responseMarker = Data("\"token_usage_record\"".utf8)

        let version: Int
        let home: String
        let start: Date
        var cursors: [String: Cursor] = [:]
        var responses: [String: Response] = [:]

        func total() throws -> UInt64? {
            var total: UInt64?
            func add(_ tokens: UInt64) throws {
                let (sum, overflow) = (total ?? 0).addingReportingOverflow(tokens)
                guard !overflow else { throw CocoaError(.fileReadCorruptFile) }
                total = sum
            }
            for response in responses.values where response.timestamp >= start {
                try add(response.tokens)
            }
            // A copied counter can also appear in a rollout that only contains counters.
            var seen = Set(cursors.values.lazy.filter(\.hasResponses).flatMap { $0.counters.keys })
            for (_, cursor) in cursors.sorted(by: { $0.key < $1.key }) where !cursor.hasResponses {
                for (reading, tokens) in cursor.counters where seen.insert(reading).inserted {
                    try add(tokens)
                }
            }
            return total
        }

        mutating func readAppends(in file: URL, through end: Date) throws {
            // The file may have moved to the archive since it was enumerated.
            guard let handle = try? FileHandle(forReadingFrom: file) else { return }
            defer { try? handle.close() }
            var attributes = stat()
            guard fstat(handle.fileDescriptor, &attributes) == 0, attributes.st_size >= 0 else {
                throw CocoaError(.fileReadUnknown)
            }
            let birth = attributes.st_birthtimespec
            let key = "\(attributes.st_dev):\(attributes.st_ino):\(birth.tv_sec):\(birth.tv_nsec)"
            let size = UInt64(attributes.st_size)
            var cursor = cursors[key] ?? Cursor()
            if try cursor.offset > size || Self.fingerprint(handle, before: cursor.offset) != cursor.fingerprint {
                // Re-read changed bytes while keeping usage observed before the rewrite.
                cursor.offset = 0
                cursor.previousTotal = nil
                cursor.fingerprint = nil
                cursors[key] = cursor
            }
            guard cursor.offset < size else { return }
            try handle.seek(toOffset: cursor.offset)
            try consumeAppends(in: handle, byteCount: size - cursor.offset, through: end, cursor: &cursor)
            cursor.fingerprint = try Self.fingerprint(handle, before: cursor.offset)
            cursors[key] = cursor
        }

        private mutating func consumeAppends(
            in handle: FileHandle, byteCount: UInt64, through end: Date, cursor: inout Cursor
        ) throws {
            let decoder = JSONDecoder()
            var remaining = byteCount
            var pending = Data()
            while remaining > 0,
                  let chunk = try handle.read(upToCount: Int(min(remaining, 64 * 1_024))),
                  !chunk.isEmpty {
                remaining -= UInt64(chunk.count)
                guard let newline = chunk.lastIndex(of: 0x0a) else {
                    pending.append(chunk)
                    continue
                }
                // Carry only the unfinished line forward. Its bytes stay outside the saved cursor.
                pending.append(contentsOf: chunk[...newline])
                guard consume(pending, through: end, cursor: &cursor, decoder: decoder) else { return }
                pending = Data(chunk.suffix(from: newline + 1))
            }
        }

        private mutating func consume(_ data: Data, through end: Date, cursor: inout Cursor, decoder: JSONDecoder) -> Bool {
            for line in data.split(separator: 0x0a, omittingEmptySubsequences: false).dropLast() {
                if (line.range(of: Self.tokenMarker) != nil || line.range(of: Self.responseMarker) != nil),
                   let event = try? decoder.decode(Event.self, from: line),
                   let (timestamp, usage) = event.reading {
                    guard timestamp <= end else { return false }
                    switch usage {
                    case let .response(id, tokens):
                        cursor.hasResponses = true
                        if responses[id].map({ timestamp < $0.timestamp }) ?? true {
                            responses[id] = Response(timestamp: timestamp, tokens: tokens)
                        }
                    case let .counter(total, last):
                        cursor.recordCounter(Reading(timestamp: timestamp, total: total, last: last), start: start)
                    }
                }
                cursor.offset += UInt64(line.count) + 1
            }
            return true
        }

        private static func fingerprint(_ file: FileHandle, before offset: UInt64) throws -> Data? {
            guard offset > 0 else { return nil }
            let length = min(offset, 128)
            try file.seek(toOffset: offset - length)
            guard let bytes = try file.read(upToCount: Int(length)), bytes.count == Int(length) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return Data(SHA256.hash(data: bytes))
        }
    }

    private struct Cursor: Codable, Equatable {
        var offset: UInt64 = 0
        var previousTotal: UInt64?
        var fingerprint: Data?
        var hasResponses = false
        var counters: [Reading: UInt64] = [:]

        mutating func recordCounter(_ reading: Reading, start: Date) {
            let previous = previousTotal
            previousTotal = reading.total
            guard reading.timestamp >= start, counters[reading] == nil else { return }
            // Cumulative values can repeat or reset after a rollback.
            counters[reading] = previous.flatMap { reading.total >= $0 ? reading.total - $0 : nil } ?? reading.last
        }
    }

    private struct Reading: Codable, Hashable {
        let timestamp: Date
        let total: UInt64
        let last: UInt64?
    }

    private struct Response: Codable, Equatable {
        let timestamp: Date
        let tokens: UInt64
    }

    private struct Event: Decodable {
        enum Usage {
            case response(id: String, tokens: UInt64)
            case counter(total: UInt64, last: UInt64?)
        }

        struct Payload: Decodable {
            struct Count: Decodable {
                let totalTokens: UInt64

                enum CodingKeys: String, CodingKey { case totalTokens = "total_tokens" }
            }

            struct CounterInfo: Decodable {
                let total: Count
                let last: Count?

                enum CodingKeys: String, CodingKey {
                    case total = "total_token_usage"
                    case last = "last_token_usage"
                }
            }

            let type: String?
            let info: CounterInfo?
            let responseID: String?
            let usage: Count?

            enum CodingKeys: String, CodingKey {
                case type, info, usage
                case responseID = "response_id"
            }
        }

        let timestamp: String
        let type: String
        let payload: Payload

        var reading: (Date, Usage)? {
            let usage: Usage
            switch type {
            case "token_usage_record":
                guard let id = payload.responseID, !id.isEmpty, let tokens = payload.usage?.totalTokens else { return nil }
                usage = .response(id: id, tokens: tokens)
            case "event_msg" where payload.type == "token_count":
                guard let counter = payload.info else { return nil }
                usage = .counter(total: counter.total.totalTokens, last: counter.last?.totalTokens)
            default:
                return nil
            }
            let date = (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(timestamp))
                ?? (try? Date.ISO8601FormatStyle().parse(timestamp))
            return date.map { ($0, usage) }
        }
    }
}
