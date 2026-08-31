import AppKit

@MainActor
final class StatusBarController: NSObject, NSMenuDelegate {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let store: UsageStore
    private let preferences: GovernorPreferences
    private let governor: GovernorCoordinator
    private let loginItemManager: LoginItemManager
    private let onRefresh: () -> Void
    private let onGovernorChanged: () -> Void

    init(
        store: UsageStore,
        preferences: GovernorPreferences,
        governor: GovernorCoordinator,
        loginItemManager: LoginItemManager,
        onRefresh: @escaping () -> Void,
        onGovernorChanged: @escaping () -> Void
    ) {
        self.store = store
        self.preferences = preferences
        self.governor = governor
        self.loginItemManager = loginItemManager
        self.onRefresh = onRefresh
        self.onGovernorChanged = onGovernorChanged
        super.init()
        configureStatusItem()
        rebuildMenu()
    }

    func refreshTitle() {
        statusItem.length = NSStatusItem.variableLength
        statusItem.button?.image = nil
        statusItem.button?.title = store.statusText
        statusItem.button?.toolTip = preferences.isManagedModeEnabled
            ? "Codex Usage · 托管已开启"
            : "Codex Usage · 自动动作已关闭"
        rebuildMenu()
    }

    private func configureStatusItem() {
        guard let button = statusItem.button else { return }
        button.image = nil
        button.imagePosition = .noImage
        button.title = store.statusText
        button.toolTip = "Codex Usage"
        AppLogger.write("status button created")
    }

