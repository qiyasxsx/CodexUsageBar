import Combine
import Foundation

@MainActor
final class GovernorCoordinator: ObservableObject {
    @Published private(set) var decision = GovernorDecision(
        state: .hold,
        fast: false,
        maxActive: 0,
        limitingBucketID: nil,
        limitingLagPercent: nil,
        limitingFloorPercent: nil,
        reason: "managed-disabled"
    )
    @Published private(set) var rootThreads: [ManagedThread] = []
    @Published private(set) var activeCount = 0
    @Published private(set) var statusMessage = "托管已关闭"
    @Published private(set) var lastError: String?
    @Published private(set) var isReconciling = false

    private let preferences: GovernorPreferences
    private let threadProvider: any CodexThreadProviding
    private let activityProvider: any RolloutActivityProviding
    private let settingsController: ThreadSettingsControlling
    private let turnEvidenceReader: any GovernedTurnEvidenceReading
    private let queueClient: any CodexQueueing
    private let persistence: GovernorPersistence
    private let desktopSessionProvider: @Sendable () -> String?
    private let controllerCalibrationTokenProvider: @Sendable () -> String?
    private let accountFingerprintProvider: @Sendable () -> String?
    private let accountFingerprintRefresher: @Sendable () async throws -> String?
    private let quotaGenerationProvider: @Sendable () -> UInt64?
    private let validatedQueueExecutableProvider: @Sendable (String) -> CodexExecutableIdentity?
    private let actionLease: GovernorActionLease
    private var observation: GovernorObservation?
    private var cancellables = Set<AnyCancellable>()

    init(
        preferences: GovernorPreferences,
        actionLease: GovernorActionLease = GovernorActionLease(),
        threadProvider: any CodexThreadProviding,
        activityProvider: any RolloutActivityProviding = RolloutActivityProvider(),
        settingsController: ThreadSettingsControlling,
        turnEvidenceReader: any GovernedTurnEvidenceReading = GovernedTurnEvidenceReader(),
        queueClient: any CodexQueueing = CodexQueueClient(),
        persistence: GovernorPersistence = GovernorPersistence(),
        desktopSessionProvider: @escaping @Sendable () -> String? = {
            CodexDesktopResolver.runningIdentity()?.calibrationSessionToken
        },
        controllerCalibrationTokenProvider: @escaping @Sendable () -> String? = {
            ControllerCalibrationIdentity.currentToken()
        },
        accountFingerprintProvider: @escaping @Sendable () -> String? = { nil },
        accountFingerprintRefresher: @escaping @Sendable () async throws -> String? = { nil },
        quotaGenerationProvider: @escaping @Sendable () -> UInt64? = { nil },
        validatedQueueExecutableProvider: @escaping @Sendable (String) -> CodexExecutableIdentity? = { token in
            guard let identity = CodexExecutableResolver.currentIdentity(useCache: false),
                  ControllerCalibrationIdentity.token(for: identity) == token
            else { return nil }
            return identity
        }
    ) {
        self.preferences = preferences
        self.actionLease = actionLease
        self.threadProvider = threadProvider
        self.activityProvider = activityProvider
        self.settingsController = settingsController
        self.turnEvidenceReader = turnEvidenceReader
        self.queueClient = queueClient
        self.persistence = persistence
        self.desktopSessionProvider = desktopSessionProvider
        self.controllerCalibrationTokenProvider = controllerCalibrationTokenProvider
        self.accountFingerprintProvider = accountFingerprintProvider
        self.accountFingerprintRefresher = accountFingerprintRefresher
        self.quotaGenerationProvider = quotaGenerationProvider
        self.validatedQueueExecutableProvider = validatedQueueExecutableProvider

        preferences.$isManagedModeEnabled
            .dropFirst()
            .sink { [actionLease] enabled in
                if !enabled { actionLease.invalidate() }
            }
            .store(in: &cancellables)
        preferences.$pauseUntil
            .dropFirst()
            .sink { [actionLease] pauseUntil in
                if let pauseUntil, pauseUntil > Date() { actionLease.invalidate() }
            }
            .store(in: &cancellables)
    }

    var registeredThreadIDs: [String] {
        guard let accountFingerprint = accountFingerprintProvider() else { return [] }
        return persistence.registeredThreadIDs(accountFingerprint: accountFingerprint)
    }

    var recoverableQueueRuns: [PendingGovernorRun] {
        let pendingRuns = persistence.pendingRuns
        let supersededRunIDs = Set(pendingRuns.compactMap(\.supersedesRunID))
        return pendingRuns.filter { !supersededRunIDs.contains($0.runID) }.sorted { lhs, rhs in
            if lhs.isQuarantined != rhs.isQuarantined {
                return !lhs.isQuarantined
            }
            return lhs.queuedAt < rhs.queuedAt
        }
    }

    func hasUnconsumedCheckpointReport(runID: String) -> Bool {
        persistence.reports.contains { !$0.consumed && $0.runID == runID }
    }

    func invalidateAccountSession(accountChanged: Bool) {
        actionLease.invalidate()
        if accountChanged { preferences.clearControllerCalibration() }
        setHold(
            reason: accountChanged ? "account-changed" : "account-session-unavailable",
            message: accountChanged
                ? "Codex 账号已变化；托管校准已清除并停止新回合"
                : "账号会话暂不可验证；已停止新回合"
        )
    }

    func invalidateQuotaSnapshot() {
        actionLease.invalidate()
        setHold(reason: "usage-refreshing", message: "额度发生变化，完整核验前不启动新回合")
    }

    func isThreadRegistered(_ threadID: String) -> Bool {
        guard let accountFingerprint = accountFingerprintProvider() else { return false }
        return persistence.isRegistered(threadID, accountFingerprint: accountFingerprint)
    }

