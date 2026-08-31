import Foundation

private enum TestFailure: Error, CustomStringConvertible {
    case failed(String)

    var description: String {
        switch self {
        case let .failed(message): return message
        }
    }
}

private func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw TestFailure.failed(message) }
}

@main
private enum RolloutActivityTests {
    static func main() throws {
        if CommandLine.arguments.contains("--real-snapshot") {
            let provider = RolloutActivityProvider()
            let startedAt = Date()
            let snapshot = try provider.snapshot()
            let elapsed = Date().timeIntervalSince(startedAt)
            let firstBytes = provider.cachedFileBytesRead
            let secondStartedAt = Date()
            let secondSnapshot = try provider.snapshot()
            let secondElapsed = Date().timeIntervalSince(secondStartedAt)
            let incrementalBytes = provider.cachedFileBytesRead - firstBytes
            print(
                "RealSnapshot threads=\(snapshot.threads.count) "
                    + "active=\(snapshot.activeThreadIDs.count) "
                    + "unknown=\(snapshot.unknownThreadIDs.count) "
                    + "readMiB=\(firstBytes / (1_024 * 1_024)) "
                    + String(format: "elapsed=%.3fs ", elapsed)
                    + "secondActive=\(secondSnapshot.activeThreadIDs.count) "
                    + "secondReadKiB=\(incrementalBytes / 1_024) "
                    + String(format: "secondElapsed=%.3fs", secondElapsed)
            )
            return
        }
        try testLifecycleScanning()
        try testLifecycleIdentityAndOrdinalValidation()
        try testTailScanningIsBoundedAndHandlesBlockBoundaries()
        try testMalformedRolloutFailsClosed()
        try testDatabaseRowParsing()
        try testReadOnlySnapshotAndCacheRefresh()
        try testIncrementalNestedStartFailsClosed()
        try testOversizedAppendFailsClosed()
        try testUnresolvedActiveProjectFailsClosed()
        try testWALVisibility()
        print("RolloutActivityTests passed")
    }

    private static func testLifecycleScanning() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let rollout = directory.appendingPathComponent("lifecycle.jsonl")

        try writeEvents(["task_started"], to: rollout)
        try expect(
            RolloutActivityProvider.scanRollout(at: rollout) == .active,
            "the latest task_started event must be active"
        )

        try writeEvents(["task_started", "task_complete"], to: rollout)
        try expect(
            RolloutActivityProvider.scanRollout(at: rollout) == .terminal,
            "task_complete must terminate the preceding start"
        )

        try writeEvents(["task_started", "turn_aborted"], to: rollout)
        try expect(
            RolloutActivityProvider.scanRollout(at: rollout) == .terminal,
            "turn_aborted must be terminal"
        )

        try writeEvents(["task_started", "task_complete", "task_started"], to: rollout)
        try expect(
            RolloutActivityProvider.scanRollout(at: rollout) == .active,
            "only the final lifecycle event may determine activity"
        )

        let reordered = Data(
            "{\"payload\": {\"turn_id\":\"\(fixtureTurnIDs[1])\", \"type\" : \"task_started\"}, \"type\" : \"event_msg\", \"ordinal\": 3}".utf8
        )
        try (
            try eventData("task_started", ordinal: 1)
                + eventData("task_complete", ordinal: 2)
                + reordered
        ).write(to: rollout)
        try expect(
            RolloutActivityProvider.scanRollout(at: rollout) == .active,
            "whitespace and key order must not hide a newer task_started event"
        )

