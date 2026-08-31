import Foundation

enum GovernorReportStatus: String, Codable {
    case `continue`
    case complete
    case blocked
    case needsUser = "needs-user"
}

enum GovernorComplexity: String, Codable {
    case routine
    case normal
    case hard
    case extreme

    var effort: String {
        switch self {
        case .routine, .normal: return "medium"
        case .hard: return "high"
        case .extreme: return "ultra"
        }
    }
}

struct GovernorReport: Codable, Equatable {
    let runID: String
    let threadID: String
    let status: GovernorReportStatus
    let nextStep: String?
    let complexity: GovernorComplexity?
    let reason: String?
    let receivedAt: Date
    var consumed: Bool
    var quotaAccounted: Bool? = nil
    var quotaSettledBucketKeys: [String]? = nil
    var quotaZeroObservationsByBucketKey: [String: Int]? = nil
    var quotaLastObservedAtByBucketKey: [String: Date]? = nil

    var isQuotaAccounted: Bool {
        quotaAccounted == true
    }
}

struct QuotaBaseline: Codable, Equatable {
    let bucketID: String
    let windowID: String
    let resetAt: Date
    let usedPercent: Double
}

enum PendingRunQueueState: String, Codable {
    case prepared
    case queued
    case outcomeUnknown = "outcome-unknown"
    case quarantined
}

struct PendingGovernorRun: Codable, Equatable {
    let runID: String
    let threadID: String
    var projectKey: String
    var projectIdentityVersion: Int?
    let accountFingerprint: String?
    let queuedAt: Date
    let baseline: [QuotaBaseline]
    let requestedSettings: RequestedThreadSettings?
    let turnEvidenceBaseline: GovernedTurnEvidenceBaseline?
    let supersedesRunID: String?
    let quotaLearningEligible: Bool?
    var queueState: PendingRunQueueState?

    var effectiveQueueState: PendingRunQueueState {
        // v0.2 state files had no queueState. Those runs had already crossed
        // the queue boundary, so preserve their previous in-flight meaning.
        queueState ?? .queued
    }

    var isQuarantined: Bool {
        effectiveQueueState == .quarantined
    }

    var reservesConcurrencySlot: Bool {
        !isQuarantined
    }

    var mayLearnQuotaCost: Bool {
        // Old state did not prove that the turn was isolated. Never infer
        // learning eligibility during migration.
        quotaLearningEligible == true
    }

    init(
        runID: String,
        threadID: String,
        projectKey: String,
        projectIdentityVersion: Int? = ProjectIdentity.currentSchemeVersion,
        accountFingerprint: String? = nil,
        queuedAt: Date,
        baseline: [QuotaBaseline],
        requestedSettings: RequestedThreadSettings? = nil,
        turnEvidenceBaseline: GovernedTurnEvidenceBaseline? = nil,
        supersedesRunID: String? = nil,
        quotaLearningEligible: Bool = true,
        queueState: PendingRunQueueState = .queued
    ) {
        self.runID = runID
        self.threadID = threadID
        self.projectKey = projectKey
        self.projectIdentityVersion = projectIdentityVersion
        self.accountFingerprint = accountFingerprint
        self.queuedAt = queuedAt
        self.baseline = baseline
        self.requestedSettings = requestedSettings
        self.turnEvidenceBaseline = turnEvidenceBaseline
        self.supersedesRunID = supersedesRunID
        self.quotaLearningEligible = quotaLearningEligible
        self.queueState = queueState
    }
}

private struct PersistedGovernorState: Codable {
    var reports: [GovernorReport] = []
    var pendingRuns: [PendingGovernorRun] = []
    var adoptedThreadIDs: [String] = []
    var adoptedThreadAccountFingerprints: [String: String]?
    var turnHistory: [TurnDelta] = []
}

enum GovernorPersistenceError: LocalizedError {
    case storageUnavailable(String)
    case stateUnreadable(String)
    case writeFailed(String)
    case accountIdentityUnavailable

