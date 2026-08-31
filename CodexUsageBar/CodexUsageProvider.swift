import Foundation

/// Reads the same ChatGPT rate-limit snapshot exposed by Codex App Server.
/// The shared connection is also used by the governor's read-only thread
/// discovery, so the menu-bar app still owns only one helper process.
final class QuotaSnapshotGenerationGate: @unchecked Sendable {
    private let lock = NSLock()
    private var generation: UInt64 = 0

    var current: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return generation
    }

    @discardableResult
    func invalidate() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        if generation < UInt64.max {
            generation += 1
        }
        return generation
    }

    func invalidate(ifCurrent candidate: UInt64) -> UInt64? {
        lock.lock()
        defer { lock.unlock() }
        guard generation == candidate else { return nil }
        if generation < UInt64.max {
            generation += 1
        }
        return generation
    }

    func accepts(_ candidate: UInt64) -> Bool {
        current == candidate
    }

    func performIfCurrent<T>(_ candidate: UInt64, _ operation: () -> T) -> T? {
        lock.lock()
        defer { lock.unlock() }
        guard generation == candidate else { return nil }
        return operation()
    }
}

/// Serializes complete account-bound reads. A newer read must never finish
/// ahead of an older read and then be overwritten by the older response.
actor UsageFullReadGate {
    private var isHeld = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        if !isHeld {
            isHeld = true
            return
        }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func release() {
        guard !waiters.isEmpty else {
            isHeld = false
            return
        }
        waiters.removeFirst().resume()
    }
}

final class CodexUsageProvider: UsageProvider, UsageUpdateSource, QuotaSnapshotGenerationSource, @unchecked Sendable {
    private let lock = NSLock()
    private let client: CodexAppServerClient
    private let onAuthorizationInvalidatedSynchronously: @Sendable () -> Void
    private let onAccountSessionInvalidated: @Sendable (_ accountChanged: Bool) -> Void
    private let onQuotaSnapshotInvalidated: @Sendable (_ generation: UInt64) -> Void
    private let quotaGenerationGate = QuotaSnapshotGenerationGate()
    private let accountSessionGenerationGate = QuotaSnapshotGenerationGate()
    private let fullReadGate = UsageFullReadGate()
    private let accountReadGate = UsageFullReadGate()
    private let updatesStream: AsyncStream<UsageSnapshot>
    private let updatesContinuation: AsyncStream<UsageSnapshot>.Continuation

    private var observerID: UUID?
    private var accountFingerprint: String?
    private var latestRateLimits: [String: Any]?
    private var latestPlanType: String?
    private var notificationRefreshInFlight = false
    private var notificationRefreshRequested = false

    init(
        client: CodexAppServerClient,
        onAuthorizationInvalidatedSynchronously: @escaping @Sendable () -> Void = {},
        onAccountSessionInvalidated: @escaping @Sendable (_ accountChanged: Bool) -> Void = { _ in },
        onQuotaSnapshotInvalidated: @escaping @Sendable (_ generation: UInt64) -> Void = { _ in }
    ) {
        self.client = client
        self.onAuthorizationInvalidatedSynchronously = onAuthorizationInvalidatedSynchronously
        self.onAccountSessionInvalidated = onAccountSessionInvalidated
        self.onQuotaSnapshotInvalidated = onQuotaSnapshotInvalidated
        var continuation: AsyncStream<UsageSnapshot>.Continuation!
        updatesStream = AsyncStream { continuation = $0 }
        updatesContinuation = continuation
        observerID = client.addObserver { [weak self] notification in
            self?.handle(notification)
        }
    }

    deinit {
        if let observerID {
            client.removeObserver(observerID)
        }
        updatesContinuation.finish()
    }

    var updates: AsyncStream<UsageSnapshot> {
        updatesStream
    }

    var currentAccountFingerprint: String? {
        withLockedState { accountFingerprint }
    }

