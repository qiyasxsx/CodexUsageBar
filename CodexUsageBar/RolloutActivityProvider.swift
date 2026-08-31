import Foundation
import CoreFoundation

enum RolloutLifecycleState: String, Codable, Equatable {
    case active
    case terminal
    case unknown
}

struct RolloutThreadMetadata: Identifiable, Equatable {
    let id: String
    let rolloutPath: String
    let cwd: String
    let projectID: String?
    let source: String
    let threadSource: String?
    let agentRole: String?
    let updatedAt: Date
    let name: String?
    let archived: Bool

    init(
        id: String,
        rolloutPath: String,
        cwd: String,
        projectID: String?,
        source: String,
        threadSource: String?,
        agentRole: String?,
        updatedAt: Date,
        name: String?,
        archived: Bool = false
    ) {
        self.id = id
        self.rolloutPath = rolloutPath
        self.cwd = cwd
        self.projectID = projectID
        self.source = source
        self.threadSource = threadSource
        self.agentRole = agentRole
        self.updatedAt = updatedAt
        self.name = name
        self.archived = archived
    }

    var projectKey: String {
        ProjectIdentity.key(forCWD: cwd)
    }

    var hasResolvedProjectIdentity: Bool {
        ProjectIdentity.isResolved(projectKey)
    }

    var isCandidateRootTask: Bool {
        guard !archived, agentRole == nil, !cwd.isEmpty, hasResolvedProjectIdentity else { return false }
        guard source == "cli" || source == "vscode" else { return false }
        return threadSource == nil || threadSource == "user"
    }
}

struct RolloutThreadActivity: Identifiable, Equatable {
    let metadata: RolloutThreadMetadata
    let lifecycle: RolloutLifecycleState

    var id: String { metadata.id }
}

struct RolloutActivitySnapshot: Equatable {
    let threads: [RolloutThreadActivity]

    var candidateRootThreads: [RolloutThreadActivity] {
        threads.filter(\.metadata.isCandidateRootTask)
    }

    var activeThreadIDs: Set<String> {
        Set(threads.lazy.filter { $0.lifecycle == .active }.map(\.id))
    }

    var activeProjectKeys: Set<String> {
        Set(threads.lazy.filter { $0.lifecycle == .active }.map(\.metadata.projectKey))
    }

    var unknownThreadIDs: Set<String> {
        Set(threads.lazy.filter { $0.lifecycle == .unknown }.map(\.id))
    }

    /// Unknown lifecycle is reserved too. Callers can therefore fail closed
    /// without mistaking an unreadable or malformed rollout for idle work.
    var reservedThreadIDs: Set<String> {
        Set(threads.lazy.filter { $0.lifecycle != .terminal }.map(\.id))
    }

    var reservedProjectKeys: Set<String> {
        Set(threads.lazy.filter { $0.lifecycle != .terminal }.map(\.metadata.projectKey))
    }
}

enum RolloutActivityError: Error, CustomStringConvertible {
    case databaseQueryFailed(String)
    case malformedDatabaseRows
    case unresolvedProjectIdentity

    var description: String {
        switch self {
        case let .databaseQueryFailed(message):
            return "无法只读查询 Codex 任务数据库：\(message)"
        case .malformedDatabaseRows:
            return "Codex 任务数据库返回了不完整的线程元数据。"
        case .unresolvedProjectIdentity:
            return "无法确认活动任务所属的本地工作树，已停止自动调度。"
        }
    }
}

protocol RolloutActivityProviding: Sendable {
    func snapshot(
        relevantThreadIDs: Set<String>,
        relevantProjectKeys: Set<String>,
        recentWindow: TimeInterval,
        now: Date
    ) throws -> RolloutActivitySnapshot
}

/// Reads Codex thread metadata from the state database and derives activity
/// exclusively from each rollout's lifecycle events. It deliberately does not
/// use App Server thread status, which is not authoritative across processes.
final class RolloutActivityProvider: RolloutActivityProviding, @unchecked Sendable {
    private enum LifecycleEventKind {
        case started
        case terminal
    }

    private struct LifecycleRecord {
        let kind: LifecycleEventKind
        let turnID: String
        let ordinal: UInt64
    }

    private struct LifecycleCursor {
        let lifecycle: RolloutLifecycleState
        let turnID: String?
        let ordinal: UInt64
        let isTrusted: Bool
    }