    func setThreadRegistered(_ threadID: String, enabled: Bool) {
        if !enabled {
            // Cancelling a single registration is also an emergency stop for
            // any settings/queue action currently targeting it.
            actionLease.invalidate()
        }
        do {
            try persistence.setRegistered(
                threadID,
                enabled,
                accountFingerprint: accountFingerprintProvider()
            )
            lastError = nil
            statusMessage = enabled
                ? "已登记托管任务；总开关开启后自动续跑"
                : "已取消登记；已启动回合结束后不再续跑"
        } catch {
            lastError = error.localizedDescription
            statusMessage = "任务登记无法持久化，托管保持 Hold"
        }
    }

    /// Explicit recovery for a crash/unknown queue boundary. Exact evidence
    /// releases the run. Otherwise the task is unregistered and converted to
    /// a project-scoped quarantine tombstone: other projects may continue,
    /// but this project remains blocked in case a delayed accepted turn starts.
    func resolveUncertainQueueOutcome(runID: String) async -> Bool {
        guard !preferences.isManagedModeEnabled, !isReconciling,
              let run = recoverableQueueRuns.first(where: { $0.runID == runID })
        else {
            statusMessage = "请先关闭“托管自动切换”，再解除待确认队列状态"
            return false
        }
        isReconciling = true
        actionLease.invalidate()
        defer { isReconciling = false }

        var canonicalProjectKey = (
            run.projectIdentityVersion == ProjectIdentity.currentSchemeVersion
                && ProjectIdentity.isCanonicalWorktreeKey(run.projectKey)
        ) ? run.projectKey : nil
        do {
            let discovery = try await discoverThreads(
                additionalThreadIDs: [run.threadID],
                additionalProjectKeys: [run.projectKey]
            )
            rootThreads = discovery.roots
            let appThread = discovery.allThreads.first(where: { $0.id == run.threadID })
            let rolloutThread = discovery.activity.threads.first(where: { $0.id == run.threadID })
            if let appThread, appThread.hasResolvedProjectIdentity {
                canonicalProjectKey = appThread.projectKey
            } else if let rolloutThread, rolloutThread.metadata.hasResolvedProjectIdentity {
                canonicalProjectKey = rolloutThread.metadata.projectKey
            }

            let appServerAllowsRelease = appThread.map {
                $0.status == .idle && !$0.needsUser
            } ?? true
            if appServerAllowsRelease,
               rolloutThread?.lifecycle == .terminal,
               run.requestedSettings != nil,
               run.turnEvidenceBaseline != nil
            {
                let verification = try await verifyGovernedTurn(for: run)
                switch verification {
                case .verified, .aborted:
                    guard try persistence.resolveUncertainRunAndUnregister(runID: runID) else {
                        statusMessage = "待确认队列状态已变化，请刷新后重试"
                        return false
                    }
                    lastError = nil
                    setHold(
                        reason: "managed-disabled",
                        message: "已核验本次回合结束并释放项目锁；任务登记保持关闭"
                    )
                    return true
                case .pending:
                    break
                case let .invalid(detail):
                    preferences.clearControllerCalibration()
                    AppLogger.write("manual queue recovery evidence failed for thread \(run.threadID): \(detail)")
                }
            }
        } catch {
            // Discovery/evidence failure may still be safely reduced to a
            // canonical project tombstone. It never authorizes another turn.
            lastError = error.localizedDescription
        }

        // A successful `codex queue` return is not an ambiguous queue
        // boundary. Until this exact run's marker and terminal are proven it
        // must continue reserving a global slot; converting it to a lightweight
        // project quarantine could overbook when task_started arrives late.
        if run.effectiveQueueState == .queued {
            statusMessage = "已确认排队的回合尚未证明结束；继续保留活动槽，不会隔离或重放"
            return false
        }

        guard let canonicalProjectKey else {
            statusMessage = "未确认回合无法对应到唯一 Git 工作树，必须保持全局 Hold"
            return false
        }
        do {
            guard try persistence.quarantineUncertainRunAndUnregister(
                runID: runID,
                canonicalProjectKey: canonicalProjectKey
            ) else {
                statusMessage = "待确认队列状态已变化，请刷新后重试"
                return false
            }
            lastError = nil
            setHold(
                reason: "managed-disabled",
                message: "已隔离未确认回合并取消登记；该项目继续锁定，其他项目可托管"
            )
            return true
        } catch {
            lastError = error.localizedDescription
            statusMessage = "隔离状态无法持久化，队列 Hold 保持不变"
            return false
        }
    }

