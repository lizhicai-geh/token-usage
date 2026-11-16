import AppKit
import Combine
import ServiceManagement
import WidgetKit

@MainActor
final class UsageController: NSObject, NSApplicationDelegate, ObservableObject {
    @Published private(set) var snapshot: UsageSnapshot?
    @Published var selectedActivityDay: Date?
    @Published private var localError: String?
    @Published private var accountError: String?
    @Published private var rateLimitsError: String?
    @Published private var isRefreshingLocal = false
    @Published private var isRefreshingAccount = false
    @Published private var isRefreshingRateLimits = false
    @Published private(set) var backgroundRefreshNeedsApproval = false
    @Published private(set) var backgroundRefreshError: String?

    private let readAccount: @Sendable () async throws -> AccountUsage
    private let readRateLimits: @Sendable () async throws -> AccountRateLimits
    private let readLocal: @Sendable () async throws -> AccountUsage.DailyBucket?
    private let persist: ((inout UsageSnapshot) -> Void) throws -> UsageSnapshot
    private let reloadWidget: () -> Void
    private var refreshLoops: [Task<Void, Never>] = []
    private var widgetReloadTask: Task<Void, Never>?
    private var lastWidgetReload: ContinuousClock.Instant?
    private var isManuallyRefreshing = false

    var isRefreshing: Bool { isRefreshingLocal || isRefreshingAccount || isRefreshingRateLimits }
    var errorMessage: String? { localError ?? accountError ?? rateLimitsError }

    override convenience init() {
        self.init(environment: ProcessInfo.processInfo.environment)
    }

    convenience init(environment: [String: String]) {
        self.init(
            snapshot: .load(),
            readAccount: {
                try await Task.detached(priority: .utility) {
                    try AppServerClient.installed(environment: environment).readUsage()
                }.value
            },
            readLocal: {
                try await Task.detached(priority: .utility) {
                    try LocalUsage.readToday(environment: environment)
                }.value
            },
            readRateLimits: {
                try await Task.detached(priority: .utility) {
                    try AppServerClient.installed(environment: environment).readRateLimits()
                }.value
            },
            persist: { try UsageStore.update($0) },
            reloadWidget: {
                WidgetCenter.shared.reloadTimelines(ofKind: UsageSnapshot.widgetKind)
            }
        )
    }