        let reorderedTerminal = Data(
            "{\"payload\": {\"turn_id\":\"\(fixtureTurnIDs[0])\", \"type\" : \"turn_aborted\"}, \"ordinal\": 2, \"type\" : \"event_msg\"}".utf8
        )
        try (try eventData("task_started", ordinal: 1) + reorderedTerminal).write(to: rollout)
        try expect(
            RolloutActivityProvider.scanRollout(at: rollout) == .terminal,
            "a valid reordered lifecycle event without a trailing newline must still parse"
        )
    }

    private static func testLifecycleIdentityAndOrdinalValidation() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let missingOrdinal = directory.appendingPathComponent("missing-ordinal.jsonl")
        try Data(
            "{\"type\":\"event_msg\",\"payload\":{\"type\":\"task_started\",\"turn_id\":\"\(fixtureTurnIDs[0])\"}}\n".utf8
        ).write(to: missingOrdinal)
        try expect(
            RolloutActivityProvider.scanRollout(at: missingOrdinal) == .unknown,
            "a lifecycle candidate without an ordinal must fail closed"
        )

        let missingTurnID = directory.appendingPathComponent("missing-turn-id.jsonl")
        try Data(
            "{\"ordinal\":1,\"type\":\"event_msg\",\"payload\":{\"type\":\"task_started\"}}\n".utf8
        ).write(to: missingTurnID)
        try expect(
            RolloutActivityProvider.scanRollout(at: missingTurnID) == .unknown,
            "a lifecycle candidate without a turn_id must fail closed"
        )

        let mismatchedTurn = directory.appendingPathComponent("mismatched-turn.jsonl")
        try (
            try eventData("task_started", ordinal: 10, turnID: fixtureTurnIDs[0])
                + eventData("task_complete", ordinal: 11, turnID: fixtureTurnIDs[1])
        ).write(to: mismatchedTurn)
        try expect(
            RolloutActivityProvider.scanRollout(at: mismatchedTurn) == .unknown,
            "a terminal event must match the nearest task_started turn_id"
        )

        let notNearestStart = directory.appendingPathComponent("not-nearest-start.jsonl")
        try (
            try eventData("task_started", ordinal: 20, turnID: fixtureTurnIDs[0])
                + eventData("task_started", ordinal: 21, turnID: fixtureTurnIDs[1])
                + eventData("task_complete", ordinal: 22, turnID: fixtureTurnIDs[0])
        ).write(to: notNearestStart)
        try expect(
            RolloutActivityProvider.scanRollout(at: notNearestStart) == .unknown,
            "a terminal event cannot skip a newer task_started from another turn"
        )

        let reversedOrdinal = directory.appendingPathComponent("reversed-ordinal.jsonl")
        try (
            try eventData("task_started", ordinal: 31)
                + eventData("task_complete", ordinal: 30)
        ).write(to: reversedOrdinal)
        try expect(
            RolloutActivityProvider.scanRollout(at: reversedOrdinal) == .unknown,
            "decreasing lifecycle ordinals must fail closed"
        )

        let duplicateOrdinal = directory.appendingPathComponent("duplicate-ordinal.jsonl")
        try (
            try eventData("task_started", ordinal: 40)
                + eventData("turn_aborted", ordinal: 40)
        ).write(to: duplicateOrdinal)
        try expect(
            RolloutActivityProvider.scanRollout(at: duplicateOrdinal) == .unknown,
            "duplicate lifecycle ordinals must fail closed"
        )

        let stalePairMasksActive = directory.appendingPathComponent("stale-pair-masks-active.jsonl")
        try (
            try eventData("task_started", ordinal: 50, turnID: fixtureTurnIDs[1])
                + eventData("task_started", ordinal: 40, turnID: fixtureTurnIDs[0])
                + eventData("task_complete", ordinal: 41, turnID: fixtureTurnIDs[0])
        ).write(to: stalePairMasksActive)
        try expect(
            RolloutActivityProvider.scanRollout(at: stalePairMasksActive) == .unknown,
            "a stale self-consistent terminal pair cannot mask an earlier physical start with a higher ordinal"
        )

        let replayedOldCompleteBatch = directory.appendingPathComponent(
            "replayed-old-complete-batch-masks-active.jsonl"
        )
        try (
            try eventData("task_started", ordinal: 50, turnID: fixtureTurnIDs[1])
                + eventData("task_started", ordinal: 10, turnID: fixtureTurnIDs[2])
                + eventData("task_complete", ordinal: 20, turnID: fixtureTurnIDs[2])
                + eventData("task_started", ordinal: 40, turnID: fixtureTurnIDs[0])
                + eventData("task_complete", ordinal: 41, turnID: fixtureTurnIDs[0])
        ).write(to: replayedOldCompleteBatch)
        try expect(
            RolloutActivityProvider.scanRollout(at: replayedOldCompleteBatch) == .unknown,
            "multiple replayed old complete pairs cannot hide a physically earlier active turn"
        )
    }

    private static func testMalformedRolloutFailsClosed() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let malformed = directory.appendingPathComponent("malformed.jsonl")
        try Data("{\"payload\":{\"type\":\"task_started\"}}\nnot-json\n".utf8).write(to: malformed)
        try expect(
            RolloutActivityProvider.scanRollout(at: malformed) == .unknown,
            "any malformed JSONL row must fail closed"
        )

        let braceWrappedMalformed = directory.appendingPathComponent("brace-malformed.jsonl")
        var braceWrappedData = try eventData("task_complete")
        braceWrappedData.append(Data("{not-json}\n".utf8))
        try braceWrappedData.write(to: braceWrappedMalformed)
        try expect(
            RolloutActivityProvider.scanRollout(at: braceWrappedMalformed) == .unknown,
            "a brace-wrapped malformed newer row must not reveal an older terminal state"
        )

        let noLifecycle = directory.appendingPathComponent("no-lifecycle.jsonl")
        try Data("{\"payload\":{\"type\":\"user_message\",\"content\":\"secret\"}}\n".utf8)
            .write(to: noLifecycle)
        try expect(
            RolloutActivityProvider.scanRollout(at: noLifecycle) == .unknown,
            "a rollout without a lifecycle event must be unknown"
        )

        let truncatedLifecycle = directory.appendingPathComponent("truncated-lifecycle.jsonl")
        var truncatedData = try eventData("task_started")
        truncatedData.append(Data(#"{"type":"event_msg","payload":{"type":"task_complete""#.utf8))
        try truncatedData.write(to: truncatedLifecycle)
        try expect(
            RolloutActivityProvider.scanRollout(at: truncatedLifecycle) == .unknown,
            "a structural marker inside a truncated JSONL row must fail closed"
        )

        let reorderedTruncated = directory.appendingPathComponent("reordered-truncated-lifecycle.jsonl")
        var reorderedTruncatedData = try eventData("task_complete")
        reorderedTruncatedData.append(Data(#"{"payload": {"turn_id":"new", "type" : "task_sta""#.utf8))
        try reorderedTruncatedData.write(to: reorderedTruncated)
        try expect(
            RolloutActivityProvider.scanRollout(at: reorderedTruncated) == .unknown,
            "an incomplete reordered activity event must never reveal an older terminal state"
        )
        try expect(
            RolloutActivityProvider.scanRollout(at: directory.appendingPathComponent("missing")) == .unknown,
            "an unreadable rollout must fail closed"
        )
    }

    private static func testTailScanningIsBoundedAndHandlesBlockBoundaries() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let large = directory.appendingPathComponent("large.jsonl")
        var largeData = Data()
        for _ in 0..<4 {
            largeData.append(try validPaddingLine(byteCount: 2 * 1_024 * 1_024))
        }
        largeData.append(try eventData("task_started", ordinal: 1))
        largeData.append(try eventData("task_complete", ordinal: 2))
        largeData.append(
            try eventData("task_started", ordinal: 3, turnID: fixtureTurnIDs[1])
        )
        largeData.append(
            try eventData("task_complete", ordinal: 4, turnID: fixtureTurnIDs[1])
        )
        // This escaped JSON-string lookalike must not be treated as a raw
        // lifecycle structure marker.
        largeData.append(Data((#"{"payload":{"content":"\"type\":\"event_msg\",\"payload\":{\"type\":\"task_started\""}}"# + "\n").utf8))
        largeData.append(try validPaddingLine(byteCount: 1 * 1_024 * 1_024))
        try largeData.write(to: large)
        let largeResult = RolloutActivityProvider.scanRolloutWithMetrics(at: large)
        try expect(largeResult.lifecycle == .terminal, "escaped prompt content must not shadow the real lifecycle")
        try expect(
            largeResult.bytesRead == largeData.count
                && largeResult.bytesRead < RolloutActivityProvider.maximumScanBytes,
            "a terminal result must validate the complete bounded lifecycle history"
        )

        let boundary = directory.appendingPathComponent("boundary.jsonl")
        let exactMarker = Data(#""type":"event_msg","payload":{"type":"task_started""#.utf8)
        let exactEvent = Data(
            "{\"ordinal\":1,\"type\":\"event_msg\",\"payload\":{\"type\":\"task_started\",\"turn_id\":\"\(fixtureTurnIDs[0])\"}}".utf8
        ) + Data([10])
        guard let markerRange = exactEvent.range(of: exactMarker) else {
            throw TestFailure.failed("boundary fixture must contain the lifecycle marker")
        }
        let bytesAfterMarker = exactEvent.count - markerRange.lowerBound
        let suffixLength = RolloutActivityProvider.scanBlockSize + 5 - bytesAfterMarker
        var boundaryData = exactEvent
        boundaryData.append(try validPaddingLine(byteCount: suffixLength))
        try boundaryData.write(to: boundary)
        let boundaryResult = RolloutActivityProvider.scanRolloutWithMetrics(at: boundary)
        try expect(boundaryResult.lifecycle == .active, "overlap must recover a marker split across reverse blocks")
        try expect(
            boundaryResult.bytesRead <= 2 * RolloutActivityProvider.scanBlockSize + 128,
            "cross-block recovery must remain bounded"
        )

        let noMarker = directory.appendingPathComponent("bounded-no-marker.jsonl")
        var noMarkerData = Data()
        for _ in 0..<50_000 { noMarkerData.append(Data("{}\n".utf8)) }
        try noMarkerData.write(to: noMarker)
        let byteLimit = RolloutActivityProvider.scanBlockSize * 2 + 256
        let boundedResult = RolloutActivityProvider.scanRolloutWithMetrics(
            at: noMarker,
            maximumBytes: byteLimit
        )
        try expect(boundedResult.lifecycle == .unknown, "scan limit exhaustion must fail closed")
        try expect(boundedResult.bytesRead <= byteLimit, "rollout scanning must enforce its hard byte limit")

        let crossBlockNoNewline = directory.appendingPathComponent("cross-block-no-newline.jsonl")
        let paddedEvent = Data(
            ("{\"padding\":\"" + String(repeating: "x", count: RolloutActivityProvider.scanBlockSize)
                + "\",\"ordinal\":1,\"payload\":{\"type\":\"task_started\",\"turn_id\":\"\(fixtureTurnIDs[0])\"},\"type\":\"event_msg\"}").utf8
        )
        try paddedEvent.write(to: crossBlockNoNewline)
        try expect(
            RolloutActivityProvider.scanRollout(at: crossBlockNoNewline) == .active,
            "a semantic lifecycle record crossing a block at EOF needs no trailing newline"
        )

        let oversizedRecord = directory.appendingPathComponent("oversized-record.jsonl")
        var oversizedData = try eventData("task_started", ordinal: 1)
        oversizedData.append(try eventData("task_complete", ordinal: 2))
        oversizedData.append(Data("{\"content\":\"".utf8))
        oversizedData.append(Data(repeating: 0x78, count: RolloutActivityProvider.maximumJSONLRecordBytes + 1))
        try oversizedData.write(to: oversizedRecord)
        let oversizedResult = RolloutActivityProvider.scanRolloutWithMetrics(at: oversizedRecord)
        try expect(oversizedResult.lifecycle == .unknown, "an oversized incomplete JSONL record must fail closed")
        try expect(
            oversizedResult.bytesRead <= RolloutActivityProvider.maximumJSONLRecordBytes + 2 * RolloutActivityProvider.scanBlockSize,
            "the per-record safety cap must stop quadratic carry growth"
        )
    }

    private static func testDatabaseRowParsing() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let project = directory.appendingPathComponent("project", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        try runGit(["init", "--quiet", project.path])
        let data = Data("""
            [{
              "id":"thread-user",
              "rollout_path":"/tmp/rollout.jsonl",
              "cwd":"\(project.path)",
              "project_id":null,
              "source":"vscode",
              "thread_source":"user",
              "agent_role":null,
              "updated_at_ms":1234000,
              "name":"User task"
            }]
            """.utf8)
        let rows = try RolloutActivityProvider.parseDatabaseRows(data)
        try expect(rows.count == 1, "one complete database row must parse")
        try expect(rows[0].isCandidateRootTask, "an explicit user vscode task must be a root candidate")
        let projectKey = ProjectIdentity.key(forCWD: project.path)
        try expect(rows[0].projectKey == projectKey, "a Git cwd must use its canonical worktree root")
        try expect(rows[0].updatedAt == Date(timeIntervalSince1970: 1_234), "millisecond dates must parse")

        let subagent = RolloutThreadMetadata(
            id: "thread-agent",
            rolloutPath: "/tmp/agent.jsonl",
            cwd: project.path,
            projectID: "project-1",
            source: #"{"subagent":{"other":"guardian"}}"#,
            threadSource: "subagent",
            agentRole: "worker",
            updatedAt: Date(),
            name: nil
        )
        try expect(!subagent.isCandidateRootTask, "subagents must never be root candidates")
        try expect(subagent.projectKey == projectKey, "project id must never override canonical cwd identity")

        do {
            _ = try RolloutActivityProvider.parseDatabaseRows(Data("[{\"id\":\"partial\"}]".utf8))
            throw TestFailure.failed("an incomplete database row must fail closed")
        } catch RolloutActivityError.malformedDatabaseRows {
            // Expected.
        }
    }

    private static func testReadOnlySnapshotAndCacheRefresh() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = directory.appendingPathComponent("state fixture.sqlite")
        let activeRollout = directory.appendingPathComponent("active.jsonl")
        let archivedActiveRollout = directory.appendingPathComponent("archived-active.jsonl")
        let terminalRollout = directory.appendingPathComponent("terminal.jsonl")
        let unknownRollout = directory.appendingPathComponent("unknown.jsonl")
        let projectA = directory.appendingPathComponent("a", isDirectory: true)
        let projectB = directory.appendingPathComponent("b", isDirectory: true)
        let projectC = directory.appendingPathComponent("c", isDirectory: true)
        try FileManager.default.createDirectory(at: projectA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: projectB, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: projectC, withIntermediateDirectories: true)
        try runGit(["init", "--quiet", projectA.path])
        try runGit(["init", "--quiet", projectB.path])
        try runGit(["init", "--quiet", projectC.path])
        try writeEvents(["task_started"], to: activeRollout)
        try writeEvents(["task_started"], to: archivedActiveRollout)
        try writeEvents(["task_started", "task_complete"], to: terminalRollout)
        try Data("malformed\n".utf8).write(to: unknownRollout)

        try runSQLite(database, sql: """
            CREATE TABLE threads (
              id TEXT PRIMARY KEY,
              rollout_path TEXT NOT NULL,
              cwd TEXT NOT NULL,
              project_id TEXT,
              source TEXT NOT NULL,
              thread_source TEXT,
              agent_role TEXT,
              updated_at INTEGER NOT NULL,
              updated_at_ms INTEGER,
              name TEXT,
              archived INTEGER NOT NULL DEFAULT 0
            );
            INSERT INTO threads VALUES
              ('active', '\(sql(activeRollout.path))', '\(sql(projectA.path))', NULL, 'vscode', 'user', NULL, 10, 10000, 'Active', 0),
              ('terminal', '\(sql(terminalRollout.path))', '\(sql(projectB.path))', 'project-b', 'cli', 'user', NULL, 9, 9000, 'Terminal', 0),
              ('unknown', '\(sql(unknownRollout.path))', '\(sql(projectC.path))', NULL, '{"subagent":{}}', 'subagent', 'worker', 8, 8000, NULL, 0),
              ('archived-active', '\(sql(archivedActiveRollout.path))', '\(sql(projectA.path))', NULL, 'vscode', 'user', NULL, 7, 7000, 'Archived Active', 1);
            """)

        let provider = RolloutActivityProvider(databaseURL: database)
        let projectAKey = ProjectIdentity.key(forCWD: projectA.path)
        let projectCKey = ProjectIdentity.key(forCWD: projectC.path)
        let allThreadIDs: Set<String> = ["active", "terminal", "unknown"]
        let first = try provider.snapshot(relevantThreadIDs: allThreadIDs)
        try expect(first.activeThreadIDs == ["active"], "snapshot must expose every proven active thread")
        try expect(first.activeProjectKeys == [projectAKey], "snapshot must expose active project occupancy")
        try expect(first.unknownThreadIDs == ["unknown"], "malformed rollouts must be reported as unknown")
        try expect(first.reservedThreadIDs == ["active", "unknown"], "unknown work must reserve capacity")
        try expect(first.reservedProjectKeys == [projectAKey, projectCKey], "unknown projects must fail closed")
        try expect(first.candidateRootThreads.map(\.id) == ["active", "terminal"], "only user roots are candidates")
        try expect(provider.cachedFileScanCount == 3, "the first snapshot must scan each rollout once")

        let recent = try provider.snapshot(
            recentWindow: 0.5,
            now: Date(timeIntervalSince1970: 10)
        )
        try expect(recent.threads.map(\.id) == ["active"], "only rows inside the recency window may be scanned")
        let relevantThread = try provider.snapshot(
            relevantThreadIDs: ["terminal"],
            recentWindow: 0.5,
            now: Date(timeIntervalSince1970: 10)
        )
        try expect(
            relevantThread.threads.map(\.id) == ["active", "terminal"],
            "an explicitly relevant old thread must be included"
        )
        let relevantProject = try provider.snapshot(
            relevantProjectKeys: [projectCKey],
            recentWindow: 0.5,
            now: Date(timeIntervalSince1970: 10)
        )
        try expect(
            relevantProject.threads.map(\.id) == ["active", "unknown"],
            "an explicitly relevant old project must be included"
        )
        let archivedSameProject = try provider.snapshot(
            relevantProjectKeys: [projectAKey],
            recentWindow: 0,
            now: Date(timeIntervalSince1970: 10)
        )
        try expect(
            archivedSameProject.activeThreadIDs.contains("archived-active")
                && archivedSameProject.reservedProjectKeys.contains(projectAKey),
            "an archived active rollout in a governed project must continue to reserve that worktree"
        )
        try expect(
            !archivedSameProject.candidateRootThreads.contains(where: { $0.id == "archived-active" }),
            "archived activity may block a project but must never become a scheduling candidate"
        )

        let scansBeforeCacheHit = provider.cachedFileScanCount
        _ = try provider.snapshot(relevantThreadIDs: allThreadIDs)
        try expect(provider.cachedFileScanCount == scansBeforeCacheHit, "unchanged size and mtime must hit the cache")

        let bytesBeforeIncrementalRefresh = provider.cachedFileBytesRead
        try appendEvent("task_complete", to: activeRollout)
        let refreshed = try provider.snapshot(relevantThreadIDs: allThreadIDs)
        try expect(provider.cachedFileScanCount == scansBeforeCacheHit + 1, "a changed rollout must be rescanned")
        try expect(!refreshed.activeThreadIDs.contains("active"), "the refreshed terminal lifecycle must replace cached active state")
        try expect(!refreshed.reservedThreadIDs.contains("active"), "terminal work must release its reservation")
        try expect(
            provider.cachedFileBytesRead - bytesBeforeIncrementalRefresh < RolloutActivityProvider.scanBlockSize,
            "a growing cached rollout must scan only its appended records"
        )

        // WAL-aware read-only access must not create new database sidecars.
        try expect(
            !FileManager.default.fileExists(atPath: database.path + "-wal")
                && !FileManager.default.fileExists(atPath: database.path + "-journal"),
            "snapshot queries must not create database sidecar files"
        )
    }

    private static func testIncrementalNestedStartFailsClosed() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = directory.appendingPathComponent("nested-start.sqlite")
        let rollout = directory.appendingPathComponent("nested-start.jsonl")
        let untrustedRollout = directory.appendingPathComponent("untrusted-active.jsonl")
        let project = directory.appendingPathComponent("project", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        try runGit(["init", "--quiet", project.path])
        try writeEvents(["task_started", "task_complete"], to: rollout)
        try (
            try eventData("task_started", ordinal: 50, turnID: fixtureTurnIDs[1])
                + eventData("task_started", ordinal: 40, turnID: fixtureTurnIDs[0])
        ).write(to: untrustedRollout)
        try runSQLite(database, sql: """
            CREATE TABLE threads (
              id TEXT PRIMARY KEY,
              rollout_path TEXT NOT NULL,
              cwd TEXT NOT NULL,
              project_id TEXT,
              source TEXT NOT NULL,
              thread_source TEXT,
              agent_role TEXT,
              updated_at INTEGER NOT NULL,
              updated_at_ms INTEGER,
              name TEXT,
              archived INTEGER NOT NULL DEFAULT 0
            );
            INSERT INTO threads VALUES
              ('nested', '\(sql(rollout.path))', '\(sql(project.path))', NULL, 'vscode', 'user', NULL, 10, 10000, 'Nested', 0),
              ('untrusted', '\(sql(untrustedRollout.path))', '\(sql(project.path))', NULL, 'vscode', 'user', NULL, 9, 9000, 'Untrusted', 0);
            """)

        let provider = RolloutActivityProvider(databaseURL: database)
        let initial = try provider.snapshot(relevantThreadIDs: ["nested"])
        try expect(
            initial.threads.first?.lifecycle == .terminal,
            "the incremental fixture must begin with a trusted terminal cursor"
        )

        try appendEvent(
            "task_started",
            ordinal: 3,
            turnID: fixtureTurnIDs[1],
            to: rollout
        )
        let trustedActive = try provider.snapshot(relevantThreadIDs: ["nested"])
        try expect(
            trustedActive.activeThreadIDs == ["nested"],
            "a start advanced from a trusted terminal cursor must be active"
        )
        try appendEvent(
            "task_started",
            ordinal: 4,
            turnID: fixtureTurnIDs[2],
            to: rollout
        )
        try appendEvent(
            "task_complete",
            ordinal: 5,
            turnID: fixtureTurnIDs[2],
            to: rollout
        )
        let nested = try provider.snapshot(relevantThreadIDs: ["nested"])
        try expect(
            nested.unknownThreadIDs == ["nested"],
            "incremental start B plus terminal B cannot hide an unclosed cached start A"
        )

        let untrustedActive = try provider.snapshot(relevantThreadIDs: ["untrusted"])
        try expect(
            untrustedActive.activeThreadIDs == ["untrusted"],
            "a newest start may reserve capacity before its older history is proven"
        )
        try appendEvent(
            "task_complete",
            ordinal: 41,
            turnID: fixtureTurnIDs[0],
            to: untrustedRollout
        )
        let untrustedTerminal = try provider.snapshot(relevantThreadIDs: ["untrusted"])
        try expect(
            untrustedTerminal.unknownThreadIDs == ["untrusted"],
            "an untrusted active cache must re-prove history before a later terminal can release it"
        )
    }

    private static func testOversizedAppendFailsClosed() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = directory.appendingPathComponent("large-append.sqlite")
        let rollout = directory.appendingPathComponent("large-append.jsonl")
        let project = directory.appendingPathComponent("project", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        try runGit(["init", "--quiet", project.path])
        try writeEvents(["task_started", "task_complete"], to: rollout)
        try runSQLite(database, sql: """
            CREATE TABLE threads (
              id TEXT PRIMARY KEY,
              rollout_path TEXT NOT NULL,
              cwd TEXT NOT NULL,
              project_id TEXT,
              source TEXT NOT NULL,
              thread_source TEXT,
              agent_role TEXT,
              updated_at INTEGER NOT NULL,
              updated_at_ms INTEGER,
              name TEXT,
              archived INTEGER NOT NULL DEFAULT 0
            );
            INSERT INTO threads VALUES
              ('large', '\(sql(rollout.path))', '\(sql(project.path))', NULL, 'vscode', 'user', NULL, 10, 10000, 'Large', 0);
            """)
        let provider = RolloutActivityProvider(databaseURL: database)
        let initialSnapshot = try provider.snapshot(relevantThreadIDs: ["large"])
        try expect(
            initialSnapshot.threads.first?.lifecycle == .terminal,
            "the fixture must first cache a terminal lifecycle"
        )

        let writer = try FileHandle(forWritingTo: rollout)
        let initialSize = try writer.seekToEnd()
        try writer.seek(
            toOffset: initialSize + UInt64(RolloutActivityProvider.maximumScanBytes) + 1_024
        )
        try writer.write(contentsOf: Data([0x0A]))
        try writer.write(
            contentsOf: try eventData("task_started", ordinal: 3, turnID: fixtureTurnIDs[1])
        )
        try writer.write(
            contentsOf: try eventData("task_complete", ordinal: 4, turnID: fixtureTurnIDs[1])
        )
        try writer.write(
            contentsOf: try eventData("task_started", ordinal: 5, turnID: fixtureTurnIDs[2])
        )
        try writer.write(
            contentsOf: try eventData("task_complete", ordinal: 6, turnID: fixtureTurnIDs[2])
        )
        try writer.close()

        let terminal = try provider.snapshot(relevantThreadIDs: ["large"])
        try expect(
            terminal.threads.first?.lifecycle == .unknown,
            "an append beyond the proof bound must fail closed instead of trusting a tail pair"
        )
        let scansAfterTerminal = provider.cachedFileScanCount
        let cachedTerminal = try provider.snapshot(relevantThreadIDs: ["large"])
        try expect(
            cachedTerminal.threads.first?.lifecycle == .unknown
                && provider.cachedFileScanCount == scansAfterTerminal,
            "an unprovable oversized append must cache its unknown fingerprint"
        )
    }

    private static func testUnresolvedActiveProjectFailsClosed() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = directory.appendingPathComponent("unresolved-state.sqlite")
        let rollout = directory.appendingPathComponent("active.jsonl")
        try writeEvents(["task_started"], to: rollout)
        let missingCWD = directory.appendingPathComponent("missing-worktree").path
        try runSQLite(database, sql: """
            CREATE TABLE threads (
              id TEXT PRIMARY KEY,
              rollout_path TEXT NOT NULL,
              cwd TEXT NOT NULL,
              project_id TEXT,
              source TEXT NOT NULL,
              thread_source TEXT,
              agent_role TEXT,
              updated_at INTEGER NOT NULL,
              updated_at_ms INTEGER,
              name TEXT,
              archived INTEGER NOT NULL DEFAULT 0
            );
            INSERT INTO threads VALUES
              ('unresolved', '\(sql(rollout.path))', '\(sql(missingCWD))', 'project-id-cannot-rescue-path', 'vscode', 'user', NULL, 10, 10000, 'Unresolved', 0);
            """)

        let provider = RolloutActivityProvider(databaseURL: database)
        do {
            _ = try provider.snapshot(relevantThreadIDs: ["unresolved"])
            throw TestFailure.failed("an active unresolved project must fail the entire snapshot closed")
        } catch RolloutActivityError.unresolvedProjectIdentity {
            // Expected.
        }
    }

    private static func testWALVisibility() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = directory.appendingPathComponent("wal-state.sqlite")
        let rollout = directory.appendingPathComponent("wal-active.jsonl")
        let project = directory.appendingPathComponent("wal", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        try runGit(["init", "--quiet", project.path])
        try writeEvents(["task_started"], to: rollout)
        try runSQLite(database, sql: """
            CREATE TABLE threads (
              id TEXT PRIMARY KEY,
              rollout_path TEXT NOT NULL,
              cwd TEXT NOT NULL,
              project_id TEXT,
              source TEXT NOT NULL,
              thread_source TEXT,
              agent_role TEXT,
              updated_at INTEGER NOT NULL,
              updated_at_ms INTEGER,
              name TEXT,
              archived INTEGER NOT NULL DEFAULT 0
            );
            """)

        let writer = Process()
        let input = Pipe()
        let output = Pipe()
        writer.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        writer.arguments = [database.path]
        writer.standardInput = input
        writer.standardOutput = output
        try writer.run()
        defer {
            if writer.isRunning {
                try? input.fileHandleForWriting.write(contentsOf: Data(".exit\n".utf8))
                try? input.fileHandleForWriting.close()
                writer.waitUntilExit()
            }
        }
        let insert = """
            PRAGMA journal_mode=WAL;
            PRAGMA wal_autocheckpoint=0;
            BEGIN IMMEDIATE;
            INSERT INTO threads VALUES
              ('wal-active', '\(sql(rollout.path))', '\(sql(project.path))', NULL, 'vscode', 'user', NULL, 20, 20000, 'WAL Active', 0);
            COMMIT;
            """
        try input.fileHandleForWriting.write(contentsOf: Data((insert + "\n").utf8))

        let walPath = database.path + "-wal"
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline {
            if let size = (try? FileManager.default.attributesOfItem(atPath: walPath)[.size]) as? NSNumber,
               size.intValue > 0 {
                break
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
        guard FileManager.default.fileExists(atPath: walPath) else {
            throw TestFailure.failed("WAL fixture did not create a live sidecar")
        }

        let provider = RolloutActivityProvider(databaseURL: database)
        var sawWALRow = false
        let readDeadline = Date().addingTimeInterval(2)
        repeat {
            if let snapshot = try? provider.snapshot(relevantThreadIDs: ["wal-active"]),
               snapshot.activeThreadIDs == ["wal-active"] {
                sawWALRow = true
                break
            }
            Thread.sleep(forTimeInterval: 0.02)
        } while Date() < readDeadline
        try expect(
            sawWALRow,
            "read-only metadata queries must include rows that exist only in the live WAL"
        )
    }

    private static func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("CodexUsageBar-RolloutTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private static func writeEvents(_ types: [String], to url: URL) throws {
        var data = Data()
        var turnIndex = 0
        var turnID = fixtureTurnIDs[turnIndex]
        var previousWasTerminal = false
        for (index, type) in types.enumerated() {
            if type == "task_started", previousWasTerminal {
                turnIndex += 1
                turnID = fixtureTurnIDs[min(turnIndex, fixtureTurnIDs.count - 1)]
            }
            data.append(try eventData(type, ordinal: index + 1, turnID: turnID))
            previousWasTerminal = type == "task_complete" || type == "turn_aborted"
        }
        try data.write(to: url, options: .atomic)
    }

    private static func appendEvent(
        _ type: String,
        ordinal: Int = 2,
        turnID: String = fixtureTurnIDs[0],
        to url: URL
    ) throws {
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: eventData(type, ordinal: ordinal, turnID: turnID))
    }

    private static func eventData(
        _ type: String,
        ordinal: Int = 1,
        turnID: String = fixtureTurnIDs[0]
    ) throws -> Data {
        Data(
            "{\"timestamp\":\"2026-09-01T00:00:00Z\",\"ordinal\":\(ordinal),\"type\":\"event_msg\",\"payload\":{\"type\":\"\(type)\",\"turn_id\":\"\(turnID)\",\"ignored_content\":\"must never be logged\"}}\n".utf8
        )
    }

    private static let fixtureTurnIDs = [
        "00000000-0000-4000-8000-000000000001",
        "00000000-0000-4000-8000-000000000002",
        "00000000-0000-4000-8000-000000000003"
    ]

    private static func validPaddingLine(byteCount: Int) throws -> Data {
        let prefix = Data(#"{"padding":""#.utf8)
        let suffix = Data(#""}"#.utf8) + Data([10])
        guard byteCount >= prefix.count + suffix.count else {
            throw TestFailure.failed("padding fixture is too small")
        }
        var data = prefix
        data.append(Data(repeating: 0x78, count: byteCount - prefix.count - suffix.count))
        data.append(suffix)
        return data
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

    private static func runGit(_ arguments: [String]) throws {
        let process = Process()
        let errors = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = arguments
        process.standardError = errors
        try process.run()
        process.waitUntilExit()
        if process.terminationStatus != 0 {
            let text = String(data: errors.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            throw TestFailure.failed("git fixture failed: \(text)")
        }
    }

    private static func sql(_ value: String) -> String {
        value.replacingOccurrences(of: "'", with: "''")
    }
}