    var errorDescription: String? {
        switch self {
        case let .storageUnavailable(message):
            return "托管状态目录不可用：\(message)"
        case let .stateUnreadable(message):
            return "托管状态文件无法安全读取：\(message)"
        case let .writeFailed(message):
            return "托管状态无法持久化：\(message)"
        case .accountIdentityUnavailable:
            return "当前 Codex 账号身份尚未完成核验。"
        }
    }
}

final class GovernorPersistence: @unchecked Sendable {
    private let lock = NSLock()
    private let fileURL: URL
    private var state: PersistedGovernorState
    private let initializationError: GovernorPersistenceError?
    private var runtimeError: GovernorPersistenceError?

    init(fileURL: URL? = nil) {
        let resolvedURL: URL
        var storageError: GovernorPersistenceError?
        if let fileURL {
            resolvedURL = fileURL
        } else {
            do {
                resolvedURL = try AppLogger.applicationSupportDirectory()
                    .appendingPathComponent("governor-state.json")
            } catch {
                resolvedURL = FileManager.default.homeDirectoryForCurrentUser
                    .appendingPathComponent("Library/Application Support/CodexUsageBar/governor-state.json")
                storageError = .storageUnavailable(error.localizedDescription)
            }
        }
        self.fileURL = resolvedURL
        if let storageError {
            self.state = PersistedGovernorState()
            self.initializationError = storageError
        } else {
            switch Self.load(from: resolvedURL) {
            case let .success(state):
                self.state = state
                self.initializationError = nil
            case let .failure(error):
                self.state = PersistedGovernorState()
                self.initializationError = error
            }
        }
    }

    var healthError: GovernorPersistenceError? {
        if let initializationError { return initializationError }
        return withLock { runtimeError }
    }

    var reports: [GovernorReport] {
        withLock { state.reports }
    }

    var pendingRuns: [PendingGovernorRun] {
        withLock { state.pendingRuns }
    }

    var inFlightPendingRuns: [PendingGovernorRun] {
        withLock {
            let reportedRunIDs = Set(state.reports.lazy.filter { !$0.consumed }.map(\.runID))
            return state.pendingRuns.filter { !reportedRunIDs.contains($0.runID) }
        }
    }

    var unresolvedQueueOutcomeRuns: [PendingGovernorRun] {
        inFlightPendingRuns.filter {
            $0.effectiveQueueState == .prepared || $0.effectiveQueueState == .outcomeUnknown
        }
    }

    var turnHistory: [TurnDelta] {
        withLock { state.turnHistory }
    }

    func turnHistory(accountFingerprint: String) -> [TurnDelta] {
        withLock {
            state.turnHistory.filter { $0.accountFingerprint == accountFingerprint }
        }
    }

    /// Kept under the historical `adoptedThreadIDs` JSON key so upgrades do
    /// not lose the user's explicit task selection.
    func registeredThreadIDs(accountFingerprint: String) -> [String] {
        withLock {
            let owners = state.adoptedThreadAccountFingerprints ?? [:]
            return state.adoptedThreadIDs.filter { owners[$0] == accountFingerprint }
        }
    }

    func isRegistered(_ threadID: String, accountFingerprint: String) -> Bool {
        withLock {
            state.adoptedThreadIDs.contains(threadID)
                && state.adoptedThreadAccountFingerprints?[threadID] == accountFingerprint
        }
    }

    func setRegistered(
        _ threadID: String,
        _ registered: Bool,
        accountFingerprint: String?
    ) throws {
        if registered, accountFingerprint == nil {
            throw GovernorPersistenceError.accountIdentityUnavailable
        }
        try mutate { state in
            if registered {
                if !state.adoptedThreadIDs.contains(threadID) {
                    state.adoptedThreadIDs.append(threadID)
                }
                var owners = state.adoptedThreadAccountFingerprints ?? [:]
                owners[threadID] = accountFingerprint
                state.adoptedThreadAccountFingerprints = owners
            } else {
                state.adoptedThreadIDs.removeAll { $0 == threadID }
                state.adoptedThreadAccountFingerprints?[threadID] = nil
            }
        }
    }