    func reconcile(snapshot: UsageSnapshot?, force: Bool = false) async {
        // This runs before the in-flight guard so a menu click invalidates the
        // AX/queue callbacks of the currently reconciling action immediately.
        if !preferences.canAct {
            actionLease.invalidate()
        }
        guard !isReconciling else { return }
        isReconciling = true
        // Bind this reconciliation to a lease before its first suspension.
        // Any quota/account/UI invalidation during discovery must invalidate
        // this exact run; creating the lease after discovery would let a stale
        // snapshot accidentally acquire a fresh authorization generation.
        let leaseGeneration = actionLease.begin()
        defer {
            actionLease.finish(leaseGeneration)
            isReconciling = false
        }

        preferences.clearExpiredPauseIfNeeded()

        if !preferences.isManagedModeEnabled, !force, !rootThreads.isEmpty {
            setHold(reason: "managed-disabled", message: "自动动作已关闭；可查看额度和登记任务")
            return
        }

        let discovery: GovernorDiscovery
        do {
            discovery = try await discoverThreads()
            rootThreads = discovery.roots
            lastError = nil
        } catch {
            lastError = error.localizedDescription
            if preferences.isManagedModeEnabled {
                setHold(reason: "thread-discovery-failed", message: "任务活动状态不可验证，已停止新回合")
            } else {
                setHold(reason: "managed-disabled", message: "托管已关闭；任务列表暂不可读")
            }
            AppLogger.write("governor discovery failed: \(error.localizedDescription)")
            return
        }

        guard preferences.isManagedModeEnabled else {
            setHold(reason: "managed-disabled", message: "自动动作已关闭；可查看额度和登记任务")
            return
        }
        guard !preferences.isTemporarilyPaused else {
            setHold(reason: "temporarily-paused", message: "托管已暂停 30 分钟")
            return
        }
        guard !preferences.isCalibrationInterlocked else {
            setHold(reason: "calibration-interlock", message: "控制器正在安装或隔离校准，自动动作已锁定")
            return
        }
        if let persistenceError = persistence.healthError {
            lastError = persistenceError.localizedDescription
            setHold(reason: "persistence-unavailable", message: "托管状态不可安全读取，已停止新回合")
            return
        }
        guard let snapshot else {
            setHold(reason: "usage-unavailable", message: "额度不可读，已停止新回合")
            return
        }
        guard quotaGenerationProvider().map({ $0 == snapshot.quotaGeneration }) != false else {
            setHold(reason: "usage-refreshing", message: "额度快照已被更新通知取代，完整核验前不启动新回合")
            return
        }
        guard accountFingerprintProvider() == snapshot.accountFingerprint else {
            setHold(reason: "account-session-mismatch", message: "额度账号与当前 Desktop 会话不一致，已停止新回合")
            return
        }
        guard let validatedCalibrationToken = preferences.validatedControllerCalibrationToken(
            accountFingerprint: snapshot.accountFingerprint
        ) else {
            setHold(reason: "controller-not-calibrated", message: "控制器尚未通过当前 Codex 版本及账号校准")
            return
        }
        guard let expectedQueueExecutable = validatedQueueExecutableProvider(validatedCalibrationToken)
        else {
            preferences.clearControllerCalibration()
            setHold(reason: "controller-not-calibrated", message: "Codex CLI 已变化，必须重新隔离校准")
            return
        }
        let supersededRunIDs: [String]
        do {
            supersededRunIDs = try persistence.consumeSupersededReports()
        } catch {
            lastError = error.localizedDescription
            setHold(reason: "persistence-unavailable", message: "托管状态无法持久化，已停止新回合")
            return
        }
        if !supersededRunIDs.isEmpty {
            AppLogger.write("suppressed superseded governor reports: \(supersededRunIDs.joined(separator: ","))")
        }
        if let unresolved = persistence.unresolvedQueueOutcomeRuns.first {
            setHold(
                reason: "queue-outcome-unknown",
                message: "队列结果待人工确认，已停止自动续跑（\(unresolved.threadID)）"
            )
            return
        }
        let inFlightRuns = persistence.inFlightPendingRuns.filter { !$0.isQuarantined }
        let pendingRuns = persistence.pendingRuns
        guard pendingRuns.filter({ !$0.isQuarantined }).allSatisfy({
            $0.accountFingerprint == snapshot.accountFingerprint
        }) else {
            setHold(
                reason: "pending-account-mismatch",
                message: "存在其他或旧账号的待确认回合；请关闭托管后从菜单核验，或切回原账号"
            )
            return
        }
        let rootsByID = Dictionary(uniqueKeysWithValues: rootThreads.map { ($0.id, $0) })
        guard inFlightRuns.allSatisfy({ run in
            guard let thread = rootsByID[run.threadID] else { return false }
            return thread.hasResolvedProjectIdentity && run.projectKey == thread.projectKey
        }) else {
            setHold(
                reason: "inflight-project-identity-mismatch",
                message: "旧回合的项目身份无法与当前工作树安全对应，已停止自动续跑"
            )
            return
        }
        let appServerReserved = conservativelyReservedThreads(
            in: discovery.allThreads,
            governedRoots: rootThreads
        )
        guard appServerReserved.allSatisfy(\.hasResolvedProjectIdentity) else {
            setHold(
                reason: "active-project-identity-unresolved",
                message: "存在项目身份无法解析的活动或待处理任务，已停止自动续跑"
            )
            return
        }

        let policy = QuotaPolicy.evaluate(
            buckets: snapshot.buckets,
            history: persistence.turnHistory(accountFingerprint: snapshot.accountFingerprint),
            now: Date(),
            externalBlocked: snapshot.isRateLimitReached,
            // `force` refreshes discovery/UI state, but must never erase quota
            // hysteresis. Reset/window-set changes already bypass hysteresis
            // inside QuotaPolicy using explicit bucket identities.
            previousObservation: observation
        )
        observation = policy.observation
        decision = policy.decision

        guard decision.state != .hold else {
            statusMessage = "Hold · \(humanReason(decision.reason))"
            return
        }

        do {
            try requireActionAuthorized(
                leaseGeneration,
                quotaGeneration: snapshot.quotaGeneration
            )
            activeCount = discovery.activity.reservedThreadIDs
                .union(appServerReserved.map(\.id))
                .union(pendingRuns.filter(\.reservesConcurrencySlot).map(\.threadID))
                .count
            statusMessage = "\(decision.state.rawValue) · \(decision.fast ? "Fast" : "Standard") · \(activeCount)/\(decision.maxActive)"

            try await dispatchEligibleTasks(
                snapshot: snapshot,
                roots: rootThreads,
                appServerReserved: appServerReserved,
                activity: discovery.activity,
                leaseGeneration: leaseGeneration,
                maxActive: decision.maxActive,
                validatedCalibrationToken: validatedCalibrationToken,
                expectedQueueExecutable: expectedQueueExecutable
            )
        } catch {
            lastError = error.localizedDescription
            if let queueError = error as? CodexQueueError, queueError.isOutcomeUnknown {
                setHold(reason: "queue-outcome-unknown", message: "队列结果无法确认，已停止自动续跑")
            } else if !preferences.isManagedModeEnabled {
                setHold(reason: "managed-disabled", message: "自动动作已关闭；可查看额度和登记任务")
            } else if preferences.isTemporarilyPaused {
                setHold(reason: "temporarily-paused", message: "托管已暂停 30 分钟")
            } else if error is GovernorActionCancelledError || (error as? CodexQueueError) == .cancelled {
                setHold(reason: "action-cancelled", message: "托管动作已取消，未启动新回合")
            } else {
                setHold(reason: "thread-discovery-failed", message: "任务状态不可验证，已停止新回合")
            }
            AppLogger.write("governor reconcile failed: \(error.localizedDescription)")
        }
    }

