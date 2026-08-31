import Foundation

enum ControllerCalibrationCLI {
    static func exitCodeIfRequested(arguments: [String]) -> Int32? {
        if arguments.contains("--controller-usagebar-instance-count") {
            print(CodexDesktopResolver.otherUsageBarApplicationCount())
            return 0
        }

        if arguments.contains("--controller-stop-usagebar-instances") {
            guard CodexDesktopResolver.terminateOtherUsageBarApplications() else {
                fputs("unable to terminate every running CodexUsageBar instance\n", stderr)
                return 1
            }
            print("USAGEBAR_INSTANCES_STOPPED")
            return 0
        }

        if arguments.contains("--controller-desktop-token") {
            guard let identity = CodexDesktopResolver.runningIdentity() else {
                fputs("exactly one supported ChatGPT/Codex Desktop process must be running\n", stderr)
                return 1
            }
            print(identity.calibrationToken)
            return 0
        }

        if arguments.contains("--controller-desktop-session-token") {
            guard let identity = CodexDesktopResolver.runningIdentity() else {
                fputs("exactly one supported ChatGPT/Codex Desktop process must be running\n", stderr)
                return 1
            }
            print(identity.calibrationSessionToken)
            return 0
        }

        if arguments.contains("--controller-calibration-token") {
            guard let token = ControllerCalibrationIdentity.currentToken() else {
                fputs("unable to resolve the controller and Desktop calibration identity\n", stderr)
                return 1
            }
            print(token)
            return 0
        }

        if arguments.contains("--controller-account-fingerprint") {
            let completion = DispatchSemaphore(value: 0)
            let result = AccountFingerprintResultBox()
            let client = CodexAppServerClient()
            Task.detached {
                defer {
                    client.shutdown()
                    completion.signal()
                }
                do {
                    let response = try await client.request(
                        method: "account/read",
                        params: ["refreshToken": false]
                    )
                    guard let fingerprint = AccountIdentity.fingerprint(fromAccountRead: response) else {
                        throw UsageProviderError.unsupportedAccount
                    }
                    result.set(.success(fingerprint))
                } catch {
                    result.set(.failure(error))
                }
            }
            guard completion.wait(timeout: .now() + 20) == .success else {
                client.shutdown()
                fputs("account fingerprint request timed out\n", stderr)
                return 1
            }
            switch result.value {
            case let .success(fingerprint):
                print(fingerprint)
                return 0
            case let .failure(error):
                fputs("unable to bind calibration account: \(error.localizedDescription)\n", stderr)
                return 1
            case .none:
                fputs("account fingerprint request completed without a result\n", stderr)
                return 1
            }
        }

        if arguments.contains("--controller-calibration-probe") {
            guard let threadID = value(after: "--thread", in: arguments), isValidThreadID(threadID) else {
                fputs("invalid controller calibration probe arguments\n", stderr)
                return 2
            }
            do {
                let evidence = try calibrationEvidence(threadID: threadID)
                if let baselineText = value(after: "--after-ordinal", in: arguments),
                   let baseline = Int(baselineText), baseline >= 0 {
                    let phase = evidence.phaseEvidence(after: baseline)
                    print([
                        "CALIBRATION_PHASE",
                        phase.status.rawValue,
                        String(evidence.latestOrdinal),
                        phase.startedTurnID,
                        phase.terminalTurnID,
                        phase.model,
                        phase.effort,
                        phase.serviceTier
                    ].joined(separator: "|"))
                } else {
                    print([
                        "CALIBRATION_PROBE",
                        evidence.lifecycle,
                        String(evidence.taskCompleteCount),
                        String(evidence.settingsCount),
                        evidence.model,
                        evidence.effort,
                        evidence.serviceTier,
                        String(evidence.latestOrdinal)
                    ].joined(separator: "|"))
                }
                return 0
            } catch {
                fputs("controller calibration probe failed: \(error.localizedDescription)\n", stderr)
                return 1
            }
        }

        guard arguments.contains("--controller-calibrate") else { return nil }

        guard let threadID = value(after: "--thread", in: arguments),
              isValidThreadID(threadID),
              let phase = value(after: "--phase", in: arguments),
              let expectedDesktopSession = value(after: "--expected-desktop-session", in: arguments),
              let expectedControllerToken = value(after: "--expected-controller-token", in: arguments),
              let expectedAccountFingerprint = value(after: "--expected-account-fingerprint", in: arguments),
              CodexDesktopResolver.runningIdentity()?.calibrationSessionToken == expectedDesktopSession,
              let expectedExecutable = CodexExecutableResolver.currentIdentity(useCache: false),
              ControllerCalibrationIdentity.token(for: expectedExecutable) == expectedControllerToken,
              let configuration = configuration(for: phase)
        else {
            fputs("invalid controller calibration arguments\n", stderr)
            return 2
        }

        let completion = DispatchSemaphore(value: 0)
        let result = CalibrationResultBox()
        Task.detached {
            let accountClient = CodexAppServerClient()
            defer { accountClient.shutdown() }
            do {
                try requireDesktopSession(expectedDesktopSession)
                try requireControllerIdentity(expectedControllerToken, executable: expectedExecutable)
                try await requireAccountIdentity(expectedAccountFingerprint, client: accountClient)
                try await DesktopComposerSettingsController().apply(
                    configuration.settings,
                    to: threadID,
                    visibleTitle: "CodexUsageBar 控制器隔离校准"
                )
                try requireDesktopSession(expectedDesktopSession)
                try requireControllerIdentity(expectedControllerToken, executable: expectedExecutable)
                try await requireAccountIdentity(expectedAccountFingerprint, client: accountClient)
                try await CodexQueueClient().enqueue(
                    threadID: threadID,
                    message: configuration.prompt,
                    expectedExecutable: expectedExecutable
                )
                try requireDesktopSession(expectedDesktopSession)
                try requireControllerIdentity(expectedControllerToken, executable: expectedExecutable)
                try await requireAccountIdentity(expectedAccountFingerprint, client: accountClient)
                result.set(.success(()))
            } catch {
                result.set(.failure(error))
            }
            completion.signal()
        }
        completion.wait()

        switch result.value {
        case .success:
            print("CALIBRATION_QUEUED \(phase)")
            return 0
        case let .failure(error):
            fputs("controller calibration failed: \(error.localizedDescription)\n", stderr)
            return 1
        case .none:
            fputs("controller calibration failed without a result\n", stderr)
            return 1
        }
    }

