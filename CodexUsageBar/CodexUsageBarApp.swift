import AppKit
import Combine

@main
@MainActor
final class CodexUsageBarApp: NSObject, NSApplicationDelegate {
    private var statusBarController: StatusBarController?
    private var store: UsageStore?
    private var client: CodexAppServerClient?
    private var coordinator: GovernorCoordinator?
    private var preferences: GovernorPreferences?
    private var loginItemManager: LoginItemManager?
    private var cancellables = Set<AnyCancellable>()
    private var refreshTimer: Timer?
    private var governorTimer: Timer?
    private var wakeObserver: NSObjectProtocol?
    private var reportObserver: NSObjectProtocol?

    static func main() {
        if let exitCode = GovernorReportCLI.exitCodeIfRequested(arguments: CommandLine.arguments) {
            exit(exitCode)
        }
        if let exitCode = ControllerCalibrationCLI.exitCodeIfRequested(arguments: CommandLine.arguments) {
            exit(exitCode)
        }
        let app = NSApplication.shared
        let delegate = CodexUsageBarApp()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard shouldRunAsSingleInstance() else { return }

        let client = CodexAppServerClient()
        let actionLease = GovernorActionLease()
        let usageProvider = CodexUsageProvider(
            client: client,
            onAuthorizationInvalidatedSynchronously: {
                actionLease.invalidate()
            },
            onAccountSessionInvalidated: { [weak self] accountChanged in
                DispatchQueue.main.async {
                    self?.store?.invalidateAccountSession()
                    self?.coordinator?.invalidateAccountSession(accountChanged: accountChanged)
                }
            },
            onQuotaSnapshotInvalidated: { [weak self] generation in
                DispatchQueue.main.async {
                    self?.store?.invalidateQuotaSnapshot(generation: generation)
                    self?.coordinator?.invalidateQuotaSnapshot()
                }
            }
        )
        let store = UsageStore(provider: usageProvider)
        let preferences = GovernorPreferences()
        let loginItemManager = LoginItemManager()
        let coordinator = GovernorCoordinator(
            preferences: preferences,
            actionLease: actionLease,
            threadProvider: CodexThreadProvider(client: client),
            settingsController: DesktopComposerSettingsController(),
            accountFingerprintProvider: { usageProvider.currentAccountFingerprint },
            accountFingerprintRefresher: {
                try await usageProvider.refreshAccountFingerprintForAuthorization()
            },
            quotaGenerationProvider: { usageProvider.currentQuotaGeneration }
        )
        let controller = StatusBarController(
            store: store,
            preferences: preferences,
            governor: coordinator,
            loginItemManager: loginItemManager,
            onRefresh: { [weak self] in self?.refreshAndReconcile(forcePolicy: true) },
            onGovernorChanged: { [weak self] in self?.reconcileGovernor(forcePolicy: true) }
        )

        self.client = client
        self.store = store
        self.preferences = preferences
        self.loginItemManager = loginItemManager
        self.coordinator = coordinator
        self.statusBarController = controller

        observeUIChanges(store: store, preferences: preferences, coordinator: coordinator, loginItemManager: loginItemManager)
        observeSystemEvents()

        refreshTimer = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshAndReconcile(forcePolicy: false) }
        }
        governorTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.reconcileGovernor(forcePolicy: false) }
        }

        loginItemManager.ensureEnabledWhenInstalled()
        refreshAndReconcile(forcePolicy: true)
    }

    func applicationWillTerminate(_ notification: Notification) {
        refreshTimer?.invalidate()
        governorTimer?.invalidate()
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
        }
        if let reportObserver {
            DistributedNotificationCenter.default().removeObserver(reportObserver)
        }
        cancellables.removeAll()
        store?.shutdown()
        client?.shutdown()
    }

    private func observeUIChanges(
        store: UsageStore,
        preferences: GovernorPreferences,
        coordinator: GovernorCoordinator,
        loginItemManager: LoginItemManager
    ) {
        let updates: [AnyPublisher<Void, Never>] = [
            store.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
            preferences.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
            coordinator.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
            loginItemManager.objectWillChange.map { _ in () }.eraseToAnyPublisher()
        ]

        Publishers.MergeMany(updates)
            .receive(on: RunLoop.main)
            .sink { [weak self] in
                DispatchQueue.main.async { self?.statusBarController?.refreshTitle() }
            }
            .store(in: &cancellables)

        store.$snapshot
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.reconcileGovernor(forcePolicy: false)
            }
            .store(in: &cancellables)
    }

    private func observeSystemEvents() {
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.refreshAndReconcile(forcePolicy: true) }
        }

        reportObserver = DistributedNotificationCenter.default().addObserver(
            forName: GovernorReportCLI.notificationName,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            Task { @MainActor in
                guard let self,
                      self.coordinator?.receiveReport(notification) == true
                else {
                    return
                }
                if let acknowledgementID = notification.userInfo?["acknowledgementID"] as? String {
                    DistributedNotificationCenter.default().postNotificationName(
                        GovernorReportCLI.acknowledgementName,
                        object: acknowledgementID,
                        userInfo: nil,
                        deliverImmediately: true
                    )
                }
                self.refreshAndReconcile(forcePolicy: true)
            }
        }
    }

    private func refreshAndReconcile(forcePolicy: Bool) {
        guard let store else { return }
        Task { @MainActor [weak self, weak store] in
            guard let self, let store else { return }
            await store.refresh()
            await self.coordinator?.reconcile(snapshot: store.snapshot, force: forcePolicy)
        }
    }

    private func reconcileGovernor(forcePolicy: Bool) {
        guard let store, let coordinator else { return }
        Task { @MainActor in
            await coordinator.reconcile(snapshot: store.snapshot, force: forcePolicy)
        }
    }

    private func shouldRunAsSingleInstance() -> Bool {
        guard let bundleIdentifier = Bundle.main.bundleIdentifier else { return true }

        let currentProcessID = ProcessInfo.processInfo.processIdentifier
        let hasOtherInstance = NSRunningApplication
            .runningApplications(withBundleIdentifier: bundleIdentifier)
            .contains { $0.processIdentifier != currentProcessID }

        guard !hasOtherInstance else {
            NSApplication.shared.terminate(nil)
            return false
        }
        return true
    }
}
