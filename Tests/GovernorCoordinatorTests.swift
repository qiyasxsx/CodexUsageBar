import Foundation

private enum GovernorTestFailure: Error, CustomStringConvertible {
    case failed(String)

    var description: String {
        switch self {
        case let .failed(message): return message
        }
    }
}

private func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw GovernorTestFailure.failed(message) }
}

@main
@MainActor
private enum GovernorCoordinatorTests {
    static func main() async throws {
        try await testOneClickOffCancelsSettingsBeforeQueue()
        try await testQuotaInvalidationDuringDiscoveryCancelsStaleSnapshot()
        try await testProviderGenerationChangeCancelsAtomicQueueStart()
        try await testSynchronousInvalidationDuringBaselineCancelsQueueStart()
        try await testOldUnregisteredAppServerActivityConsumesGlobalSlot()
        try await testUnresolvedNonRootAppServerActivityHoldsGlobally()
        try await testForcedRefreshPreservesQuotaHysteresis()
        try await testUnregisterCancelsSettingsBeforeQueue()
        try await testOneClickOffCancelsPreparedQueue()
        try await testUnregisterCancelsPreparedQueue()
        try await testManualTurnRaceCancelsAtomicQueueStart()
        try await testQuotaHeadroomCapsSprintBatch()
        try await testConcurrentBatchDisablesQuotaLearning()
        try await testAppServerBusyOrNeedsUserNeverDispatches()
        try await testLegacyInFlightProjectIdentityHolds()
        try await testUnregisteredTerminalReportRequiresExactTurnEvidence()
        try await testExplicitUnknownQueueRecoveryRequiresTerminalAndUnregisters()
        try await testPreparedRunQuarantinesProjectButNotGlobalSlot()
        try await testConfirmedQueuedRunCannotDowngradeItsGlobalSlot()
        try await testLegacyEvidenceQuarantinesWithoutClearingCalibration()
        try await testBogusLegacyProjectCannotEscapeGlobalHold()
        try testMultipleQuarantinesRemainSelectable()
        try await testReportedPendingRunKeepsProjectReservedAfterUnregister()
        try await testQueuedAndLegacyRecoveryClearsSupersededChain()
        try await testMissingRootTerminalRecovery()
        try await testUnknownQueueOutcomeNeverReplays()
        try await testDuplicateVisibleTitleFailsClosed()
        try await testExcludedSameTitleFailsClosed()
        try await testReportWaitsForTerminalAndAccountsExactlyOnce()
        try await testAbortedGovernedTurnNeverContinues()
        print("GovernorCoordinatorTests passed")
    }

    private static func testSynchronousInvalidationDuringBaselineCancelsQueueStart() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let project = try fixture.makeGitProject("quota-baseline-generation")
        let thread = makeThread(
            id: "00000000-0000-0000-0000-000000000094",
            name: "Quota baseline generation",
            project: project.path
        )
        let actionLease = GovernorActionLease()
        let quotaGeneration = MutableQuotaGeneration(0)
        let evidence = GatedBaselineEvidenceReader(gatedCheck: 2)
        let queue = FakeQueueClient { _, startAuthorized in
            try await Task.detached {
                try startAuthorized({})
            }.value
        }
        let coordinator = fixture.coordinator(
            roots: [thread],
            activity: FakeActivityProvider(threads: [makeActivity(thread, lifecycle: .terminal)]),
            settings: FakeSettingsController(),
            turnEvidenceReader: evidence,
            queue: queue,
            quotaGenerationProvider: { quotaGeneration.current },
            actionLease: actionLease
        )
        try fixture.persistence.setRegistered(thread.id, true)
        fixture.preferences.setManagedModeEnabled(true)

        let reconcile = Task {
            await coordinator.reconcile(
                snapshot: makeSnapshot(quotaGeneration: 0),
                force: true
            )
        }
        try await evidence.waitUntilGatedCheckStarted()
        // Change an external authorization source while the second rollout
        // fingerprint I/O is already running under the action lease. The
        // coordinator must recheck it after I/O and before Process.run.
        quotaGeneration.set(1)
        evidence.releaseGatedCheck()
        await reconcile.value