    private static func value(after flag: String, in arguments: [String]) -> String? {
        guard let index = arguments.firstIndex(of: flag), arguments.indices.contains(index + 1) else { return nil }
        return arguments[index + 1]
    }

    private static func isValidThreadID(_ value: String) -> Bool {
        value.range(of: #"^[0-9a-fA-F-]{36}$"#, options: .regularExpression) != nil
    }

    private static func requireDesktopSession(_ expected: String) throws {
        guard CodexDesktopResolver.runningIdentity()?.calibrationSessionToken == expected else {
            throw CalibrationProbeError.desktopSessionChanged
        }
    }

    private static func requireControllerIdentity(
        _ expectedToken: String,
        executable: CodexExecutableIdentity
    ) throws {
        guard CodexExecutableResolver.identity(
            atPath: executable.canonicalPath,
            useCache: false
        ) == executable,
        ControllerCalibrationIdentity.token(for: executable) == expectedToken
        else {
            throw CalibrationProbeError.desktopSessionChanged
        }
    }

    private static func requireAccountIdentity(
        _ expectedFingerprint: String,
        client: CodexAppServerClient
    ) async throws {
        let response = try await client.request(
            method: "account/read",
            params: ["refreshToken": false]
        )
        guard AccountIdentity.fingerprint(fromAccountRead: response) == expectedFingerprint else {
            throw CalibrationProbeError.accountChanged
        }
    }

    private static func calibrationEvidence(threadID: String) throws -> CalibrationEvidence {
        let databasePath = ProcessInfo.processInfo.environment["CODEX_STATE_DB"]
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".codex/state_5.sqlite").path
        let title = "CodexUsageBar 控制器隔离校准"
        let rolloutPath = try sqliteQuery(
            databasePath: databasePath,
            sql: "SELECT rollout_path FROM threads WHERE id='\(threadID)' AND archived=0 LIMIT 1;"
        )
        let actualTitle = try sqliteQuery(
            databasePath: databasePath,
            sql: "SELECT COALESCE(NULLIF(name,''), title) FROM threads WHERE id='\(threadID)' AND archived=0 LIMIT 1;"
        )
        let duplicateCount = try sqliteQuery(
            databasePath: databasePath,
            sql: "SELECT COUNT(*) FROM threads WHERE archived=0 AND COALESCE(NULLIF(name,''), title)='\(title)';"
        )
        guard !rolloutPath.isEmpty,
              actualTitle == title,
              duplicateCount == "1"
        else {
            throw CalibrationProbeError.invalidDedicatedTask
        }

        let rolloutURL = URL(fileURLWithPath: rolloutPath)
        for attempt in 0..<5 {
            do {
                return try parseCalibrationEvidenceForTesting(at: rolloutURL)
            } catch CalibrationProbeError.rolloutWriteInProgress where attempt < 4 {
                Thread.sleep(forTimeInterval: 0.05)
            }
        }
        throw CalibrationProbeError.rolloutWriteInProgress
    }