    @discardableResult
    func receiveReport(_ notification: Notification) -> Bool {
        guard let report = GovernorReportCLI.parse(notification) else {
            AppLogger.write("rejected malformed governor report")
            return false
        }
        do {
            guard try persistence.receive(report) else {
                AppLogger.write("rejected stale governor report for thread \(report.threadID)")
                return false
            }
            statusMessage = "已收到任务检查点：\(report.status.rawValue)"
            return true
        } catch {
            lastError = error.localizedDescription
            statusMessage = "检查点无法持久化，托管保持 Hold"
            AppLogger.write("failed to persist governor report: \(error.localizedDescription)")
            return false
        }
    }

    private func dispatchEligibleTasks(
        snapshot: UsageSnapshot,
        roots: [ManagedThread],
        appServerReserved: [ManagedThread],
        activity: RolloutActivitySnapshot,
        leaseGeneration: UInt64,
        maxActive: Int,
        validatedCalibrationToken: String,
        expectedQueueExecutable: CodexExecutableIdentity
    ) async throws {
        let byID = Dictionary(uniqueKeysWithValues: roots.map { ($0.id, $0) })
        let lifecycleByID = Dictionary(uniqueKeysWithValues: activity.threads.map { ($0.id, $0.lifecycle) })
        let pendingByRunID = Dictionary(uniqueKeysWithValues: persistence.pendingRuns.map { ($0.runID, $0) })
        var requests: [ContinuationRequest] = []

        for report in persistence.reports where !report.consumed {
            try requireActionAuthorized(
                leaseGeneration,
                quotaGeneration: snapshot.quotaGeneration
            )
            guard let pending = pendingByRunID[report.runID] else { continue }

            // The report command runs inside the governed turn. Do not verify,
            // account quota, consume a terminal report, or start a successor
            // until rollout evidence proves that turn has actually ended and
            // a post-report quota snapshot has arrived.
            guard lifecycleByID[report.threadID] == .terminal else { continue }
            let verification = try await verifyGovernedTurn(for: pending)
            try requireActionAuthorized(
                leaseGeneration,
                quotaGeneration: snapshot.quotaGeneration
            )
            switch verification {
            case .pending:
                continue
            case .aborted:
                try persistence.consumeReportAndUnregister(
                    runID: report.runID,
                    threadID: report.threadID
                )
                statusMessage = "托管回合已中止；已取消该任务登记且不会自动续跑"
                continue
            case let .invalid(detail):
                preferences.clearControllerCalibration()
                AppLogger.write("governed turn evidence failed for thread \(pending.threadID): \(detail)")
                throw ThreadSettingsControllerError.verificationMismatch("\(detail)，已清除校准")
            case .verified:
                break
            }
            // Explicit unregistration is authoritative, but the pending run
            // remains a reservation until exact post-baseline evidence proves
            // it ended. This prevents an old terminal tail from freeing the
            // worktree while a delayed accepted turn is still starting.
            guard persistence.isRegistered(
                report.threadID,
                accountFingerprint: snapshot.accountFingerprint
            ) else {
                try persistence.consumeReport(runID: report.runID)
                continue
            }
            try requireActionAuthorized(
                leaseGeneration,
                threadID: report.threadID,
                quotaGeneration: snapshot.quotaGeneration
            )
            guard snapshot.buckets.allSatisfy({
                $0.sourceLoggedAt >= report.receivedAt.addingTimeInterval(5)
            }) else { continue }
            if !report.isQuotaAccounted {
                let settled = try persistence.accountReportQuota(
                    runID: report.runID,
                    currentBuckets: snapshot.buckets
                )
                guard settled else { continue }
            }
            switch report.status {
            case .continue:
                guard let thread = byID[report.threadID], lifecycleByID[thread.id] == .terminal else {
                    try persistence.consumeReportAndUnregister(
                        runID: report.runID,
                        threadID: report.threadID
                    )
                    statusMessage = "原任务已不可继续；已安全结束托管并取消登记"
                    continue
                }
                requests.append(
                    ContinuationRequest(
                        thread: thread,
                        nextStep: report.nextStep ?? "继续原任务",
                        complexity: report.complexity ?? .normal,
                        sourceRunID: report.runID
                    )
                )
            case .complete, .blocked, .needsUser:
                try persistence.consumeReportAndUnregister(
                    runID: report.runID,
                    threadID: report.threadID
                )
            }
        }

        let replaceableRunIDs = Set(requests.compactMap(\.sourceRunID))
        let currentPendingRuns = persistence.pendingRuns
        let blockingPendingRuns = currentPendingRuns.filter { !replaceableRunIDs.contains($0.runID) }
        let occupiedProjects = activity.reservedProjectKeys
            .union(appServerReserved.map(\.projectKey))
            .union(blockingPendingRuns.map(\.projectKey))
        let occupiedThreadIDs = activity.reservedThreadIDs
            .union(appServerReserved.map(\.id))
            .union(blockingPendingRuns.filter(\.reservesConcurrencySlot).map(\.threadID))
        activeCount = occupiedThreadIDs.count
        let availableSlots = max(0, maxActive - activeCount)
        let pendingThreadIDs = Set(currentPendingRuns.map(\.threadID))
        if requests.count < availableSlots {
            for thread in roots where requests.count < availableSlots {
                try requireActionAuthorized(
                    leaseGeneration,
                    quotaGeneration: snapshot.quotaGeneration
                )
                guard persistence.isRegistered(
                    thread.id,
                    accountFingerprint: snapshot.accountFingerprint
                ),
                      lifecycleByID[thread.id] == .terminal,
                      thread.status == .idle,
                      !thread.needsUser,
                      !occupiedProjects.contains(thread.projectKey),
                      !pendingThreadIDs.contains(thread.id),
                      !requests.contains(where: { $0.thread.id == thread.id })
                else {
                    continue
                }
                requests.append(
                    ContinuationRequest(
                        thread: thread,
                        nextStep: "检查原用户目标当前状态；若未完成则从安全检查点继续，已完成则直接报告 complete",
                        complexity: .normal,
                        sourceRunID: nil
                    )
                )
            }
        }

        var usedProjects = occupiedProjects
        var plannedRequests: [ContinuationRequest] = []
        for request in requests {
            try requireActionAuthorized(
                leaseGeneration,
                quotaGeneration: snapshot.quotaGeneration
            )
            guard plannedRequests.count < availableSlots,
                  !usedProjects.contains(request.thread.projectKey)
            else { continue }
            plannedRequests.append(request)
            usedProjects.insert(request.thread.projectKey)
        }

        // A quota delta is attributable only when no other active/reserved
        // turn exists and this dispatch plan contains exactly one new turn.
        // Concurrent runs share one snapshot baseline, so their later
        // cumulative deltas may settle the runs but must never train P90.
        let quotaLearningEligible = activeCount == 0
            && currentPendingRuns.allSatisfy { !$0.isQuarantined }
            && plannedRequests.count == 1
        for request in plannedRequests {
            try requireActionAuthorized(
                leaseGeneration,
                quotaGeneration: snapshot.quotaGeneration
            )
            try await dispatch(
                request,
                snapshot: snapshot,
                quotaLearningEligible: quotaLearningEligible,
                leaseGeneration: leaseGeneration,
                validatedCalibrationToken: validatedCalibrationToken,
                expectedQueueExecutable: expectedQueueExecutable
            )
        }
    }