    func unregister(_ threadID: String) throws {
        try setRegistered(threadID, false, accountFingerprint: nil)
    }

    func addPendingRun(_ run: PendingGovernorRun) throws {
        try mutate {
            $0.pendingRuns.removeAll { $0.runID == run.runID }
            $0.pendingRuns.append(run)
        }
    }

    func removePendingRun(runID: String) throws {
        try mutate { $0.pendingRuns.removeAll { $0.runID == runID } }
    }

    func markQueueOutcomeUnknown(runID: String) throws {
        try mutate { state in
            guard let index = state.pendingRuns.firstIndex(where: { $0.runID == runID }) else { return }
            state.pendingRuns[index].queueState = .outcomeUnknown
        }
    }

    /// Converts an unreported ambiguous queue result into a project-scoped
    /// tombstone. The task is unregistered and no longer consumes a global
    /// concurrency slot, but the canonical project remains reserved until
    /// exact post-baseline evidence can release it.
    @discardableResult
    func quarantineUncertainRunAndUnregister(
        runID: String,
        canonicalProjectKey: String
    ) throws -> Bool {
        var quarantined = false
        try mutate { state in
            let unconsumedReportIDs = Set(
                state.reports.lazy.filter { !$0.consumed }.map(\.runID)
            )
            guard let index = state.pendingRuns.firstIndex(where: {
                $0.runID == runID
                    && $0.effectiveQueueState != .queued
                    && !unconsumedReportIDs.contains($0.runID)
            }) else { return }
            let threadID = state.pendingRuns[index].threadID
            let supersededRunID = state.pendingRuns[index].supersedesRunID
            state.pendingRuns[index].projectKey = canonicalProjectKey
            state.pendingRuns[index].projectIdentityVersion = ProjectIdentity.currentSchemeVersion
            state.pendingRuns[index].queueState = .quarantined
            if let supersededRunID {
                state.pendingRuns.removeAll { $0.runID == supersededRunID }
                for reportIndex in state.reports.indices where
                    state.reports[reportIndex].runID == supersededRunID
                {
                    state.reports[reportIndex].consumed = true
                }
            }
            state.adoptedThreadIDs.removeAll { $0 == threadID }
            state.adoptedThreadAccountFingerprints?[threadID] = nil
            quarantined = true
        }
        return quarantined
    }

    @discardableResult
    func resolveUncertainRunAndUnregister(runID: String) throws -> Bool {
        var resolved = false
        try mutate { state in
            // The coordinator calls this only after exact settings/start/run
            // marker/terminal evidence verifies. At that point an already
            // acknowledged checkpoint report is safe to consume as part of
            // the same atomic release; until then it remains a normal queued
            // reservation and can never be downgraded to quarantine.
            guard let run = state.pendingRuns.first(where: { $0.runID == runID }) else { return }
            var abandonedRunIDs: Set<String> = [runID]
            if let supersededRunID = run.supersedesRunID {
                abandonedRunIDs.insert(supersededRunID)
            }
            state.pendingRuns.removeAll { abandonedRunIDs.contains($0.runID) }
            state.adoptedThreadIDs.removeAll { $0 == run.threadID }
            state.adoptedThreadAccountFingerprints?[run.threadID] = nil
            for index in state.reports.indices where abandonedRunIDs.contains(state.reports[index].runID) {
                state.reports[index].consumed = true
            }
            resolved = true
        }
        return resolved
    }