        try expect(queue.invocationCount == 1, "the fixture must enter the atomic start boundary")
        try expect(queue.callCount == 0, "notification during baseline I/O must cancel before Process.run")
        try expect(evidence.checkCount == 2, "the fixture must reach the final locked fingerprint check")
        try expect(fixture.persistence.pendingRuns.isEmpty, "baseline-time invalidation must remove prepared state")
    }

    private static func testProviderGenerationChangeCancelsAtomicQueueStart() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let project = try fixture.makeGitProject("quota-provider-generation")
        let thread = makeThread(
            id: "00000000-0000-0000-0000-000000000095",
            name: "Quota provider generation",
            project: project.path
        )
        let quotaGeneration = MutableQuotaGeneration(0)
        let queue = FakeQueueClient { _, startAuthorized in
            // Simulate account/rateLimits/updated incrementing the provider's
            // thread-safe generation before the MainActor invalidation block
            // gets a chance to run.
            quotaGeneration.set(1)
            try startAuthorized({})
        }
        let coordinator = fixture.coordinator(
            roots: [thread],
            activity: FakeActivityProvider(threads: [makeActivity(thread, lifecycle: .terminal)]),
            settings: FakeSettingsController(),
            queue: queue,
            quotaGenerationProvider: { quotaGeneration.current }
        )
        try fixture.persistence.setRegistered(thread.id, true)
        fixture.preferences.setManagedModeEnabled(true)

        await coordinator.reconcile(
            snapshot: makeSnapshot(quotaGeneration: 0),
            force: true
        )

        try expect(queue.invocationCount == 1, "the fixture must reach the final queue authorization boundary")
        try expect(queue.callCount == 0, "a newer provider generation must prevent Process.run before MainActor invalidation")
        try expect(fixture.persistence.pendingRuns.isEmpty, "a pre-start generation cancellation must remove prepared state")
    }

    private static func testForcedRefreshPreservesQuotaHysteresis() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        fixture.preferences.setManagedModeEnabled(true)
        let coordinator = fixture.coordinator(
            roots: [],
            activity: FakeActivityProvider(threads: []),
            settings: FakeSettingsController(),
            queue: FakeQueueClient()
        )
        let resetAt = Date().addingTimeInterval(3_600)
        let observedAt = Date()

        await coordinator.reconcile(
            snapshot: makeSnapshot(usedPercent: 56, resetAt: resetAt, sourceLoggedAt: observedAt),
            force: true
        )
        try expect(coordinator.decision.state == .conserve, "fixture must begin in Conserve")

        await coordinator.reconcile(
            snapshot: makeSnapshot(usedPercent: 30, resetAt: resetAt, sourceLoggedAt: observedAt),
            force: true
        )
        try expect(
            coordinator.decision.state == .conserve,
            "a refreshed snapshot must not bypass the first hysteresis confirmation"
        )
    }

    private static func testOldUnregisteredAppServerActivityConsumesGlobalSlot() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let candidateProject = try fixture.makeGitProject("candidate-project")
        let activeProject = try fixture.makeGitProject("old-active-project")
        let candidate = makeThread(
            id: "00000000-0000-0000-0000-000000000096",
            name: "Managed candidate",
            project: candidateProject.path
        )
        let oldActive = makeThread(
            id: "00000000-0000-0000-0000-000000000097",
            name: "Old unregistered active",
            project: activeProject.path,
            status: .active,
            updatedAt: Date().addingTimeInterval(-48 * 60 * 60)
        )
        try fixture.persistence.setRegistered(candidate.id, true)
        fixture.preferences.setManagedModeEnabled(true)
        let queue = FakeQueueClient()
        let coordinator = fixture.coordinator(
            roots: [candidate, oldActive],
            activity: FakeActivityProvider(threads: [makeActivity(candidate, lifecycle: .terminal)]),
            settings: FakeSettingsController(),
            queue: queue
        )

        await coordinator.reconcile(snapshot: makeSnapshot(), force: true)

        try expect(coordinator.activeCount == 1, "an old unregistered App Server active root must consume a global slot")
        try expect(queue.callCount == 0, "Normal capacity must not overbook beside an old unregistered active task")
    }

    private static func testUnresolvedNonRootAppServerActivityHoldsGlobally() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let candidateProject = try fixture.makeGitProject("resolved-candidate")
        let candidate = makeThread(
            id: "00000000-0000-0000-0000-000000000098",
            name: "Resolved candidate",
            project: candidateProject.path
        )
        let unresolvedActive = ManagedThread(
            id: "00000000-0000-0000-0000-000000000099",
            name: "Unresolved non-root active",
            cwd: "",
            projectID: nil,
            parentThreadID: candidate.id,
            agentRole: "worker",
            updatedAt: Date().addingTimeInterval(-48 * 60 * 60),
            status: .active,
            activeFlags: [],
            sourceKind: "subagent"
        )
        try fixture.persistence.setRegistered(candidate.id, true)
        fixture.preferences.setManagedModeEnabled(true)
        let queue = FakeQueueClient()
        let coordinator = fixture.coordinator(
            roots: [candidate],
            allThreads: [candidate, unresolvedActive],
            activity: FakeActivityProvider(threads: [makeActivity(candidate, lifecycle: .terminal)]),
            settings: FakeSettingsController(),
            queue: queue
        )

        await coordinator.reconcile(snapshot: makeSnapshot(), force: true)

        try expect(coordinator.decision.state == .hold, "unresolved positive App Server activity must hold globally")
        try expect(queue.callCount == 0, "an unresolved active non-root task must never be ignored")
    }

    private static func testQuotaInvalidationDuringDiscoveryCancelsStaleSnapshot() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let thread = makeThread(
            id: "00000000-0000-0000-0000-000000000100",
            name: "Quota generation race",
            project: "/tmp/quota-generation-race"
        )
        let gate = AsyncGate()
        let provider = GatedThreadProvider(roots: [thread], gate: gate)
        let settings = FakeSettingsController()
        let queue = FakeQueueClient()
        let coordinator = fixture.coordinator(
            roots: [thread],
            activity: FakeActivityProvider(threads: [makeActivity(thread, lifecycle: .terminal)]),
            settings: settings,
            queue: queue,
            threadProvider: provider
        )
        try fixture.persistence.setRegistered(thread.id, true)
        fixture.preferences.setManagedModeEnabled(true)

        let reconcile = Task {
            await coordinator.reconcile(snapshot: makeSnapshot(), force: true)
        }
        try await gate.waitUntilStarted()
        coordinator.invalidateQuotaSnapshot()
        await gate.release()
        await reconcile.value

        try expect(settings.callCount == 0, "a stale quota snapshot must not reach Desktop settings")
        try expect(queue.callCount == 0, "quota invalidation during discovery must prevent queue startup")
    }

    private static func testUnregisterCancelsSettingsBeforeQueue() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let thread = makeThread(id: "00000000-0000-0000-0000-000000000107", name: "Unique unregister", project: "/tmp/u")
        let activity = FakeActivityProvider(threads: [makeActivity(thread, lifecycle: .terminal)])
        let gate = AsyncGate()
        let settings = FakeSettingsController { shouldContinue in
            await gate.markStarted()
            await gate.waitForRelease()
            guard shouldContinue() else { throw ThreadSettingsControllerError.actionCancelled }
        }
        let queue = FakeQueueClient()
        let coordinator = fixture.coordinator(
            roots: [thread],
            activity: activity,
            settings: settings,
            queue: queue
        )
        try fixture.persistence.setRegistered(thread.id, true)
        fixture.preferences.setManagedModeEnabled(true)

        let task = Task { await coordinator.reconcile(snapshot: makeSnapshot(), force: true) }
        try await gate.waitUntilStarted()
        coordinator.setThreadRegistered(thread.id, enabled: false)
        await gate.release()
        await task.value

        try expect(queue.callCount == 0, "unregistering during AX settings must prevent queue startup")
        try expect(!fixture.persistence.isRegistered(thread.id), "the cancellation must persist registration off")
        try expect(fixture.persistence.pendingRuns.isEmpty, "unregistering before prepare must leave no pending run")
    }

    private static func testOneClickOffCancelsSettingsBeforeQueue() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let thread = makeThread(id: "00000000-0000-0000-0000-000000000101", name: "Unique A", project: "/tmp/a")
        let activity = FakeActivityProvider(threads: [makeActivity(thread, lifecycle: .terminal)])
        let gate = AsyncGate()
        let settings = FakeSettingsController { shouldContinue in
            await gate.markStarted()
            await gate.waitForRelease()
            guard shouldContinue() else { throw ThreadSettingsControllerError.actionCancelled }
        }
        let queue = FakeQueueClient()
        let coordinator = fixture.coordinator(
            roots: [thread],
            activity: activity,
            settings: settings,
            queue: queue
        )
        try fixture.persistence.setRegistered(thread.id, true)
        fixture.preferences.setManagedModeEnabled(true)

        let task = Task { await coordinator.reconcile(snapshot: makeSnapshot(), force: true) }
        try await gate.waitUntilStarted()
        fixture.preferences.setManagedModeEnabled(false)
        await gate.release()
        await task.value

        try expect(queue.callCount == 0, "one-click off during settings must prevent queue startup")
        try expect(fixture.persistence.pendingRuns.isEmpty, "cancellation before prepare must leave no pending run")
    }

    private static func testOneClickOffCancelsPreparedQueue() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let thread = makeThread(id: "00000000-0000-0000-0000-000000000102", name: "Unique B", project: "/tmp/b")
        let activity = FakeActivityProvider(threads: [makeActivity(thread, lifecycle: .terminal)])
        let gate = AsyncGate()
        let queue = FakeQueueClient { shouldContinue, startAuthorized in
            await gate.markStarted()
            await gate.waitForRelease()
            _ = shouldContinue()
            try startAuthorized({})
        }
        let coordinator = fixture.coordinator(
            roots: [thread],
            activity: activity,
            settings: FakeSettingsController(),
            queue: queue
        )
        try fixture.persistence.setRegistered(thread.id, true)
        fixture.preferences.setManagedModeEnabled(true)

        let task = Task { await coordinator.reconcile(snapshot: makeSnapshot(), force: true) }
        try await gate.waitUntilStarted()
        try expect(
            fixture.persistence.pendingRuns.first?.effectiveQueueState == .prepared,
            "the crash barrier must be durable before queue awaits"
        )
        fixture.preferences.setManagedModeEnabled(false)
        await gate.release()
        await task.value

        try expect(queue.invocationCount == 1, "the fake queue authorization boundary should be entered exactly once")
        try expect(queue.callCount == 0, "one-click off must win before the external queue process starts")
        try expect(fixture.persistence.pendingRuns.isEmpty, "a queue cancelled before external start must remove prepared state")
    }

    private static func testUnregisterCancelsPreparedQueue() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let thread = makeThread(id: "00000000-0000-0000-0000-000000000108", name: "Unique prepared unregister", project: "/tmp/u2")
        let activity = FakeActivityProvider(threads: [makeActivity(thread, lifecycle: .terminal)])
        let gate = AsyncGate()
        let queue = FakeQueueClient { _, startAuthorized in
            await gate.markStarted()
            await gate.waitForRelease()
            try startAuthorized({})
        }
        let coordinator = fixture.coordinator(
            roots: [thread],
            activity: activity,
            settings: FakeSettingsController(),
            queue: queue
        )
        try fixture.persistence.setRegistered(thread.id, true)
        fixture.preferences.setManagedModeEnabled(true)

        let task = Task { await coordinator.reconcile(snapshot: makeSnapshot(), force: true) }
        try await gate.waitUntilStarted()
        try expect(
            fixture.persistence.pendingRuns.first?.effectiveQueueState == .prepared,
            "the prepared record must exist before unregister races the atomic start"
        )
        coordinator.setThreadRegistered(thread.id, enabled: false)
        await gate.release()
        await task.value

        try expect(queue.invocationCount == 1, "the queue boundary must be reached before unregister")
        try expect(queue.callCount == 0, "unregister must win at the atomic external-start boundary")
        try expect(fixture.persistence.pendingRuns.isEmpty, "unregister before external start must remove prepared state")
    }

    private static func testManualTurnRaceCancelsAtomicQueueStart() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let thread = makeThread(
            id: "00000000-0000-0000-0000-000000000109",
            name: "Manual race",
            project: "/tmp/manual-race"
        )
        let evidence = MutableTurnEvidenceReader(verification: .verified)
        let queue = FakeQueueClient { _, startAuthorized in
            // Simulate a manual Desktop turn appending to the rollout after
            // the last async discovery check but before Process.run().
            evidence.setBaselineUnchanged(false)
            try startAuthorized({})
        }
        let coordinator = fixture.coordinator(
            roots: [thread],
            activity: FakeActivityProvider(threads: [makeActivity(thread, lifecycle: .terminal)]),
            settings: FakeSettingsController(),
            turnEvidenceReader: evidence,
            queue: queue
        )
        try fixture.persistence.setRegistered(thread.id, true)
        fixture.preferences.setManagedModeEnabled(true)

        await coordinator.reconcile(snapshot: makeSnapshot(), force: true)

        try expect(queue.invocationCount == 1, "the test must reach the final queue authorization boundary")
        try expect(queue.callCount == 0, "a rollout append before Process.run must prevent the external queue start")
        try expect(fixture.persistence.pendingRuns.isEmpty, "a proven pre-start race must remove the prepared tombstone")
    }

    private static func testQuotaHeadroomCapsSprintBatch() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let threads = (1...3).map { index in
            makeThread(
                id: String(format: "00000000-0000-0000-0000-%012d", 300 + index),
                name: "Unique quota \(index)",
                project: "/tmp/quota-\(index)"
            )
        }
        let activity = FakeActivityProvider(threads: threads.map { makeActivity($0, lifecycle: .terminal) })
        let queue = FakeQueueClient()
        let coordinator = fixture.coordinator(
            roots: threads,
            activity: activity,
            settings: FakeSettingsController(),
            queue: queue
        )
        for thread in threads { try fixture.persistence.setRegistered(thread.id, true) }
        fixture.preferences.setManagedModeEnabled(true)

        await coordinator.reconcile(
            snapshot: makeSnapshot(
                usedPercent: 92,
                resetAt: Date().addingTimeInterval(1)
            ),
            force: true
        )

        try expect(coordinator.decision.state == .boost, "near-reset lag should still select a multi-slot Boost state")
        try expect(coordinator.decision.maxActive == 1, "quota headroom must cap Boost to one funded turn")
        try expect(queue.callCount == 1, "one snapshot must not fan out beyond funded quota headroom")
        try expect(fixture.persistence.inFlightPendingRuns.count == 1, "only one durable in-flight run may reserve the remaining headroom")
        try expect(
            fixture.persistence.inFlightPendingRuns.first?.mayLearnQuotaCost == true,
            "one isolated governed turn may train the quota cost model"
        )
    }

    private static func testConcurrentBatchDisablesQuotaLearning() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        var threads: [ManagedThread] = []
        for index in 1...2 {
            let project = try fixture.makeGitProject("concurrent-quota-\(index)")
            threads.append(makeThread(
                id: String(format: "00000000-0000-0000-0000-%012d", 350 + index),
                name: "Concurrent quota \(index)",
                project: project.path
            ))
        }
        let coordinator = fixture.coordinator(
            roots: threads,
            activity: FakeActivityProvider(threads: threads.map { makeActivity($0, lifecycle: .terminal) }),
            settings: FakeSettingsController(),
            queue: FakeQueueClient()
        )
        for thread in threads { try fixture.persistence.setRegistered(thread.id, true) }
        fixture.preferences.setManagedModeEnabled(true)

        await coordinator.reconcile(
            snapshot: makeSnapshot(usedPercent: 40),
            force: true
        )

        try expect(fixture.persistence.inFlightPendingRuns.count == 2, "the fixture must dispatch a concurrent batch")
        try expect(
            fixture.persistence.inFlightPendingRuns.allSatisfy { !$0.mayLearnQuotaCost },
            "every run sharing a concurrent baseline must be excluded from quota learning"
        )
    }

    private static func testAppServerBusyOrNeedsUserNeverDispatches() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let threads = [
            makeThread(id: "00000000-0000-0000-0000-000000000401", name: "Busy active", project: "/tmp/busy-1", status: .active),
            makeThread(id: "00000000-0000-0000-0000-000000000402", name: "Busy error", project: "/tmp/busy-2", status: .systemError),
            makeThread(id: "00000000-0000-0000-0000-000000000403", name: "Busy unknown", project: "/tmp/busy-3", status: .unknown),
            makeThread(id: "00000000-0000-0000-0000-000000000404", name: "Needs input", project: "/tmp/busy-4", activeFlags: ["waitingOnUserInput"]),
            makeThread(id: "00000000-0000-0000-0000-000000000405", name: "Needs approval", project: "/tmp/busy-5", activeFlags: ["waitingOnApproval"])
        ]
        let activity = FakeActivityProvider(threads: threads.map { makeActivity($0, lifecycle: .terminal) })
        let settings = FakeSettingsController()
        let queue = FakeQueueClient()
        let coordinator = fixture.coordinator(
            roots: threads,
            activity: activity,
            settings: settings,
            queue: queue
        )
        for thread in threads { try fixture.persistence.setRegistered(thread.id, true) }
        fixture.preferences.setManagedModeEnabled(true)

        await coordinator.reconcile(snapshot: makeSnapshot(), force: true)

        try expect(settings.callCount == 0, "terminal rollout must not override AppServer active/error/unknown or needs-user state")
        try expect(queue.callCount == 0, "approval and user-input waits must never be auto-continued")
    }

    private static func testLegacyInFlightProjectIdentityHolds() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let thread = makeThread(
            id: "00000000-0000-0000-0000-000000000406",
            name: "Legacy project key",
            project: fixture.directory.path
        )
        let activity = FakeActivityProvider(threads: [makeActivity(thread, lifecycle: .terminal)])
        let queue = FakeQueueClient()
        let coordinator = fixture.coordinator(
            roots: [thread],
            activity: activity,
            settings: FakeSettingsController(),
            queue: queue
        )
        try fixture.persistence.setRegistered(thread.id, true)
        try fixture.persistence.addPendingRun(PendingGovernorRun(
            runID: "00000000-0000-0000-0000-000000000407",
            threadID: thread.id,
            projectKey: "legacy-project-id-or-subdirectory",
            accountFingerprint: "account:test",
            queuedAt: Date(),
            baseline: [],
            requestedSettings: RequestedThreadSettings(model: "gpt-5.6-sol", effort: "medium", fast: false),
            queueState: .queued
        ))
        fixture.preferences.setManagedModeEnabled(true)

        await coordinator.reconcile(snapshot: makeSnapshot(), force: true)

        try expect(coordinator.decision.state == .hold, "an unmigrated in-flight project key must fail closed")
        try expect(queue.callCount == 0, "a legacy queued run must not permit a second same-worktree queue")
    }

    private static func testUnregisteredTerminalReportRequiresExactTurnEvidence() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let thread = makeThread(
            id: "00000000-0000-0000-0000-000000000408",
            name: "Cancelled report",
            project: fixture.directory.path
        )
        let run = PendingGovernorRun(
            runID: "00000000-0000-0000-0000-000000000409",
            threadID: thread.id,
            projectKey: thread.projectKey,
            accountFingerprint: "account:test",
            queuedAt: Date().addingTimeInterval(-30),
            baseline: [],
            requestedSettings: RequestedThreadSettings(model: "gpt-5.6-sol", effort: "medium", fast: false),
            turnEvidenceBaseline: makeEvidenceBaseline(),
            queueState: .queued
        )
        try fixture.persistence.setRegistered(thread.id, true)
        try fixture.persistence.addPendingRun(run)
        _ = try fixture.persistence.receive(GovernorReport(
            runID: run.runID,
            threadID: thread.id,
            status: .continue,
            nextStep: "must not continue",
            complexity: .normal,
            reason: nil,
            receivedAt: Date().addingTimeInterval(-10),
            consumed: false
        ))
        try fixture.persistence.setRegistered(thread.id, false)
        fixture.preferences.setManagedModeEnabled(true)
        let queue = FakeQueueClient()
        let coordinator = fixture.coordinator(
            roots: [thread],
            activity: FakeActivityProvider(threads: [makeActivity(thread, lifecycle: .terminal)]),
            settings: FakeSettingsController(),
            turnEvidenceReader: FakeTurnEvidenceReader(verification: .verified),
            queue: queue
        )

        await coordinator.reconcile(snapshot: makeSnapshot(), force: true)

        try expect(fixture.persistence.pendingRuns.isEmpty, "cancelled terminal report must remove its pending run")
        try expect(fixture.persistence.reports.first?.consumed == true, "cancelled terminal report must be durably consumed")
        try expect(queue.callCount == 0, "cancelled report must never queue a successor")
        try expect(fixture.preferences.isControllerCalibrated, "valid exact turn evidence must retain calibration")
    }

    private static func testExplicitUnknownQueueRecoveryRequiresTerminalAndUnregisters() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let project = try fixture.makeGitProject("unknown-outcome")
        let thread = makeThread(
            id: "00000000-0000-0000-0000-000000000410",
            name: "Unknown queue recovery",
            project: project.path
        )
        let run = PendingGovernorRun(
            runID: "00000000-0000-0000-0000-000000000411",
            threadID: thread.id,
            projectKey: thread.projectKey,
            accountFingerprint: "account:test",
            queuedAt: Date(),
            baseline: [],
            requestedSettings: RequestedThreadSettings(model: "gpt-5.6-sol", effort: "medium", fast: false),
            turnEvidenceBaseline: makeEvidenceBaseline(),
            queueState: .outcomeUnknown
        )
        try fixture.persistence.setRegistered(thread.id, true)
        try fixture.persistence.addPendingRun(run)
        let activity = FakeActivityProvider(threads: [makeActivity(thread, lifecycle: .terminal)])
        let evidence = MutableTurnEvidenceReader(verification: .pending)
        let coordinator = fixture.coordinator(
            roots: [thread],
            activity: activity,
            settings: FakeSettingsController(),
            turnEvidenceReader: evidence,
            queue: FakeQueueClient()
        )

        let quarantined = await coordinator.resolveUncertainQueueOutcome(runID: run.runID)
        try expect(quarantined, "a canonical unknown queue with no exact start must become a project quarantine")
        try expect(
            fixture.persistence.pendingRuns.first?.effectiveQueueState == .quarantined,
            "a terminal tail before the governed marker must not release the project reservation"
        )
        try expect(!fixture.persistence.isRegistered(thread.id), "quarantine must unregister automatic continuation")
        try expect(fixture.preferences.isControllerCalibrated, "pending evidence must not clear a valid calibration")

        evidence.setVerification(.verified)
        let resolved = await coordinator.resolveUncertainQueueOutcome(runID: run.runID)
        try expect(resolved, "exact post-baseline completion plus explicit confirmation may resolve an unknown queue")
        try expect(fixture.persistence.pendingRuns.isEmpty, "resolved unknown queue must remove its pending barrier")
        try expect(!fixture.persistence.isRegistered(thread.id), "recovery must unregister the task to prevent automatic replay")
    }

    private static func testPreparedRunQuarantinesProjectButNotGlobalSlot() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let lockedProject = try fixture.makeGitProject("prepared-locked")
        let otherProject = try fixture.makeGitProject("prepared-other")
        let source = makeThread(
            id: "00000000-0000-0000-0000-000000000431",
            name: "Prepared source",
            project: lockedProject.path
        )
        let sameProject = makeThread(
            id: "00000000-0000-0000-0000-000000000432",
            name: "Same project",
            project: lockedProject.path
        )
        let other = makeThread(
            id: "00000000-0000-0000-0000-000000000433",
            name: "Other project",
            project: otherProject.path
        )
        let reportedSourceRun = PendingGovernorRun(
            runID: "00000000-0000-0000-0000-000000000430",
            threadID: source.id,
            projectKey: source.projectKey,
            accountFingerprint: "account:test",
            queuedAt: Date().addingTimeInterval(-30),
            baseline: [],
            requestedSettings: RequestedThreadSettings(model: "gpt-5.6-sol", effort: "medium", fast: false),
            turnEvidenceBaseline: makeEvidenceBaseline(),
            queueState: .queued
        )
        let run = PendingGovernorRun(
            runID: "00000000-0000-0000-0000-000000000434",
            threadID: source.id,
            projectKey: source.projectKey,
            accountFingerprint: "account:test",
            queuedAt: Date(),
            baseline: [],
            requestedSettings: RequestedThreadSettings(model: "gpt-5.6-sol", effort: "medium", fast: false),
            turnEvidenceBaseline: makeEvidenceBaseline(),
            supersedesRunID: reportedSourceRun.runID,
            queueState: .prepared
        )
        try fixture.persistence.setRegistered(source.id, true)
        try fixture.persistence.addPendingRun(reportedSourceRun)
        _ = try fixture.persistence.receive(GovernorReport(
            runID: reportedSourceRun.runID,
            threadID: source.id,
            status: .continue,
            nextStep: "prepared successor",
            complexity: .normal,
            reason: nil,
            receivedAt: Date().addingTimeInterval(-20),
            consumed: false
        ))
        try fixture.persistence.addPendingRun(run)
        let activity = FakeActivityProvider(threads: [makeActivity(source, lifecycle: .terminal)])
        let queue = FakeQueueClient()
        let coordinator = fixture.coordinator(
            roots: [source],
            activity: activity,
            settings: FakeSettingsController(),
            turnEvidenceReader: FakeTurnEvidenceReader(verification: .pending),
            queue: queue
        )

        let quarantined = await coordinator.resolveUncertainQueueOutcome(runID: run.runID)
        try expect(quarantined, "a prepared run with no start evidence must be quarantined, never released")
        try expect(
            fixture.persistence.pendingRuns.first?.isQuarantined == true
                && fixture.persistence.pendingRuns.first?.reservesConcurrencySlot == false,
            "quarantine must keep the project lock without consuming a global activity slot"
        )
        try expect(
            fixture.persistence.pendingRuns.map(\.runID) == [run.runID],
            "quarantining a prepared successor must atomically remove its superseded source reservation"
        )
        try expect(
            fixture.persistence.reports.first(where: { $0.runID == reportedSourceRun.runID })?.consumed == true,
            "quarantining a prepared successor must atomically consume the superseded report"
        )

        try fixture.persistence.setRegistered(sameProject.id, true)
        try fixture.persistence.setRegistered(other.id, true)
        fixture.preferences.setManagedModeEnabled(true)
        activity.setThreads([
            makeActivity(sameProject, lifecycle: .terminal),
            makeActivity(other, lifecycle: .terminal)
        ])
        let resumedCoordinator = fixture.coordinator(
            roots: [sameProject, other],
            activity: activity,
            settings: FakeSettingsController(),
            queue: queue
        )
        await resumedCoordinator.reconcile(snapshot: makeSnapshot(), force: true)

        try expect(queue.callCount == 1, "a quarantine must still allow a funded turn in another project")
        try expect(
            fixture.persistence.pendingRuns.contains(where: { $0.threadID == other.id && !$0.isQuarantined }),
            "the other project must be the one admitted"
        )
        try expect(
            !fixture.persistence.pendingRuns.contains(where: { $0.threadID == sameProject.id }),
            "the quarantined project must remain blocked"
        )
    }

    private static func testLegacyEvidenceQuarantinesWithoutClearingCalibration() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let project = try fixture.makeGitProject("legacy-evidence")
        let thread = makeThread(
            id: "00000000-0000-0000-0000-000000000435",
            name: "Legacy evidence",
            project: project.path
        )
        let run = PendingGovernorRun(
            runID: "00000000-0000-0000-0000-000000000436",
            threadID: thread.id,
            projectKey: thread.projectKey,
            accountFingerprint: "account:test",
            queuedAt: Date(),
            baseline: [],
            requestedSettings: nil,
            turnEvidenceBaseline: nil,
            queueState: .prepared
        )
        try fixture.persistence.setRegistered(thread.id, true)
        try fixture.persistence.addPendingRun(run)
        let coordinator = fixture.coordinator(
            roots: [thread],
            activity: FakeActivityProvider(threads: [makeActivity(thread, lifecycle: .terminal)]),
            settings: FakeSettingsController(),
            queue: FakeQueueClient()
        )

        let quarantined = await coordinator.resolveUncertainQueueOutcome(runID: run.runID)

        try expect(quarantined, "legacy nil evidence with canonical discovery must become a quarantine")
        try expect(fixture.persistence.pendingRuns.first?.isQuarantined == true, "legacy evidence must not be mistaken for completion")
        try expect(fixture.preferences.isControllerCalibrated, "missing legacy evidence must not invalidate current UI calibration")
    }

    private static func testConfirmedQueuedRunCannotDowngradeItsGlobalSlot() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let queuedProject = try fixture.makeGitProject("queued-reservation")
        let otherProject = try fixture.makeGitProject("queued-other")
        let source = makeThread(
            id: "00000000-0000-0000-0000-000000000443",
            name: "Confirmed queued source",
            project: queuedProject.path
        )
        let other = makeThread(
            id: "00000000-0000-0000-0000-000000000444",
            name: "Queued other",
            project: otherProject.path
        )
        let run = PendingGovernorRun(
            runID: "00000000-0000-0000-0000-000000000445",
            threadID: source.id,
            projectKey: source.projectKey,
            accountFingerprint: "account:test",
            queuedAt: Date(),
            baseline: [],
            requestedSettings: RequestedThreadSettings(model: "gpt-5.6-sol", effort: "medium", fast: false),
            turnEvidenceBaseline: makeEvidenceBaseline(),
            queueState: .queued
        )
        try fixture.persistence.setRegistered(source.id, true)
        try fixture.persistence.setRegistered(other.id, true)
        try fixture.persistence.addPendingRun(run)
        let activity = FakeActivityProvider(threads: [
            makeActivity(source, lifecycle: .terminal),
            makeActivity(other, lifecycle: .terminal)
        ])
        let queue = FakeQueueClient()
        let coordinator = fixture.coordinator(
            roots: [source, other],
            activity: activity,
            settings: FakeSettingsController(),
            turnEvidenceReader: FakeTurnEvidenceReader(verification: .pending),
            queue: queue
        )

        let downgraded = await coordinator.resolveUncertainQueueOutcome(runID: run.runID)
        try expect(!downgraded, "a confirmed queued run without exact terminal evidence must not become a quarantine")
        try expect(
            fixture.persistence.pendingRuns.first?.effectiveQueueState == .queued
                && fixture.persistence.pendingRuns.first?.reservesConcurrencySlot == true,
            "the queued run must retain its normal global slot reservation"
        )

        fixture.preferences.setManagedModeEnabled(true)
        await coordinator.reconcile(snapshot: makeSnapshot(), force: true)
        try expect(queue.callCount == 0, "a delayed confirmed queue must prevent another turn from overbooking the only Normal slot")
    }

    private static func testBogusLegacyProjectCannotEscapeGlobalHold() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let thread = makeThread(
            id: "00000000-0000-0000-0000-000000000437",
            name: "Bogus legacy",
            project: "/path/that/does/not/exist"
        )
        let run = PendingGovernorRun(
            runID: "00000000-0000-0000-0000-000000000438",
            threadID: thread.id,
            projectKey: "bogus-current-version-key",
            projectIdentityVersion: ProjectIdentity.currentSchemeVersion,
            accountFingerprint: "account:test",
            queuedAt: Date(),
            baseline: [],
            requestedSettings: nil,
            turnEvidenceBaseline: nil,
            queueState: .outcomeUnknown
        )
        try fixture.persistence.setRegistered(thread.id, true)
        try fixture.persistence.addPendingRun(run)
        let coordinator = fixture.coordinator(
            roots: [],
            activity: FakeActivityProvider(threads: []),
            settings: FakeSettingsController(),
            queue: FakeQueueClient(),
            threadProvider: FakeThreadProvider(
                roots: [],
                failure: GovernorTestFailure.failed("discovery unavailable")
            )
        )

        let resolved = await coordinator.resolveUncertainQueueOutcome(runID: run.runID)
        try expect(!resolved, "an arbitrary legacy key plus discovery failure must not create a false project boundary")
        try expect(fixture.persistence.pendingRuns == [run], "the global unknown-outcome barrier must remain durable")

        fixture.preferences.setManagedModeEnabled(true)
        await coordinator.reconcile(snapshot: makeSnapshot(), force: true)
        try expect(coordinator.decision.state == .hold, "an unresolvable legacy pending run must remain globally fail closed")
    }

    private static func testMultipleQuarantinesRemainSelectable() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let older = PendingGovernorRun(
            runID: "00000000-0000-0000-0000-000000000439",
            threadID: "00000000-0000-0000-0000-000000000440",
            projectKey: "/tmp/quarantine-a",
            accountFingerprint: "account:test",
            queuedAt: Date().addingTimeInterval(-30),
            baseline: [],
            queueState: .quarantined
        )
        let newer = PendingGovernorRun(
            runID: "00000000-0000-0000-0000-000000000441",
            threadID: "00000000-0000-0000-0000-000000000442",
            projectKey: "/tmp/quarantine-b",
            accountFingerprint: "account:test",
            queuedAt: Date(),
            baseline: [],
            queueState: .quarantined
        )
        try fixture.persistence.addPendingRun(newer)
        try fixture.persistence.addPendingRun(older)
        let coordinator = fixture.coordinator(
            roots: [],
            activity: FakeActivityProvider(threads: []),
            settings: FakeSettingsController(),
            queue: FakeQueueClient()
        )
        try expect(
            coordinator.recoverableQueueRuns.map(\.runID) == [older.runID, newer.runID],
            "every quarantine must remain exposed in stable oldest-first menu order"
        )
    }

    private static func testReportedPendingRunKeepsProjectReservedAfterUnregister() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let project = fixture.directory.path
        let archivedSource = makeThread(
            id: "00000000-0000-0000-0000-000000000421",
            name: "Archived reported source",
            project: project
        )
        let candidate = makeThread(
            id: "00000000-0000-0000-0000-000000000422",
            name: "Same project candidate",
            project: project
        )
        let run = PendingGovernorRun(
            runID: "00000000-0000-0000-0000-000000000423",
            threadID: archivedSource.id,
            projectKey: archivedSource.projectKey,
            accountFingerprint: "account:test",
            queuedAt: Date().addingTimeInterval(-10),
            baseline: [],
            requestedSettings: RequestedThreadSettings(model: "gpt-5.6-sol", effort: "medium", fast: false),
            turnEvidenceBaseline: makeEvidenceBaseline(),
            queueState: .queued
        )
        try fixture.persistence.setRegistered(archivedSource.id, true)
        try fixture.persistence.addPendingRun(run)
        _ = try fixture.persistence.receive(GovernorReport(
            runID: run.runID,
            threadID: archivedSource.id,
            status: .continue,
            nextStep: "continue later",
            complexity: .normal,
            reason: nil,
            receivedAt: Date(),
            consumed: false
        ))
        try fixture.persistence.setRegistered(archivedSource.id, false)
        try fixture.persistence.setRegistered(candidate.id, true)
        fixture.preferences.setManagedModeEnabled(true)
        let activity = FakeActivityProvider(threads: [
            makeActivity(archivedSource, lifecycle: .terminal),
            makeActivity(candidate, lifecycle: .terminal)
        ])
        let queue = FakeQueueClient()
        let evidence = MutableTurnEvidenceReader(verification: .pending)
        let coordinator = fixture.coordinator(
            roots: [candidate],
            allThreads: [candidate],
            activity: activity,
            settings: FakeSettingsController(),
            turnEvidenceReader: evidence,
            queue: queue
        )

        await coordinator.reconcile(snapshot: makeSnapshot(), force: true)

        try expect(
            activity.lastRelevantThreadIDs.contains(archivedSource.id),
            "every unconsumed pending run must remain explicitly relevant after unregister/archive"
        )
        try expect(
            activity.lastRelevantProjectKeys.contains(archivedSource.projectKey),
            "every unconsumed pending run must reserve its canonical project"
        )
        try expect(queue.callCount == 0, "a reported but unverified run must block another task in the same worktree")
        try expect(fixture.persistence.pendingRuns == [run], "the reported pending run must remain durable until exact terminal evidence")
        try expect(
            coordinator.recoverableQueueRuns.map(\.runID) == [run.runID],
            "a reported pending run must remain visible in the manual recovery menu"
        )

        fixture.preferences.setManagedModeEnabled(false)
        evidence.setVerification(.verified)
        let resolved = await coordinator.resolveUncertainQueueOutcome(runID: run.runID)
        try expect(resolved, "exact terminal evidence must provide a safe release path for a reported run")
        try expect(fixture.persistence.pendingRuns.isEmpty, "reported run recovery must atomically release its reservation")
        try expect(
            fixture.persistence.reports.first(where: { $0.runID == run.runID })?.consumed == true,
            "reported run recovery must atomically consume its durable checkpoint"
        )
    }

    private static func testQueuedAndLegacyRecoveryClearsSupersededChain() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let thread = makeThread(
            id: "00000000-0000-0000-0000-000000000412",
            name: "Legacy queued recovery",
            project: fixture.directory.path
        )
        let source = PendingGovernorRun(
            runID: "00000000-0000-0000-0000-000000000413",
            threadID: thread.id,
            projectKey: thread.projectKey,
            accountFingerprint: "account:test",
            queuedAt: Date().addingTimeInterval(-60),
            baseline: [],
            requestedSettings: RequestedThreadSettings(model: "gpt-5.6-sol", effort: "medium", fast: false),
            turnEvidenceBaseline: makeEvidenceBaseline(),
            queueState: .queued
        )
        let replacement = PendingGovernorRun(
            runID: "00000000-0000-0000-0000-000000000414",
            threadID: thread.id,
            projectKey: "legacy-project-id",
            accountFingerprint: "account:test",
            queuedAt: Date().addingTimeInterval(-30),
            baseline: [],
            requestedSettings: RequestedThreadSettings(model: "gpt-5.6-sol", effort: "medium", fast: false),
            turnEvidenceBaseline: makeEvidenceBaseline(),
            supersedesRunID: source.runID,
            queueState: .queued
        )
        try fixture.persistence.setRegistered(thread.id, true)
        try fixture.persistence.addPendingRun(source)
        _ = try fixture.persistence.receive(GovernorReport(
            runID: source.runID,
            threadID: thread.id,
            status: .continue,
            nextStep: "must never replay",
            complexity: .normal,
            reason: nil,
            receivedAt: Date().addingTimeInterval(-40),
            consumed: false
        ))
        try fixture.persistence.addPendingRun(replacement)
        let coordinator = fixture.coordinator(
            roots: [thread],
            activity: FakeActivityProvider(threads: [makeActivity(thread, lifecycle: .terminal)]),
            settings: FakeSettingsController(),
            queue: FakeQueueClient()
        )

        try expect(
            coordinator.recoverableQueueRuns.map(\.runID) == [replacement.runID],
            "ordinary queued runs without a report must be exposed for explicit recovery"
        )
        let resolved = await coordinator.resolveUncertainQueueOutcome(runID: replacement.runID)
        try expect(resolved, "terminal explicit recovery must allow a legacy project-key mismatch")
        try expect(fixture.persistence.pendingRuns.isEmpty, "recovery must atomically remove replacement and superseded pending runs")
        try expect(
            fixture.persistence.reports.first(where: { $0.runID == source.runID })?.consumed == true,
            "recovery must atomically consume the superseded continuation report"
        )
        try expect(!fixture.persistence.isRegistered(thread.id), "recovery must leave the task unregistered")
        try fixture.persistence.setRegistered(thread.id, true)
        let replayed = try fixture.persistence.consumeSupersededReports()
        try expect(
            replayed.isEmpty,
            "re-registering after recovery must not rediscover an old continuation chain"
        )
    }

    private static func testMissingRootTerminalRecovery() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let archivedThread = makeThread(
            id: "00000000-0000-0000-0000-000000000419",
            name: "Archived recovery",
            project: fixture.directory.appendingPathComponent("deleted-worktree").path
        )
        let run = PendingGovernorRun(
            runID: "00000000-0000-0000-0000-000000000420",
            threadID: archivedThread.id,
            projectKey: "legacy-deleted-worktree",
            accountFingerprint: "account:test",
            queuedAt: Date().addingTimeInterval(-60),
            baseline: [],
            requestedSettings: RequestedThreadSettings(model: "gpt-5.6-sol", effort: "medium", fast: false),
            turnEvidenceBaseline: makeEvidenceBaseline(),
            queueState: .queued
        )
        try fixture.persistence.setRegistered(archivedThread.id, true)
        try fixture.persistence.addPendingRun(run)
        let coordinator = fixture.coordinator(
            roots: [],
            allThreads: [],
            activity: FakeActivityProvider(threads: [makeActivity(archivedThread, lifecycle: .terminal)]),
            settings: FakeSettingsController(),
            queue: FakeQueueClient()
        )

        let resolved = await coordinator.resolveUncertainQueueOutcome(runID: run.runID)

        try expect(resolved, "an archived or deleted-worktree task may be explicitly abandoned after terminal rollout evidence")
        try expect(fixture.persistence.pendingRuns.isEmpty, "missing-root recovery must clear the durable slot")
        try expect(!fixture.persistence.isRegistered(archivedThread.id), "missing-root recovery must unregister the task")
    }

    private static func testUnknownQueueOutcomeNeverReplays() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let thread = makeThread(id: "00000000-0000-0000-0000-000000000103", name: "Unique C", project: "/tmp/c")
        let activity = FakeActivityProvider(threads: [makeActivity(thread, lifecycle: .terminal)])
        let queue = FakeQueueClient { _, startAuthorized in
            try startAuthorized({})
            throw CodexQueueError.outcomeUnknown("test unknown")
        }
        let coordinator = fixture.coordinator(
            roots: [thread],
            activity: activity,
            settings: FakeSettingsController(),
            queue: queue
        )
        try fixture.persistence.setRegistered(thread.id, true)
        fixture.preferences.setManagedModeEnabled(true)

        await coordinator.reconcile(snapshot: makeSnapshot(), force: true)
        try expect(queue.callCount == 1, "the first queue attempt must cross the boundary once")
        try expect(
            fixture.persistence.unresolvedQueueOutcomeRuns.count == 1,
            "unknown queue outcome must remain a durable Hold barrier"
        )
        await coordinator.reconcile(snapshot: makeSnapshot(), force: true)
        try expect(queue.callCount == 1, "an unknown outcome must never be replayed automatically")
    }

    private static func testDuplicateVisibleTitleFailsClosed() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let target = makeThread(id: "00000000-0000-0000-0000-000000000104", name: "Duplicate", project: "/tmp/d1")
        let other = makeThread(id: "00000000-0000-0000-0000-000000000105", name: "Duplicate", project: "/tmp/d2")
        let activity = FakeActivityProvider(threads: [
            makeActivity(target, lifecycle: .terminal),
            makeActivity(other, lifecycle: .terminal)
        ])
        let settings = FakeSettingsController()
        let queue = FakeQueueClient()
        let coordinator = fixture.coordinator(
            roots: [target, other],
            activity: activity,
            settings: settings,
            queue: queue
        )
        try fixture.persistence.setRegistered(target.id, true)
        fixture.preferences.setManagedModeEnabled(true)

        await coordinator.reconcile(snapshot: makeSnapshot(), force: true)
        try expect(settings.callCount == 0, "offscreen duplicate titles must block every AX write")
        try expect(queue.callCount == 0, "a title-ambiguous UUID must never be queued")
    }

    private static func testExcludedSameTitleFailsClosed() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let target = makeThread(
            id: "00000000-0000-0000-0000-000000000417",
            name: "Duplicate excluded",
            project: fixture.directory.path
        )
        let excluded = ManagedThread(
            id: "00000000-0000-0000-0000-000000000418",
            name: target.name,
            cwd: target.cwd,
            projectID: nil,
            parentThreadID: target.id,
            agentRole: "worker",
            updatedAt: Date(),
            status: .idle,
            activeFlags: [],
            sourceKind: "subAgent"
        )
        let settings = FakeSettingsController()
        let queue = FakeQueueClient()
        let coordinator = fixture.coordinator(
            roots: [target],
            allThreads: [target, excluded],
            activity: FakeActivityProvider(threads: [makeActivity(target, lifecycle: .terminal)]),
            settings: settings,
            queue: queue
        )
        try fixture.persistence.setRegistered(target.id, true)
        fixture.preferences.setManagedModeEnabled(true)

        await coordinator.reconcile(snapshot: makeSnapshot(), force: true)

        try expect(settings.callCount == 0, "an excluded same-title task must block every AX write")
        try expect(queue.callCount == 0, "an excluded same-title task must never be queued through the target UUID")
    }

    private static func testReportWaitsForTerminalAndAccountsExactlyOnce() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let thread = makeThread(id: "00000000-0000-0000-0000-000000000106", name: "Unique E", project: "/tmp/e")
        let activity = FakeActivityProvider(threads: [makeActivity(thread, lifecycle: .active)])
        let queue = FakeQueueClient()
        let queuedAt = Date().addingTimeInterval(-20)
        let reportAt = Date().addingTimeInterval(-10)
        let resetAt = Date().addingTimeInterval(3_600)
        let run = PendingGovernorRun(
            runID: "00000000-0000-0000-0000-000000000201",
            threadID: thread.id,
            projectKey: thread.projectKey,
            accountFingerprint: "account:test",
            queuedAt: queuedAt,
            baseline: [QuotaBaseline(
                bucketID: "codex.primary",
                windowID: "window-1",
                resetAt: resetAt,
                usedPercent: 10
            )],
            requestedSettings: RequestedThreadSettings(model: "gpt-5.6-sol", effort: "medium", fast: false),
            turnEvidenceBaseline: makeEvidenceBaseline()
        )
        try fixture.persistence.setRegistered(thread.id, true)
        try fixture.persistence.addPendingRun(run)
        _ = try fixture.persistence.receive(GovernorReport(
            runID: run.runID,
            threadID: thread.id,
            status: .continue,
            nextStep: "continue safely",
            complexity: .normal,
            reason: nil,
            receivedAt: reportAt,
            consumed: false
        ))
        fixture.preferences.setManagedModeEnabled(true)
        let coordinator = fixture.coordinator(
            roots: [thread],
            activity: activity,
            settings: FakeSettingsController(),
            turnEvidenceReader: FakeTurnEvidenceReader(verification: .verified),
            queue: queue
        )
        let snapshot = makeSnapshot(
            usedPercent: 12,
            resetAt: resetAt,
            sourceLoggedAt: reportAt.addingTimeInterval(6)
        )

        await coordinator.reconcile(snapshot: snapshot, force: true)
        try expect(fixture.persistence.turnHistory.isEmpty, "an in-turn report must not account quota before task_complete")
        try expect(queue.callCount == 0, "an active rollout must not dispatch its successor")

        activity.setThreads([makeActivity(thread, lifecycle: .terminal)])
        await coordinator.reconcile(snapshot: snapshot, force: true)
        try expect(fixture.persistence.turnHistory.map(\.percent) == [2], "a terminal report must account one accurate delta")
        try expect(queue.callCount == 1, "a terminal continue report must dispatch one successor")
        try expect(
            fixture.persistence.reports.first(where: { $0.runID == run.runID })?.consumed == true,
            "dispatching a successor must durably consume its source report"
        )

        await coordinator.reconcile(snapshot: snapshot, force: true)
        try expect(fixture.persistence.turnHistory.count == 1, "a consumed report must never account twice")
        try expect(queue.callCount == 1, "a consumed report must never dispatch twice")
    }

    private static func testAbortedGovernedTurnNeverContinues() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let thread = makeThread(
            id: "00000000-0000-0000-0000-000000000415",
            name: "Aborted governed turn",
            project: fixture.directory.path
        )
        let run = PendingGovernorRun(
            runID: "00000000-0000-0000-0000-000000000416",
            threadID: thread.id,
            projectKey: thread.projectKey,
            accountFingerprint: "account:test",
            queuedAt: Date().addingTimeInterval(-30),
            baseline: [],
            requestedSettings: RequestedThreadSettings(model: "gpt-5.6-sol", effort: "medium", fast: false),
            turnEvidenceBaseline: makeEvidenceBaseline(),
            queueState: .queued
        )
        try fixture.persistence.setRegistered(thread.id, true)
        try fixture.persistence.addPendingRun(run)
        _ = try fixture.persistence.receive(GovernorReport(
            runID: run.runID,
            threadID: thread.id,
            status: .continue,
            nextStep: "must not continue after abort",
            complexity: .normal,
            reason: nil,
            receivedAt: Date().addingTimeInterval(-10),
            consumed: false
        ))
        fixture.preferences.setManagedModeEnabled(true)
        let queue = FakeQueueClient()
        let coordinator = fixture.coordinator(
            roots: [thread],
            activity: FakeActivityProvider(threads: [makeActivity(thread, lifecycle: .terminal)]),
            settings: FakeSettingsController(),
            turnEvidenceReader: FakeTurnEvidenceReader(verification: .aborted),
            queue: queue
        )

        await coordinator.reconcile(snapshot: makeSnapshot(), force: true)

        try expect(queue.callCount == 0, "an aborted governed turn must never queue a successor")
        try expect(fixture.persistence.pendingRuns.isEmpty, "abort handling must consume the pending run")
        try expect(fixture.persistence.reports.first?.consumed == true, "abort handling must durably consume its report")
        try expect(!fixture.persistence.isRegistered(thread.id), "abort handling must unregister the task")
    }

    private static func makeThread(
        id: String,
        name: String,
        project: String,
        status: ManagedThreadStatus = .idle,
        activeFlags: [String] = [],
        updatedAt: Date = Date()
    ) -> ManagedThread {
        ManagedThread(
            id: id,
            name: name,
            cwd: project,
            projectID: nil,
            parentThreadID: nil,
            agentRole: nil,
            updatedAt: updatedAt,
            status: status,
            activeFlags: activeFlags,
            sourceKind: "vscode"
        )
    }

    private static func makeActivity(
        _ thread: ManagedThread,
        lifecycle: RolloutLifecycleState
    ) -> RolloutThreadActivity {
        RolloutThreadActivity(
            metadata: RolloutThreadMetadata(
                id: thread.id,
                rolloutPath: "/tmp/\(thread.id).jsonl",
                cwd: thread.cwd,
                projectID: thread.projectID,
                source: "vscode",
                threadSource: "user",
                agentRole: nil,
                updatedAt: thread.updatedAt,
                name: thread.name
            ),
            lifecycle: lifecycle
        )
    }

    private static func makeSnapshot(
        usedPercent: Double = 48,
        resetAt: Date = Date().addingTimeInterval(3_600),
        sourceLoggedAt: Date = Date(),
        quotaGeneration: UInt64 = 0
    ) -> UsageSnapshot {
        UsageSnapshot(
            buckets: [QuotaBucket(
                id: "codex.primary",
                windowID: "window-1",
                usedPercent: usedPercent,
                resetAt: resetAt,
                duration: 7_200,
                sourceLoggedAt: sourceLoggedAt,
                isValid: true
            )],
            accountFingerprint: "account:test",
            rateLimitReachedType: nil,
            spendControlReached: false,
            planType: "pro",
            sourceLoggedAt: sourceLoggedAt,
            updatedAt: sourceLoggedAt,
            quotaGeneration: quotaGeneration
        )
    }
}

