import Foundation

struct GovernedAppliedSettings: Codable, Equatable {
    let model: String?
    let effort: String?
    let serviceTier: String?

    func matches(_ expected: RequestedThreadSettings) -> Bool {
        let isFast = serviceTier == "priority" || serviceTier == "fast"
        return model == expected.model
            && (expected.effort == nil || effort == expected.effort)
            && isFast == expected.fast
    }
}

struct GovernedTurnEvidenceBaseline: Codable, Equatable {
    let rolloutPath: String
    let byteOffset: UInt64
    let latestOrdinal: Int
    let fileNumber: UInt64
    let deviceNumber: UInt64
    let inheritedSettings: GovernedAppliedSettings?
}

enum GovernedTurnVerification: Equatable {
    case pending
    case verified
    case aborted
    case invalid(String)
}

protocol GovernedTurnEvidenceReading: Sendable {
    func captureBaseline(threadID: String) throws -> GovernedTurnEvidenceBaseline
    /// Final synchronous check performed while the governor's action lease is
    /// locked and immediately before `Process.run()`. Any appended rollout
    /// byte means another actor may have started or changed the task, so the
    /// prepared queue action must fail closed.
    func isBaselineUnchanged(
        threadID: String,
        baseline: GovernedTurnEvidenceBaseline
    ) throws -> Bool
    func verifyCompletedTurn(
        threadID: String,
        runID: String,
        baseline: GovernedTurnEvidenceBaseline,
        expected: RequestedThreadSettings
    ) throws -> GovernedTurnVerification
}

final class GovernedTurnEvidenceReader: GovernedTurnEvidenceReading, @unchecked Sendable {
    private struct Fingerprint: Equatable {
        let size: UInt64
        let modifiedAt: TimeInterval
        let fileNumber: UInt64
        let deviceNumber: UInt64
    }

    private struct BaselineCacheEntry {
        let fingerprint: Fingerprint
        let latestOrdinal: Int
        let inheritedSettings: GovernedAppliedSettings?
    }

    private enum EventKind: Equatable {
        case settings(GovernedAppliedSettings)
        case started(turnID: String)
        case marker(runID: String)
        case completed(turnID: String)
        case aborted(turnID: String)
    }

    private struct Event: Equatable {
        let ordinal: Int
        let kind: EventKind
    }

    private enum EvidenceScanError: LocalizedError {
        case invalid(String)

        var errorDescription: String? {
            switch self {
            case let .invalid(detail): return detail
            }
        }
    }

    private enum OversizedRecordClassification {
        case relevant
        case irrelevant
        case unknown
    }

    private let databaseURL: URL
    private let readChunkBytes = 64 * 1_024
    private let maximumRelevantRecordBytes = 16 * 1_024 * 1_024
    private let cacheLock = NSLock()
    private var baselineCache: [String: BaselineCacheEntry] = [:]