    func markQueuedAndConsumeSuperseded(runID: String) throws {
        try mutate { state in
            guard let index = state.pendingRuns.firstIndex(where: { $0.runID == runID }) else { return }
            state.pendingRuns[index].queueState = .queued
            guard let supersededRunID = state.pendingRuns[index].supersedesRunID else { return }
            if let reportIndex = state.reports.firstIndex(where: { $0.runID == supersededRunID }) {
                state.reports[reportIndex].consumed = true
            }
            state.pendingRuns.removeAll { $0.runID == supersededRunID }
        }
    }

    /// A newer prepared run is durable before the external queue command
    /// starts. If the app exits after that command but before committing its
    /// result, the relationship prevents the old continuation report from
    /// being replayed on restart.
    @discardableResult
    func consumeSupersededReports() throws -> [String] {
        var consumedRunIDs: [String] = []
        try mutate { state in
            let supersededRunIDs = Set(state.pendingRuns.compactMap(\.supersedesRunID))
            guard !supersededRunIDs.isEmpty else { return }
            for index in state.reports.indices where
                !state.reports[index].consumed && supersededRunIDs.contains(state.reports[index].runID)
            {
                state.reports[index].consumed = true
                consumedRunIDs.append(state.reports[index].runID)
            }
            state.pendingRuns.removeAll { supersededRunIDs.contains($0.runID) }
        }
        return consumedRunIDs
    }

    func receive(_ report: GovernorReport) throws -> Bool {
        var accepted = false
        try mutate { state in
            if let existing = state.reports.first(where: { $0.runID == report.runID }) {
                // An identical notification may be retried after a lost ACK.
                // Conflicting content never replaces the first durable report
                // or clears its quota-accounting marker. This remains true
                // after the pending run has been consumed and across restart.
                accepted = existing.hasSameCheckpointPayload(as: report)
                return
            }
            guard state.pendingRuns.contains(where: { $0.runID == report.runID && $0.threadID == report.threadID }) else {
                return
            }
            if let pendingIndex = state.pendingRuns.firstIndex(where: { $0.runID == report.runID }) {
                // A report proves that the queued turn did execute, resolving
                // any conservative unknown outcome from the CLI boundary.
                state.pendingRuns[pendingIndex].queueState = .queued
            }
            state.reports.append(report)
            accepted = true
        }
        return accepted
    }

    func consumeReport(runID: String) throws {
        try mutate { state in
            if let index = state.reports.firstIndex(where: { $0.runID == runID }) {
                state.reports[index].consumed = true
            }
            state.pendingRuns.removeAll { $0.runID == runID }
        }
    }

    func consumeReportAndUnregister(runID: String, threadID: String) throws {
        try mutate { state in
            if let index = state.reports.firstIndex(where: { $0.runID == runID }) {
                state.reports[index].consumed = true
            }
            state.pendingRuns.removeAll { $0.runID == runID }
            state.adoptedThreadIDs.removeAll { $0 == threadID }
            state.adoptedThreadAccountFingerprints?[threadID] = nil
        }
    }

