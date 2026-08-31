import Foundation

enum AppServerClientError: LocalizedError {
    case executableUnavailable
    case processUnavailable
    case timeout
    case requestFailed(String)
    case malformedResponse

    var errorDescription: String? {
        switch self {
        case .executableUnavailable:
            return "未找到 Codex 可执行文件。"
        case .processUnavailable:
            return "Codex App Server 暂时不可用。"
        case .timeout:
            return "Codex App Server 响应超时。"
        case let .requestFailed(message):
            return message.isEmpty ? "Codex App Server 请求失败。" : message
        case .malformedResponse:
            return "Codex App Server 返回了无法解析的数据。"
        }
    }
}

struct AppServerNotification: @unchecked Sendable {
    let method: String
    let params: [String: Any]
}

/// One serialized JSON-RPC connection shared by Usage and governor features.
///
/// The subprocess is deliberately launched without inherited thread/session
/// identifiers. Otherwise a menu-bar app started from Codex can accidentally
/// bind its helper to the task that happened to install it.
final class CodexAppServerClient: @unchecked Sendable {
    typealias Observer = @Sendable (AppServerNotification) -> Void

    private let stateLock = NSLock()
    private let writeLock = NSLock()
    private let startupGate = DispatchSemaphore(value: 1)

    private var process: Process?
    private var processIdentity: ObjectIdentifier?
    private var inputPipe: Pipe?
    private var outputPipe: Pipe?
    private var readerTask: Task<Void, Never>?
    private var processReady = false
    private var nextRequestID = 1
    private var pendingRequests: [Int: CheckedContinuation<[String: Any], Error>] = [:]
    private var timeoutTasks: [Int: Task<Void, Never>] = [:]
    private var observers: [UUID: Observer] = [:]

    func request(method: String, params: [String: Any] = [:]) async throws -> [String: Any] {
        try await ensureProcess()
        return try await sendRequest(method: method, params: params)
    }

    @discardableResult
    func addObserver(_ observer: @escaping Observer) -> UUID {
        let id = UUID()
        withLockedState { observers[id] = observer }
        return id
    }

    func removeObserver(_ id: UUID) {
        _ = withLockedState { observers.removeValue(forKey: id) }
    }

    func shutdown() {
        stopProcess()
    }

    private func ensureProcess() async throws {
        if isProcessReady() {
            return
        }

        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async { [startupGate] in
                startupGate.wait()
                continuation.resume()
            }
        }
        defer { startupGate.signal() }

        if isProcessReady() {
            return
        }

        stopProcess()

        guard let executablePath = Self.codexExecutablePath() else {
            throw AppServerClientError.executableUnavailable
        }

        let process = Process()
        let inputPipe = Pipe()
        let outputPipe = Pipe()
        let processIdentity = ObjectIdentifier(process)
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = Self.appServerArguments
        process.environment = Self.sanitizedEnvironment()
        process.standardInput = inputPipe
        process.standardOutput = outputPipe
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { [weak self] _ in
            self?.processDidTerminate(identity: processIdentity)
        }

