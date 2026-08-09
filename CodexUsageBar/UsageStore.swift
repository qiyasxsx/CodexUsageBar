import AppKit
import Foundation

@MainActor
final class UsageStore: ObservableObject {
    @Published private(set) var snapshot: UsageSnapshot?
    @Published private(set) var isLoading = false
    @Published private(set) var errorMessage: String?

    private let provider: UsageProvider
    private let timeFormatter: DateFormatter
    private var refreshGeneration = 0
    private var updateTask: Task<Void, Never>?

    init(provider: UsageProvider) {
        self.provider = provider
        self.timeFormatter = DateFormatter()
        self.timeFormatter.locale = Locale(identifier: "zh_CN")
        self.timeFormatter.dateFormat = "HH:mm"

        if let updateSource = provider as? UsageUpdateSource {
            let updates = updateSource.updates
            updateTask = Task { [weak self] in
                for await snapshot in updates {
                    guard !Task.isCancelled else {
                        return
                    }
                    self?.applyPushedSnapshot(snapshot)
                }
            }
        }
    }

    var statusText: String {
        if isLoading, snapshot == nil {
            return "w--"
        }

        if let snapshot {
            return snapshot.menuBarText
        }

        return "w--"
    }

    var updatedAtText: String {
        guard let snapshot else {
            return "尚未成功更新"
        }

        return "官方数据：\(timeFormatter.string(from: snapshot.sourceLoggedAt))"
    }

    var detailMessage: String {
        if let errorMessage, snapshot == nil {
            return errorMessage
        }

        if snapshot == nil {
            return "正在读取 Usage..."
        }

        if let errorMessage {
            return errorMessage
        }

        return ""
    }

    func refresh() async {
        guard !isLoading else {
            return
        }

        refreshGeneration += 1
        let generation = refreshGeneration
        isLoading = true
        defer {
            if generation == refreshGeneration {
                isLoading = false
            }
        }

        do {
            let nextSnapshot = try await provider.fetchUsage()
            guard generation == refreshGeneration else {
                return
            }

            applyPushedSnapshot(nextSnapshot)
        } catch {
            guard generation == refreshGeneration else {
                return
            }

            snapshot = nil
            errorMessage = (error as? LocalizedError)?.errorDescription ?? "无法读取 Usage"
        }
    }

    func shutdown() {
        updateTask?.cancel()
        updateTask = nil
        (provider as? UsageLifecycleProvider)?.shutdown()
    }

    private func applyPushedSnapshot(_ nextSnapshot: UsageSnapshot) {
        if let currentSnapshot = snapshot,
           nextSnapshot.sourceLoggedAt < currentSnapshot.sourceLoggedAt {
            return
        }

        snapshot = nextSnapshot
        errorMessage = nil
    }

    func openOfficialUsage() {
        guard let url = URL(string: "https://chatgpt.com/codex/usage") else {
            return
        }

        NSWorkspace.shared.open(url)
    }
}