    private func dispatch(
        _ request: ContinuationRequest,
        snapshot: UsageSnapshot,
        quotaLearningEligible: Bool,
        leaseGeneration: UInt64,
        validatedCalibrationToken: String,
        expectedQueueExecutable: CodexExecutableIdentity
    ) async throws {
        let expectedAccountFingerprint = snapshot.accountFingerprint
        let expectedQuotaGeneration = snapshot.quotaGeneration
        guard controllerCalibrationTokenProvider() == validatedCalibrationToken,
              accountFingerprintProvider() == expectedAccountFingerprint,
              let desktopSession = desktopSessionProvider()
        else {
            throw ThreadSettingsControllerError.desktopUnavailable
        }
        let controllerCalibrationToken = validatedCalibrationToken
        try requireActionAuthorized(
            leaseGeneration,
            threadID: request.thread.id,
            desktopSession: desktopSession,
            controllerCalibrationToken: controllerCalibrationToken,
            accountFingerprint: expectedAccountFingerprint,
            quotaGeneration: expectedQuotaGeneration
        )
        let threadBeforeSettings = try await requireDispatchableThread(
            request.thread.id,
            replaceableRunID: request.sourceRunID
        )
        try requireActionAuthorized(
            leaseGeneration,
            threadID: request.thread.id,
            desktopSession: desktopSession,
            controllerCalibrationToken: controllerCalibrationToken,
            accountFingerprint: expectedAccountFingerprint,
            quotaGeneration: expectedQuotaGeneration
        )

        let settings = RequestedThreadSettings(
            model: "gpt-5.6-sol",
            effort: request.complexity?.effort,
            fast: decision.fast
        )
        try await settingsController.apply(
            settings,
            to: request.thread.id,
            visibleTitle: threadBeforeSettings.name,
            shouldContinue: { [actionLease, persistence, desktopSessionProvider, controllerCalibrationTokenProvider, accountFingerprintProvider, quotaGenerationProvider] in
                actionLease.isValid(leaseGeneration)
                    && persistence.isRegistered(
                        request.thread.id,
                        accountFingerprint: expectedAccountFingerprint
                    )
                    && !ControllerCalibrationInterlock.isLocked
                    && desktopSessionProvider() == desktopSession
                    && controllerCalibrationTokenProvider() == controllerCalibrationToken
                    && accountFingerprintProvider() == expectedAccountFingerprint
                    && (quotaGenerationProvider().map { $0 == expectedQuotaGeneration } ?? true)
            }
        )
        try requireActionAuthorized(
            leaseGeneration,
            threadID: request.thread.id,
            desktopSession: desktopSession,
            controllerCalibrationToken: controllerCalibrationToken,
            accountFingerprint: expectedAccountFingerprint,
            quotaGeneration: expectedQuotaGeneration
        )

        // Capture the rollout fingerprint after the semantic Desktop settings
        // write/readback. The exact fingerprint is checked again under the
        // action-lease lock immediately before the external queue process
        // starts. This detects every rollout change observed by that point;
        // Desktop itself does not participate in the lock, so documentation
        // still requires one-click Off before manual task/account changes.
        let evidenceReader = turnEvidenceReader
        let turnEvidenceBaseline = try await Task.detached(priority: .utility) {
            try evidenceReader.captureBaseline(threadID: request.thread.id)
        }.value
        try requireActionAuthorized(
            leaseGeneration,
            threadID: request.thread.id,
            desktopSession: desktopSession,
            controllerCalibrationToken: controllerCalibrationToken,
            accountFingerprint: expectedAccountFingerprint,
            quotaGeneration: expectedQuotaGeneration
        )

        let runID = UUID().uuidString.lowercased()
        let run = PendingGovernorRun(
            runID: runID,
            threadID: request.thread.id,
            projectKey: threadBeforeSettings.projectKey,
            accountFingerprint: expectedAccountFingerprint,
            queuedAt: Date(),
            baseline: snapshot.buckets.map {
                QuotaBaseline(
                    bucketID: $0.id,
                    windowID: $0.windowID,
                    resetAt: $0.resetAt,
                    usedPercent: $0.usedPercent
                )
            },
            requestedSettings: settings,
            turnEvidenceBaseline: turnEvidenceBaseline,
            supersedesRunID: request.sourceRunID,
            quotaLearningEligible: quotaLearningEligible,
            queueState: .prepared
        )
        // This durable prepared record is the exactly-once crash barrier. No
        // external queue process may start unless the atomic write succeeds.
        try persistence.addPendingRun(run)

        guard isActionAuthorized(
            leaseGeneration,
            threadID: request.thread.id,
            desktopSession: desktopSession,
            controllerCalibrationToken: controllerCalibrationToken,
            accountFingerprint: expectedAccountFingerprint,
            quotaGeneration: expectedQuotaGeneration
        ) else {
            try persistence.removePendingRun(runID: runID)
            throw GovernorActionCancelledError()
        }

        do {
            _ = try await requireDispatchableThread(
                request.thread.id,
                reservedRunID: runID,
                expectedProjectKey: run.projectKey
            )
            guard try await accountFingerprintRefresher() == expectedAccountFingerprint else {
                throw GovernorActionCancelledError()
            }
            try requireActionAuthorized(
                leaseGeneration,
                threadID: request.thread.id,
                desktopSession: desktopSession,
                controllerCalibrationToken: controllerCalibrationToken,
                accountFingerprint: expectedAccountFingerprint,
                quotaGeneration: expectedQuotaGeneration
            )
            try await queueClient.enqueue(
                threadID: request.thread.id,
                message: continuationPrompt(runID: runID, threadID: request.thread.id, nextStep: request.nextStep),
                expectedExecutable: expectedQueueExecutable,
                shouldContinue: { [actionLease, persistence, desktopSessionProvider, controllerCalibrationTokenProvider, accountFingerprintProvider, quotaGenerationProvider] in
                    actionLease.isValid(leaseGeneration)
                        && persistence.isRegistered(
                            request.thread.id,
                            accountFingerprint: expectedAccountFingerprint
                        )
                        && !ControllerCalibrationInterlock.isLocked
                        && desktopSessionProvider() == desktopSession
                        && controllerCalibrationTokenProvider() == controllerCalibrationToken
                        && accountFingerprintProvider() == expectedAccountFingerprint
                        && (quotaGenerationProvider().map { $0 == expectedQuotaGeneration } ?? true)
                },
                startAuthorized: { [actionLease, persistence, desktopSessionProvider, controllerCalibrationTokenProvider, accountFingerprintProvider, quotaGenerationProvider, evidenceReader] operation in
                    let isExternallyAuthorized: @Sendable () -> Bool = {
                        persistence.isRegistered(
                            request.thread.id,
                            accountFingerprint: expectedAccountFingerprint
                        )
                            && !ControllerCalibrationInterlock.isLocked
                            && desktopSessionProvider() == desktopSession
                            && controllerCalibrationTokenProvider() == controllerCalibrationToken
                            && accountFingerprintProvider() == expectedAccountFingerprint
                            && (quotaGenerationProvider().map { $0 == expectedQuotaGeneration } ?? true)
                    }
                    guard actionLease.isValid(leaseGeneration),
                          isExternallyAuthorized(),
                          try evidenceReader.isBaselineUnchanged(
                              threadID: request.thread.id,
                              baseline: turnEvidenceBaseline
                          )
                    else {
                        throw CodexQueueError.cancelled
                    }
                    let started = try actionLease.performIfValid(
                        leaseGeneration,
                        authorization: isExternallyAuthorized,
                        operation: {
                            // Repeat the exact rollout fingerprint check while
                            // holding the same lease that linearizes the
                            // synchronous provider invalidation and Process.run.
                            guard try evidenceReader.isBaselineUnchanged(
                                threadID: request.thread.id,
                                baseline: turnEvidenceBaseline
                            ), isExternallyAuthorized() else {
                                throw CodexQueueError.cancelled
                            }
                            try operation()
                        }
                    )
                    guard started else { throw CodexQueueError.cancelled }
                }
            )
        } catch let error as CodexQueueError where error.isOutcomeUnknown {
            // If this write itself fails, the already durable `.prepared`
            // state remains an equally conservative restart barrier.
            try? persistence.markQueueOutcomeUnknown(runID: runID)
            throw error
        } catch {
            try persistence.removePendingRun(runID: runID)
            throw error
        }
        try persistence.markQueuedAndConsumeSuperseded(runID: runID)
        statusMessage = "已托管续跑：\(request.thread.name)"
        AppLogger.write("queued governed run \(runID) for thread \(request.thread.id)")
    }