    init(databaseURL: URL? = nil) {
        self.databaseURL = databaseURL
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".codex/state_5.sqlite")
    }

    func captureBaseline(threadID: String) throws -> GovernedTurnEvidenceBaseline {
        let rolloutURL = try rolloutURL(for: threadID)
            .resolvingSymlinksInPath().standardizedFileURL
        for _ in 0..<3 {
            guard let before = fingerprint(for: rolloutURL) else { break }
            let cached = cacheLock.withLock { baselineCache[rolloutURL.path] }
            let canExtendCache = cached.map {
                $0.fingerprint.fileNumber == before.fileNumber
                    && $0.fingerprint.deviceNumber == before.deviceNumber
                    && $0.fingerprint.size <= before.size
                    && ($0.fingerprint.size < before.size || $0.fingerprint == before)
            } == true
            var latestOrdinal = canExtendCache ? cached?.latestOrdinal ?? 0 : 0
            var inheritedSettings = canExtendCache ? cached?.inheritedSettings : nil
            let scanOffset = canExtendCache ? cached?.fingerprint.size ?? 0 : 0
            let complete = try scanLines(
                in: rolloutURL,
                offset: scanOffset,
                endOffset: before.size,
                requireBoundaryNewline: scanOffset > 0
            ) { line in
                guard let event = try Self.parseRelevantEvent(line) else { return }
                guard event.ordinal > latestOrdinal else {
                    throw EvidenceScanError.invalid("reordered governed-turn ordinal before baseline")
                }
                latestOrdinal = event.ordinal
                if case let .settings(settings) = event.kind {
                    inheritedSettings = settings
                }
            }
            guard complete else {
                throw ThreadSettingsControllerError.currentSettingsUnavailable
            }
            guard fingerprint(for: rolloutURL) == before else { continue }
            cacheLock.withLock {
                baselineCache[rolloutURL.path] = BaselineCacheEntry(
                    fingerprint: before,
                    latestOrdinal: latestOrdinal,
                    inheritedSettings: inheritedSettings
                )
            }
            return GovernedTurnEvidenceBaseline(
                rolloutPath: rolloutURL.path,
                byteOffset: before.size,
                latestOrdinal: latestOrdinal,
                fileNumber: before.fileNumber,
                deviceNumber: before.deviceNumber,
                inheritedSettings: inheritedSettings
            )
        }
        throw ThreadSettingsControllerError.currentSettingsUnavailable
    }

    func isBaselineUnchanged(
        threadID: String,
        baseline: GovernedTurnEvidenceBaseline
    ) throws -> Bool {
        let currentURL = try rolloutURL(for: threadID)
            .resolvingSymlinksInPath().standardizedFileURL
        guard currentURL.path == baseline.rolloutPath,
              let current = fingerprint(for: currentURL)
        else {
            return false
        }
        return current.fileNumber == baseline.fileNumber
            && current.deviceNumber == baseline.deviceNumber
            && current.size == baseline.byteOffset
    }

    func verifyCompletedTurn(
        threadID: String,
        runID: String,
        baseline: GovernedTurnEvidenceBaseline,
        expected: RequestedThreadSettings
    ) throws -> GovernedTurnVerification {
        let currentURL = try rolloutURL(for: threadID)
            .resolvingSymlinksInPath().standardizedFileURL
        guard currentURL.path == baseline.rolloutPath else {
            return .invalid("rollout path changed")
        }
        for _ in 0..<3 {
            guard let before = fingerprint(for: currentURL),
                  before.fileNumber == baseline.fileNumber,
                  before.deviceNumber == baseline.deviceNumber,
                  before.size >= baseline.byteOffset
            else {
                return .invalid("rollout was replaced or truncated")
            }
            var events: [Event] = []
            do {
                let complete = try scanLines(
                    in: currentURL,
                    offset: baseline.byteOffset,
                    endOffset: before.size,
                    requireBoundaryNewline: baseline.byteOffset > 0
                ) { line in
                    if let event = try Self.parseRelevantEvent(line) {
                        events.append(event)
                    }
                }
                guard fingerprint(for: currentURL) == before else { continue }
                guard complete else { return .pending }
            } catch let error as EvidenceScanError {
                return .invalid(error.localizedDescription)
            }
            let verification = Self.verifyEvents(
                events,
                afterOrdinal: baseline.latestOrdinal,
                inheritedSettings: baseline.inheritedSettings,
                runID: runID,
                expected: expected
            )
            if verification == .verified || verification == .aborted {
                var latestOrdinal = baseline.latestOrdinal
                var inheritedSettings = baseline.inheritedSettings
                for event in events {
                    latestOrdinal = max(latestOrdinal, event.ordinal)
                    if case let .settings(settings) = event.kind {
                        inheritedSettings = settings
                    }
                }
                cacheLock.withLock {
                    baselineCache[currentURL.path] = BaselineCacheEntry(
                        fingerprint: before,
                        latestOrdinal: latestOrdinal,
                        inheritedSettings: inheritedSettings
                    )
                }
            }
            return verification
        }
        return .pending
    }

    static func verifyAppendedDataForTesting(
        _ data: Data,
        afterOrdinal: Int,
        inheritedSettings: GovernedAppliedSettings? = nil,
        runID: String,
        expected: RequestedThreadSettings
    ) -> GovernedTurnVerification {
        guard data.isEmpty || data.last == 0x0A else { return .pending }
        var events: [Event] = []
        for line in data.split(separator: 0x0A) {
            do {
                if let event = try parseRelevantEvent(Data(line)) {
                    events.append(event)
                }
            } catch let error as EvidenceScanError {
                return .invalid(error.localizedDescription)
            } catch {
                return .invalid("malformed governed-turn evidence")
            }
        }
        return verifyEvents(
            events,
            afterOrdinal: afterOrdinal,
            inheritedSettings: inheritedSettings,
            runID: runID,
            expected: expected
        )
    }

    private static func verifyEvents(
        _ events: [Event],
        afterOrdinal: Int,
        inheritedSettings: GovernedAppliedSettings?,
        runID: String,
        expected: RequestedThreadSettings
    ) -> GovernedTurnVerification {
        var lastOrdinal = afterOrdinal
        for event in events {
            guard event.ordinal > lastOrdinal else {
                return .invalid("missing or reordered governed-turn ordinal")
            }
            lastOrdinal = event.ordinal
        }

        let markers = events.filter {
            if case let .marker(candidateRunID) = $0.kind { return candidateRunID == runID }
            return false
        }
        guard markers.count <= 1 else {
            return .invalid("duplicate governed run marker")
        }
        guard let marker = markers.first else {
            // A same-settings manual turn after the baseline is not evidence
            // for this run. Keep the run pending/quarantined until its unique
            // prompt marker appears.
            return .pending
        }

        let settingsEvents = events.filter {
            if case .settings = $0.kind { return true }
            return false
        }
        let starts = events.filter {
            if case .started = $0.kind { return true }
            return false
        }
        let terminals = events.filter {
            switch $0.kind {
            case .completed, .aborted: return true
            default: return false
            }
        }
        guard let start = starts.last(where: { $0.ordinal < marker.ordinal }) else {
            return .invalid("governed marker without preceding start")
        }
        guard !terminals.contains(where: {
            $0.ordinal > start.ordinal && $0.ordinal < marker.ordinal
        }) else {
            return .invalid("governed marker follows a terminated turn")
        }

        let effectiveSettings: GovernedAppliedSettings?
        if let latestSettings = settingsEvents.last(where: { $0.ordinal < start.ordinal }),
           case let .settings(settings) = latestSettings.kind {
            effectiveSettings = settings
        } else {
            // The Desktop controller intentionally performs no click when the
            // composer already matches. Consecutive turns then inherit the
            // latest applied settings captured before the AX check.
            effectiveSettings = inheritedSettings
        }
        guard effectiveSettings?.matches(expected) == true else {
            return .invalid("governed turn settings mismatch")
        }
        let startedTurnID: String
        if case let .started(turnID) = start.kind {
            startedTurnID = turnID
        } else {
            return .invalid("missing governed start")
        }
        let phaseTerminals = terminals.filter { $0.ordinal > marker.ordinal }
        guard let terminal = phaseTerminals.first else { return .pending }
        guard !starts.contains(where: {
            $0.ordinal > start.ordinal && $0.ordinal < terminal.ordinal
        }) else {
            return .invalid("another turn started inside governed marker phase")
        }
        guard !settingsEvents.contains(where: {
            $0.ordinal > start.ordinal && $0.ordinal < terminal.ordinal
        }) else {
            return .invalid("settings changed after the governed start")
        }
        switch terminal.kind {
        case let .completed(turnID):
            guard terminal.ordinal > start.ordinal, turnID == startedTurnID else {
                return .invalid("completed turn does not match governed start")
            }
            return .verified
        case let .aborted(turnID):
            guard terminal.ordinal > start.ordinal, turnID == startedTurnID else {
                return .invalid("aborted turn does not match governed start")
            }
            return .aborted
        default:
            return .invalid("invalid governed terminal")
        }
    }

    private static func parseRelevantEvent(_ line: Data) throws -> Event? {
        guard mightContainRelevantEvent(line) else { return nil }
        guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else {
            throw EvidenceScanError.invalid("malformed relevant governed-turn record")
        }
        guard
              let recordType = object["type"] as? String,
              let payload = object["payload"] as? [String: Any]
        else {
            throw EvidenceScanError.invalid("incomplete relevant governed-turn record")
        }
        if recordType == "response_item",
           payload["type"] as? String == "message",
           payload["role"] as? String == "user",
           let content = payload["content"] as? [[String: Any]]
        {
            let runIDs = content.compactMap { item -> String? in
                guard item["type"] as? String == "input_text",
                      let text = item["text"] as? String
                else { return nil }
                return governedRunID(in: text)
            }
            guard runIDs.count <= 1 else {
                throw EvidenceScanError.invalid("duplicate governed run marker in user message")
            }
            guard let runID = runIDs.first else { return nil }
            guard let ordinal = (object["ordinal"] as? NSNumber)?.intValue else {
                throw EvidenceScanError.invalid("missing governed marker ordinal")
            }
            return Event(ordinal: ordinal, kind: .marker(runID: runID))
        }

        guard recordType == "event_msg",
              let type = payload["type"] as? String,
              relevantEventTypes.contains(type)
        else { return nil }
        guard let ordinal = (object["ordinal"] as? NSNumber)?.intValue else {
            throw EvidenceScanError.invalid("missing governed-turn ordinal")
        }

        switch type {
        case "thread_settings_applied":
            guard let settings = payload["thread_settings"] as? [String: Any] else {
                throw EvidenceScanError.invalid("missing governed-turn settings")
            }
            return Event(
                ordinal: ordinal,
                kind: .settings(GovernedAppliedSettings(
                    model: settings["model"] as? String,
                    effort: settings["reasoning_effort"] as? String,
                    serviceTier: settings["service_tier"] as? String ?? "default"
                ))
            )
        case "task_started":
            guard let turnID = payload["turn_id"] as? String, !turnID.isEmpty else {
                throw EvidenceScanError.invalid("missing governed turn id")
            }
            return Event(ordinal: ordinal, kind: .started(turnID: turnID))
        case "task_complete":
            guard let turnID = payload["turn_id"] as? String, !turnID.isEmpty else {
                throw EvidenceScanError.invalid("missing completed turn id")
            }
            return Event(ordinal: ordinal, kind: .completed(turnID: turnID))
        case "turn_aborted":
            guard let turnID = payload["turn_id"] as? String, !turnID.isEmpty else {
                throw EvidenceScanError.invalid("missing aborted turn id")
            }
            return Event(ordinal: ordinal, kind: .aborted(turnID: turnID))
        default:
            return nil
        }
    }

    private static func governedRunID(in text: String) -> String? {
        guard let prefixRange = text.range(of: governedRunMarkerPrefix) else { return nil }
        let suffix = text[prefixRange.upperBound...]
        guard let lineEnd = suffix.firstIndex(where: { $0 == "\n" || $0 == "\r" }) else {
            return validatedRunID(String(suffix))
        }
        return validatedRunID(String(suffix[..<lineEnd]))
    }

    private static func validatedRunID(_ raw: String) -> String? {
        let value = raw.trimmingCharacters(in: .whitespaces)
        guard value.range(of: #"^[0-9a-fA-F-]{36}$"#, options: .regularExpression) != nil else {
            return nil
        }
        return value.lowercased()
    }

    private func rolloutURL(for threadID: String) throws -> URL {
        guard threadID.range(of: #"^[0-9a-fA-F-]{36}$"#, options: .regularExpression) != nil,
              FileManager.default.fileExists(atPath: databaseURL.path)
        else { throw ThreadSettingsControllerError.currentSettingsUnavailable }
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        process.arguments = [
            "-readonly", "-noheader", databaseURL.path,
            "SELECT rollout_path FROM threads WHERE id='\(threadID)' LIMIT 1;"
        ]
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                throw ThreadSettingsControllerError.currentSettingsUnavailable
            }
            let path = (String(data: data, encoding: .utf8) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !path.isEmpty else { throw ThreadSettingsControllerError.currentSettingsUnavailable }
            return URL(fileURLWithPath: path)
        } catch let error as ThreadSettingsControllerError {
            throw error
        } catch {
            throw ThreadSettingsControllerError.currentSettingsUnavailable
        }
    }

    /// Streams a stable file range with bounded memory. Oversized unrelated
    /// JSONL records (for example tool output) are skipped; lifecycle records
    /// remain subject to an explicit per-record safety limit.
    private func scanLines(
        in url: URL,
        offset: UInt64,
        endOffset: UInt64,
        requireBoundaryNewline: Bool,
        onLine: (Data) throws -> Void
    ) throws -> Bool {
        guard endOffset >= offset else {
            throw EvidenceScanError.invalid("invalid governed-turn evidence range")
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        if requireBoundaryNewline {
            try handle.seek(toOffset: offset - 1)
            guard try handle.read(upToCount: 1) == Data([0x0A]) else {
                throw EvidenceScanError.invalid("governed-turn baseline is not on a record boundary")
            }
        }
        try handle.seek(toOffset: offset)

        var remaining = endOffset - offset
        var buffer = Data()
        var discardingOversizedRecord = false
        while remaining > 0 {
            let count = Int(min(UInt64(readChunkBytes), remaining))
            guard let chunk = try handle.read(upToCount: count), chunk.count == count else {
                throw EvidenceScanError.invalid("short governed-turn evidence read")
            }
            remaining -= UInt64(chunk.count)

            if discardingOversizedRecord {
                guard let newline = chunk.firstIndex(of: 0x0A) else { continue }
                discardingOversizedRecord = false
                buffer.append(chunk[chunk.index(after: newline)...])
            } else {
                buffer.append(chunk)
            }

            while let newline = buffer.firstIndex(of: 0x0A) {
                let line = Data(buffer[..<newline])
                buffer.removeSubrange(...newline)
                if !line.isEmpty { try onLine(line) }
            }

            if buffer.count > maximumRelevantRecordBytes {
                switch Self.classifyOversizedRecordPrefix(buffer) {
                case .relevant:
                    throw EvidenceScanError.invalid("governed-turn lifecycle record exceeds 16 MiB")
                case .unknown:
                    throw EvidenceScanError.invalid("oversized rollout record cannot be classified safely")
                case .irrelevant:
                    break
                }
                buffer.removeAll(keepingCapacity: false)
                discardingOversizedRecord = true
            }
        }
        return !discardingOversizedRecord && buffer.isEmpty
    }

    private func fingerprint(for url: URL) -> Fingerprint? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let type = attributes[.type] as? FileAttributeType,
              type == .typeRegular,
              let size = (attributes[.size] as? NSNumber)?.uint64Value,
              let modifiedAt = attributes[.modificationDate] as? Date
        else { return nil }
        return Fingerprint(
            size: size,
            modifiedAt: modifiedAt.timeIntervalSince1970,
            fileNumber: (attributes[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0,
            deviceNumber: (attributes[.systemNumber] as? NSNumber)?.uint64Value ?? 0
        )
    }

    private static func mightContainRelevantEvent(_ data: Data) -> Bool {
        relevantEventNeedles.contains { data.range(of: $0) != nil }
    }

    /// Semantically inspects only the JSON prefix already held by the bounded
    /// scanner. Words inside a large prompt/tool payload cannot masquerade as
    /// top-level `event_msg.payload.type`; an unclassifiable key order fails
    /// closed rather than being skipped.
    private static func classifyOversizedRecordPrefix(_ data: Data) -> OversizedRecordClassification {
        var objectDepth = 0
        var expectingKey: [Int: Bool] = [:]
        var currentKey: [Int: String] = [:]
        var payloadDepth: Int?
        var topLevelType: String?
        var payloadType: String?
        var index = data.startIndex

        func classificationIfKnown() -> OversizedRecordClassification? {
            guard let topLevelType else { return nil }
            guard topLevelType == "event_msg" else { return .irrelevant }
            guard let payloadType else { return nil }
            return relevantEventTypes.contains(payloadType) ? .relevant : .irrelevant
        }

        while index < data.endIndex {
            let byte = data[index]
            switch byte {
            case 0x7B: // {
                let parentDepth = objectDepth
                let parentKey = currentKey[parentDepth]
                objectDepth += 1
                expectingKey[objectDepth] = true
                if parentDepth == 1, parentKey == "payload" {
                    payloadDepth = objectDepth
                }
                currentKey[parentDepth] = nil
                index = data.index(after: index)
            case 0x7D: // }
                expectingKey[objectDepth] = nil
                currentKey[objectDepth] = nil
                if payloadDepth == objectDepth { payloadDepth = nil }
                objectDepth = max(0, objectDepth - 1)
                index = data.index(after: index)
            case 0x2C: // ,
                expectingKey[objectDepth] = true
                currentKey[objectDepth] = nil
                index = data.index(after: index)
            case 0x22: // "
                var cursor = data.index(after: index)
                var token = Data()
                var escaped = false
                var tokenIsSimple = true
                while cursor < data.endIndex {
                    let value = data[cursor]
                    if escaped {
                        tokenIsSimple = false
                        escaped = false
                    } else if value == 0x5C {
                        escaped = true
                    } else if value == 0x22 {
                        break
                    } else if token.count < 256 {
                        token.append(value)
                    }
                    cursor = data.index(after: cursor)
                }
                guard cursor < data.endIndex else { return .unknown }
                let string = tokenIsSimple ? String(data: token, encoding: .utf8) : nil
                if expectingKey[objectDepth] == true {
                    currentKey[objectDepth] = string
                    expectingKey[objectDepth] = false
                } else if let key = currentKey[objectDepth] {
                    if objectDepth == 1, key == "type" { topLevelType = string }
                    if objectDepth == payloadDepth, key == "type" { payloadType = string }
                    currentKey[objectDepth] = nil
                    if let classification = classificationIfKnown() { return classification }
                }
                index = data.index(after: cursor)
            default:
                index = data.index(after: index)
            }
        }
        return classificationIfKnown() ?? .unknown
    }

    private static let relevantEventTypes = Set([
        "thread_settings_applied", "task_started", "task_complete", "turn_aborted"
    ])

    static let governedRunMarkerPrefix = "CODEXUSAGEBAR_GOVERNED_RUN_ID="

    private static let relevantEventNeedles = relevantEventTypes.map { Data($0.utf8) }
        + [Data(governedRunMarkerPrefix.utf8)]
}

private extension NSLock {
    func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock()
        defer { unlock() }
        return try body()
    }
}