@MainActor
private final class Fixture {
    let directory: URL
    let defaults: UserDefaults
    let suite: String
    let preferences: GovernorPreferences
    let persistence: GovernorPersistence

    init() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("CodexUsageBar-GovernorTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        suite = "local.codex.usagebar.governor-tests.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else {
            throw GovernorTestFailure.failed("unable to create isolated defaults")
        }
        self.defaults = defaults
        preferences = GovernorPreferences(
            defaults: defaults,
            calibrationIdentityProvider: { "test-desktop-build" }
        )
        preferences.markControllerCalibrated(accountFingerprint: "account:test")
        persistence = GovernorPersistence(fileURL: directory.appendingPathComponent("state.json"))
    }

    func coordinator(
        roots: [ManagedThread],
        allThreads: [ManagedThread]? = nil,
        activity: FakeActivityProvider,
        settings: FakeSettingsController,
        turnEvidenceReader: any GovernedTurnEvidenceReading = FakeTurnEvidenceReader(),
        queue: FakeQueueClient,
        threadProvider: (any CodexThreadProviding)? = nil,
        quotaGenerationProvider: @escaping @Sendable () -> UInt64? = { nil },
        actionLease: GovernorActionLease = GovernorActionLease()
    ) -> GovernorCoordinator {
        GovernorCoordinator(
            preferences: preferences,
            actionLease: actionLease,
            threadProvider: threadProvider ?? FakeThreadProvider(roots: roots, allThreads: allThreads),
            activityProvider: activity,
            settingsController: settings,
            turnEvidenceReader: turnEvidenceReader,
            queueClient: queue,
            persistence: persistence,
            desktopSessionProvider: { "test-desktop-session" },
            controllerCalibrationTokenProvider: { "test-desktop-build" },
            accountFingerprintProvider: { "account:test" },
            accountFingerprintRefresher: { "account:test" },
            quotaGenerationProvider: quotaGenerationProvider,
            validatedQueueExecutableProvider: { token in
                guard token == "test-desktop-build" else { return nil }
                return CodexExecutableIdentity(canonicalPath: "/tmp/fake-codex", sha256: "test-sha256")
            }
        )
    }