    private func requireDispatchableThread(
        _ threadID: String,
        reservedRunID: String? = nil,
        replaceableRunID: String? = nil,
        expectedProjectKey: String? = nil
    ) async throws -> ManagedThread {
        let discovery = try await discoverThreads()
        guard let accountFingerprint = accountFingerprintProvider(),
              persistence.isRegistered(threadID, accountFingerprint: accountFingerprint),
              let thread = discovery.roots.first(where: { $0.id == threadID }),
              discovery.activity.threads.first(where: { $0.id == threadID })?.lifecycle == .terminal,
              thread.status == .idle,
              !thread.needsUser,
              discovery.allThreads.filter({ $0.name == thread.name }).count == 1
        else {
            throw GovernorThreadStateError.notDispatchable
        }

        if let expectedProjectKey, thread.projectKey != expectedProjectKey {
            throw GovernorThreadStateError.projectChanged
        }

        let pendingRuns = persistence.pendingRuns
        let appServerReserved = conservativelyReservedThreads(
            in: discovery.allThreads,
            governedRoots: discovery.roots
        )
        guard appServerReserved.allSatisfy(\.hasResolvedProjectIdentity) else {
            throw GovernorThreadStateError.notDispatchable
        }
        if let replaceableRunID {
            guard let replaceable = pendingRuns.first(where: { $0.runID == replaceableRunID }),
                  replaceable.threadID == threadID,
                  replaceable.projectKey == thread.projectKey,
                  persistence.reports.contains(where: {
                      !$0.consumed
                          && $0.runID == replaceableRunID
                          && $0.threadID == threadID
                          && $0.status == .continue
                  })
            else {
                throw GovernorThreadStateError.capacityChanged
            }
        }
        let reservedRun = reservedRunID.flatMap { runID in
            pendingRuns.first(where: { $0.runID == runID })
        }
        let replaceableRunIDs = Set(
            [reservedRunID, replaceableRunID, reservedRun?.supersedesRunID].compactMap { $0 }
        )
        let blockingPendingRuns = pendingRuns.filter { !replaceableRunIDs.contains($0.runID) }
        let occupiedThreadIDs = discovery.activity.reservedThreadIDs
            .union(appServerReserved.map(\.id))
            .union(blockingPendingRuns.filter(\.reservesConcurrencySlot).map(\.threadID))
            .union(reservedRun.map { [$0.threadID] } ?? [])
        if let reservedRunID {
            guard reservedRun?.runID == reservedRunID,
                  !blockingPendingRuns.contains(where: { $0.threadID == threadID }),
                  occupiedThreadIDs.count <= decision.maxActive
            else {
                throw GovernorThreadStateError.capacityChanged
            }
        } else {
            guard !occupiedThreadIDs.contains(threadID),
                  occupiedThreadIDs.count < decision.maxActive
            else {
                throw GovernorThreadStateError.capacityChanged
            }
        }

        let occupiedByOtherProject = discovery.activity.reservedProjectKeys
            .union(appServerReserved.filter { $0.id != threadID }.map(\.projectKey))
            .union(blockingPendingRuns.map(\.projectKey))
        guard !occupiedByOtherProject.contains(thread.projectKey) else {
            throw GovernorThreadStateError.projectOccupied
        }
        return thread
    }

