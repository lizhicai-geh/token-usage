import Darwin
import Foundation
import OSLog

if CommandLine.arguments.dropFirst().first == "--refresh-widget" {
    Task { @MainActor in
        let controller = UsageController(environment: BackgroundRefresh.environment())
        await controller.refreshInBackground()
        if let error = controller.errorMessage {
            Logger(subsystem: "dev.codextoken.app", category: "background-refresh").error("Refresh failed: \(error)")
        }
        exit(EXIT_SUCCESS)
    }
    dispatchMain()
}

CodexTokenApp.main()