    static func parseCalibrationEvidenceForTesting(at rolloutURL: URL) throws -> CalibrationEvidence {
        let values = try rolloutURL.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard values.isRegularFile == true,
              let fileSize = values.fileSize,
              fileSize <= 64 * 1_024 * 1_024
        else {
            throw CalibrationProbeError.rolloutUnavailable
        }
        let data = try Data(contentsOf: rolloutURL, options: .mappedIfSafe)
        let endsWithNewline = data.last == 0x0A
        let lines = data.split(separator: 0x0A, omittingEmptySubsequences: false)

        var lifecycle = "unknown"
        var taskCompleteCount = 0
        var settingsCount = 0
        var model = "unknown"
        var effort = "unknown"
        var serviceTier = "unknown"
        var latestOrdinal = 0
        var calibrationEvents: [CalibrationEvent] = []

        for (index, line) in lines.enumerated() {
            if line.isEmpty, index == lines.count - 1, endsWithNewline { continue }
            guard !line.isEmpty,
                  let object = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any]
            else {
                if index == lines.count - 1, !endsWithNewline {
                    throw CalibrationProbeError.rolloutWriteInProgress
                }
                throw CalibrationProbeError.malformedRollout
            }
            if let ordinal = (object["ordinal"] as? NSNumber)?.intValue {
                latestOrdinal = max(latestOrdinal, ordinal)
            }
            guard object["type"] as? String == "event_msg",
                  let payload = object["payload"] as? [String: Any],
                  let type = payload["type"] as? String
            else {
                continue
            }
            guard let ordinal = (object["ordinal"] as? NSNumber)?.intValue else {
                throw CalibrationProbeError.malformedRollout
            }
            switch type {
            case "task_started":
                guard let turnID = payload["turn_id"] as? String, !turnID.isEmpty else {
                    throw CalibrationProbeError.malformedRollout
                }
                lifecycle = type
                calibrationEvents.append(CalibrationEvent(ordinal: ordinal, kind: .started, turnID: turnID))
            case "task_complete":
                guard let turnID = payload["turn_id"] as? String, !turnID.isEmpty else {
                    throw CalibrationProbeError.malformedRollout
                }
                lifecycle = type
                taskCompleteCount += 1
                calibrationEvents.append(CalibrationEvent(ordinal: ordinal, kind: .completed, turnID: turnID))
            case "turn_aborted":
                guard let turnID = payload["turn_id"] as? String, !turnID.isEmpty else {
                    throw CalibrationProbeError.malformedRollout
                }
                lifecycle = type
                calibrationEvents.append(CalibrationEvent(ordinal: ordinal, kind: .aborted, turnID: turnID))
            case "thread_settings_applied":
                guard let settings = payload["thread_settings"] as? [String: Any] else {
                    throw CalibrationProbeError.malformedRollout
                }
                settingsCount += 1
                model = settings["model"] as? String ?? "unknown"
                effort = settings["reasoning_effort"] as? String ?? "unknown"
                serviceTier = settings["service_tier"] as? String ?? "default"
                calibrationEvents.append(CalibrationEvent(
                    ordinal: ordinal,
                    kind: .settings,
                    model: model,
                    effort: effort,
                    serviceTier: serviceTier
                ))
            default:
                continue
            }
        }
        return CalibrationEvidence(
            lifecycle: lifecycle,
            taskCompleteCount: taskCompleteCount,
            settingsCount: settingsCount,
            model: model,
            effort: effort,
            serviceTier: serviceTier,
            latestOrdinal: latestOrdinal,
            events: calibrationEvents
        )
    }

    private static func sqliteQuery(databasePath: String, sql: String) throws -> String {
        let process = Process()
        let output = Pipe()
        let errors = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        process.arguments = ["-readonly", "-noheader", databasePath, sql]
        process.standardOutput = output
        process.standardError = errors
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let detail = String(
                data: errors.fileHandleForReading.readDataToEndOfFile(),
                encoding: .utf8
            )?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "sqlite query failed"
            throw CalibrationProbeError.database(detail)
        }
        return String(
            data: output.fileHandleForReading.readDataToEndOfFile(),
            encoding: .utf8
        )?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private static func configuration(for phase: String) -> (settings: RequestedThreadSettings, prompt: String)? {
        switch phase {
        case "standard":
            return (
                RequestedThreadSettings(model: "gpt-5.6-sol", effort: "medium", fast: false),
                "这是 CodexUsageBar 控制器的 Standard 隔离校准回合。不要读取或修改文件，只回复 `CALIBRATION_STANDARD_OK`，然后结束。"
            )
        case "fast":
            return (
                RequestedThreadSettings(model: "gpt-5.6-sol", effort: "high", fast: true),
                "这是 CodexUsageBar 控制器的 Fast 隔离校准回合。不要读取或修改文件，只回复 `CALIBRATION_FAST_OK`，然后结束。"
            )
        default:
            return nil
        }
    }
}