        do {
            try process.run()
        } catch {
            throw AppServerClientError.processUnavailable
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
                // The termination handler resolves outstanding requests.
            }
            self?.processDidTerminate(identity: processIdentity)
        }

        do {
            _ = try await sendRequest(
                method: "initialize",
                params: [
                    "clientInfo": [
                        "name": "CodexUsageBar",
                        "title": "CodexUsageBar",
                        "version": "0.3.0"
                    ],
                    "capabilities": ["experimentalApi": true]
                ]
            )
            try sendNotification(method: "initialized", params: [:])
            withLockedState { processReady = true }
        } catch {
            stopProcess()
            throw error
        }
    }

    private func sendRequest(method: String, params: [String: Any]) async throws -> [String: Any] {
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
            throw AppServerClientError.malformedResponse
        }

        return try await withCheckedThrowingContinuation { continuation in
            stateLock.lock()
            guard inputPipe?.fileHandleForWriting != nil else {
                stateLock.unlock()
                continuation.resume(throwing: AppServerClientError.processUnavailable)
                return
            }

            pendingRequests[requestID] = continuation
            timeoutTasks[requestID] = Task { [weak self] in
                do {
                    try await Task.sleep(nanoseconds: 8_000_000_000)
                } catch {
                    return
                }
                self?.timeoutRequest(requestID)
            }
            stateLock.unlock()

            do {
                try write(data)
            } catch {
                failRequest(requestID, with: error)
            }
        }
    }

    private func sendNotification(method: String, params: [String: Any]) throws {
        let data = try JSONSerialization.data(withJSONObject: ["method": method, "params": params])
        try write(data)
    }

    private func write(_ data: Data) throws {
        writeLock.lock()
        defer { writeLock.unlock() }

        guard let handle = withLockedState({ inputPipe?.fileHandleForWriting }) else {
            throw AppServerClientError.processUnavailable
        }

        var payload = data
        payload.append(10)
        do {
            try handle.write(contentsOf: payload)
        } catch {
            throw AppServerClientError.processUnavailable
        }
    }

    private func handleLine(_ line: String) {
        guard let data = line.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data),
              let message = object as? [String: Any]
        else {
            return
        }

        if let requestID = Self.integer(message["id"]) {
            if let error = message["error"] as? [String: Any] {
                let text = error["message"] as? String ?? ""
                failRequest(requestID, with: AppServerClientError.requestFailed(text))
            } else if let result = message["result"] as? [String: Any] {
                finishRequest(requestID, with: .success(result))
            } else if message.keys.contains("result") {
                finishRequest(requestID, with: .success([:]))
            }
        }

        guard let method = message["method"] as? String else {
            return
        }
        let notification = AppServerNotification(
            method: method,
            params: message["params"] as? [String: Any] ?? [:]
        )
        let callbacks = withLockedState { Array(observers.values) }
        callbacks.forEach { $0(notification) }
    }

    private func processDidTerminate(identity: ObjectIdentifier) {
        let state: ([Int: CheckedContinuation<[String: Any], Error>], [Int: Task<Void, Never>])? = withLockedState {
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
            let timeouts = timeoutTasks
            timeoutTasks.removeAll()
            return (pending, timeouts)
        }

        guard let (pending, timeouts) = state else {
            return
        }
        timeouts.values.forEach { $0.cancel() }
        pending.values.forEach { $0.resume(throwing: AppServerClientError.processUnavailable) }
        let notification = AppServerNotification(method: "appServer/terminated", params: [:])
        let callbacks = withLockedState { Array(observers.values) }
        callbacks.forEach { $0(notification) }
    }

    private func stopProcess() {
        let state: (Process?, Task<Void, Never>?, [Int: CheckedContinuation<[String: Any], Error>], [Int: Task<Void, Never>]) = withLockedState {
            let captured = (process, readerTask, pendingRequests, timeoutTasks)
            process = nil
            processIdentity = nil
            inputPipe = nil
            outputPipe = nil
            readerTask = nil
            processReady = false
            pendingRequests.removeAll()
            timeoutTasks.removeAll()
            return captured
        }

        state.1?.cancel()
        state.3.values.forEach { $0.cancel() }
        state.2.values.forEach { $0.resume(throwing: AppServerClientError.processUnavailable) }
        if let process = state.0, process.isRunning {
            process.terminate()
        }
    }

    private func isProcessReady() -> Bool {
        withLockedState { processReady && process?.isRunning == true }
    }

    private func nextID() -> Int {
        withLockedState {
            defer { nextRequestID += 1 }
            return nextRequestID
        }
    }

    private func finishRequest(_ requestID: Int, with result: Result<[String: Any], Error>) {
        stateLock.lock()
        let continuation = pendingRequests.removeValue(forKey: requestID)
        let timeout = timeoutTasks.removeValue(forKey: requestID)
        stateLock.unlock()
        timeout?.cancel()
        continuation?.resume(with: result)
    }

    private func failRequest(_ requestID: Int, with error: Error) {
        finishRequest(requestID, with: .failure(error))
    }

    private func timeoutRequest(_ requestID: Int) {
        failRequest(requestID, with: AppServerClientError.timeout)
    }

    private func withLockedState<T>(_ body: () -> T) -> T {
        stateLock.lock()
        defer { stateLock.unlock() }
        return body()
    }

    private static func integer(_ value: Any?) -> Int? {
        if let value = value as? Int { return value }
        if let value = value as? NSNumber { return value.intValue }
        if let value = value as? String { return Int(value) }
        return nil
    }

    static func codexExecutablePath() -> String? {
        CodexExecutableResolver.currentIdentity()?.canonicalPath
    }

    static let appServerArguments = ["-s", "read-only", "-a", "never", "app-server", "--stdio"]

    static func sanitizedEnvironment() -> [String: String] {
        var environment = ProcessInfo.processInfo.environment
        [
            "CODEX_THREAD_ID",
            "CODEX_SESSION_ID",
            "CODEX_TASK_ID",
            "CODEX_AGENT_ID",
            "CODEX_PARENT_THREAD_ID",
            "CODEX_PERMISSION_PROFILE",
            "CODEX_INTERNAL_ORIGINATOR_OVERRIDE"
        ].forEach { environment.removeValue(forKey: $0) }
        return environment
    }
}