    private struct LifecycleScanResult {
        let lifecycle: RolloutLifecycleState
        let cursor: LifecycleCursor?
        let bytesRead: Int
    }

    private struct FileFingerprint: Equatable {
        let size: UInt64
        let modifiedAt: TimeInterval
    }

    private struct CacheEntry {
        let fingerprint: FileFingerprint
        let lifecycle: RolloutLifecycleState
        let cursor: LifecycleCursor?
        let endedWithNewline: Bool
    }

    private let databaseURL: URL
    private let sqliteExecutableURL: URL
    private let fileManager: FileManager
    private let lock = NSLock()
    private var cache: [String: CacheEntry] = [:]
    private var scanCount = 0
    private var bytesRead = 0

    init(
        databaseURL: URL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".codex/state_5.sqlite"),
        sqliteExecutableURL: URL = URL(fileURLWithPath: "/usr/bin/sqlite3"),
        fileManager: FileManager = .default
    ) {
        self.databaseURL = databaseURL
        self.sqliteExecutableURL = sqliteExecutableURL
        self.fileManager = fileManager
    }

    func snapshot(
        relevantThreadIDs: Set<String> = [],
        relevantProjectKeys: Set<String> = [],
        recentWindow: TimeInterval = 24 * 60 * 60,
        now: Date = Date()
    ) throws -> RolloutActivitySnapshot {
        let cutoff = now.addingTimeInterval(-max(0, recentWindow))
        let rows = try queryThreadMetadata().filter { metadata in
            let explicitlyRelevant = relevantThreadIDs.contains(metadata.id)
            return metadata.updatedAt >= cutoff
                || explicitlyRelevant
                || relevantProjectKeys.contains(metadata.projectKey)
        }
        let activities = rows.map { metadata in
            RolloutThreadActivity(
                metadata: metadata,
                lifecycle: lifecycle(atPath: metadata.rolloutPath)
            )
        }
        guard !activities.contains(where: {
            $0.lifecycle != .terminal && !$0.metadata.hasResolvedProjectIdentity
        }) else {
            // An unresolved active/unknown task may be an alias of any
            // otherwise-resolved worktree. Refuse the entire snapshot instead
            // of allowing two possibly-identical projects to occupy slots.
            throw RolloutActivityError.unresolvedProjectIdentity
        }
        return RolloutActivitySnapshot(threads: activities)
    }

    /// Internal diagnostics for deterministic cache tests; no rollout contents
    /// are retained or exposed.
    var cachedFileScanCount: Int {
        lock.withLock { scanCount }
    }

    var cachedFileBytesRead: Int {
        lock.withLock { bytesRead }
    }

    private func queryThreadMetadata() throws -> [RolloutThreadMetadata] {
        let process = Process()
        let output = Pipe()
        let errors = Pipe()
        process.executableURL = sqliteExecutableURL
        process.arguments = [
            "-readonly",
            "-json",
            databaseURL.standardizedFileURL.path,
            Self.threadMetadataQuery
        ]
        process.standardOutput = output
        process.standardError = errors

        do {
            try process.run()
        } catch {
            throw RolloutActivityError.databaseQueryFailed(error.localizedDescription)
        }

        // Drain stdout while sqlite is running so a large thread list cannot
        // fill the pipe and deadlock waitUntilExit().
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let message = String(
                data: errors.fileHandleForReading.readDataToEndOfFile(),
                encoding: .utf8
            )?.trimmingCharacters(in: .whitespacesAndNewlines)
            throw RolloutActivityError.databaseQueryFailed(message ?? "sqlite3 exit \(process.terminationStatus)")
        }
        return try Self.parseDatabaseRows(data)
    }

    private func lifecycle(atPath path: String) -> RolloutLifecycleState {
        guard var fingerprint = fingerprint(atPath: path) else {
            return .unknown
        }
        let cached = lock.withLock { cache[path] }
        if let cached, cached.fingerprint == fingerprint {
            return cached.lifecycle
        }

        let url = URL(fileURLWithPath: path)
        for _ in 0..<2 {
            let result: LifecycleScanResult
            if let cached,
               cached.endedWithNewline,
               fingerprint.size > cached.fingerprint.size {
                let appendedSize = fingerprint.size - cached.fingerprint.size
                if cached.cursor?.lifecycle == .active,
                   cached.cursor?.isTrusted == false {
                    // A newest start is safe to reserve immediately, but its
                    // older history was intentionally not scanned. Before a
                    // later append can release that reservation, re-prove the
                    // complete terminal chain from disk.
                    result = Self.scanRolloutCursorWithMetrics(at: url)
                } else if appendedSize >= UInt64(Self.maximumScanBytes) {
                    // A very large append cannot be advanced from the trusted
                    // cursor within the proof bound. A bounded reverse scan may
                    // still conservatively prove a newest active start; a
                    // terminal remains unknown unless its full lifecycle chain
                    // reaches the file boundary.
                    result = Self.scanRolloutCursorWithMetrics(at: url)
                } else {
                    result = Self.scanAppendedLifecycleCursorWithMetrics(
                        at: url,
                        fromOffset: cached.fingerprint.size,
                        initial: cached.cursor
                    )
                }
            } else {
                result = Self.scanRolloutCursorWithMetrics(at: url)
            }
            lock.withLock {
                scanCount += 1
                bytesRead += result.bytesRead
            }
            guard let fingerprintAfterScan = self.fingerprint(atPath: path) else {
                return .unknown
            }
            if fingerprintAfterScan == fingerprint {
                lock.withLock {
                    cache[path] = CacheEntry(
                        fingerprint: fingerprint,
                        lifecycle: result.lifecycle,
                        cursor: result.cursor,
                        endedWithNewline: Self.fileEndsWithNewline(at: url)
                    )
                }
                return result.lifecycle
            }
            fingerprint = fingerprintAfterScan
        }

        // A rollout that changes throughout both reads is live or otherwise
        // unstable. Preserve neither partial interpretation; reserve it as
        // unknown until a later stable snapshot.
        lock.withLock {
            cache[path] = CacheEntry(
                fingerprint: fingerprint,
                lifecycle: .unknown,
                cursor: nil,
                endedWithNewline: Self.fileEndsWithNewline(at: url)
            )
        }
        return .unknown
    }

    private func fingerprint(atPath path: String) -> FileFingerprint? {
        guard let attributes = try? fileManager.attributesOfItem(atPath: path),
              let type = attributes[.type] as? FileAttributeType,
              type == .typeRegular,
              let size = attributes[.size] as? NSNumber,
              let modifiedAt = attributes[.modificationDate] as? Date
        else {
            return nil
        }
        return FileFingerprint(size: size.uint64Value, modifiedAt: modifiedAt.timeIntervalSince1970)
    }

    static func scanRollout(at url: URL) -> RolloutLifecycleState {
        scanRolloutWithMetrics(at: url).lifecycle
    }

    static func scanRolloutWithMetrics(
        at url: URL,
        maximumBytes: Int = maximumScanBytes
    ) -> (lifecycle: RolloutLifecycleState, bytesRead: Int) {
        let result = scanRolloutCursorWithMetrics(at: url, maximumBytes: maximumBytes)
        return (result.lifecycle, result.bytesRead)
    }

    private static func scanRolloutCursorWithMetrics(
        at url: URL,
        maximumBytes: Int = maximumScanBytes
    ) -> LifecycleScanResult {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return LifecycleScanResult(lifecycle: .unknown, cursor: nil, bytesRead: 0)
        }
        defer { try? handle.close() }

        do {
            let fileSize = try handle.seekToEnd()
            guard fileSize > 0 else {
                return LifecycleScanResult(lifecycle: .unknown, cursor: nil, bytesRead: 0)
            }
            var upperBound = fileSize
            var totalBytesRead = 0
            var carriedLinePrefix = Data()
            var readingFileTail = true
            var lifecycleProof = ReverseLifecycleProof()

            while upperBound > 0 {
                let blockStart = upperBound > UInt64(scanBlockSize)
                    ? upperBound - UInt64(scanBlockSize)
                    : 0
                let requestedCount = Int(upperBound - blockStart)
                guard maximumBytes > 0,
                      totalBytesRead + requestedCount <= maximumBytes
                else {
                    return LifecycleScanResult(
                        lifecycle: .unknown,
                        cursor: nil,
                        bytesRead: totalBytesRead
                    )
                }
                try handle.seek(toOffset: blockStart)
                let block = try handle.read(upToCount: requestedCount) ?? Data()
                totalBytesRead += block.count
                guard block.count == requestedCount else {
                    return LifecycleScanResult(
                        lifecycle: .unknown,
                        cursor: nil,
                        bytesRead: totalBytesRead
                    )
                }

                var buffer = Data()
                buffer.reserveCapacity(block.count + carriedLinePrefix.count)
                buffer.append(block)
                buffer.append(carriedLinePrefix)
                var lineEnd = buffer.count

                // A single trailing newline terminates the final JSONL row; it
                // is not itself an empty record. Any additional blank or
                // malformed complete row remains a fail-closed error.
                if readingFileTail, lineEnd > 0, buffer[lineEnd - 1] == 0x0A {
                    lineEnd -= 1
                }

                while lineEnd > 0 {
                    if let newline = buffer[..<lineEnd].lastIndex(of: 0x0A) {
                        switch resolveReverseLifecycle(
                            inCompleteLine: buffer[(newline + 1)..<lineEnd],
                            proof: &lifecycleProof
                        ) {
                        case let .resolved(cursor):
                            return LifecycleScanResult(
                                lifecycle: cursor.lifecycle,
                                cursor: cursor,
                                bytesRead: totalBytesRead
                            )
                        case .invalid:
                            return LifecycleScanResult(
                                lifecycle: .unknown,
                                cursor: nil,
                                bytesRead: totalBytesRead
                            )
                        case .unresolved:
                            break
                        }
                        lineEnd = newline
                    } else if blockStart == 0 {
                        switch resolveReverseLifecycle(
                            inCompleteLine: buffer[..<lineEnd],
                            proof: &lifecycleProof
                        ) {
                        case let .resolved(cursor):
                            return LifecycleScanResult(
                                lifecycle: cursor.lifecycle,
                                cursor: cursor,
                                bytesRead: totalBytesRead
                            )
                        case .invalid:
                            return LifecycleScanResult(
                                lifecycle: .unknown,
                                cursor: nil,
                                bytesRead: totalBytesRead
                            )
                        case .unresolved:
                            lineEnd = 0
                        }
                    } else {
                        break
                    }
                }
                guard blockStart > 0 else { break }
                carriedLinePrefix = Data(buffer[..<lineEnd])
                guard carriedLinePrefix.count <= maximumJSONLRecordBytes else {
                    return LifecycleScanResult(
                        lifecycle: .unknown,
                        cursor: nil,
                        bytesRead: totalBytesRead
                    )
                }
                upperBound = blockStart
                readingFileTail = false
            }
            if let cursor = lifecycleProof.completedCursor {
                return LifecycleScanResult(
                    lifecycle: cursor.lifecycle,
                    cursor: cursor,
                    bytesRead: totalBytesRead
                )
            }
            return LifecycleScanResult(
                lifecycle: .unknown,
                cursor: nil,
                bytesRead: totalBytesRead
            )
        } catch {
            return LifecycleScanResult(lifecycle: .unknown, cursor: nil, bytesRead: 0)
        }
    }

    private static func scanAppendedLifecycleCursorWithMetrics(
        at url: URL,
        fromOffset: UInt64,
        initial: LifecycleCursor?,
        maximumBytes: Int = maximumScanBytes
    ) -> LifecycleScanResult {
        guard fromOffset > 0,
              let handle = try? FileHandle(forReadingFrom: url)
        else {
            return LifecycleScanResult(lifecycle: .unknown, cursor: nil, bytesRead: 0)
        }
        defer { try? handle.close() }

        do {
            try handle.seek(toOffset: fromOffset - 1)
            guard try handle.read(upToCount: 1) == Data([0x0A]) else {
                return LifecycleScanResult(lifecycle: .unknown, cursor: nil, bytesRead: 1)
            }
            let fileSize = try handle.seekToEnd()
            guard fileSize >= fromOffset else {
                return LifecycleScanResult(lifecycle: .unknown, cursor: nil, bytesRead: 1)
            }
            let appendedSize = fileSize - fromOffset
            guard maximumBytes > 0,
                  appendedSize < UInt64(maximumBytes)
            else {
                return LifecycleScanResult(lifecycle: .unknown, cursor: nil, bytesRead: 1)
            }
            try handle.seek(toOffset: fromOffset)
            let data = try handle.read(upToCount: Int(appendedSize)) ?? Data()
            guard data.count == Int(appendedSize) else {
                return LifecycleScanResult(
                    lifecycle: .unknown,
                    cursor: nil,
                    bytesRead: data.count + 1
                )
            }
            guard !data.isEmpty else {
                return LifecycleScanResult(
                    lifecycle: initial?.lifecycle ?? .unknown,
                    cursor: initial,
                    bytesRead: 1
                )
            }

            let endsWithNewline = data.last == 0x0A
            let lines = data.split(separator: 0x0A, omittingEmptySubsequences: false)
            var cursor = initial
            for (index, line) in lines.enumerated() {
                if line.isEmpty, index == lines.count - 1, endsWithNewline { continue }
                switch self.lifecycle(inCompleteLine: line) {
                case let .valid(record):
                    guard let nextCursor = advanceLifecycle(cursor, with: record) else {
                        return LifecycleScanResult(
                            lifecycle: .unknown,
                            cursor: nil,
                            bytesRead: data.count + 1
                        )
                    }
                    cursor = nextCursor
                case .none: continue
                case .invalid:
                    return LifecycleScanResult(
                        lifecycle: .unknown,
                        cursor: nil,
                        bytesRead: data.count + 1
                    )
                }
            }
            return LifecycleScanResult(
                lifecycle: cursor?.lifecycle ?? .unknown,
                cursor: cursor,
                bytesRead: data.count + 1
            )
        } catch {
            return LifecycleScanResult(lifecycle: .unknown, cursor: nil, bytesRead: 0)
        }
    }

    private static func fileEndsWithNewline(at url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        do {
            let size = try handle.seekToEnd()
            guard size > 0 else { return false }
            try handle.seek(toOffset: size - 1)
            return try handle.read(upToCount: 1) == Data([0x0A])
        } catch {
            return false
        }
    }

    private enum LifecycleCandidate {
        case valid(LifecycleRecord)
        case invalid
        case none
    }

    private enum ReverseLifecycleResolution {
        case resolved(LifecycleCursor)
        case invalid
        case unresolved
    }

    private struct ReverseLifecycleProof {
        enum Expectation {
            case newest
            case started(turnID: String)
            case boundary
        }

        var expectation = Expectation.newest
        var finalCursor: LifecycleCursor?
        var newerOrdinal: UInt64?

        var completedCursor: LifecycleCursor? {
            guard case .boundary = expectation else { return nil }
            return finalCursor
        }
    }

    private static func resolveReverseLifecycle(
        inCompleteLine line: Data.SubSequence,
        proof: inout ReverseLifecycleProof
    ) -> ReverseLifecycleResolution {
        switch lifecycle(inCompleteLine: line) {
        case .none:
            return .unresolved
        case .invalid:
            return .invalid
        case let .valid(record):
            if let newerOrdinal = proof.newerOrdinal,
               record.ordinal >= newerOrdinal {
                return .invalid
            }
            proof.newerOrdinal = record.ordinal
            switch proof.expectation {
            case .newest:
                switch record.kind {
                case .started:
                    return .resolved(
                        LifecycleCursor(
                            lifecycle: .active,
                            turnID: record.turnID,
                            ordinal: record.ordinal,
                            isTrusted: false
                        )
                    )
                case .terminal:
                    proof.finalCursor = LifecycleCursor(
                        lifecycle: .terminal,
                        turnID: nil,
                        ordinal: record.ordinal,
                        isTrusted: true
                    )
                    proof.expectation = .started(turnID: record.turnID)
                }
                return .unresolved
            case let .started(turnID):
                guard record.kind == .started,
                      record.turnID == turnID
                else {
                    return .invalid
                }
                proof.expectation = .boundary
                return .unresolved
            case .boundary:
                guard record.kind == .terminal else { return .invalid }
                proof.expectation = .started(turnID: record.turnID)
                return .unresolved
            }
        }
    }

    private static func advanceLifecycle(
        _ cursor: LifecycleCursor?,
        with record: LifecycleRecord
    ) -> LifecycleCursor? {
        if let cursor, record.ordinal <= cursor.ordinal {
            return nil
        }
        switch record.kind {
        case .started:
            guard cursor?.lifecycle != .active else { return nil }
            return LifecycleCursor(
                lifecycle: .active,
                turnID: record.turnID,
                ordinal: record.ordinal,
                isTrusted: cursor?.lifecycle == .terminal && cursor?.isTrusted == true
            )
        case .terminal:
            guard let cursor,
                  cursor.isTrusted,
                  cursor.lifecycle == .active,
                  cursor.turnID == record.turnID
            else {
                return nil
            }
            return LifecycleCursor(
                lifecycle: .terminal,
                turnID: nil,
                ordinal: record.ordinal,
                isTrusted: true
            )
        }
    }

    private static func lifecycle(inCompleteLine line: Data.SubSequence) -> LifecycleCandidate {
        guard !line.isEmpty else { return .invalid }

        // Every complete row must be valid JSON before an older terminal event
        // can be trusted. Merely seeing outer braces is insufficient because a
        // malformed newer row may represent a partially written lifecycle
        // transition and must fail closed.
        guard let object = try? JSONSerialization.jsonObject(with: Data(line)),
              let event = object as? [String: Any]
        else {
            return .invalid
        }
        guard event["type"] as? String == "event_msg",
              let payload = event["payload"] as? [String: Any],
              let rawType = payload["type"] as? String,
              let kind = lifecycleKindByEventType[rawType]
        else {
            return .none
        }
        guard let turnID = nonemptyString(payload["turn_id"]),
              let ordinal = validOrdinal(event["ordinal"])
        else {
            return .invalid
        }
        return .valid(
            LifecycleRecord(kind: kind, turnID: turnID, ordinal: ordinal)
        )
    }

    private static func validOrdinal(_ value: Any?) -> UInt64? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID()
        else {
            return nil
        }
        let value = number.doubleValue
        guard value.isFinite,
              value >= 0,
              value.rounded(.towardZero) == value,
              value <= Double(Int64.max)
        else {
            return nil
        }
        let ordinal = number.uint64Value
        guard Double(ordinal) == value else { return nil }
        return ordinal
    }

    static func parseDatabaseRows(_ data: Data) throws -> [RolloutThreadMetadata] {
        guard let rows = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            throw RolloutActivityError.malformedDatabaseRows
        }
        return try rows.map { row in
            guard let id = nonemptyString(row["id"]),
                  let rolloutPath = nonemptyString(row["rollout_path"]),
                  let cwd = nonemptyString(row["cwd"]),
                  let source = nonemptyString(row["source"]),
                  let updatedAtMilliseconds = number(row["updated_at_ms"])
            else {
                throw RolloutActivityError.malformedDatabaseRows
            }
            return RolloutThreadMetadata(
                id: id,
                rolloutPath: rolloutPath,
                cwd: cwd,
                projectID: nullableString(row["project_id"]),
                source: source,
                threadSource: nullableString(row["thread_source"]),
                agentRole: nullableString(row["agent_role"]),
                updatedAt: Date(timeIntervalSince1970: updatedAtMilliseconds / 1_000),
                name: nullableString(row["name"]),
                archived: (number(row["archived"]) ?? 0) != 0
            )
        }
    }

    private static func nonemptyString(_ value: Any?) -> String? {
        guard let value = value as? String, !value.isEmpty else { return nil }
        return value
    }

    private static func nullableString(_ value: Any?) -> String? {
        guard !(value is NSNull) else { return nil }
        return value as? String
    }

    private static func number(_ value: Any?) -> TimeInterval? {
        if let value = value as? NSNumber { return value.doubleValue }
        if let value = value as? Double { return value }
        if let value = value as? Int { return Double(value) }
        return nil
    }

    private static let threadMetadataQuery = """
        SELECT
            id,
            rollout_path,
            cwd,
            project_id,
            source,
            thread_source,
            agent_role,
            COALESCE(updated_at_ms, updated_at * 1000) AS updated_at_ms,
            name,
            archived
        FROM threads
        ORDER BY updated_at_ms DESC;
        """

    static let scanBlockSize = 64 * 1_024
    static let maximumScanBytes = 128 * 1_024 * 1_024
    static let maximumJSONLRecordBytes = 4 * 1_024 * 1_024

    private static let lifecycleKindByEventType: [String: LifecycleEventKind] = [
        "task_started": .started,
        "task_complete": .terminal,
        "turn_aborted": .terminal
    ]
}

private extension NSLock {
    func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock()
        defer { unlock() }
        return try body()
    }
}