    init(snapshot: UsageSnapshot?, readAccount: @escaping @Sendable () async throws -> AccountUsage,
         readLocal: @escaping @Sendable () async throws -> AccountUsage.DailyBucket?,
         readRateLimits: @escaping @Sendable () async throws -> AccountRateLimits,
         persist: @escaping ((inout UsageSnapshot) -> Void) throws -> UsageSnapshot,
         reloadWidget: @escaping () -> Void = {}) {
        self.snapshot = snapshot
        self.readAccount = readAccount
        self.readLocal = readLocal
        self.readRateLimits = readRateLimits
        self.persist = persist
        self.reloadWidget = reloadWidget
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        refreshLoops = [poll(refreshLocal), poll(refreshAccount), poll(refreshRateLimits)]
        Task {
            do {
                try await Task.detached(priority: .utility) {
                    try BackgroundRefresh.saveConfiguration()
                    try BackgroundRefresh.register()
                }.value
            } catch {
                backgroundRefreshError = String(localized: "无法启用小组件后台刷新：\(error.localizedDescription)")
            }
            backgroundRefreshNeedsApproval = BackgroundRefresh.needsApproval
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        backgroundRefreshNeedsApproval = BackgroundRefresh.needsApproval
    }

    func openBackgroundSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    func applicationWillTerminate(_ notification: Notification) {
        for loop in refreshLoops { loop.cancel() }
        widgetReloadTask?.cancel()
    }

    func refresh() async {
        await refreshAll(forceWidgetReload: true)
    }

    func refreshInBackground() async {
        let recent = Date.now.addingTimeInterval(-90)
        if let snapshot,
           let local = snapshot.localFetchedAt, local >= recent,
           let account = snapshot.fetchedAt, account >= recent,
           let limits = snapshot.rateLimitsFetchedAt, limits >= recent,
           snapshot.accountUnavailable != true, snapshot.rateLimitsUnavailable != true {
            return
        }
        await refreshAll(forceWidgetReload: false)
    }

    private func refreshAll(forceWidgetReload: Bool) async {
        guard !isManuallyRefreshing else { return }
        let previous = snapshot
        isManuallyRefreshing = true
        widgetReloadTask?.cancel()
        widgetReloadTask = nil
        defer { isManuallyRefreshing = false }

        async let local: Void = refreshLocal()
        async let account: Void = refreshAccount()
        async let rateLimits: Void = refreshRateLimits()
        _ = await (local, account, rateLimits)
        if let snapshot, forceWidgetReload || previous?.hasSameWidgetData(as: snapshot) != true {
            requestWidgetReload()
        }
    }

    func refreshLocal() async {
        guard !isRefreshingLocal else { return }
        isRefreshingLocal = true
        defer { isRefreshingLocal = false }

        let started = Date.now
        do {
            let local = try await readLocal()
            try updateSnapshot {
                guard $0.localFetchedAt.map({ $0 <= started }) ?? true else { return }
                $0.localToday = local
                $0.localFetchedAt = started
            }
            localError = nil
        } catch {
            localError = error.localizedDescription
        }
    }

    func refreshAccount() async {
        guard !isRefreshingAccount else { return }
        isRefreshingAccount = true
        defer { isRefreshingAccount = false }

        let started = Date.now
        let usage: AccountUsage
        do {
            usage = try await readAccount()
        } catch {
            accountError = error.localizedDescription
            try? updateSnapshot {
                guard $0.fetchedAt.map({ $0 <= started }) ?? true else { return }
                $0.accountUnavailable = true
            }
            return
        }

        do {
            try updateSnapshot {
                guard $0.fetchedAt.map({ $0 <= started }) ?? true else { return }
                $0.usage = usage
                $0.fetchedAt = started
                $0.accountUnavailable = false
            }
            accountError = nil
        } catch {
            accountError = error.localizedDescription
        }
    }

    func refreshRateLimits() async {
        guard !isRefreshingRateLimits else { return }
        isRefreshingRateLimits = true
        defer { isRefreshingRateLimits = false }

        let started = Date.now
        let limits: AccountRateLimits
        do {
            limits = try await readRateLimits()
        } catch {
            rateLimitsError = String(localized: "额度查询失败：\(error.localizedDescription)")
            try? updateSnapshot {
                guard $0.rateLimitsFetchedAt.map({ $0 <= started }) ?? true else { return }
                $0.rateLimitsUnavailable = true
            }
            return
        }

        do {
            try updateSnapshot {
                guard $0.rateLimitsFetchedAt.map({ $0 <= started }) ?? true else { return }
                $0.rateLimits = limits
                $0.rateLimitsFetchedAt = started
                $0.rateLimitsUnavailable = false
            }
            rateLimitsError = nil
        } catch {
            rateLimitsError = String(localized: "额度保存失败：\(error.localizedDescription)")
        }
    }

    private func updateSnapshot(_ update: (inout UsageSnapshot) -> Void) throws {
        let updated = try persist(update)
        let widgetDataChanged = snapshot.map { !updated.hasSameWidgetData(as: $0) } ?? true
        snapshot = updated
        if widgetDataChanged { scheduleWidgetReload() }
    }

    private func scheduleWidgetReload() {
        guard !isManuallyRefreshing, widgetReloadTask == nil else { return }
        let clock = ContinuousClock()
        // Combine nearby writes and give WidgetKit time between automatic requests.
        let deadline = max(clock.now + .seconds(2), lastWidgetReload.map { $0 + .seconds(300) } ?? clock.now)
        widgetReloadTask = Task { [weak self] in
            do { try await clock.sleep(until: deadline) } catch { return }
            guard !Task.isCancelled, let self else { return }
            widgetReloadTask = nil
            requestWidgetReload()
        }
    }

    private func requestWidgetReload() {
        lastWidgetReload = ContinuousClock().now
        reloadWidget()
    }

    private func poll(_ refresh: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        Task {
            let clock = ContinuousClock()
            while !Task.isCancelled {
                let nextRefresh = clock.now + .seconds(60)
                await refresh()
                do {
                    try await clock.sleep(until: nextRefresh)
                } catch {
                    break
                }
            }
        }
    }
}