    private func conservativelyReservedThreads(
        in allThreads: [ManagedThread],
        governedRoots: [ManagedThread]
    ) -> [ManagedThread] {
        guard let accountFingerprint = accountFingerprintProvider() else { return allThreads }
        let registered = Set(
            persistence.registeredThreadIDs(accountFingerprint: accountFingerprint)
        )
        let governedProjects = Set(
            governedRoots.lazy
                .filter { registered.contains($0.id) }
                .map(\.projectKey)
        )
        return allThreads.filter { thread in
            if thread.needsUser { return true }
            switch thread.status {
            case .active, .systemError, .unknown:
                return true
            case .notLoaded:
                return registered.contains(thread.id)
                    || governedProjects.contains(thread.projectKey)
            case .idle:
                return false
            }
        }
    }

    private func isActionAuthorized(
        _ generation: UInt64,
        threadID: String? = nil,
        desktopSession: String? = nil,
        controllerCalibrationToken: String? = nil,
        accountFingerprint: String? = nil,
        quotaGeneration: UInt64? = nil
    ) -> Bool {
        let registrationAccount = accountFingerprint ?? accountFingerprintProvider()
        return preferences.canAct
            && preferences.isControllerCalibrated
            && actionLease.isValid(generation)
            && threadID.map { threadID in
                guard let registrationAccount else { return false }
                return persistence.isRegistered(
                    threadID,
                    accountFingerprint: registrationAccount
                )
            } != false
            && desktopSession.map { desktopSessionProvider() == $0 } != false
            && controllerCalibrationToken.map { controllerCalibrationTokenProvider() == $0 } != false
            && accountFingerprint.map { accountFingerprintProvider() == $0 } != false
            && quotaGeneration.map { expected in
                quotaGenerationProvider().map { $0 == expected } ?? true
            } != false
    }

    private func requireActionAuthorized(
        _ generation: UInt64,
        threadID: String? = nil,
        desktopSession: String? = nil,
        controllerCalibrationToken: String? = nil,
        accountFingerprint: String? = nil,
        quotaGeneration: UInt64? = nil
    ) throws {
        guard isActionAuthorized(
            generation,
            threadID: threadID,
            desktopSession: desktopSession,
            controllerCalibrationToken: controllerCalibrationToken,
            accountFingerprint: accountFingerprint,
            quotaGeneration: quotaGeneration
        ) else {
            throw GovernorActionCancelledError()
        }
    }

    private func discoverThreads(
        additionalThreadIDs: Set<String> = [],
        additionalProjectKeys: Set<String> = []
    ) async throws -> GovernorDiscovery {
        let catalog = try await threadProvider.fetchCatalog(limit: 100)
        let allThreads = catalog.allThreads
        let listedRoots = catalog.roots
        let pendingRuns = persistence.pendingRuns
        let currentRegistrations = accountFingerprintProvider().map {
            persistence.registeredThreadIDs(accountFingerprint: $0)
        } ?? []
        let relevantThreadIDs = Set(currentRegistrations)
            .union(pendingRuns.map(\.threadID))
            .union(additionalThreadIDs)
        let relevantProjects = Set(
            listedRoots.lazy
                .filter { relevantThreadIDs.contains($0.id) }
                .map(\.projectKey)
        )
            .union(pendingRuns.map(\.projectKey))
            .union(additionalProjectKeys)
        let activityProvider = activityProvider
        let activity = try await Task.detached(priority: .utility) {
            try activityProvider.snapshot(
                relevantThreadIDs: relevantThreadIDs,
                relevantProjectKeys: relevantProjects,
                recentWindow: 24 * 60 * 60,
                now: Date()
            )
        }.value
        let lifecycleByID = Dictionary(uniqueKeysWithValues: activity.threads.map { ($0.id, $0.lifecycle) })
        let roots = listedRoots.map { thread in
            switch lifecycleByID[thread.id] {
            case .active: return thread.replacingStatus(.active)
            case .terminal:
                // A terminal rollout is necessary but not sufficient. A
                // newer AppServer active/error/unknown signal is a positive
                // fail-closed constraint and must never be overwritten by a
                // slightly older rollout tail snapshot.
                switch thread.status {
                case .active, .systemError, .unknown:
                    return thread
                case .idle, .notLoaded:
                    return thread.replacingStatus(.idle)
                }
            case .unknown: return thread.replacingStatus(.unknown)
            case .none:
                switch thread.status {
                case .active, .systemError, .unknown:
                    return thread
                case .idle, .notLoaded:
                    return thread.replacingStatus(.notLoaded)
                }
            }
        }
        return GovernorDiscovery(roots: roots, allThreads: allThreads, activity: activity)
    }