    var currentQuotaGeneration: UInt64 {
        quotaGenerationGate.current
    }

    func refreshAccountFingerprintForAuthorization() async throws -> String {
        try await readVerifiedAccountFingerprint()
    }

    func fetchUsage() async throws -> UsageSnapshot {
        await fullReadGate.acquire()
        do {
            let snapshot = try await fetchUsageSerially()
            await fullReadGate.release()
            return snapshot
        } catch {
            await fullReadGate.release()
            throw error
        }
    }

    private func fetchUsageSerially() async throws -> UsageSnapshot {
        let quotaGeneration = quotaGenerationGate.current
        let verifiedAccountFingerprint = try await readVerifiedAccountFingerprint()
        let response: [String: Any]
        do {
            response = try await client.request(method: "account/rateLimits/read")
        } catch let error as AppServerClientError {
            throw map(error)
        } catch {
            throw UsageProviderError.appServerUnavailable
        }

        guard let rateLimits = Self.codexRateLimits(from: response) else {
            throw UsageProviderError.unreadableUsage
        }
        let confirmedAccountFingerprint = try await readVerifiedAccountFingerprint()
        guard confirmedAccountFingerprint == verifiedAccountFingerprint else {
            throw UsageProviderError.accountChangedDuringRead
        }
        guard quotaGenerationGate.accepts(quotaGeneration) else {
            throw UsageProviderError.quotaChangedDuringRead
        }

        let planType = Self.string(rateLimits["planType"]) ?? withLockedState { latestPlanType }
        guard let snapshot = Self.makeSnapshot(
            from: rateLimits,
            accountFingerprint: verifiedAccountFingerprint,
            planType: planType,
            quotaGeneration: quotaGeneration
        ) else {
            throw UsageProviderError.unreadableUsage
        }

        let accepted = withLockedState { () -> Bool in
            guard quotaGenerationGate.accepts(quotaGeneration) else { return false }
            latestRateLimits = rateLimits
            latestPlanType = planType
            return true
        }
        guard accepted else { throw UsageProviderError.quotaChangedDuringRead }
        return snapshot
    }

    private func readVerifiedAccountFingerprint() async throws -> String {
        await accountReadGate.acquire()
        do {
            let fingerprint = try await readVerifiedAccountFingerprintSerially()
            await accountReadGate.release()
            return fingerprint
        } catch {
            await accountReadGate.release()
            throw error
        }
    }

    private func readVerifiedAccountFingerprintSerially() async throws -> String {
        let requestSessionGeneration = accountSessionGenerationGate.current
        let response: [String: Any]
        do {
            response = try await client.request(
                method: "account/read",
                params: ["refreshToken": false]
            )
        } catch let error as AppServerClientError {
            throw map(error)
        } catch {
            throw UsageProviderError.appServerUnavailable
        }

        guard let account = response["account"] as? [String: Any] else {
            throw UsageProviderError.notLoggedIn
        }
        guard let fingerprint = AccountIdentity.fingerprint(fromAccount: account) else {
            throw UsageProviderError.unsupportedAccount
        }
        let changed = withLockedState {
            accountFingerprint != nil && accountFingerprint != fingerprint
        }
        if changed {
            // Revoke every not-yet-started action before publishing the new
            // account identity. Both generations also reject any old account
            // or quota read that was already in flight.
            onAuthorizationInvalidatedSynchronously()
            guard let nextSessionGeneration = accountSessionGenerationGate.invalidate(
                ifCurrent: requestSessionGeneration
            ) else {
                throw UsageProviderError.accountChangedDuringRead
            }
            let nextQuotaGeneration = quotaGenerationGate.invalidate()
            guard accountSessionGenerationGate.performIfCurrent(nextSessionGeneration, {
                withLockedState {
                    accountFingerprint = fingerprint
                    latestPlanType = Self.string(account["planType"])
                    latestRateLimits = nil
                }
                return true
            }) == true else {
                throw UsageProviderError.accountChangedDuringRead
            }
            onQuotaSnapshotInvalidated(nextQuotaGeneration)
            onAccountSessionInvalidated(true)
            return fingerprint
        }

        // The account notification handler advances this gate before clearing
        // state. Holding the gate while committing makes a pre-notification
        // response unable to restore an invalidated identity afterward.
        guard accountSessionGenerationGate.performIfCurrent(requestSessionGeneration, {
            withLockedState {
                accountFingerprint = fingerprint
                latestPlanType = Self.string(account["planType"])
            }
            return true
        }) == true else {
            throw UsageProviderError.accountChangedDuringRead
        }
        return fingerprint
    }

