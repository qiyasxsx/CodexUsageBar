import Foundation

/// Reads the same ChatGPT rate-limit snapshot exposed to Codex itself.
///
/// One read-only app-server process is kept alive for the lifetime of the
/// menu-bar app. The process emits sparse `account/rateLimits/updated`
/// notifications, while `fetchUsage()` performs an occasional authoritative
/// snapshot read when the app starts, when the menu opens, or on the slow
/// fallback timer.
final class CodexUsageProvider: UsageProvider, UsageUpdateSource, UsageLifecycleProvider, @unchecked Sendable {
    private let lock = NSLock()
    private let updatesStream: AsyncStream<UsageSnapshot>
    private let updatesContinuation: AsyncStream<UsageSnapshot>.Continuation

    private var process: Process?
    private var processIdentity: ObjectIdentifier?
    private var inputPipe: Pipe?
    private var outputPipe: Pipe?
    private var readerTask: Task<Void, Never>?
    private var processReady = false
    private var nextRequestID = 1
    private var pendingRequests: [Int: CheckedContinuation<[String: Any], Error>] = [:]
    private var timeoutTasks: [Int: Task<Void, Never>] = [:]
    private var latestRateLimits: [String: Any]?

    init() {
        var continuation: AsyncStream<UsageSnapshot>.Continuation!
        updatesStream = AsyncStream { continuation = $0 }
        updatesContinuation = continuation
    }

    var updates: AsyncStream<UsageSnapshot> {
        updatesStream
    }

    func fetchUsage() async throws -> UsageSnapshot {
        try await ensureProcess()

        let response = try await request(
            method: "account/rateLimits/read",
            params: [:]
        )

        guard let rateLimits = codexRateLimits(from: response),
              let snapshot = makeSnapshot(from: rateLimits)
        else {
            throw UsageProviderError.unreadableUsage
        }

        withLockedState {
            latestRateLimits = rateLimits
        }
        return snapshot
    }

    func shutdown() {
        stopProcess()
        updatesContinuation.finish()
    }

    private func ensureProcess() async throws {
        if isProcessReady() {
            return
        }

        stopProcess()

        guard let executablePath = Self.codexExecutablePath() else {
            throw UsageProviderError.dataSourceUnavailable
        }

        let process = Process()
        let inputPipe = Pipe()
        let outputPipe = Pipe()
        let processIdentity = ObjectIdentifier(process)
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = ["-s", "read-only", "-a", "untrusted", "app-server", "--stdio"]
        process.standardInput = inputPipe
        process.standardOutput = outputPipe
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { [weak self] _ in
            self?.processDidTerminate(identity: processIdentity)
        }

        do {
            try process.run()
        } catch {
            throw UsageProviderError.appServerUnavailable
        }

        withLockedState {
            self.process = process
            self.processIdentity = processIdentity
            self.inputPipe = inputPipe
            self.outputPipe = outputPipe
            self.processReady = false
        }

        let outputHandle = outputPipe.fileHandleForReading
        readerTask = Task.detached { [weak self, outputHandle, processIdentity] in
            do {
                for try await line in outputHandle.bytes.lines {
                    self?.handleLine(String(line))
                }
            } catch {
                // Process termination resolves any pending request below.
            }
            self?.processDidTerminate(identity: processIdentity)
        }

        do {
            _ = try await request(
                method: "initialize",
                params: [
                    "clientInfo": [
                        "name": "CodexUsageBar",
                        "version": "0.2.0"
                    ],
                    "capabilities": [:]
                ]
            )
            try sendNotification(method: "initialized", params: [:])

            let accountResponse = try await request(
                method: "account/read",
                params: ["refreshToken": false]
            )
            guard let account = accountResponse["account"] as? [String: Any],
                  account["type"] != nil
            else {
                throw UsageProviderError.notLoggedIn
            }

            withLockedState {
                processReady = true
            }
        } catch {
            stopProcess()
            throw error
        }
    }