    func makeGitProject(_ name: String) throws -> URL {
        let url = directory.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", url.path, "init", "--quiet"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw GovernorTestFailure.failed("unable to initialize isolated Git project")
        }
        return url
    }

    func cleanup() {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: directory)
    }
}

private final class FakeThreadProvider: CodexThreadProviding, @unchecked Sendable {
    let roots: [ManagedThread]
    let allThreads: [ManagedThread]
    let failure: Error?
    init(roots: [ManagedThread], allThreads: [ManagedThread]? = nil, failure: Error? = nil) {
        self.roots = roots
        self.allThreads = allThreads ?? roots
        self.failure = failure
    }
    func fetchCatalog(limit _: Int) async throws -> ManagedThreadCatalog {
        if let failure { throw failure }
        return ManagedThreadCatalog(allThreads: allThreads, roots: roots)
    }
}

private final class MutableQuotaGeneration: @unchecked Sendable {
    private let lock = NSLock()
    private var value: UInt64

    init(_ value: UInt64) {
        self.value = value
    }

    var current: UInt64 {
        lock.withLock { value }
    }

    func set(_ value: UInt64) {
        lock.withLock { self.value = value }
    }
}

private final class GatedBaselineEvidenceReader: GovernedTurnEvidenceReading, @unchecked Sendable {
    private let condition = NSCondition()
    private let gatedCheck: Int
    private var gatedCheckStarted = false
    private var gatedCheckReleased = false
    private var checks = 0