    private func rebuildMenu() {
        let menu = NSMenu()
        menu.delegate = self

        let managedItem = NSMenuItem(
            title: MenuLabels.managedMode,
            action: #selector(toggleManagedMode),
            keyEquivalent: ""
        )
        managedItem.target = self
        managedItem.state = preferences.isManagedModeEnabled ? .on : .off
        menu.addItem(managedItem)

        if preferences.isManagedModeEnabled {
            let pauseTitle = preferences.isTemporarilyPaused ? "立即恢复托管" : "暂停托管 30 分钟"
            let pauseItem = NSMenuItem(title: pauseTitle, action: #selector(togglePause), keyEquivalent: "")
            pauseItem.target = self
            menu.addItem(pauseItem)
            menu.addItem(disabledItem("手动操作已登记任务或切换账号前，请先关闭总开关"))
        }

        menu.addItem(disabledItem(governor.statusMessage))
        if preferences.isManagedModeEnabled && !preferences.isControllerCalibrated {
            menu.addItem(disabledItem("安全锁：当前 Codex 版本尚未通过隔离校准"))
        }
        if let lag = governor.decision.limitingLagPercent {
            menu.addItem(disabledItem(String(format: "额度偏差：%+.1f%% · 并发上限 %d", lag, governor.decision.maxActive)))
        }
        if let error = governor.lastError {
            menu.addItem(disabledItem("托管错误：\(bounded(error))"))
        }
        let recoverableRuns = governor.recoverableQueueRuns
        for run in recoverableRuns {
            let actionTitle: String
            if governor.hasUnconsumedCheckpointReport(runID: run.runID) {
                actionTitle = "核验已报告回合…"
            } else {
                switch run.effectiveQueueState {
                case .quarantined:
                    actionTitle = "重新核验隔离回合…"
                case .queued:
                    actionTitle = "核验已排队回合…"
                case .prepared, .outcomeUnknown:
                    actionTitle = "核验或隔离未确认回合…"
                }
            }
            let resolveItem = NSMenuItem(
                title: "\(actionTitle) · …\(run.threadID.suffix(6))",
                action: #selector(resolveUncertainQueueOutcome(_:)),
                keyEquivalent: ""
            )
            resolveItem.target = self
            resolveItem.representedObject = QueueRunMenuIdentity(run.runID)
            resolveItem.isEnabled = !preferences.isManagedModeEnabled && !governor.isReconciling
            menu.addItem(resolveItem)
        }
        if !recoverableRuns.isEmpty && preferences.isManagedModeEnabled {
            menu.addItem(disabledItem("先关闭“托管自动切换”才能核验或隔离"))
        }

        let registeredThreadIDs = Set(governor.registeredThreadIDs)
        if !governor.rootThreads.isEmpty || !registeredThreadIDs.isEmpty {
            menu.addItem(.separator())
            menu.addItem(disabledItem("托管任务（勾选即确认可从当前检查点继续）"))
            if !preferences.isManagedModeEnabled {
                menu.addItem(disabledItem("总开关关闭中：可登记，但不会执行"))
            }

            let sortedThreads = governor.rootThreads.sorted { left, right in
                let leftRegistered = registeredThreadIDs.contains(left.id)
                let rightRegistered = registeredThreadIDs.contains(right.id)
                if leftRegistered != rightRegistered { return leftRegistered }
                return left.updatedAt > right.updatedAt
            }
            let visibleThreads = Array(sortedThreads.filter { registeredThreadIDs.contains($0.id) })
                + Array(sortedThreads.filter { !registeredThreadIDs.contains($0.id) }.prefix(6))
            for thread in visibleThreads {
                let item = NSMenuItem(
                    title: "\(statusSymbol(thread.status)) \(bounded(thread.name)) · …\(thread.id.suffix(6))",
                    action: #selector(toggleManagedThread(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.state = registeredThreadIDs.contains(thread.id) ? .on : .off
                item.representedObject = ThreadMenuIdentity(thread.id)
                menu.addItem(item)
            }

            let loadedIDs = Set(governor.rootThreads.map(\.id))
            for threadID in registeredThreadIDs.subtracting(loadedIDs).sorted() {
                let item = NSMenuItem(
                    title: "? 未加载任务 · …\(threadID.suffix(6))",
                    action: #selector(toggleManagedThread(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.state = .on
                item.representedObject = ThreadMenuIdentity(threadID)
                menu.addItem(item)
            }
        }

        menu.addItem(.separator())
        if let snapshot = store.snapshot {
            for line in snapshot.windowLines {
                menu.addItem(disabledItem(line))
            }
            menu.addItem(disabledItem(store.updatedAtText))
            if let planType = snapshot.planType, !planType.isEmpty {
                menu.addItem(disabledItem("账户：\(planType)"))
            }
        } else {
            menu.addItem(disabledItem(store.detailMessage))
        }
        if let detail = store.errorMessage, !detail.isEmpty {
            menu.addItem(disabledItem(detail))
        }

        menu.addItem(.separator())
        let refreshItem = NSMenuItem(
            title: store.isLoading ? "刷新中..." : "刷新额度与托管状态",
            action: #selector(refreshUsage),
            keyEquivalent: "r"
        )
        refreshItem.target = self
        refreshItem.isEnabled = !store.isLoading && !governor.isReconciling
        menu.addItem(refreshItem)

        let loginItem = NSMenuItem(
            title: "登录时启动",
            action: #selector(toggleLoginItem),
            keyEquivalent: ""
        )
        loginItem.target = self
        loginItem.state = loginItemManager.isEnabled ? .on : .off
        menu.addItem(loginItem)
        if loginItemManager.status == .requiresApproval {
            menu.addItem(disabledItem("登录启动需要在“系统设置”中批准"))
        }
        if let error = loginItemManager.errorMessage {
            menu.addItem(disabledItem("登录启动错误：\(bounded(error))"))
        }

        let openItem = NSMenuItem(
            title: "打开官方 Usage",
            action: #selector(openOfficialUsage),
            keyEquivalent: "o"
        )
        openItem.target = self
        menu.addItem(openItem)

        let logItem = NSMenuItem(title: "打开诊断日志", action: #selector(openLog), keyEquivalent: "")
        logItem.target = self
        menu.addItem(logItem)

        menu.addItem(.separator())
        let quitItem = NSMenuItem(title: "退出", action: #selector(quit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
        statusItem.menu = menu
    }

    func menuWillOpen(_ menu: NSMenu) {
        loginItemManager.refresh()
        onRefresh()
    }

    private func disabledItem(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    private func bounded(_ value: String) -> String {
        let line = value.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? value
        return String(line.prefix(72))
    }

    private func statusSymbol(_ status: ManagedThreadStatus) -> String {
        switch status {
        case .active: return "●"
        case .idle, .notLoaded: return "○"
        case .systemError: return "!"
        case .unknown: return "?"
        }
    }

    @objc private func toggleManagedMode() {
        preferences.toggleManagedMode()
        AppLogger.write("managed mode \(preferences.isManagedModeEnabled ? "enabled" : "disabled")")
        onGovernorChanged()
    }

    @objc private func togglePause() {
        if preferences.isTemporarilyPaused {
            preferences.clearPause()
        } else {
            preferences.pauseForThirtyMinutes()
        }
        onGovernorChanged()
    }

    @objc private func toggleManagedThread(_ sender: NSMenuItem) {
        guard let identity = sender.representedObject as? ThreadMenuIdentity else { return }
        governor.setThreadRegistered(
            identity.threadID,
            enabled: !governor.isThreadRegistered(identity.threadID)
        )
        onGovernorChanged()
    }

    @objc private func refreshUsage() {
        onRefresh()
    }

    @objc private func resolveUncertainQueueOutcome(_ sender: NSMenuItem) {
        guard let identity = sender.representedObject as? QueueRunMenuIdentity,
              !preferences.isManagedModeEnabled
        else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "确认核验这个托管回合？"
        alert.informativeText = "应用只会在本次 run 的唯一标记、设置、开始与终止证据完全闭合时释放。已报告或已经确认排队的回合无法证明时会继续保留全局活动槽；只有 prepared/结果未知回合可降为项目隔离。"
        alert.addButton(withTitle: "核验安全状态")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            _ = await governor.resolveUncertainQueueOutcome(runID: identity.runID)
            onGovernorChanged()
        }
    }

    @objc private func toggleLoginItem() {
        loginItemManager.setEnabled(!loginItemManager.isEnabled)
    }

    @objc private func openOfficialUsage() {
        store.openOfficialUsage()
    }

    @objc private func openLog() {
        guard let directory = try? AppLogger.applicationSupportDirectory() else { return }
        NSWorkspace.shared.activateFileViewerSelecting([directory.appendingPathComponent("CodexUsageBar.log")])
    }

    @objc private func quit() {
        NSApplication.shared.terminate(nil)
    }
}

private final class ThreadMenuIdentity: NSObject {
    let threadID: String

    init(_ threadID: String) {
        self.threadID = threadID
    }
}

private final class QueueRunMenuIdentity: NSObject {
    let runID: String

    init(_ runID: String) {
        self.runID = runID
    }
}