    private func request(method: String, params: [String: Any]) async throws -> [String: Any] {
        let requestID = nextID()
        let message: [String: Any] = [
            "id": requestID,
            "method": method,
            "params": params
        ]
        let data: Data
        do {
            data = try JSONSerialization.data(withJSONObject: message)
        } catch {
            throw UsageProviderError.appServerUnavailable
        }

        return try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            guard let inputHandle = inputPipe?.fileHandleForWriting else {
                lock.unlock()
                continuation.resume(throwing: UsageProviderError.appServerUnavailable)
                return
            }

            pendingRequests[requestID] = continuation
            let timeoutTask = Task { [weak self] in
                do {
                    try await Task.sleep(nanoseconds: 8_000_000_000)
                } catch {
                    return
                }
                self?.timeoutRequest(requestID)
            }
            timeoutTasks[requestID] = timeoutTask
            lock.unlock()

            var payload = data
            payload.append(10)
            do {
                try inputHandle.write(contentsOf: payload)
            } catch {
                self.failRequest(requestID, with: UsageProviderError.appServerUnavailable)
            }
        }
    }

    private func sendNotification(method: String, params: [String: Any]) throws {
        let message: [String: Any] = [
            "method": method,
            "params": params
        ]
        let data: Data
        do {
            data = try JSONSerialization.data(withJSONObject: message)
        } catch {
            throw UsageProviderError.appServerUnavailable
        }

        lock.lock()
        guard let inputHandle = inputPipe?.fileHandleForWriting else {
            lock.unlock()
            throw UsageProviderError.appServerUnavailable
        }
        lock.unlock()

        var payload = data
        payload.append(10)
        do {
            try inputHandle.write(contentsOf: payload)
        } catch {
            throw UsageProviderError.appServerUnavailable
        }
    }

    private func handleLine(_ line: String) {
        guard let data = line.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data),
              let message = object as? [String: Any]
        else {
            return
        }

        if let requestID = integer(message["id"]) {
            if let error = message["error"] as? [String: Any] {
                let text = error["message"] as? String ?? ""
                failRequest(requestID, with: UsageProviderError.appServerRequestFailed(text))
            } else if let result = message["result"] as? [String: Any] {
                finishRequest(requestID, with: .success(result))
            }
        }

        guard message["method"] as? String == "account/rateLimits/updated",
              let params = message["params"] as? [String: Any],
              let incoming = params["rateLimits"] as? [String: Any]
        else {
            return
        }

        lock.lock()
        let merged = mergeRateLimits(latestRateLimits, with: incoming)
        latestRateLimits = merged
        lock.unlock()

        if let snapshot = makeSnapshot(from: merged) {
            updatesContinuation.yield(snapshot)
        }
    }

    private func makeSnapshot(from rateLimits: [String: Any]) -> UsageSnapshot? {
        if let limitID = rateLimits["limitId"] as? String, limitID != "codex" {
            return nil
        }

        let windows = ["primary", "secondary"].compactMap { key -> (minutes: Int, usedPercent: Int, resetAt: Int?)? in
            guard let window = rateLimits[key] as? [String: Any],
                  let minutes = integer(window["windowDurationMins"]),
                  let usedPercent = integer(window["usedPercent"]),
                  minutes > 0
            else {
                return nil
            }

            return (
                minutes: minutes,
                usedPercent: usedPercent,
                resetAt: integer(window["resetsAt"])
            )
        }

        guard let week = windows.first(where: { $0.minutes >= 10_079 }) else {
            return nil
        }

        let receivedAt = Date()
        return UsageSnapshot(
            weekWindowLabel: windowLabel(minutes: week.minutes),
            weekWindowPercent: remainingPercent(fromUsedPercent: week.usedPercent),
            weekWindowResetText: resetText(epochSeconds: week.resetAt),
            sourceLoggedAt: receivedAt,
            updatedAt: receivedAt
        )
    }

    /// Newer app-server responses can carry multiple metered buckets. Prefer
    /// the explicit Codex bucket and retain the historical single-bucket
    /// field only for compatibility with older Codex versions.
    private func codexRateLimits(from response: [String: Any]) -> [String: Any]? {
        if let rateLimitsByLimitID = response["rateLimitsByLimitId"] as? [String: Any],
           let codexRateLimits = rateLimitsByLimitID["codex"] as? [String: Any] {
            return codexRateLimits
        }

        return response["rateLimits"] as? [String: Any]
    }

    private func processDidTerminate(identity: ObjectIdentifier) {
        let terminatedState: ([Int: CheckedContinuation<[String: Any], Error>], [Int: Task<Void, Never>])? = withLockedState {
            guard processIdentity == identity else {
                return nil
            }

            processReady = false
            process = nil
            processIdentity = nil
            inputPipe = nil
            outputPipe = nil
            let pending = pendingRequests
            pendingRequests.removeAll()
            let timeoutTasks = self.timeoutTasks
            self.timeoutTasks.removeAll()
            return (pending, timeoutTasks)
        }

        guard let (pending, timeoutTasks) = terminatedState else {
            return
        }

        timeoutTasks.values.forEach { $0.cancel() }
        pending.values.forEach { $0.resume(throwing: UsageProviderError.appServerUnavailable) }
    }

    private func stopProcess() {
        let state: (Process?, Task<Void, Never>?, [Int: CheckedContinuation<[String: Any], Error>], [Int: Task<Void, Never>]) = withLockedState {
            let process = self.process
            let readerTask = self.readerTask
            self.process = nil
            self.processIdentity = nil
            self.inputPipe = nil
            self.outputPipe = nil
            self.readerTask = nil
            self.processReady = false
            let pending = pendingRequests
            pendingRequests.removeAll()
            let timeoutTasks = self.timeoutTasks
            self.timeoutTasks.removeAll()
            return (process, readerTask, pending, timeoutTasks)
        }

        let (process, readerTask, pending, timeoutTasks) = state

        readerTask?.cancel()
        timeoutTasks.values.forEach { $0.cancel() }
        pending.values.forEach { $0.resume(throwing: UsageProviderError.appServerUnavailable) }
        if let process, process.isRunning {
            process.terminate()
        }
    }

    private func isProcessReady() -> Bool {
        withLockedState {
            processReady && process?.isRunning == true
        }
    }

    private func nextID() -> Int {
        withLockedState {
            defer { nextRequestID += 1 }
            return nextRequestID
        }
    }

    private func finishRequest(_ requestID: Int, with result: Result<[String: Any], Error>) {
        lock.lock()
        let continuation = pendingRequests.removeValue(forKey: requestID)
        let timeoutTask = timeoutTasks.removeValue(forKey: requestID)
        lock.unlock()

        timeoutTask?.cancel()
        continuation?.resume(with: result)
    }

    private func failRequest(_ requestID: Int, with error: Error) {
        finishRequest(requestID, with: .failure(error))
    }

    private func timeoutRequest(_ requestID: Int) {
        failRequest(requestID, with: UsageProviderError.appServerTimeout)
    }

    private static func mergeRateLimits(_ existing: [String: Any]?, with incoming: [String: Any]) -> [String: Any] {
        var result = existing ?? [:]
        for (key, value) in incoming {
            if let incomingDictionary = value as? [String: Any],
               let existingDictionary = result[key] as? [String: Any] {
                result[key] = mergeRateLimits(existingDictionary, with: incomingDictionary)
            } else {
                result[key] = value
            }
        }
        return result
    }

    private func mergeRateLimits(_ existing: [String: Any]?, with incoming: [String: Any]) -> [String: Any] {
        Self.mergeRateLimits(existing, with: incoming)
    }

    private func withLockedState<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    private static func integer(_ value: Any?) -> Int? {
        if let value = value as? Int {
            return value
        }
        if let value = value as? NSNumber {
            return value.intValue
        }
        if let value = value as? String {
            return Int(value)
        }
        return nil
    }

    private func integer(_ value: Any?) -> Int? {
        Self.integer(value)
    }

    private func remainingPercent(fromUsedPercent usedPercent: Int) -> Int {
        min(100, max(0, 100 - usedPercent))
    }

    private func resetText(epochSeconds: Int?) -> String {
        guard let epochSeconds else {
            return "--"
        }

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "M月d日"
        return formatter.string(from: Date(timeIntervalSince1970: TimeInterval(epochSeconds)))
    }

    private func windowLabel(minutes: Int) -> String {
        "\(max(1, Int(ceil(Double(minutes) / 10_080)))) 周"
    }

    private static func codexExecutablePath() -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var candidates = [
            ProcessInfo.processInfo.environment["CODEX_BIN"],
            "/Applications/ChatGPT.app/Contents/Resources/codex",
            "/Applications/Codex.app/Contents/Resources/codex",
            "\(home)/Applications/ChatGPT.app/Contents/Resources/codex",
            "\(home)/Applications/Codex.app/Contents/Resources/codex"
        ].compactMap { $0 }

        if let pathValue = ProcessInfo.processInfo.environment["PATH"] {
            candidates.append(contentsOf: pathValue.split(separator: ":").map { "\($0)/codex" })
        }

        return candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) })
    }
}
