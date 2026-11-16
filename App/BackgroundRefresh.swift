import Darwin
import Foundation
import ServiceManagement

enum BackgroundRefresh {
    private static let label = "dev.codextoken.app.widget-refresh"
    private static let configurationKeys = ["CODEX_HOME", "CODEX_TOKEN_WIDGET_CLI", "PATH"]
    private static var agentFile: URL {
        FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/LaunchAgents/\(label).plist")
    }
    private static var domain: String { "gui/\(getuid())" }
    private static var serviceTarget: String { "\(domain)/\(label)" }

    static var needsApproval: Bool {
        SMAppService.statusForLegacyPlist(at: agentFile) == .requiresApproval
    }

    private static var configurationFile: URL? {
        UsageSnapshot.directory?.appending(path: "refresh-environment.json")
    }

    static func saveConfiguration() throws {
        guard let configurationFile else { throw CocoaError(.fileNoSuchFile) }
        let environment = ProcessInfo.processInfo.environment
        let configuration = environment.filter { configurationKeys.contains($0.key) }
        try UsageStore.withLock("usage.lock") { _ in
            try JSONEncoder().encode(configuration).write(to: configurationFile, options: .atomic)
        }
    }

    static func environment() -> [String: String] {
        let environment = ProcessInfo.processInfo.environment
        guard let configurationFile, let data = try? Data(contentsOf: configurationFile),
              let configuration = try? JSONDecoder().decode([String: String].self, from: data) else {
            return environment
        }
        return environment.merging(configuration.filter { configurationKeys.contains($0.key) }) { _, saved in saved }
    }

    static func register() throws {
        guard let executable = Bundle.main.executableURL else { throw CocoaError(.fileNoSuchFile) }
        let plist: [String: Any] = [
            "Label": label,
            "ProgramArguments": [executable.path, "--refresh-widget"],
            "AssociatedBundleIdentifiers": ["dev.codextoken.app"],
            "RunAtLoad": true,
            "StartInterval": 300
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try UsageStore.withLock("refresh-registration.lock") { _ in
            guard !needsApproval else { return }
            let loaded = try launchctl(["print", serviceTarget]) == 0
            if (try? Data(contentsOf: agentFile)) != data {
                try FileManager.default.createDirectory(at: agentFile.deletingLastPathComponent(),
                                                        withIntermediateDirectories: true)
                if loaded { try requireSuccess("bootout", serviceTarget) }
                try data.write(to: agentFile, options: .atomic)
            } else if loaded {
                return
            }
            guard !needsApproval else { return }
            try requireSuccess("bootstrap", domain, agentFile.path)
        }
    }

    private static func requireSuccess(_ arguments: String...) throws {
        let status = try launchctl(arguments)
        guard status == 0 || needsApproval else { throw POSIXError(.EIO) }
    }

    private static func launchctl(_ arguments: [String]) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(filePath: "/bin/launchctl")
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }
}
