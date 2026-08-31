import Foundation
import ServiceManagement

@MainActor
final class LoginItemManager: ObservableObject {
    private let defaults: UserDefaults
    private let userSelectionKey = "loginItem.userSelectionMade"
    @Published private(set) var status: SMAppService.Status = SMAppService.mainApp.status
    @Published private(set) var errorMessage: String?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    var isEnabled: Bool {
        status == .enabled
    }

    var statusText: String {
        switch status {
        case .enabled:
            return "登录时启动：已开启"
        case .requiresApproval:
            return "登录时启动：需在系统设置批准"
        case .notFound:
            return "登录时启动：当前不可用"
        case .notRegistered:
            return "登录时启动：已关闭"
        @unknown default:
            return "登录时启动：未知"
        }
    }

    func refresh() {
        status = SMAppService.mainApp.status
    }

    func ensureEnabledWhenInstalled() {
        guard Bundle.main.bundleURL.path.contains("/Applications/") else {
            refresh()
            return
        }
        guard !defaults.bool(forKey: userSelectionKey) else {
            refresh()
            return
        }
        guard status == .notRegistered else {
            refresh()
            return
        }
        setEnabled(true)
    }

    func setEnabled(_ enabled: Bool) {
        // Record intent before talking to ServiceManagement. Even if macOS
        // rejects this attempt, a later manual launch must not silently undo
        // the user's explicit choice.
        defaults.set(true, forKey: userSelectionKey)
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
        refresh()
    }
}