struct CalibrationEvidence {
    let lifecycle: String
    let taskCompleteCount: Int
    let settingsCount: Int
    let model: String
    let effort: String
    let serviceTier: String
    let latestOrdinal: Int
    let events: [CalibrationEvent]

    func phaseEvidence(after baseline: Int) -> CalibrationPhaseEvidence {
        let phaseEvents = events.filter { $0.ordinal > baseline }.sorted { $0.ordinal < $1.ordinal }
        let settings = phaseEvents.filter { $0.kind == .settings }
        let starts = phaseEvents.filter { $0.kind == .started }
        let terminals = phaseEvents.filter { $0.kind == .completed || $0.kind == .aborted }

        let latestSettings = settings.last
        let partial = CalibrationPhaseEvidence(
            status: .pending,
            startedTurnID: starts.first?.turnID ?? "none",
            terminalTurnID: terminals.first?.turnID ?? "none",
            model: latestSettings?.model ?? "unknown",
            effort: latestSettings?.effort ?? "unknown",
            serviceTier: latestSettings?.serviceTier ?? "unknown"
        )
        guard starts.count <= 1,
              terminals.count <= 1,
              !terminals.contains(where: { $0.kind == .aborted })
        else {
            return partial.replacingStatus(.invalid)
        }
        guard let start = starts.first else {
            return terminals.isEmpty ? partial : partial.replacingStatus(.invalid)
        }
        guard !settings.isEmpty,
              settings.allSatisfy({ $0.ordinal < start.ordinal })
        else {
            return partial.replacingStatus(.invalid)
        }
        guard let terminal = terminals.first else { return partial }
        guard terminal.kind == .completed,
              terminal.ordinal > start.ordinal,
              start.turnID == terminal.turnID
        else {
            return partial.replacingStatus(.invalid)
        }
        return partial.replacingStatus(.verified)
    }
}

struct CalibrationEvent {
    enum Kind: Equatable {
        case settings
        case started
        case completed
        case aborted
    }

    let ordinal: Int
    let kind: Kind
    let turnID: String?
    let model: String?
    let effort: String?
    let serviceTier: String?

    init(
        ordinal: Int,
        kind: Kind,
        turnID: String? = nil,
        model: String? = nil,
        effort: String? = nil,
        serviceTier: String? = nil
    ) {
        self.ordinal = ordinal
        self.kind = kind
        self.turnID = turnID
        self.model = model
        self.effort = effort
        self.serviceTier = serviceTier
    }
}

struct CalibrationPhaseEvidence {
    enum Status: String {
        case pending
        case verified
        case invalid
    }

    let status: Status
    let startedTurnID: String
    let terminalTurnID: String
    let model: String
    let effort: String
    let serviceTier: String

    func replacingStatus(_ status: Status) -> CalibrationPhaseEvidence {
        CalibrationPhaseEvidence(
            status: status,
            startedTurnID: startedTurnID,
            terminalTurnID: terminalTurnID,
            model: model,
            effort: effort,
            serviceTier: serviceTier
        )
    }
}

private enum CalibrationProbeError: LocalizedError {
    case invalidDedicatedTask
    case rolloutUnavailable
    case rolloutWriteInProgress
    case malformedRollout
    case desktopSessionChanged
    case accountChanged
    case database(String)

    var errorDescription: String? {
        switch self {
        case .invalidDedicatedTask:
            return "calibration requires one unique unarchived dedicated task"
        case .rolloutUnavailable:
            return "dedicated calibration rollout is unavailable or exceeds 64 MiB"
        case .rolloutWriteInProgress:
            return "dedicated calibration rollout is changing or has an incomplete tail record"
        case .malformedRollout:
            return "dedicated calibration rollout contains a malformed record"
        case .desktopSessionChanged:
            return "the controlled ChatGPT/Codex Desktop process changed during calibration"
        case .accountChanged:
            return "the ChatGPT/Codex account changed during calibration"
        case let .database(detail):
            return detail
        }
    }
}

private final class CalibrationResultBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Result<Void, Error>?

    var value: Result<Void, Error>? {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    func set(_ value: Result<Void, Error>) {
        lock.lock()
        stored = value
        lock.unlock()
    }
}

private final class AccountFingerprintResultBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Result<String, Error>?

    var value: Result<String, Error>? {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    func set(_ value: Result<String, Error>) {
        lock.lock()
        stored = value
        lock.unlock()
    }
}
