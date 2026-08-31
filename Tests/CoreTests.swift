import Foundation

private enum TestFailure: Error, CustomStringConvertible {
    case failed(String)

    var description: String {
        switch self {
        case let .failed(message): return message
        }
    }
}

private extension GovernorPersistence {
    var registeredThreadIDs: [String] {
        registeredThreadIDs(accountFingerprint: "account:test")
    }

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

private func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw TestFailure.failed(message) }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    var current: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set() {
        lock.lock()
        value = true
        lock.unlock()
    }
}

private actor BlockingUsageProvider: UsageProvider {
    private var calls = 0
    private var firstCallReleased = false

    var callCount: Int { calls }

    func fetchUsage() async throws -> UsageSnapshot {
        calls += 1
        let call = calls
        while call == 1, !firstCallReleased {
            await Task.yield()
        }
        let now = Date()
        return UsageSnapshot(
            buckets: [QuotaBucket(
                id: "codex.primary",
                windowID: "window-1",
                usedPercent: 20,
                resetAt: now.addingTimeInterval(3_600),
                duration: 7_200,
                sourceLoggedAt: now,
                isValid: true
            )],
            accountFingerprint: "account:test",
            rateLimitReachedType: nil,
            spendControlReached: false,
            planType: "pro",
            sourceLoggedAt: now,
            updatedAt: now,
            quotaGeneration: call == 1 ? 0 : 1
        )
    }

    func waitUntilCalled(_ expected: Int) async throws {
        let deadline = Date().addingTimeInterval(5)
        while calls < expected {
            guard Date() < deadline else {
                throw TestFailure.failed("timed out waiting for the blocking usage provider")
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    func releaseFirstCall() {
        firstCallReleased = true
    }
}

@main
private enum CoreTests {
    static func main() async throws {
        if CommandLine.arguments.contains("--real-account-shape") {
            let client = CodexAppServerClient()
            defer { client.shutdown() }
            let response = try await client.request(
                method: "account/read",
                params: ["refreshToken": false]
            )
            let accountKeys = ((response["account"] as? [String: Any])?.keys ?? Dictionary<String, Any>().keys)
                .sorted().joined(separator: ",")
            print("RealAccountShape responseKeys=\(response.keys.sorted().joined(separator: ",")) accountKeys=\(accountKeys)")
            return
        }
        if CommandLine.arguments.contains("--real-thread-catalog") {
            let client = CodexAppServerClient()
            defer { client.shutdown() }
            let roots = try await CodexThreadProvider(client: client).listRootThreads()
            let statusCounts = Dictionary(grouping: roots, by: \.status)
                .mapValues(\.count)
                .map { "\($0.key.rawValue)=\($0.value)" }
                .sorted()
                .joined(separator: ",")
            print("RealThreadCatalog roots=\(roots.count) statuses=\(statusCounts)")
            return
        }
        try testCodexBucketSelectionAndSparseMerge()
        try testQuotaNotificationBurstRejectsSupersededSnapshot()
        try await testUsageFullReadGateSerializesReads()
        try await testUsageStoreInvalidationReleasesLoadingOwner()
        try testAccountFingerprintAndSessionInvalidation()
        try testSnapshotKeepsEveryRealWindow()
        try testAppServerAndThreadSafetyBoundaries()
        try testLogRedactionCoversHTTPHeaders()
        try testCanonicalProjectIdentityAcrossSources()
        try testReportValidationAndPersistence()
        try testCalibrationEvidenceBindsOneTurn()
        try testGovernedTurnEvidenceBindsExactTurn()
        try testDesktopSettingsReaderUsesOnlyWhitelistedFields()
        try testManagedSwitchDefaultsOffAndPersists()
        try await testQueueExecutableChangeCancelsBeforeProcessRun()
        try expect(MenuLabels.managedMode == "托管自动切换", "menu must expose the one-click managed switch")
        print("CoreTests passed")
    }

    @MainActor
    private static func testUsageStoreInvalidationReleasesLoadingOwner() async throws {
        let provider = BlockingUsageProvider()
        let store = UsageStore(provider: provider)
        let firstRefresh = Task { @MainActor in await store.refresh() }
        try await provider.waitUntilCalled(1)
        try expect(store.isLoading, "the blocking provider must own the first loading state")

        store.invalidateQuotaSnapshot(generation: 1)
        try expect(!store.isLoading, "quota invalidation must release the stale loading owner immediately")
        await provider.releaseFirstCall()
        await firstRefresh.value
        try expect(!store.isLoading, "the invalidated refresh must not reclaim loading on completion")

        await store.refresh()
        let callCount = await provider.callCount
        try expect(callCount == 2, "a later refresh must not be rejected by a stuck loading flag")
        try expect(store.snapshot?.quotaGeneration == 1, "the later current-generation snapshot must be accepted")
    }

    private static func testQuotaNotificationBurstRejectsSupersededSnapshot() throws {
        let gate = QuotaSnapshotGenerationGate()
        let firstNotificationGeneration = gate.invalidate()
        let firstFullReadGeneration = gate.current
        try expect(
            firstNotificationGeneration == firstFullReadGeneration,
            "the first full read must bind the notification generation that requested it"
        )

        let secondNotificationGeneration = gate.invalidate()
        try expect(
            !gate.accepts(firstFullReadGeneration),
            "N2 arriving before F1 publishes must make F1 permanently ineligible"
        )
        var staleAccountCommitted = false
        let staleCommit = gate.performIfCurrent(firstFullReadGeneration) {
            staleAccountCommitted = true
            return true
        }
        try expect(
            staleCommit == nil && !staleAccountCommitted,
            "an invalidated account response must not enter its identity commit critical section"
        )
        try expect(
            gate.accepts(secondNotificationGeneration),
            "only the full read bound to the newest burst generation may publish"
        )
    }

    private static func testUsageFullReadGateSerializesReads() async throws {
        let gate = UsageFullReadGate()
        let secondAcquired = LockedFlag()
        await gate.acquire()
        let second = Task {
            await gate.acquire()
            secondAcquired.set()
            await gate.release()
        }
        try await Task.sleep(nanoseconds: 50_000_000)
        try expect(!secondAcquired.current, "a second full read must wait for the first read to release")
        await gate.release()
        await second.value
        try expect(secondAcquired.current, "the serialized successor must run after release")
    }

    private static func testCalibrationEvidenceBindsOneTurn() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("CodexUsageBar-CalibrationTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let rollout = directory.appendingPathComponent("calibration.jsonl")

        func event(ordinal: Int, type: String, extra: [String: Any] = [:]) throws -> Data {
            var payload = extra
            payload["type"] = type
            return try JSONSerialization.data(withJSONObject: [
                "ordinal": ordinal,
                "type": "event_msg",
                "payload": payload
            ]) + Data([0x0A])
        }

        var data = try event(ordinal: 1, type: "task_complete", extra: ["turn_id": "baseline"])
        data.append(try event(ordinal: 2, type: "thread_settings_applied", extra: [
            "thread_settings": [
                "model": "gpt-5.6-sol",
                "reasoning_effort": "high",
                "service_tier": "priority"
            ]
        ]))
        data.append(try event(ordinal: 3, type: "task_started", extra: ["turn_id": "turn-1"]))
        data.append(try event(ordinal: 4, type: "task_complete", extra: ["turn_id": "turn-1"]))
        try data.write(to: rollout, options: .atomic)

        let evidence = try ControllerCalibrationCLI.parseCalibrationEvidenceForTesting(at: rollout)
        let phase = evidence.phaseEvidence(after: 1)
        try expect(phase.status == .verified, "settings/start/complete in one ordinal range must verify")
        try expect(
            phase.startedTurnID == "turn-1" && phase.terminalTurnID == "turn-1",
            "calibration completion must belong to the exact started turn"
        )
        try expect(
            phase.model == "gpt-5.6-sol" && phase.effort == "high" && phase.serviceTier == "priority",
            "phase evidence must preserve the settings immediately preceding its turn"
        )

        data.append(try event(ordinal: 5, type: "task_started", extra: ["turn_id": "conflict"]))
        try data.write(to: rollout, options: .atomic)
        let conflicting = try ControllerCalibrationCLI.parseCalibrationEvidenceForTesting(at: rollout)
            .phaseEvidence(after: 1)
        try expect(conflicting.status == .invalid, "a second started turn must invalidate phase evidence")
    }

    private static func testGovernedTurnEvidenceBindsExactTurn() throws {
        func event(ordinal: Int, type: String, extra: [String: Any] = [:]) throws -> Data {
            var payload = extra
            payload["type"] = type
            return try JSONSerialization.data(withJSONObject: [
                "ordinal": ordinal,
                "type": "event_msg",
                "payload": payload
            ]) + Data([0x0A])
        }
        func settings(_ ordinal: Int, model: String = "gpt-5.6-sol") throws -> Data {
            try event(ordinal: ordinal, type: "thread_settings_applied", extra: [
                "thread_settings": [
                    "model": model,
                    "reasoning_effort": "medium",
                    "service_tier": "default"
                ]
            ])
        }
        let runID = "00000000-0000-0000-0000-000000000777"
        func marker(_ ordinal: Int, runID: String = runID) throws -> Data {
            try JSONSerialization.data(withJSONObject: [
                "ordinal": ordinal,
                "type": "response_item",
                "payload": [
                    "type": "message",
                    "role": "user",
                    "content": [[
                        "type": "input_text",
                        "text": "\(GovernedTurnEvidenceReader.governedRunMarkerPrefix)\(runID)\ncontinue"
                    ]]
                ]
            ]) + Data([0x0A])
        }
        let expected = RequestedThreadSettings(model: "gpt-5.6-sol", effort: "medium", fast: false)
        let inherited = GovernedAppliedSettings(
            model: "gpt-5.6-sol",
            effort: "medium",
            serviceTier: "default"
        )

        var exact = try settings(11)
        exact.append(try event(ordinal: 12, type: "task_started", extra: ["turn_id": "turn-exact"]))
        exact.append(try marker(13))
        exact.append(try event(ordinal: 14, type: "task_complete", extra: ["turn_id": "turn-exact"]))
        try expect(
            GovernedTurnEvidenceReader.verifyAppendedDataForTesting(
                exact,
                afterOrdinal: 10,
                runID: runID,
                expected: expected
            ) == .verified,
            "one settings/start/complete chain must verify the exact governed turn"
        )

        var inheritedTurn = try event(ordinal: 21, type: "task_started", extra: ["turn_id": "turn-inherited"])
        inheritedTurn.append(try marker(22))
        inheritedTurn.append(try event(ordinal: 23, type: "task_complete", extra: ["turn_id": "turn-inherited"]))
        try expect(
            GovernedTurnEvidenceReader.verifyAppendedDataForTesting(
                inheritedTurn,
                afterOrdinal: 20,
                inheritedSettings: inherited,
                runID: runID,
                expected: expected
            ) == .verified,
            "a consecutive same-settings turn must inherit the baseline without requiring a duplicate settings event"
        )

        var masked = try settings(31, model: "gpt-5.6-terra")
        masked.append(try event(ordinal: 32, type: "task_started", extra: ["turn_id": "turn-wrong"]))
        masked.append(try marker(33))
        masked.append(try settings(34))
        masked.append(try event(ordinal: 35, type: "task_complete", extra: ["turn_id": "turn-wrong"]))
        if case .invalid = GovernedTurnEvidenceReader.verifyAppendedDataForTesting(
            masked,
            afterOrdinal: 30,
            inheritedSettings: inherited,
            runID: runID,
            expected: expected
        ) {
            // Expected: a later matching setting cannot mask the started turn.
        } else {
            throw TestFailure.failed("settings written after task_started must invalidate the governed-turn chain")
        }

        var aborted = try event(ordinal: 41, type: "task_started", extra: ["turn_id": "turn-aborted"])
        aborted.append(try marker(42))
        aborted.append(try event(ordinal: 43, type: "turn_aborted", extra: ["turn_id": "turn-aborted"]))
        try expect(
            GovernedTurnEvidenceReader.verifyAppendedDataForTesting(
                aborted,
                afterOrdinal: 40,
                inheritedSettings: inherited,
                runID: runID,
                expected: expected
            ) == .aborted,
            "turn_aborted must be distinguished from a successful governed completion"
        )

        var manualSameSettings = try event(ordinal: 45, type: "task_started", extra: ["turn_id": "manual"])
        manualSameSettings.append(try event(ordinal: 46, type: "task_complete", extra: ["turn_id": "manual"]))
        try expect(
            GovernedTurnEvidenceReader.verifyAppendedDataForTesting(
                manualSameSettings,
                afterOrdinal: 44,
                inheritedSettings: inherited,
                runID: runID,
                expected: expected
            ) == .pending,
            "a same-settings manual turn without the unique run marker must not unlock a governed run"
        )

        var malformedRelevant = try settings(47)
        malformedRelevant.append(try event(ordinal: 48, type: "task_started", extra: ["turn_id": "first"]))
        malformedRelevant.append(try marker(49))
        malformedRelevant.append(Data(#"{"type":"event_msg","payload":{"type":"task_started""#.utf8))
        malformedRelevant.append(0x0A)
        malformedRelevant.append(try event(ordinal: 51, type: "task_complete", extra: ["turn_id": "first"]))
        if case .invalid = GovernedTurnEvidenceReader.verifyAppendedDataForTesting(
            malformedRelevant,
            afterOrdinal: 46,
            inheritedSettings: inherited,
            runID: runID,
            expected: expected
        ) {
            // Expected: a malformed relevant row may conceal another start.
        } else {
            throw TestFailure.failed("a malformed relevant row must invalidate exact governed-turn evidence")
        }

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("CodexUsageBar-GovernedEvidence-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let rolloutURL = directory.appendingPathComponent("rollout.jsonl")
        let databaseURL = directory.appendingPathComponent("state.sqlite")
        let threadID = "00000000-0000-0000-0000-000000000099"
        try settings(51).write(to: rolloutURL, options: .atomic)
        try runSQLite(
            databaseURL,
            sql: "CREATE TABLE threads (id TEXT PRIMARY KEY, rollout_path TEXT, archived INTEGER); "
                + "INSERT INTO threads VALUES ('\(threadID)', '\(rolloutURL.path)', 1);"
        )
        let reader = GovernedTurnEvidenceReader(databaseURL: databaseURL)
        let baseline = try reader.captureBaseline(threadID: threadID)
        var streamedTurn = try event(ordinal: 52, type: "task_started", extra: ["turn_id": "streamed"])
        streamedTurn.append(try marker(53))
        streamedTurn.append(try event(ordinal: 54, type: "task_complete", extra: ["turn_id": "streamed"]))
        var oversizedIrrelevant = Data(
            "{\"type\":\"response_item\",\"payload\":{\"type\":\"message\",\"content\":\"ordinary prompt says task_started and task_complete ".utf8
        )
        oversizedIrrelevant.append(
            Data(repeating: 0x78, count: 16 * 1_024 * 1_024 + 1_024)
        )
        oversizedIrrelevant.append(Data("\"}}".utf8))
        oversizedIrrelevant.append(0x0A)
        let writer = try FileHandle(forWritingTo: rolloutURL)
        try writer.seekToEnd()
        try writer.write(contentsOf: oversizedIrrelevant)
        try writer.write(contentsOf: streamedTurn)
        try writer.close()
        let streamedVerification = try reader.verifyCompletedTurn(
            threadID: threadID,
            runID: runID,
            baseline: baseline,
            expected: expected
        )
        try expect(
            streamedVerification == .verified,
            "a >16 MiB irrelevant record containing lifecycle words must not block the exact turn"
        )

        var replacement = try settings(61)
        replacement.append(try event(ordinal: 62, type: "task_started", extra: ["turn_id": "replacement"]))
        replacement.append(try event(ordinal: 63, type: "task_complete", extra: ["turn_id": "replacement"]))
        while replacement.count < Int(baseline.byteOffset) + 1 { replacement.append(0x20) }
        replacement.append(0x0A)
        try replacement.write(to: rolloutURL, options: .atomic)
        if case .invalid = try reader.verifyCompletedTurn(
            threadID: threadID,
            runID: runID,
            baseline: baseline,
            expected: expected
        ) {
            // Expected: same path and sufficient size cannot hide inode replacement.
        } else {
            throw TestFailure.failed("replacing the rollout at the same path must invalidate persisted evidence")
        }
    }

    private static func testCodexBucketSelectionAndSparseMerge() throws {
        let response: [String: Any] = [
            "rateLimitsByLimitId": [
                "spark": ["limitId": "spark", "planType": "pro"],
                "codex": ["limitId": "codex", "planType": "pro"]
            ]
        ]
        let selected = CodexUsageProvider.codexRateLimits(from: response)
        try expect(selected?["limitId"] as? String == "codex", "must select the Codex bucket, never Spark")

        let original: [String: Any] = [
            "primary": ["usedPercent": 18.0, "resetsAt": 100.0, "windowDurationMins": 60.0]
        ]
        let merged = CodexUsageProvider.merge(original, with: ["primary": ["usedPercent": 21.0]])
        let primary = merged["primary"] as? [String: Any]
        try expect(primary?["usedPercent"] as? Double == 21, "sparse update must replace supplied fields")
        try expect(primary?["resetsAt"] as? Double == 100, "sparse update must preserve omitted fields")
        try expect(
            CodexUsageProvider.mergeSparseUpdateForTesting(
                baseline: nil,
                incoming: ["primary": ["usedPercent": 21.0]]
            ) == nil,
            "a sparse push before the full read baseline must be ignored after reconnect"
        )
        let fullBaseline: [String: Any] = [
            "primary": ["usedPercent": 18.0],
            "secondary": ["usedPercent": 42.0]
        ]
        let afterSparse = CodexUsageProvider.mergeSparseUpdateForTesting(
            baseline: fullBaseline,
            incoming: ["primary": ["usedPercent": 21.0]]
        )
        try expect(
            (afterSparse?["secondary"] as? [String: Any])?["usedPercent"] as? Double == 42,
            "a sparse push may update only after a full baseline and must preserve the tighter omitted window"
        )
    }

    private static func testAccountFingerprintAndSessionInvalidation() throws {
        let first = AccountIdentity.fingerprint(fromAccount: [
            "type": "chatgpt",
            "email": " Owner@Example.COM ",
            "planType": " Pro "
        ])
        let normalized = AccountIdentity.fingerprint(fromAccount: [
            "type": "CHATGPT",
            "email": "owner@example.com",
            "planType": "PRO"
        ])
        let other = AccountIdentity.fingerprint(fromAccount: [
            "type": "chatgpt",
            "email": "other@example.com",
            "planType": "pro"
        ])
        let otherPlan = AccountIdentity.fingerprint(fromAccount: [
            "type": "chatgpt",
            "email": "owner@example.com",
            "planType": "business"
        ])
        try expect(first != nil && first == normalized, "account fingerprint must normalize without storing plaintext identity")
        try expect(first != other, "different ChatGPT accounts must have different calibration owners")
        try expect(first != otherPlan, "the same email in a different plan/workspace class must require new calibration")
        try expect(first?.contains("owner@example.com") == false, "account fingerprint must never contain the email")
        try expect(
            AccountIdentity.fingerprint(fromAccount: ["type": "apiKey"]) == nil,
            "account variants without a stable Desktop owner must not enable management"
        )
        try expect(
            AccountIdentity.fingerprint(fromAccount: [
                "type": "chatgpt",
                "email": "owner@example.com"
            ]) == nil,
            "a ChatGPT account without its required plan owner field must fail closed"
        )
        for method in ["account/updated", "account/login/completed", "account/logout/completed", "appServer/terminated"] {
            try expect(CodexUsageProvider.isAccountSessionInvalidation(method), "\(method) must clear account quota state")
        }
    }

    private static func testSnapshotKeepsEveryRealWindow() throws {
        let now = Date(timeIntervalSince1970: 2_000_000)
        let rateLimits: [String: Any] = [
            "limitId": "codex",
            "planType": "pro",
            "primary": [
                "usedPercent": 20.0,
                "resetsAt": now.addingTimeInterval(3_600).timeIntervalSince1970,
                "windowDurationMins": 60.0
            ],
            "secondary": [
                "usedPercent": 40.0,
                "resetsAt": now.addingTimeInterval(604_800).timeIntervalSince1970,
                "windowDurationMins": 10_080.0
            ]
        ]
        guard let snapshot = CodexUsageProvider.makeSnapshot(from: rateLimits, accountFingerprint: "account:test", now: now) else {
            throw TestFailure.failed("valid multi-window response must parse")
        }
        try expect(snapshot.buckets.count == 2, "all real quota windows must be retained")

        var futureShape = rateLimits
        futureShape["tertiary"] = [
            "usedPercent": 5.0,
            "resetsAt": now.addingTimeInterval(86_400).timeIntervalSince1970,
            "windowDurationMins": 1_440.0
        ]
        futureShape["secondary"] = [
            "usedPercent": 40.0,
            "windowDurationMins": 10_080.0
        ]
        guard let partial = CodexUsageProvider.makeSnapshot(from: futureShape, accountFingerprint: "account:test", now: now) else {
            throw TestFailure.failed("declared partial windows must remain visible to the fail-closed policy")
        }
        try expect(partial.buckets.count == 3, "future declared quota windows must not be silently dropped")
        try expect(
            partial.buckets.first(where: { $0.id == "codex.secondary" })?.isValid == false,
            "an incomplete declared window must be retained as invalid"
        )

        var nullableSecondary = rateLimits
        nullableSecondary["secondary"] = NSNull()
        let primaryOnly = CodexUsageProvider.makeSnapshot(from: nullableSecondary, accountFingerprint: "account:test", now: now)
        try expect(
            primaryOnly?.buckets.map(\.id) == ["codex.primary"],
            "an official nullable secondary window must not create an invalid bucket"
        )
        var nullablePrimary = rateLimits
        nullablePrimary["primary"] = NSNull()
        let secondaryOnly = CodexUsageProvider.makeSnapshot(from: nullablePrimary, accountFingerprint: "account:test", now: now)
        try expect(
            secondaryOnly?.buckets.map(\.id) == ["codex.secondary"],
            "an official nullable primary window must not create an invalid bucket"
        )
        var withSpendControl = rateLimits
        withSpendControl["individualLimit"] = [
            "limit": 1_000.0,
            "remainingPercent": 75.0,
            "resetsAt": now.addingTimeInterval(86_400).timeIntervalSince1970,
            "used": 250.0
        ]
        let withoutSpendBucket = CodexUsageProvider.makeSnapshot(from: withSpendControl, accountFingerprint: "account:test", now: now)
        try expect(
            withoutSpendBucket?.buckets.count == 2,
            "the official spend-control snapshot must not be misclassified as a rate window"
        )
        var extremeWindow = rateLimits
        extremeWindow["tertiary"] = [
            "usedPercent": 1.0,
            "resetsAt": Double.greatestFiniteMagnitude,
            "windowDurationMins": Double.infinity
        ]
        let extremeSnapshot = CodexUsageProvider.makeSnapshot(from: extremeWindow, accountFingerprint: "account:test", now: now)
        try expect(
            extremeSnapshot?.buckets.first(where: { $0.id == "codex.tertiary" })?.isValid == false,
            "non-finite or out-of-range numeric windows must become invalid Hold evidence, never trap"
        )
        var spendControlReached = rateLimits
        spendControlReached["spendControlReached"] = true
        let spendBlocked = CodexUsageProvider.makeSnapshot(from: spendControlReached, accountFingerprint: "account:test", now: now)
        try expect(
            spendBlocked?.isRateLimitReached == true,
            "official spendControlReached=true must block all new governed turns"
        )
        try expect(snapshot.menuBarText == "w60", "menu text should use the longest window")
        try expect(snapshot.windowLines.count == 2, "menu should expose every returned window")
    }

    private static func testAppServerAndThreadSafetyBoundaries() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("CodexUsageBar-AppServerTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try runGit(["init", "--quiet", directory.path])
        try expect(
            CodexAppServerClient.appServerArguments == ["-s", "read-only", "-a", "never", "app-server", "--stdio"],
            "the helper must use the current fail-closed approval value"
        )
        let listParams = CodexThreadProvider.threadListParams(limit: 100)
        try expect(listParams["sourceKinds"] == nil, "thread discovery must not hard-code a drifting all-source enum")
        let parsed = try CodexThreadProvider.parseThread([
            "id": "00000000-0000-0000-0000-000000000003",
            "cwd": directory.path,
            "name": "Parsed task",
            "updatedAt": 1_234.0,
            "source": "vscode",
            "status": ["type": "notLoaded"]
        ])
        try expect(parsed.isRootUserTask, "a complete interactive row must parse as a root candidate")
        do {
            _ = try CodexThreadProvider.parseThread([
                "id": "00000000-0000-0000-0000-000000000004",
                "cwd": directory.path,
                "updatedAt": 1_234.0,
                "source": "vscode",
                "status": ["type": "futureUnknownState"]
            ])
            throw TestFailure.failed("an unknown App Server status must fail the discovery snapshot closed")
        } catch AppServerClientError.malformedResponse {
            // Expected.
        }
        let common = (
            id: "00000000-0000-0000-0000-000000000002",
            name: "Main task",
            cwd: directory.path,
            updatedAt: Date(),
            status: ManagedThreadStatus.idle
        )
        let userTask = ManagedThread(
            id: common.id,
            name: common.name,
            cwd: common.cwd,
            projectID: nil,
            parentThreadID: nil,
            agentRole: nil,
            updatedAt: common.updatedAt,
            status: common.status,
            activeFlags: [],
            sourceKind: "vscode"
        )
        let subagent = ManagedThread(
            id: common.id,
            name: common.name,
            cwd: common.cwd,
            projectID: nil,
            parentThreadID: nil,
            agentRole: nil,
            updatedAt: common.updatedAt,
            status: common.status,
            activeFlags: [],
            sourceKind: "subAgent"
        )
        try expect(userTask.isRootUserTask, "interactive vscode tasks may be managed roots")
        try expect(!subagent.isRootUserTask, "subagent source must never be auto-adopted as a root")
    }

    private static func testLogRedactionCoversHTTPHeaders() throws {
        let authorization = AppLogger.redactedForTesting(
            "request failed Authorization: Bearer abc123-secret"
        )
        try expect(
            !authorization.localizedCaseInsensitiveContains("bearer")
                && !authorization.contains("abc123-secret"),
            "Authorization colon form must remove both Bearer and its secret"
        )
        let cookie = AppLogger.redactedForTesting("Cookie: session=private-value; account=user")
        try expect(
            !cookie.contains("private-value") && !cookie.contains("account=user"),
            "Cookie colon form must redact the complete header value"
        )
        let token = AppLogger.redactedForTesting("token = top-secret diagnostic follows")
        try expect(!token.contains("top-secret"), "token equals form must remain redacted")
    }

    private static func testCanonicalProjectIdentityAcrossSources() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("CodexUsageBar-ProjectIdentityTests-\(UUID().uuidString)", isDirectory: true)
        let worktree = directory.appendingPathComponent("worktree", isDirectory: true)
        let firstSubdirectory = worktree.appendingPathComponent("Sources/First", isDirectory: true)
        let secondSubdirectory = worktree.appendingPathComponent("Tests/Second", isDirectory: true)
        try FileManager.default.createDirectory(at: firstSubdirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: secondSubdirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try runGit(["init", "--quiet", worktree.path])

        let symlink = directory.appendingPathComponent("worktree-link", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: worktree)

        let appServerThread = ManagedThread(
            id: "00000000-0000-0000-0000-000000000091",
            name: "App Server task",
            cwd: firstSubdirectory.path,
            projectID: "app-server-project-id",
            parentThreadID: nil,
            agentRole: nil,
            updatedAt: Date(),
            status: .idle,
            activeFlags: [],
            sourceKind: "vscode"
        )
        let databaseThread = RolloutThreadMetadata(
            id: appServerThread.id,
            rolloutPath: directory.appendingPathComponent("rollout.jsonl").path,
            cwd: secondSubdirectory.path,
            projectID: nil,
            source: "vscode",
            threadSource: "user",
            agentRole: nil,
            updatedAt: Date(),
            name: appServerThread.name
        )
        let symlinkThread = ManagedThread(
            id: "00000000-0000-0000-0000-000000000092",
            name: "Symlink task",
            cwd: symlink.appendingPathComponent("Sources/First").path,
            projectID: "different-project-id",
            parentThreadID: nil,
            agentRole: nil,
            updatedAt: Date(),
            status: .idle,
            activeFlags: [],
            sourceKind: "cli"
        )
        let canonicalRoot = ProjectIdentity.key(forCWD: worktree.path)
        try expect(
            canonicalRoot != ProjectIdentity.unresolvedKey,
            "the Git fixture root must resolve before alias comparisons"
        )
        try expect(
            appServerThread.projectKey == canonicalRoot,
            "a sibling cwd must resolve to the Git worktree root, not projectId (root=\(canonicalRoot), sibling=\(appServerThread.projectKey))"
        )
        try expect(
            databaseThread.projectKey == appServerThread.projectKey,
            "App Server projectId and a missing database project_id must share the canonical root"
        )
        try expect(
            symlinkThread.projectKey == appServerThread.projectKey,
            "a symlinked cwd must serialize with the real worktree path"
        )

        let secondWorktree = directory.appendingPathComponent("second-worktree", isDirectory: true)
        let secondChild = secondWorktree.appendingPathComponent("Sources/First", isDirectory: true)
        try FileManager.default.createDirectory(at: secondChild, withIntermediateDirectories: true)
        try runGit(["init", "--quiet", secondWorktree.path])
        try FileManager.default.removeItem(at: symlink)
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: secondWorktree)
        let retargetedIdentity = ProjectIdentity.key(
            forCWD: symlink.appendingPathComponent("Sources/First").path
        )
        try expect(
            retargetedIdentity == ProjectIdentity.key(forCWD: secondWorktree.path)
                && retargetedIdentity != canonicalRoot,
            "retargeting the same symlink path must invalidate the cached project identity"
        )

        let nestedRepository = worktree.appendingPathComponent("Sources/NestedRepository", isDirectory: true)
        try FileManager.default.createDirectory(at: nestedRepository, withIntermediateDirectories: true)
        let beforeNestedInit = ProjectIdentity.key(forCWD: nestedRepository.path)
        try runGit(["init", "--quiet", nestedRepository.path])
        let afterNestedInit = ProjectIdentity.key(forCWD: nestedRepository.path)
        try expect(
            beforeNestedInit == canonicalRoot
                && afterNestedInit != canonicalRoot
                && afterNestedInit.hasSuffix("/Sources/NestedRepository"),
            "creating a nested repository must invalidate the cached parent worktree identity"
        )

        let unresolvedThread = ManagedThread(
            id: "00000000-0000-0000-0000-000000000093",
            name: "Unresolved task",
            cwd: directory.appendingPathComponent("missing").path,
            projectID: "must-not-override-cwd",
            parentThreadID: nil,
            agentRole: nil,
            updatedAt: Date(),
            status: .idle,
            activeFlags: [],
            sourceKind: "vscode"
        )
        try expect(
            unresolvedThread.projectKey == ProjectIdentity.unresolvedKey,
            "an unverifiable cwd must not fall back to projectId"
        )
        try expect(
            !unresolvedThread.isRootUserTask,
            "an unverifiable project identity must not enter automatic scheduling"
        )

        let nonGitRoot = directory.appendingPathComponent("plain-directory", isDirectory: true)
        let nonGitChild = nonGitRoot.appendingPathComponent("nested", isDirectory: true)
        try FileManager.default.createDirectory(at: nonGitChild, withIntermediateDirectories: true)
        let rootIdentity = ProjectIdentity.key(forCWD: nonGitRoot.path)
        let childIdentity = ProjectIdentity.key(forCWD: nonGitChild.path)
        try expect(
            rootIdentity == ProjectIdentity.unresolvedKey
                && childIdentity == ProjectIdentity.unresolvedKey,
            "a non-Git root and child must conservatively share the unresolved identity"
        )
    }

    private static func runGit(_ arguments: [String]) throws {
        let process = Process()
        let errors = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = arguments
        process.standardError = errors
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let message = String(
                data: errors.fileHandleForReading.readDataToEndOfFile(),
                encoding: .utf8
            ) ?? ""
            throw TestFailure.failed("git fixture failed: \(message)")
        }
    }

    private static func testReportValidationAndPersistence() throws {
        try expect(
            GovernorReportCLI.exitCodeIfRequested(arguments: ["CodexUsageBar"]) == nil,
            "normal app launches must not enter report mode"
        )
        try expect(
            GovernorReportCLI.exitCodeIfRequested(arguments: [
                "CodexUsageBar",
                "--governor-report",
                "--run-id", "00000000-0000-0000-0000-000000000001",
                "--thread", "00000000-0000-0000-0000-000000000002",
                "--status", "continue"
            ]) == 2,
            "continue reports without a next step must fail before notification delivery"
        )
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("CodexUsageBar-CoreTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let stateURL = directory.appendingPathComponent("state.json")
        let persistence = GovernorPersistence(fileURL: stateURL)
        try expect(persistence.registeredThreadIDs.isEmpty, "task registration must default to empty")
        try persistence.setRegistered("thread-1", true)
        try expect(persistence.isRegistered("thread-1"), "explicit task registration must persist in memory")
        try expect(
            !persistence.isRegistered("thread-1", accountFingerprint: "account:other"),
            "a registration from one account must not become active after switching accounts"
        )
        try persistence.setRegistered("thread-1", true, accountFingerprint: "account:other")
        try expect(
            persistence.isRegistered("thread-1", accountFingerprint: "account:other")
                && !persistence.isRegistered("thread-1", accountFingerprint: "account:test"),
            "re-registering must explicitly transfer the task to the current account only"
        )
        try persistence.setRegistered("thread-1", true, accountFingerprint: "account:test")
        let reset = Date().addingTimeInterval(3_600)
        let run = PendingGovernorRun(
            runID: "run-1",
            threadID: "thread-1",
            projectKey: "/tmp/project",
            accountFingerprint: "account:test",
            queuedAt: Date(),
            baseline: [QuotaBaseline(bucketID: "codex.primary", windowID: "window-1", resetAt: reset, usedPercent: 10)],
            requestedSettings: RequestedThreadSettings(model: "gpt-5.6-sol", effort: "high", fast: true)
        )
        try persistence.addPendingRun(run)
        try persistence.setRegistered("thread-1", false)
        try expect(
            persistence.pendingRuns == [run],
            "unregistering must not erase a queued or outcome-unknown run"
        )

        let notification = Notification(
            name: GovernorReportCLI.notificationName,
            userInfo: [
                "runID": "run-1",
                "threadID": "thread-1",
                "status": "continue",
                "nextStep": "run tests",
                "complexity": "hard"
            ]
        )
        guard let report = GovernorReportCLI.parse(notification) else {
            throw TestFailure.failed("a well-formed report notification must parse")
        }
        let acceptedReport = try persistence.receive(report)
        try expect(acceptedReport, "only a matching pending run should be accepted")
        let repeatedReport = GovernorReport(
            runID: report.runID,
            threadID: report.threadID,
            status: report.status,
            nextStep: report.nextStep,
            complexity: report.complexity,
            reason: report.reason,
            receivedAt: Date().addingTimeInterval(1),
            consumed: false
        )
        let acceptedRepeat = try persistence.receive(repeatedReport)
        try expect(
            acceptedRepeat,
            "an equivalent report retry may receive the original durable ACK"
        )
        let conflictingReport = GovernorReport(
            runID: report.runID,
            threadID: report.threadID,
            status: .complete,
            nextStep: nil,
            complexity: nil,
            reason: nil,
            receivedAt: Date().addingTimeInterval(2),
            consumed: false
        )
        let acceptedConflict = try persistence.receive(conflictingReport)
        try expect(
            !acceptedConflict,
            "a conflicting second report for one run must be rejected"
        )
        try expect(
            persistence.reports.count == 1 && persistence.reports[0].status == .continue,
            "a conflict must preserve the first durable checkpoint"
        )
        try expect(
            persistence.inFlightPendingRuns.isEmpty,
            "a pending run with a received report must no longer occupy an in-flight slot"
        )
        let acceptedStale = try persistence.receive(GovernorReport(
            runID: "stale",
            threadID: "thread-1",
            status: .complete,
            nextStep: nil,
            complexity: nil,
            reason: nil,
            receivedAt: Date(),
            consumed: false
        ))
        try expect(!acceptedStale, "stale reports must be rejected")

        let zeroSettled = try persistence.accountReportQuota(
            runID: run.runID,
            currentBuckets: [QuotaBucket(
                id: "codex.primary",
                windowID: "window-1",
                usedPercent: 10,
                resetAt: reset,
                duration: 3_600,
                sourceLoggedAt: Date(),
                isValid: true
            )]
        )
        try expect(!zeroSettled, "a same-window zero delta must wait for quota settlement")
        try expect(persistence.turnHistory.isEmpty, "an unsettled zero delta must not enter turn history")
        try expect(
            persistence.reports.first?.isQuotaAccounted == false,
            "an unsettled zero delta must not permanently mark the report accounted"
        )

        let positiveSettled = try persistence.accountReportQuota(
            runID: run.runID,
            currentBuckets: [QuotaBucket(
                id: "codex.primary",
                windowID: "window-1",
                usedPercent: 12.5,
                resetAt: reset,
                duration: 3_600,
                sourceLoggedAt: Date(),
                isValid: true
            )]
        )
        try expect(positiveSettled, "a later positive same-window delta must settle the report")
        try expect(persistence.turnHistory.last?.percent == 2.5, "same-window turn delta must be recorded")
        _ = try persistence.accountReportQuota(
            runID: run.runID,
            currentBuckets: [QuotaBucket(
                id: "codex.primary",
                windowID: "window-1",
                usedPercent: 12.5,
                resetAt: reset,
                duration: 3_600,
                sourceLoggedAt: Date(),
                isValid: true
            )]
        )
        try expect(persistence.turnHistory.count == 1, "one report must account its quota delta exactly once")

        let delayedReset = reset.addingTimeInterval(3_600)
        let multiWindowRun = PendingGovernorRun(
            runID: "run-multi-window",
            threadID: "thread-multi-window",
            projectKey: "/tmp/project-multi-window",
            accountFingerprint: "account:test",
            queuedAt: Date(),
            baseline: [
                QuotaBaseline(bucketID: "codex.primary", windowID: "window-1", resetAt: reset, usedPercent: 30),
                QuotaBaseline(bucketID: "codex.secondary", windowID: "window-2", resetAt: delayedReset, usedPercent: 40)
            ]
        )
        try persistence.addPendingRun(multiWindowRun)
        _ = try persistence.receive(GovernorReport(
            runID: multiWindowRun.runID,
            threadID: multiWindowRun.threadID,
            status: .complete,
            nextStep: nil,
            complexity: nil,
            reason: nil,
            receivedAt: Date(),
            consumed: false
        ))
        let partialSettlement = try persistence.accountReportQuota(
            runID: multiWindowRun.runID,
            currentBuckets: [
                QuotaBucket(
                    id: "codex.primary", windowID: "window-1", usedPercent: 31,
                    resetAt: reset, duration: 3_600, sourceLoggedAt: Date(), isValid: true
                ),
                QuotaBucket(
                    id: "codex.secondary", windowID: "window-2", usedPercent: 40,
                    resetAt: delayedReset, duration: 604_800, sourceLoggedAt: Date(), isValid: true
                )
            ]
        )
        try expect(!partialSettlement, "one updated window must not acknowledge a delayed second window")
        try expect(
            persistence.turnHistory(accountFingerprint: "account:test").map(\.percent) == [2.5, 1],
            "a positively settled window must be persisted exactly once while another window waits"
        )
        let fullSettlement = try persistence.accountReportQuota(
            runID: multiWindowRun.runID,
            currentBuckets: [
                QuotaBucket(
                    id: "codex.primary", windowID: "window-1", usedPercent: 31,
                    resetAt: reset, duration: 3_600, sourceLoggedAt: Date(), isValid: true
                ),
                QuotaBucket(
                    id: "codex.secondary", windowID: "window-2", usedPercent: 41.5,
                    resetAt: delayedReset, duration: 604_800, sourceLoggedAt: Date(), isValid: true
                )
            ]
        )
        try expect(fullSettlement, "all still-current windows must settle before continuation")
        try expect(
            persistence.turnHistory(accountFingerprint: "account:test").map(\.percent) == [2.5, 1, 1.5],
            "multi-window settlement must retain a sample for each window"
        )
        try persistence.consumeReport(runID: multiWindowRun.runID)

        let censoredRun = PendingGovernorRun(
            runID: "run-censored-zero",
            threadID: "thread-censored-zero",
            projectKey: "/tmp/project-censored-zero",
            accountFingerprint: "account:test",
            queuedAt: Date(),
            baseline: [QuotaBaseline(
                bucketID: "codex.rounded",
                windowID: "window-rounded",
                resetAt: delayedReset,
                usedPercent: 25
            )]
        )
        try persistence.addPendingRun(censoredRun)
        let censoredReceivedAt = Date()
        _ = try persistence.receive(GovernorReport(
            runID: censoredRun.runID,
            threadID: censoredRun.threadID,
            status: .complete,
            nextStep: nil,
            complexity: nil,
            reason: nil,
            receivedAt: censoredReceivedAt,
            consumed: false
        ))
        func roundedBucket(at sourceLoggedAt: Date) -> QuotaBucket {
            QuotaBucket(
                id: "codex.rounded",
                windowID: "window-rounded",
                usedPercent: 25,
                resetAt: delayedReset,
                duration: 604_800,
                sourceLoggedAt: sourceLoggedAt,
                isValid: true
            )
        }
        let firstZeroAt = censoredReceivedAt.addingTimeInterval(6)
        let firstZeroSettled = try persistence.accountReportQuota(
            runID: censoredRun.runID,
            currentBuckets: [roundedBucket(at: firstZeroAt)]
        )
        try expect(!firstZeroSettled, "the first fresh zero observation must remain unsettled")
        let replayedZeroSettled = try persistence.accountReportQuota(
            runID: censoredRun.runID,
            currentBuckets: [roundedBucket(at: firstZeroAt)]
        )
        try expect(!replayedZeroSettled, "replaying the same full-read timestamp must not advance zero settlement")
        let secondZeroSettled = try persistence.accountReportQuota(
            runID: censoredRun.runID,
            currentBuckets: [roundedBucket(at: firstZeroAt.addingTimeInterval(1))]
        )
        try expect(!secondZeroSettled, "the second distinct zero observation must remain unsettled")
        let thirdZeroSettled = try persistence.accountReportQuota(
            runID: censoredRun.runID,
            currentBuckets: [roundedBucket(at: firstZeroAt.addingTimeInterval(2))]
        )
        try expect(thirdZeroSettled, "three distinct fresh zero observations must settle as censored")
        try expect(
            persistence.turnHistory(accountFingerprint: "account:test").map(\.percent) == [2.5, 1, 1.5],
            "a censored zero window must keep the conservative default instead of recording zero"
        )
        try expect(
            persistence.reports.first(where: { $0.runID == censoredRun.runID })?.isQuotaAccounted == true,
            "a bounded censored window must release the report reservation"
        )
        try persistence.consumeReport(runID: censoredRun.runID)

        let overlappingRuns = (1...2).map { index in
            PendingGovernorRun(
                runID: "run-overlap-\(index)",
                threadID: "thread-overlap-\(index)",
                projectKey: "/tmp/project-overlap-\(index)",
                accountFingerprint: "account:test",
                queuedAt: Date(),
                baseline: [QuotaBaseline(
                    bucketID: "codex.overlap",
                    windowID: "window-overlap",
                    resetAt: delayedReset,
                    usedPercent: 30
                )],
                quotaLearningEligible: false
            )
        }
        for run in overlappingRuns {
            try persistence.addPendingRun(run)
            _ = try persistence.receive(GovernorReport(
                runID: run.runID,
                threadID: run.threadID,
                status: .complete,
                nextStep: nil,
                complexity: nil,
                reason: nil,
                receivedAt: Date(),
                consumed: false
            ))
            let settled = try persistence.accountReportQuota(
                runID: run.runID,
                currentBuckets: [QuotaBucket(
                    id: "codex.overlap",
                    windowID: "window-overlap",
                    usedPercent: 34,
                    resetAt: delayedReset,
                    duration: 604_800,
                    sourceLoggedAt: Date(),
                    isValid: true
                )]
            )
            try expect(settled, "an overlapping run must still settle without training")
            try persistence.consumeReport(runID: run.runID)
        }
        try expect(
            persistence.turnHistory(accountFingerprint: "account:test").map(\.percent) == [2.5, 1, 1.5],
            "two runs sharing one baseline must not duplicate or inflate cumulative quota samples"
        )

        let otherRun = PendingGovernorRun(
            runID: "run-other",
            threadID: "thread-other",
            projectKey: "/tmp/project-other",
            accountFingerprint: "account:other",
            queuedAt: Date(),
            baseline: [QuotaBaseline(
                bucketID: "codex.primary",
                windowID: "window-1",
                resetAt: reset,
                usedPercent: 20
            )]
        )
        try persistence.addPendingRun(otherRun)
        _ = try persistence.receive(GovernorReport(
            runID: otherRun.runID,
            threadID: otherRun.threadID,
            status: .complete,
            nextStep: nil,
            complexity: nil,
            reason: nil,
            receivedAt: Date(),
            consumed: false
        ))
        _ = try persistence.accountReportQuota(
            runID: otherRun.runID,
            currentBuckets: [QuotaBucket(
                id: "codex.primary",
                windowID: "window-1",
                usedPercent: 20.5,
                resetAt: reset,
                duration: 3_600,
                sourceLoggedAt: Date(),
                isValid: true
            )]
        )
        try expect(
            persistence.turnHistory(accountFingerprint: "account:test").map(\.percent) == [2.5, 1, 1.5],
            "same-window samples from another account must not influence the current account"
        )
        try expect(
            persistence.turnHistory(accountFingerprint: "account:other").map(\.percent) == [0.5],
            "quota history must remain attributable to its owning account"
        )
        try persistence.consumeReport(runID: otherRun.runID)
        let reloaded = GovernorPersistence(fileURL: stateURL)
        try expect(reloaded.pendingRuns == [run], "pending runs must survive restart")
        try expect(
            reloaded.reports.contains(where: { $0.runID == run.runID && $0.status == .continue }),
            "accepted reports must survive restart"
        )
        try expect(!reloaded.isRegistered("thread-1"), "explicit unregistration must survive restart")
        try reloaded.setRegistered("thread-1", true)
        try expect(
            GovernorPersistence(fileURL: stateURL).isRegistered("thread-1"),
            "explicit registration must survive restart"
        )

        let replacement = PendingGovernorRun(
            runID: "run-2",
            threadID: "thread-1",
            projectKey: "/tmp/project",
            accountFingerprint: "account:test",
            queuedAt: Date(),
            baseline: [],
            requestedSettings: RequestedThreadSettings(model: "gpt-5.6-sol", effort: "medium", fast: false),
            supersedesRunID: "run-1",
            queueState: .prepared
        )
        try reloaded.addPendingRun(replacement)
        let preparedReload = GovernorPersistence(fileURL: stateURL)
        try expect(
            preparedReload.unresolvedQueueOutcomeRuns.map(\.runID) == ["run-2"],
            "a durable prepared run must Hold after a crash until its queue outcome is resolved"
        )
        let superseded = try preparedReload.consumeSupersededReports()
        try expect(
            superseded == ["run-1"],
            "a newer durable run must suppress the old continuation report after restart"
        )
        try expect(
            !preparedReload.pendingRuns.contains(where: { $0.runID == "run-1" }),
            "consuming a superseded report must remove its old pending run"
        )
        try preparedReload.markQueueOutcomeUnknown(runID: "run-2")
        let unknownReload = GovernorPersistence(fileURL: stateURL)
        try expect(
            unknownReload.unresolvedQueueOutcomeRuns.first?.effectiveQueueState == .outcomeUnknown,
            "an unknown queue outcome must remain durable and block automatic retry"
        )
        let replacementReport = GovernorReport(
            runID: "run-2",
            threadID: "thread-1",
            status: .complete,
            nextStep: nil,
            complexity: nil,
            reason: nil,
            receivedAt: Date(),
            consumed: false
        )
        let acceptedReplacement = try unknownReload.receive(replacementReport)
        try expect(acceptedReplacement, "a real report must resolve an unknown queue outcome")
        try expect(unknownReload.unresolvedQueueOutcomeRuns.isEmpty, "a reported run must not keep the governor on Hold")
        try expect(unknownReload.inFlightPendingRuns.isEmpty, "a reported replacement must release its reserved slot")
        try unknownReload.consumeReportAndUnregister(runID: "run-2", threadID: "thread-1")
        let consumedReload = GovernorPersistence(fileURL: stateURL)
        try expect(consumedReload.pendingRuns.isEmpty, "consuming a report must remove its pending run")
        let acceptedConsumedRetry = try consumedReload.receive(replacementReport)
        try expect(
            acceptedConsumedRetry,
            "an equivalent retry after consume and restart must still receive the durable ACK"
        )
        let conflictingConsumedRetry = GovernorReport(
            runID: "run-2",
            threadID: "thread-1",
            status: .blocked,
            nextStep: nil,
            complexity: nil,
            reason: "conflict",
            receivedAt: Date().addingTimeInterval(1),
            consumed: false
        )
        let acceptedConflictingConsumedRetry = try consumedReload.receive(conflictingConsumedRetry)
        try expect(
            !acceptedConflictingConsumedRetry,
            "a conflicting retry after consume and restart must remain rejected"
        )

        let unavailable = GovernorPersistence(
            fileURL: directory.appendingPathComponent("missing-parent/state.json")
        )
        do {
            try unavailable.addPendingRun(run)
            throw TestFailure.failed("a prepared run must never exist only in volatile memory")
        } catch is GovernorPersistenceError {
            try expect(
                unavailable.pendingRuns.isEmpty,
                "a failed durable write must leave the in-memory state unchanged"
            )
        }

        let legacyURL = directory.appendingPathComponent("legacy-state.json")
        let legacySeed = GovernorPersistence(fileURL: legacyURL)
        try legacySeed.addPendingRun(PendingGovernorRun(
            runID: "legacy-run",
            threadID: "legacy-thread",
            projectKey: "/tmp/legacy-project",
            accountFingerprint: "account:test",
            queuedAt: Date(),
            baseline: [],
            quotaLearningEligible: true
        ))
        let legacyData = try Data(contentsOf: legacyURL)
        guard var legacyObject = try JSONSerialization.jsonObject(with: legacyData) as? [String: Any],
              var legacyRuns = legacyObject["pendingRuns"] as? [[String: Any]],
              !legacyRuns.isEmpty
        else {
            throw TestFailure.failed("unable to prepare a legacy persistence fixture")
        }
        legacyRuns[0].removeValue(forKey: "quotaLearningEligible")
        legacyObject["pendingRuns"] = legacyRuns
        try JSONSerialization.data(withJSONObject: legacyObject).write(to: legacyURL, options: .atomic)
        let legacyReload = GovernorPersistence(fileURL: legacyURL)
        try expect(legacyReload.healthError == nil, "old persisted runs without a learning flag must still decode")
        try expect(
            legacyReload.pendingRuns.first?.mayLearnQuotaCost == false,
            "an old run without proof of isolation must fail closed for quota learning"
        )

        let corruptURL = directory.appendingPathComponent("corrupt-state.json")
        try Data("not-json".utf8).write(to: corruptURL)
        let corrupt = GovernorPersistence(fileURL: corruptURL)
        try expect(corrupt.healthError != nil, "an existing unreadable state file must fail closed")
    }

    private static func testDesktopSettingsReaderUsesOnlyWhitelistedFields() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("CodexUsageBar-SettingsReader-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let databaseURL = directory.appendingPathComponent("state.sqlite")
        let configURL = directory.appendingPathComponent("config.toml")
        let rolloutURL = directory.appendingPathComponent("rollout.jsonl")
        let threadID = "00000000-0000-0000-0000-000000000001"
        let event: [String: Any] = [
            "timestamp": "2026-08-31T12:34:56.000Z",
            "type": "event_msg",
            "payload": [
                "type": "thread_settings_applied",
                "thread_settings": [
                    "model": "gpt-5.6-sol",
                    "reasoning_effort": "high",
                    "service_tier": "priority",
                    "developer_instructions": "must not be surfaced"
                ]
            ]
        ]
        var eventData = try JSONSerialization.data(withJSONObject: event)
        eventData.append(10)
        try eventData.write(to: rolloutURL)
        try Data("service_tier = \"default\"\n".utf8).write(to: configURL)

        try runSQLite(
            databaseURL,
            sql: "CREATE TABLE threads (id TEXT PRIMARY KEY, model TEXT, reasoning_effort TEXT, rollout_path TEXT); "
                + "INSERT INTO threads VALUES ('\(threadID)', 'gpt-5.6-terra', 'medium', '\(rolloutURL.path)');"
        )
        let reader = DesktopThreadSettingsReader(databaseURL: databaseURL, configURL: configURL)
        let settings = try reader.read(threadID: threadID)
        try expect(settings.model == "gpt-5.6-sol", "reader must use the model from the same applied event")
        try expect(settings.effort == "high", "reader must use the effort from the same applied event")
        try expect(settings.serviceTier == "priority" && settings.isFast == true, "reader must return the applied Fast tier")
        try expect(settings.appliedAt != nil, "reader must retain the whitelisted settings timestamp for freshness checks")
        let expected = RequestedThreadSettings(model: "gpt-5.6-sol", effort: "high", fast: true)
        guard let appliedAt = settings.appliedAt else {
            throw TestFailure.failed("fixture must include an applied timestamp")
        }
        try expect(
            settings.matches(
                expected,
                appliedNoEarlierThan: appliedAt.addingTimeInterval(-1),
                noLaterThan: appliedAt.addingTimeInterval(1)
            ),
            "one fresh settings event must verify all three requested fields"
        )
        try expect(
            !settings.matches(
                expected,
                appliedNoEarlierThan: appliedAt.addingTimeInterval(-10),
                noLaterThan: appliedAt.addingTimeInterval(-1)
            ),
            "an event after the report window must never authorize continuation"
        )
        try expect(
            DesktopComposerSettingsController.exactVisibleTitleMatch(
                "CodexUsageBar 控制器隔离校准",
                title: "CodexUsageBar 控制器隔离校准"
            ),
            "full visible titles must match exactly"
        )
        try expect(
            !DesktopComposerSettingsController.exactVisibleTitleMatch(
                "CodexUsageBar 控制器隔离校…",
                title: "CodexUsageBar 控制器隔离校准"
            ),
            "truncated sidebar prefixes must never authorize a UI write"
        )
        try expect(
            !DesktopComposerSettingsController.choiceMatches("最高", any: ["高", "High"]),
            "high effort must not be confused with the Chinese max label"
        )
        try expect(
            DesktopComposerSettingsController.choiceMatches(
                "快速 1.5 倍速度，用量更多",
                any: ["快速", "Fast"]
            ),
            "calibrated option descriptions may follow an exact choice token"
        )

        var eventWithoutTimestamp = event
        eventWithoutTimestamp.removeValue(forKey: "timestamp")
        var incompleteData = try JSONSerialization.data(withJSONObject: eventWithoutTimestamp)
        incompleteData.append(10)
        try incompleteData.write(to: rolloutURL, options: .atomic)
        do {
            _ = try reader.read(threadID: threadID)
            throw TestFailure.failed("an applied event without a timestamp must not be accepted")
        } catch ThreadSettingsControllerError.currentSettingsUnavailable {
            // Expected: freshness cannot be proved from a partial event.
        }
        try expect(GovernorComplexity.extreme.effort == "ultra", "extreme tasks must use the calibrated Desktop effort label")
    }

    private static func runSQLite(_ databaseURL: URL, sql: String) throws {
        let process = Process()
        let errors = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        process.arguments = [databaseURL.path, sql]
        process.standardError = errors
        try process.run()
        process.waitUntilExit()
        if process.terminationStatus != 0 {
            let text = String(data: errors.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            throw TestFailure.failed("sqlite fixture failed: \(text)")
        }
    }

    @MainActor
    private static func testManagedSwitchDefaultsOffAndPersists() throws {
        let suite = "local.codex.usagebar.tests.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else {
            throw TestFailure.failed("unable to create isolated UserDefaults")
        }
        defer { defaults.removePersistentDomain(forName: suite) }

        var desktopIdentity: String? = "desktop-a"
        let identityProvider = { desktopIdentity }
        let initial = GovernorPreferences(
            defaults: defaults,
            calibrationIdentityProvider: identityProvider
        )
        try expect(!initial.isManagedModeEnabled, "managed mode must default to off")
        initial.setManagedModeEnabled(true)
        initial.markControllerCalibrated(accountFingerprint: "account:test")
        try expect(initial.isControllerCalibrated, "current Desktop identity may be calibrated explicitly")
        initial.refreshControllerCalibration(accountFingerprint: "account:other")
        try expect(!initial.isControllerCalibrated, "an account change must invalidate calibration")
        initial.markControllerCalibrated(accountFingerprint: "account:test")
        desktopIdentity = "desktop-b"
        initial.refreshControllerCalibration(accountFingerprint: "account:test")
        try expect(!initial.isControllerCalibrated, "a Desktop identity/build change must invalidate calibration")
        let reloaded = GovernorPreferences(
            defaults: defaults,
            calibrationIdentityProvider: identityProvider
        )
        try expect(reloaded.isManagedModeEnabled, "managed switch must persist")
        reloaded.pauseForThirtyMinutes()
        try expect(reloaded.isTemporarilyPaused, "temporary pause must take effect")
        reloaded.setManagedModeEnabled(false)
        try expect(!reloaded.isTemporarilyPaused, "one-click off must clear temporary managed state")
    }

    private static func testQueueExecutableChangeCancelsBeforeProcessRun() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("CodexUsageBar-QueueIdentityTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let executableURL = directory.appendingPathComponent("codex-fixture")
        let markerURL = directory.appendingPathComponent("process-ran")
        let script = "#!/bin/sh\n/usr/bin/touch \"\(markerURL.path)\"\n"
        try Data(script.utf8).write(to: executableURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executableURL.path)

        guard let initial = CodexExecutableResolver.identity(atPath: executableURL.path, useCache: false) else {
            throw TestFailure.failed("unable to hash the executable fixture")
        }
        let changed = CodexExecutableIdentity(canonicalPath: initial.canonicalPath, sha256: "changed")
        let client = CodexQueueClient(
            timeout: 1,
            executableIdentityProvider: { changed },
            executionCopyProvider: { $0 }
        )
        do {
            try await client.enqueue(
                threadID: "thread",
                message: "message",
                expectedExecutable: initial
            )
            throw TestFailure.failed("a changed queue executable must cancel before Process.run")
        } catch CodexQueueError.cancelled {
            // Expected: the identity is rechecked inside the atomic start boundary.
        }
        try expect(
            !FileManager.default.fileExists(atPath: markerURL.path),
            "path or content identity changes must produce zero external process starts"
        )

        guard let stable = CodexExecutableResolver.identity(atPath: "/usr/bin/true", useCache: false) else {
            throw TestFailure.failed("unable to hash /usr/bin/true")
        }
        let probe = AtomicStartProbe()
        try await CodexQueueClient(
            timeout: 1,
            executableIdentityProvider: { stable },
            executionCopyProvider: { $0 }
        ).enqueue(
            threadID: "thread",
            message: "message",
            expectedExecutable: stable,
            shouldContinue: { probe.shouldContinue() },
            startAuthorized: { operation in try probe.authorize(operation) }
        )
        try expect(
            probe.authorizationCount == 1 && probe.shouldContinueInsideAuthorizationCount == 0,
            "the real queue client must cross the atomic start exactly once without re-entering the lease callback"
        )
    }
}

private final class AtomicStartProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var insideAuthorization = false
    private var authorizations = 0
    private var callbacksInsideAuthorization = 0

    var authorizationCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return authorizations
    }

    var shouldContinueInsideAuthorizationCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return callbacksInsideAuthorization
    }

    func shouldContinue() -> Bool {
        lock.lock()
        if insideAuthorization { callbacksInsideAuthorization += 1 }
        lock.unlock()
        return true
    }

    func authorize(_ operation: () throws -> Void) throws {
        lock.lock()
        insideAuthorization = true
        authorizations += 1
        lock.unlock()
        defer {
            lock.lock()
            insideAuthorization = false
            lock.unlock()
        }
        try operation()
    }
}