    private func verifyGovernedTurn(for run: PendingGovernorRun) async throws -> GovernedTurnVerification {
        guard let expected = run.requestedSettings,
              let baseline = run.turnEvidenceBaseline
        else {
            preferences.clearControllerCalibration()
            throw ThreadSettingsControllerError.verificationMismatch("缺少本回合唯一证据，已清除校准")
        }
        let evidenceReader = turnEvidenceReader
        return try await Task.detached(priority: .utility) {
            try evidenceReader.verifyCompletedTurn(
                threadID: run.threadID,
                runID: run.runID,
                baseline: baseline,
                expected: expected
            )
        }.value
    }

    private func continuationPrompt(runID: String, threadID: String, nextStep: String) -> String {
        let helper = Bundle.main.executableURL?.path
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Applications/CodexUsageBar.app/Contents/MacOS/CodexUsageBar")
                .path
        let helperCommand = shellQuoted(helper)
        return """
        \(GovernedTurnEvidenceReader.governedRunMarkerPrefix)\(runID)

        继续完成原用户目标，保持原范围、当前工作区、Git 边界与验收标准，不要为消耗额度扩展任务。

        当前检查点的下一步：\(nextStep)

        结束前必须且只能执行下列一条本地报告命令：
        - 还可安全继续：\(helperCommand) --governor-report --run-id "\(runID)" --thread "\(threadID)" --status continue --next-step "<明确下一步>" --complexity normal
        - 已完成：\(helperCommand) --governor-report --run-id "\(runID)" --thread "\(threadID)" --status complete
        - 受阻：\(helperCommand) --governor-report --run-id "\(runID)" --thread "\(threadID)" --status blocked --reason "<阻断原因>"
        - 需要用户：\(helperCommand) --governor-report --run-id "\(runID)" --thread "\(threadID)" --status needs-user --reason "<需要的用户输入>"

        complexity 可用 routine/normal/hard/extreme。出现密码、验证码、账号权限、付款、删除、发布、上传或任何需要用户决策的情况时，必须停止并报告 needs-user。
        """
    }

    private func shellQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private func setHold(reason: String, message: String) {
        decision = GovernorDecision(
            state: .hold,
            fast: false,
            maxActive: 0,
            limitingBucketID: nil,
            limitingLagPercent: nil,
            limitingFloorPercent: nil,
            reason: reason
        )
        statusMessage = message
    }

    private func humanReason(_ reason: String) -> String {
        switch reason {
        case "reserve-floor": return "已达安全余量"
        case "stale-data": return "额度数据过期"
        case "external-blocked": return "账户或工具受阻"
        case "no-valid-bucket": return "无可用额度窗口"
        case "invalid-bucket": return "额度窗口不完整或已过重置点"
        case "persistence-unavailable": return "托管状态不可持久化"
        default: return reason
        }
    }
}

private struct ContinuationRequest {
    let thread: ManagedThread
    let nextStep: String
    let complexity: GovernorComplexity?
    let sourceRunID: String?
}

private struct GovernorDiscovery {
    let roots: [ManagedThread]
    let allThreads: [ManagedThread]
    let activity: RolloutActivitySnapshot
}

private struct GovernorActionCancelledError: LocalizedError {
    var errorDescription: String? {
        "托管已关闭、暂停或调度代数已变化。"
    }
}

private enum GovernorThreadStateError: LocalizedError {
    case notDispatchable
    case capacityChanged
    case projectOccupied
    case projectChanged

    var errorDescription: String? {
        switch self {
        case .notDispatchable:
            return "目标任务未登记、仍在活跃、状态未知、需要用户输入或已经不可用。"
        case .capacityChanged:
            return "活跃任务或保留队列已变化，没有可安全使用的并发槽。"
        case .projectOccupied:
            return "目标项目已有其他活跃或待确认任务。"
        case .projectChanged:
            return "目标任务所属项目在调度期间发生变化。"
        }
    }
}

final class GovernorActionLease: @unchecked Sendable {
    private let lock = NSLock()
    private var generation: UInt64 = 0

    func begin() -> UInt64 {
        lock.lock()
        generation &+= 1
        let value = generation
        lock.unlock()
        return value
    }

    func invalidate() {
        lock.lock()
        generation &+= 1
        lock.unlock()
    }

    func finish(_ expectedGeneration: UInt64) {
        lock.lock()
        if generation == expectedGeneration {
            generation &+= 1
        }
        lock.unlock()
    }

    func isValid(_ expectedGeneration: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return generation == expectedGeneration
    }

    func performIfValid(
        _ expectedGeneration: UInt64,
        authorization: () -> Bool,
        operation: () throws -> Void
    ) throws -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard generation == expectedGeneration, authorization() else { return false }
        try operation()
        return true
    }
}
