import Foundation

enum CodexQueueError: LocalizedError, Equatable {
    case executableUnavailable
    case cancelled
    case failed(String)
    case outcomeUnknown(String)

    var isOutcomeUnknown: Bool {
        if case .outcomeUnknown = self { return true }
        return false
    }

    var errorDescription: String? {
        switch self {
        case .executableUnavailable:
            return "未找到 Codex 可执行文件。"
        case .cancelled:
            return "托管已关闭或暂停，未启动新的队列命令。"
        case let .failed(message):
            return message.isEmpty ? "无法向 Codex 任务排队。" : message
        case let .outcomeUnknown(message):
            return message.isEmpty
                ? "Codex 队列命令已经启动，但结果无法确认；已保持 Hold。"
                : message
        }
    }
}

protocol CodexQueueing: Sendable {
    func enqueue(
        threadID: String,
        message: String,
        expectedExecutable: CodexExecutableIdentity,
        shouldContinue: @escaping @Sendable () -> Bool,
        startAuthorized: @escaping @Sendable (_ operation: () throws -> Void) throws -> Void
    ) async throws
}

final class CodexQueueClient: CodexQueueing, @unchecked Sendable {
    private let timeout: TimeInterval
    private let executableIdentityProvider: @Sendable () -> CodexExecutableIdentity?
    private let executionCopyProvider: @Sendable (CodexExecutableIdentity) -> CodexExecutableIdentity?

    init(
        timeout: TimeInterval = 30,
        executableIdentityProvider: @escaping @Sendable () -> CodexExecutableIdentity? = {
            CodexExecutableResolver.currentIdentity(useCache: false)
        },
        executionCopyProvider: @escaping @Sendable (CodexExecutableIdentity) -> CodexExecutableIdentity? = {
            CodexExecutableResolver.verifiedExecutionCopy(for: $0)
        }
    ) {
        self.timeout = timeout
        self.executableIdentityProvider = executableIdentityProvider
        self.executionCopyProvider = executionCopyProvider
    }

    func enqueue(
        threadID: String,
        message: String,
        expectedExecutable: CodexExecutableIdentity,
        shouldContinue: @escaping @Sendable () -> Bool = { true },
        startAuthorized: @escaping @Sendable (_ operation: () throws -> Void) throws -> Void = { operation in
            try operation()
        }
    ) async throws {
        guard let actualExecutable = executableIdentityProvider() else {
            throw CodexQueueError.executableUnavailable
        }
        guard actualExecutable == expectedExecutable,
              let executable = executionCopyProvider(expectedExecutable)
        else { throw CodexQueueError.cancelled }
        guard shouldContinue() else {
            throw CodexQueueError.cancelled
        }

        let timeout = timeout
        try await Task.detached {
            let process = Process()
            let output = Pipe()
            let errors = Pipe()
            process.executableURL = URL(fileURLWithPath: executable.canonicalPath)
            process.arguments = ["queue", "--thread", threadID, "--message", message]
            process.environment = CodexAppServerClient.sanitizedEnvironment()
            process.standardOutput = output
            process.standardError = errors
            do {
                try startAuthorized {
                    // `startAuthorized` owns the final governor authorization
                    // and may hold its non-recursive action-lease lock. Do not
                    // re-enter `shouldContinue` from inside that atomic region.
                    guard let finalIdentity = CodexExecutableResolver.identity(
                        atPath: executable.canonicalPath,
                        useCache: false
                    ),
                    finalIdentity == executable,
                    finalIdentity.sha256 == expectedExecutable.sha256
                    else {
                        throw CodexQueueError.cancelled
                    }
                    try process.run()
                }
            } catch let error as CodexQueueError {
                throw error
            } catch {
                throw CodexQueueError.failed(error.localizedDescription)
            }

            let deadline = Date().addingTimeInterval(timeout)
            while process.isRunning {
                if !shouldContinue() {
                    process.terminate()
                    throw CodexQueueError.outcomeUnknown(
                        "托管在队列命令启动后被关闭或暂停，结果无法确认；已保持 Hold。"
                    )
                }
                if Date() >= deadline {
                    process.terminate()
                    throw CodexQueueError.outcomeUnknown(
                        "Codex 队列命令在 \(Int(timeout)) 秒内未返回，结果无法确认；已保持 Hold。"
                    )
                }
                do {
                    try await Task.sleep(nanoseconds: 50_000_000)
                } catch {
                    process.terminate()
                    throw CodexQueueError.outcomeUnknown(
                        "Codex 队列命令启动后等待被取消，结果无法确认；已保持 Hold。"
                    )
                }
            }

            guard shouldContinue() else {
                throw CodexQueueError.outcomeUnknown(
                    "Codex 队列命令完成边界发生授权变化，结果无法确认；已保持 Hold。"
                )
            }
            guard process.terminationStatus == 0 else {
                let data = errors.fileHandleForReading.readDataToEndOfFile()
                let text = String(data: data, encoding: .utf8) ?? ""
                let detail = String(text.prefix(500)).trimmingCharacters(in: .whitespacesAndNewlines)
                throw CodexQueueError.outcomeUnknown(
                    detail.isEmpty
                        ? "Codex 队列命令已启动但返回非零状态，结果无法确认；已保持 Hold。"
                        : "Codex 队列命令结果无法确认：\(detail)"
                )
            }
        }.value
    }
}