    @discardableResult
    func accountReportQuota(
        runID: String,
        currentBuckets: [QuotaBucket],
        recordedAt: Date = Date()
    ) throws -> Bool {
        var didSettle = false
        try mutate { state in
            guard let run = state.pendingRuns.first(where: { $0.runID == runID }),
                  let reportIndex = state.reports.firstIndex(where: { $0.runID == runID })
            else { return }
            if state.reports[reportIndex].quotaAccounted == true {
                didSettle = true
                return
            }

            var settledKeys = Set(state.reports[reportIndex].quotaSettledBucketKeys ?? [])
            var zeroCounts = state.reports[reportIndex].quotaZeroObservationsByBucketKey ?? [:]
            var lastObservedAt = state.reports[reportIndex].quotaLastObservedAtByBucketKey ?? [:]
            var newlyMeasuredDeltas: [TurnDelta] = []

            for baseline in run.baseline {
                let key = Self.quotaSettlementKey(for: baseline)
                guard !settledKeys.contains(key) else { continue }
                guard let current = currentBuckets.first(where: {
                    $0.id == baseline.bucketID
                        && $0.windowID == baseline.windowID
                        && $0.resetAt == baseline.resetAt
                }) else {
                    // Once a declared window rolls over or disappears, the
                    // old turn can no longer be measured in that window.
                    settledKeys.insert(key)
                    zeroCounts[key] = nil
                    lastObservedAt[key] = nil
                    continue
                }

                let delta = current.usedPercent - baseline.usedPercent
                guard delta.isFinite, delta >= 0 else {
                    // A decrease inside the same declared window is invalid;
                    // retain the reservation and fail closed.
                    continue
                }
                if delta > 0 {
                    if run.mayLearnQuotaCost {
                        newlyMeasuredDeltas.append(TurnDelta(
                            accountFingerprint: run.accountFingerprint,
                            bucketID: baseline.bucketID,
                            windowID: baseline.windowID,
                            resetAt: baseline.resetAt,
                            recordedAt: recordedAt,
                            percent: delta
                        ))
                    }
                    settledKeys.insert(key)
                    zeroCounts[key] = nil
                    lastObservedAt[key] = nil
                    continue
                }

                // Zero is censored rather than learned as a free turn. Only
                // distinct full reads after the report count. Three fresh zero
                // observations bound the wait while retaining the conservative
                // default turn cost for this window.
                guard current.sourceLoggedAt > state.reports[reportIndex].receivedAt,
                      current.sourceLoggedAt > (lastObservedAt[key] ?? .distantPast)
                else { continue }
                lastObservedAt[key] = current.sourceLoggedAt
                let count = (zeroCounts[key] ?? 0) + 1
                zeroCounts[key] = count
                if count >= 3 {
                    settledKeys.insert(key)
                    zeroCounts[key] = nil
                    lastObservedAt[key] = nil
                }
            }

            state.reports[reportIndex].quotaSettledBucketKeys = settledKeys.sorted()
            state.reports[reportIndex].quotaZeroObservationsByBucketKey = zeroCounts
            state.reports[reportIndex].quotaLastObservedAtByBucketKey = lastObservedAt
            state.turnHistory.append(contentsOf: newlyMeasuredDeltas)
            if state.turnHistory.count > 200 {
                state.turnHistory.removeFirst(state.turnHistory.count - 200)
            }
            if run.baseline.allSatisfy({ settledKeys.contains(Self.quotaSettlementKey(for: $0)) }) {
                state.reports[reportIndex].quotaAccounted = true
                didSettle = true
            }
        }
        return didSettle
    }

    private static func quotaSettlementKey(for baseline: QuotaBaseline) -> String {
        let resetBits = baseline.resetAt.timeIntervalSinceReferenceDate.bitPattern
        return "\(baseline.bucketID)\u{1f}\(baseline.windowID)\u{1f}\(String(resetBits, radix: 16))"
    }

    private func mutate(_ body: (inout PersistedGovernorState) -> Void) throws {
        if let initializationError {
            throw initializationError
        }
        lock.lock()
        if let runtimeError {
            lock.unlock()
            throw runtimeError
        }
        var next = state
        body(&next)
        do {
            try Self.save(next, to: fileURL)
            state = next
            lock.unlock()
        } catch {
            let wrapped = GovernorPersistenceError.writeFailed(error.localizedDescription)
            runtimeError = wrapped
            lock.unlock()
            AppLogger.write(wrapped.localizedDescription)
            throw wrapped
        }
    }

    private func withLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    private static func save(_ state: PersistedGovernorState, to url: URL) throws {
        let data = try JSONEncoder().encode(state)
        try data.write(to: url, options: .atomic)
    }

    private static func load(from url: URL) -> Result<PersistedGovernorState, GovernorPersistenceError> {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return .success(PersistedGovernorState())
        }
        do {
            let data = try Data(contentsOf: url)
            return .success(try JSONDecoder().decode(PersistedGovernorState.self, from: data))
        } catch {
            return .failure(.stateUnreadable(error.localizedDescription))
        }
    }
}