    private func handle(_ notification: AppServerNotification) {
        if Self.isAccountSessionInvalidation(notification.method) {
            onAuthorizationInvalidatedSynchronously()
            accountSessionGenerationGate.invalidate()
            let quotaGeneration = quotaGenerationGate.invalidate()
            withLockedState {
                accountFingerprint = nil
                latestRateLimits = nil
                latestPlanType = nil
            }
            onAccountSessionInvalidated(notification.method != "appServer/terminated")
            onQuotaSnapshotInvalidated(quotaGeneration)
            return
        }

        guard notification.method == "account/rateLimits/updated" else {
            return
        }
        // This synchronous callback shares the exact action-lease lock used
        // to linearize Process.run. If a queue start already owns that lock,
        // the notification is ordered after the start; otherwise it revokes
        // the start before the quota generation changes.
        onAuthorizationInvalidatedSynchronously()
        let quotaGeneration = quotaGenerationGate.invalidate()
        onQuotaSnapshotInvalidated(quotaGeneration)
        scheduleFullRefreshFromNotification()
    }

    /// A rate-limit notification is a sparse signal, not a complete quota
    /// snapshot. Coalesce bursts and immediately perform a full account-bound
    /// read instead of assigning a false fresh timestamp to untouched buckets.
    private func scheduleFullRefreshFromNotification() {
        let shouldStart = withLockedState { () -> Bool in
            if notificationRefreshInFlight {
                notificationRefreshRequested = true
                return false
            }
            notificationRefreshInFlight = true
            return true
        }
        guard shouldStart else { return }

        Task { [weak self] in
            guard let self else { return }
            while true {
                do {
                    let snapshot = try await self.fetchUsage()
                    if self.quotaGenerationGate.accepts(snapshot.quotaGeneration) {
                        self.updatesContinuation.yield(snapshot)
                    }
                } catch UsageProviderError.quotaChangedDuringRead {
                    // A newer notification owns the next full read. The loop
                    // below observes notificationRefreshRequested and repeats
                    // without publishing this stale generation.
                } catch {
                    AppLogger.write("notification-triggered full quota refresh failed: \(error.localizedDescription)")
                }
                let shouldRepeat = self.withLockedState { () -> Bool in
                    if self.notificationRefreshRequested {
                        self.notificationRefreshRequested = false
                        return true
                    }
                    self.notificationRefreshInFlight = false
                    return false
                }
                guard shouldRepeat else { return }
            }
        }
    }

    private func map(_ error: AppServerClientError) -> UsageProviderError {
        switch error {
        case .executableUnavailable:
            return .dataSourceUnavailable
        case .timeout:
            return .appServerTimeout
        case let .requestFailed(message):
            return .appServerRequestFailed(message)
        case .processUnavailable, .malformedResponse:
            return .appServerUnavailable
        }
    }

