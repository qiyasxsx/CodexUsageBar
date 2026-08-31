import CryptoKit
import Foundation

struct CodexExecutableIdentity: Equatable, Sendable {
    let canonicalPath: String
    let sha256: String

    var calibrationToken: String {
        "codex-cli:\(canonicalPath):sha256-\(sha256)"
    }
}

enum CodexExecutableResolver {
    private struct FileSignature: Equatable {
        let path: String
        let size: UInt64
        let modificationTime: TimeInterval
        let fileNumber: UInt64
        let systemNumber: UInt64
    }

    private final class IdentityCache: @unchecked Sendable {
        private let lock = NSLock()
        private var signature: FileSignature?
        private var identity: CodexExecutableIdentity?

        func value(for candidate: FileSignature) -> CodexExecutableIdentity? {
            lock.lock()
            defer { lock.unlock() }
            return signature == candidate ? identity : nil
        }

        func store(_ identity: CodexExecutableIdentity, for candidate: FileSignature) {
            lock.lock()
            signature = candidate
            self.identity = identity
            lock.unlock()
        }
    }

    private static let cache = IdentityCache()
    private static let executionCopyLock = NSLock()

    /// Resolves the CLI from the uniquely controlled Desktop first. This
    /// prevents an unrelated installed ChatGPT/Codex bundle from silently
    /// supplying the queue binary for a different controlled application.
    static func currentIdentity(useCache: Bool = true) -> CodexExecutableIdentity? {
        candidatePaths().lazy.compactMap {
            identity(atPath: $0, useCache: useCache)
        }.first
    }

    static func identity(atPath path: String, useCache: Bool = true) -> CodexExecutableIdentity? {
        let url = URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL
        let canonicalPath = url.path
        guard FileManager.default.isExecutableFile(atPath: canonicalPath),
              let attributes = try? FileManager.default.attributesOfItem(atPath: canonicalPath),
              let size = (attributes[.size] as? NSNumber)?.uint64Value,
              let modificationDate = attributes[.modificationDate] as? Date
        else {
            return nil
        }
        let signature = FileSignature(
            path: canonicalPath,
            size: size,
            modificationTime: modificationDate.timeIntervalSince1970,
            fileNumber: (attributes[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0,
            systemNumber: (attributes[.systemNumber] as? NSNumber)?.uint64Value ?? 0
        )
        if useCache, let cached = cache.value(for: signature) {
            return cached
        }
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else {
            return nil
        }
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let identity = CodexExecutableIdentity(canonicalPath: canonicalPath, sha256: digest)
        if useCache { cache.store(identity, for: signature) }
        return identity
    }

    /// Makes a private, read/execute-only copy whose bytes are verified after
    /// copying. Queue processes execute this copy rather than reopening the
    /// Desktop bundle path after a check-to-exec gap while the Desktop updates.
    static func verifiedExecutionCopy(for expected: CodexExecutableIdentity) -> CodexExecutableIdentity? {
        executionCopyLock.lock()
        defer { executionCopyLock.unlock() }

        guard identity(atPath: expected.canonicalPath, useCache: false) == expected,
              let supportDirectory = try? AppLogger.applicationSupportDirectory()
        else { return nil }
        let directory = supportDirectory.appendingPathComponent("VerifiedCLI", isDirectory: true)
        do {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o700],
                ofItemAtPath: directory.path
            )
        } catch {
            return nil
        }

        let destination = directory.appendingPathComponent("codex-current")
        if let existing = identity(atPath: destination.path, useCache: false),
           existing.sha256 == expected.sha256 {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o500],
                ofItemAtPath: destination.path
            )
            removeLegacyExecutionCopies(in: directory)
            return identity(atPath: destination.path, useCache: false)
        }
        if FileManager.default.fileExists(atPath: destination.path) {
            try? FileManager.default.removeItem(at: destination)
        }

        let temporary = directory.appendingPathComponent(".codex-\(UUID().uuidString).tmp")
        defer { try? FileManager.default.removeItem(at: temporary) }
        do {
            try FileManager.default.copyItem(
                at: URL(fileURLWithPath: expected.canonicalPath),
                to: temporary
            )
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o500],
                ofItemAtPath: temporary.path
            )
            guard let copied = identity(atPath: temporary.path, useCache: false),
                  copied.sha256 == expected.sha256
            else { return nil }
            try FileManager.default.moveItem(at: temporary, to: destination)
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o500],
                ofItemAtPath: destination.path
            )
        } catch {
            return nil
        }
        guard let verified = identity(atPath: destination.path, useCache: false),
              verified.sha256 == expected.sha256
        else { return nil }
        removeLegacyExecutionCopies(in: directory)
        return verified
    }

    private static func removeLegacyExecutionCopies(in directory: URL) {
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else { return }
        let pattern = try? NSRegularExpression(pattern: #"^codex-[0-9a-f]{64}$"#)
        for entry in entries where entry.lastPathComponent != "codex-current" {
            let name = entry.lastPathComponent
            let range = NSRange(name.startIndex..<name.endIndex, in: name)
            guard pattern?.firstMatch(in: name, range: range) != nil else { continue }
            try? FileManager.default.removeItem(at: entry)
        }
    }

    private static func candidatePaths() -> [String] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var candidates: [String] = []
        if let bundleURL = CodexDesktopResolver.controlledApplication()?.bundleURL {
            candidates.append(bundleURL.appendingPathComponent("Contents/Resources/codex").path)
        }
        if let override = ProcessInfo.processInfo.environment["CODEX_BIN"], !override.isEmpty {
            candidates.append(override)
        }
        candidates.append(contentsOf: [
            "/Applications/Codex.app/Contents/Resources/codex",
            "/Applications/ChatGPT.app/Contents/Resources/codex",
            "\(home)/Applications/Codex.app/Contents/Resources/codex",
            "\(home)/Applications/ChatGPT.app/Contents/Resources/codex"
        ])
        if let pathValue = ProcessInfo.processInfo.environment["PATH"] {
            candidates.append(contentsOf: pathValue.split(separator: ":").map { "\($0)/codex" })
        }
        var seen = Set<String>()
        return candidates.filter { seen.insert($0).inserted }
    }
}