private extension GovernorReport {
    func hasSameCheckpointPayload(as other: GovernorReport) -> Bool {
        runID == other.runID
            && threadID == other.threadID
            && status == other.status
            && nextStep == other.nextStep
            && complexity == other.complexity
            && reason == other.reason
    }
}

enum GovernorReportCLI {
    static let notificationName = Notification.Name("local.codex.usagebar.governorReport")
    static let acknowledgementName = Notification.Name("local.codex.usagebar.governorReportAck")

    static func exitCodeIfRequested(arguments: [String]) -> Int32? {
        guard arguments.contains("--governor-report") else { return nil }

        func value(after flag: String) -> String? {
            guard let index = arguments.firstIndex(of: flag), arguments.indices.contains(index + 1) else { return nil }
            return arguments[index + 1]
        }

        guard let runID = value(after: "--run-id"), UUID(uuidString: runID) != nil,
              let threadID = value(after: "--thread"),
              UUID(uuidString: threadID) != nil,
              let rawStatus = value(after: "--status"),
              let status = GovernorReportStatus(rawValue: rawStatus)
        else {
            fputs("invalid governor report arguments\n", stderr)
            return 2
        }

        let nextStep = value(after: "--next-step")
        let reason = value(after: "--reason")
        let complexity = value(after: "--complexity")
        guard (status != .continue || nextStep?.isEmpty == false),
              ((status != .blocked && status != .needsUser) || reason?.isEmpty == false),
              complexity.map({ GovernorComplexity(rawValue: $0) != nil }) != false
        else {
            fputs("incomplete governor report arguments\n", stderr)
            return 2
        }

        let acknowledgementID = UUID().uuidString.lowercased()
        var userInfo: [String: String] = [
            "runID": runID,
            "threadID": threadID,
            "status": rawStatus,
            "acknowledgementID": acknowledgementID
        ]
        if let nextStep { userInfo["nextStep"] = nextStep }
        if let complexity { userInfo["complexity"] = complexity }
        if let reason { userInfo["reason"] = reason }

        let center = DistributedNotificationCenter.default()
        let acknowledgement = DispatchSemaphore(value: 0)
        let deliveryQueue = OperationQueue()
        deliveryQueue.maxConcurrentOperationCount = 1
        let observer = center.addObserver(
            forName: acknowledgementName,
            object: acknowledgementID,
            queue: deliveryQueue
        ) { _ in
            acknowledgement.signal()
        }
        defer { center.removeObserver(observer) }

        center.postNotificationName(
            notificationName,
            object: nil,
            userInfo: userInfo,
            deliverImmediately: true
        )
        guard acknowledgement.wait(timeout: .now() + 5) == .success else {
            fputs("governor report was not durably acknowledged\n", stderr)
            return 1
        }
        print("GOVERNOR_REPORT_ACCEPTED \(runID)")
        return 0
    }

    static func parse(_ notification: Notification) -> GovernorReport? {
        guard let info = notification.userInfo as? [String: String],
              let runID = info["runID"],
              let threadID = info["threadID"],
              let rawStatus = info["status"],
              let status = GovernorReportStatus(rawValue: rawStatus)
        else {
            return nil
        }

        let nextStep = info["nextStep"]
        let reason = info["reason"]
        if status == .continue && (nextStep?.isEmpty != false) { return nil }
        if (status == .blocked || status == .needsUser) && (reason?.isEmpty != false) { return nil }

        return GovernorReport(
            runID: runID,
            threadID: threadID,
            status: status,
            nextStep: nextStep,
            complexity: info["complexity"].flatMap(GovernorComplexity.init(rawValue:)),
            reason: reason,
            receivedAt: Date(),
            consumed: false
        )
    }
}