    private func withLockedState<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    static func makeSnapshot(
        from rateLimits: [String: Any],
        accountFingerprint: String,
        planType: String? = nil,
        quotaGeneration: UInt64 = 0,
        now: Date = Date()
    ) -> UsageSnapshot? {
        if let limitID = string(rateLimits["limitId"]), limitID != "codex" {
            return nil
        }

        let limitID = string(rateLimits["limitId"]) ?? "codex"
        let declaredWindowKeys = rateLimits.keys.filter { key in
            if key == "primary" || key == "secondary" {
                guard let value = rateLimits[key] else { return false }
                return !(value is NSNull)
            }
            guard let value = rateLimits[key] as? [String: Any] else { return false }
            return value["windowDurationMins"] != nil
                || value["usedPercent"] != nil
        }.sorted()
        guard !declaredWindowKeys.isEmpty else { return nil }

        let buckets: [QuotaBucket] = declaredWindowKeys.map { key in
            guard let window = rateLimits[key] as? [String: Any],
                  let minutes = number(window["windowDurationMins"]),
                  let usedPercent = number(window["usedPercent"]),
                  let resetSeconds = number(window["resetsAt"]),
                  minutes.isFinite,
                  minutes > 0,
                  minutes <= 10 * 366 * 24 * 60,
                  usedPercent.isFinite,
                  resetSeconds.isFinite,
                  resetSeconds >= 0,
                  resetSeconds <= 4_102_444_800
            else {
                return QuotaBucket(
                    id: "\(limitID).\(key)",
                    windowID: "\(limitID).\(key).invalid",
                    usedPercent: 100,
                    resetAt: .distantPast,
                    duration: 0,
                    sourceLoggedAt: now,
                    isValid: false
                )
            }

            let duration = minutes * 60
            let resetAt = Date(timeIntervalSince1970: resetSeconds)
            return QuotaBucket(
                id: "\(limitID).\(key)",
                windowID: "\(limitID).\(key).\(resetSeconds).\(minutes)",
                usedPercent: usedPercent,
                resetAt: resetAt,
                duration: duration,
                sourceLoggedAt: now,
                isValid: usedPercent >= 0 && usedPercent <= 100 && resetAt > now
            )
        }

        return UsageSnapshot(
            buckets: buckets,
            accountFingerprint: accountFingerprint,
            rateLimitReachedType: string(rateLimits["rateLimitReachedType"]),
            spendControlReached: boolean(rateLimits["spendControlReached"]),
            planType: string(rateLimits["planType"]) ?? planType,
            sourceLoggedAt: now,
            updatedAt: now,
            quotaGeneration: quotaGeneration
        )
    }

    static func isAccountSessionInvalidation(_ method: String) -> Bool {
        method == "appServer/terminated"
            || method == "account/updated"
            || method == "account/login/completed"
            || method == "account/logout/completed"
    }

    static func codexRateLimits(from response: [String: Any]) -> [String: Any]? {
        if let byID = response["rateLimitsByLimitId"] as? [String: Any],
           let codex = byID["codex"] as? [String: Any] {
            return codex
        }
        return response["rateLimits"] as? [String: Any]
    }

    static func merge(_ existing: [String: Any], with incoming: [String: Any]) -> [String: Any] {
        var result = existing
        for (key, value) in incoming {
            if let incomingDictionary = value as? [String: Any],
               let existingDictionary = result[key] as? [String: Any] {
                result[key] = merge(existingDictionary, with: incomingDictionary)
            } else {
                result[key] = value
            }
        }
        return result
    }

    static func mergeSparseUpdateForTesting(
        baseline: [String: Any]?,
        incoming: [String: Any]
    ) -> [String: Any]? {
        guard let baseline else { return nil }
        return merge(baseline, with: incoming)
    }

    private static func number(_ value: Any?) -> Double? {
        if let value = value as? Double { return value }
        if let value = value as? Int { return Double(value) }
        if let value = value as? NSNumber { return value.doubleValue }
        if let value = value as? String { return Double(value) }
        return nil
    }

    private static func string(_ value: Any?) -> String? {
        if value is NSNull { return nil }
        return value as? String
    }

    private static func boolean(_ value: Any?) -> Bool? {
        if value is NSNull { return nil }
        if let value = value as? Bool { return value }
        if let value = value as? NSNumber { return value.boolValue }
        return nil
    }
}