    init(gatedCheck: Int = 1) {
        self.gatedCheck = gatedCheck
    }

    var checkCount: Int {
        condition.lock()
        defer { condition.unlock() }
        return checks
    }

    func waitUntilGatedCheckStarted() async throws {
        let deadline = Date().addingTimeInterval(5)
        while true {
            if isGatedCheckStarted() { return }
            guard Date() < deadline else {
                throw GovernorTestFailure.failed("timed out waiting for the baseline evidence gate")
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    private func isGatedCheckStarted() -> Bool {
        condition.lock()
        defer { condition.unlock() }
        return gatedCheckStarted
    }

    func releaseGatedCheck() {
        condition.lock()
        gatedCheckReleased = true
        condition.broadcast()
        condition.unlock()
    }

    func captureBaseline(threadID _: String) throws -> GovernedTurnEvidenceBaseline {
        makeEvidenceBaseline()
    }

    func isBaselineUnchanged(
        threadID _: String,
        baseline _: GovernedTurnEvidenceBaseline
    ) throws -> Bool {
        condition.lock()
        checks += 1
        if checks == gatedCheck {
            gatedCheckStarted = true
            condition.broadcast()
            while !gatedCheckReleased {
                condition.wait()
            }
        }
        condition.unlock()
        return true
    }

    func verifyCompletedTurn(
        threadID _: String,
        runID _: String,
        baseline _: GovernedTurnEvidenceBaseline,
        expected _: RequestedThreadSettings
    ) throws -> GovernedTurnVerification {
        .verified
    }
}

private final class GatedThreadProvider: CodexThreadProviding, @unchecked Sendable {
    private let roots: [ManagedThread]
    private let gate: AsyncGate

    init(roots: [ManagedThread], gate: AsyncGate) {
        self.roots = roots
        self.gate = gate
    }

    func fetchCatalog(limit _: Int) async throws -> ManagedThreadCatalog {
        await gate.markStarted()
        await gate.waitForRelease()
        return ManagedThreadCatalog(allThreads: roots, roots: roots)
    }
}

private final class FakeActivityProvider: RolloutActivityProviding, @unchecked Sendable {
    private let lock = NSLock()
    private var threads: [RolloutThreadActivity]
    private var relevantThreadIDs: Set<String> = []
    private var relevantProjectKeys: Set<String> = []

    init(threads: [RolloutThreadActivity]) { self.threads = threads }

    var lastRelevantThreadIDs: Set<String> { lock.withLock { relevantThreadIDs } }
    var lastRelevantProjectKeys: Set<String> { lock.withLock { relevantProjectKeys } }

    func setThreads(_ threads: [RolloutThreadActivity]) {
        lock.lock()
        self.threads = threads
        lock.unlock()
    }

    func snapshot(
        relevantThreadIDs: Set<String>,
        relevantProjectKeys: Set<String>,
        recentWindow _: TimeInterval,
        now _: Date
    ) throws -> RolloutActivitySnapshot {
        lock.lock()
        defer { lock.unlock() }
        self.relevantThreadIDs = relevantThreadIDs
        self.relevantProjectKeys = relevantProjectKeys
        return RolloutActivitySnapshot(threads: threads)
    }
}

private final class FakeSettingsController: ThreadSettingsControlling, @unchecked Sendable {
    typealias Handler = @Sendable (@escaping @Sendable () -> Bool) async throws -> Void
    private let lock = NSLock()
    private var calls = 0
    private let handler: Handler?

    init(handler: Handler? = nil) { self.handler = handler }
    var callCount: Int { lock.withLock { calls } }

    func apply(
        _ settings: RequestedThreadSettings,
        to threadID: String,
        visibleTitle: String,
        shouldContinue: @escaping @Sendable () -> Bool
    ) async throws {
        lock.withLock { calls += 1 }
        try await handler?(shouldContinue)
    }
}

private struct FakeTurnEvidenceReader: GovernedTurnEvidenceReading {
    let verification: GovernedTurnVerification

    init(verification: GovernedTurnVerification = .verified) {
        self.verification = verification
    }

    func captureBaseline(threadID _: String) throws -> GovernedTurnEvidenceBaseline {
        makeEvidenceBaseline()
    }

    func isBaselineUnchanged(
        threadID _: String,
        baseline _: GovernedTurnEvidenceBaseline
    ) throws -> Bool {
        true
    }

    func verifyCompletedTurn(
        threadID _: String,
        runID _: String,
        baseline _: GovernedTurnEvidenceBaseline,
        expected _: RequestedThreadSettings
    ) throws -> GovernedTurnVerification {
        verification
    }
}

private final class MutableTurnEvidenceReader: GovernedTurnEvidenceReading, @unchecked Sendable {
    private let lock = NSLock()
    private var verification: GovernedTurnVerification
    private var baselineUnchanged = true

    init(verification: GovernedTurnVerification) {
        self.verification = verification
    }

    func setVerification(_ verification: GovernedTurnVerification) {
        lock.withLock { self.verification = verification }
    }

    func setBaselineUnchanged(_ unchanged: Bool) {
        lock.withLock { baselineUnchanged = unchanged }
    }

    func captureBaseline(threadID _: String) throws -> GovernedTurnEvidenceBaseline {
        makeEvidenceBaseline()
    }

    func isBaselineUnchanged(
        threadID _: String,
        baseline _: GovernedTurnEvidenceBaseline
    ) throws -> Bool {
        lock.withLock { baselineUnchanged }
    }

    func verifyCompletedTurn(
        threadID _: String,
        runID _: String,
        baseline _: GovernedTurnEvidenceBaseline,
        expected _: RequestedThreadSettings
    ) throws -> GovernedTurnVerification {
        lock.withLock { verification }
    }
}

private struct ThrowingTurnEvidenceReader: GovernedTurnEvidenceReading {
    func captureBaseline(threadID _: String) throws -> GovernedTurnEvidenceBaseline {
        throw ThreadSettingsControllerError.currentSettingsUnavailable
    }

    func isBaselineUnchanged(
        threadID _: String,
        baseline _: GovernedTurnEvidenceBaseline
    ) throws -> Bool {
        throw ThreadSettingsControllerError.currentSettingsUnavailable
    }

    func verifyCompletedTurn(
        threadID _: String,
        runID _: String,
        baseline _: GovernedTurnEvidenceBaseline,
        expected _: RequestedThreadSettings
    ) throws -> GovernedTurnVerification {
        throw ThreadSettingsControllerError.currentSettingsUnavailable
    }
}

private func makeEvidenceBaseline() -> GovernedTurnEvidenceBaseline {
    GovernedTurnEvidenceBaseline(
        rolloutPath: "/tmp/fake-rollout.jsonl",
        byteOffset: 0,
        latestOrdinal: 0,
        fileNumber: 1,
        deviceNumber: 1,
        inheritedSettings: GovernedAppliedSettings(
            model: "gpt-5.6-sol",
            effort: "medium",
            serviceTier: "default"
        )
    )
}

private final class FakeQueueClient: CodexQueueing, @unchecked Sendable {
    typealias StartAuthorization = @Sendable (_ operation: () throws -> Void) throws -> Void
    typealias Handler = @Sendable (
        @escaping @Sendable () -> Bool,
        @escaping StartAuthorization
    ) async throws -> Void
    private let lock = NSLock()
    private var calls = 0
    private var invocations = 0
    private let handler: Handler?

    init(handler: Handler? = nil) { self.handler = handler }
    var callCount: Int { lock.withLock { calls } }
    var invocationCount: Int { lock.withLock { invocations } }

    func enqueue(
        threadID: String,
        message: String,
        expectedExecutable _: CodexExecutableIdentity,
        shouldContinue: @escaping @Sendable () -> Bool,
        startAuthorized: @escaping StartAuthorization
    ) async throws {
        lock.withLock { invocations += 1 }
        let countedStart: StartAuthorization = { [lock] operation in
            try startAuthorized {
                lock.withLock { self.calls += 1 }
                try operation()
            }
        }
        if let handler {
            try await handler(shouldContinue, countedStart)
        } else {
            try countedStart({})
        }
    }
}

private actor AsyncGate {
    private var started = false
    private var released = false

    func markStarted() { started = true }
    func release() { released = true }

    func waitUntilStarted() async throws {
        let deadline = Date().addingTimeInterval(5)
        while !started {
            guard Date() < deadline else {
                throw GovernorTestFailure.failed("timed out waiting for the coordinator test gate")
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    func waitForRelease() async {
        while !released { await Task.yield() }
    }
}

private extension NSLock {
    func withLock<T>(_ body: () -> T) -> T {
        lock()
        defer { unlock() }
        return body()
    }
}

private extension GovernorPersistence {
    func setRegistered(_ threadID: String, _ registered: Bool) throws {
        try setRegistered(
            threadID,
            registered,
            accountFingerprint: registered ? "account:test" : nil
        )
    }

    func isRegistered(_ threadID: String) -> Bool {
        isRegistered(threadID, accountFingerprint: "account:test")
    }
}
