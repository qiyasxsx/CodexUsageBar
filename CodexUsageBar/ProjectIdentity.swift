import Darwin
import Foundation

/// Canonical, local project identity used to serialize governor work.
///
/// `projectId` is deliberately not part of this identity. App Server may
/// expose it while the state database does not, so using it as a primary key
/// can split one worktree into two independent scheduling lanes.
enum ProjectIdentity {
    static let unresolvedKey = "codex-project:unresolved"
    static let currentSchemeVersion = 1

    static func key(forCWD cwd: String) -> String {
        guard let canonicalCWD = canonicalDirectory(cwd) else { return unresolvedKey }
        let signature = topologySignature(for: canonicalCWD)
        return cache.value(for: cwd, signature: signature) {
            resolveUncached(canonicalCWD: canonicalCWD) ?? unresolvedKey
        }
    }

    static func isResolved(_ key: String) -> Bool {
        key != unresolvedKey
    }

    /// Validates a persisted project key before it is trusted as a quarantine
    /// boundary without fresh thread discovery. A version tag alone cannot
    /// turn an arbitrary or legacy string into a canonical Git worktree root.
    static func isCanonicalWorktreeKey(_ key: String) -> Bool {
        guard key != unresolvedKey,
              let canonical = canonicalDirectory(key),
              canonical == key
        else {
            return false
        }
        return ProjectIdentity.key(forCWD: canonical) == canonical
    }

    private static func resolveUncached(canonicalCWD: String) -> String? {
        switch gitWorktreeRoot(for: canonicalCWD) {
        case let .root(root):
            return root
        case .notARepository:
            // A plain directory has no authoritative project boundary. Using
            // the cwd itself would treat `/project` and `/project/subdir` as
            // independent projects, so keep non-Git paths unresolved.
            return nil
        case .failed:
            // Falling back to a subdirectory here could let two sibling paths
            // in the same worktree run concurrently. Keep the identity
            // unresolved so callers can fail closed instead.
            return nil
        }
    }

    /// Cache signatures include the resolved cwd and every ancestor `.git`
    /// marker. Symlink retargets and nested repository topology changes thus
    /// invalidate an old project key before the next scheduling decision.
    private static func topologySignature(for canonicalCWD: String) -> String {
        var components = [canonicalCWD]
        var directory = URL(fileURLWithPath: canonicalCWD, isDirectory: true)
        while true {
            let marker = directory.appendingPathComponent(".git")
            if let attributes = try? FileManager.default.attributesOfItem(atPath: marker.path) {
                let type = (attributes[.type] as? FileAttributeType)?.rawValue ?? "unknown"
                let size = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
                let modified = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
                let inode = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
                let device = (attributes[.systemNumber] as? NSNumber)?.uint64Value ?? 0
                components.append("\(marker.path)|\(type)|\(size)|\(modified)|\(inode)|\(device)")
            } else {
                components.append("\(marker.path)|missing")
            }
            let parent = directory.deletingLastPathComponent()
            if parent.path == directory.path { break }
            directory = parent
        }
        return components.joined(separator: "\n")
    }

    private static func canonicalDirectory(_ rawPath: String) -> String? {
        guard !rawPath.isEmpty else { return nil }
        let expandedPath = NSString(string: rawPath).expandingTildeInPath
        guard let pointer = expandedPath.withCString({ realpath($0, nil) }) else {
            return nil
        }
        defer { free(pointer) }

        let path = String(cString: pointer)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory),
              isDirectory.boolValue
        else {
            return nil
        }
        return path
    }

    private enum GitResolution {
        case root(String)
        case notARepository
        case failed
    }

    private static func gitWorktreeRoot(for canonicalCWD: String) -> GitResolution {
        let process = Process()
        let standardOutput = Pipe()
        let standardError = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", canonicalCWD, "rev-parse", "--show-toplevel"]
        process.standardOutput = standardOutput
        process.standardError = standardError

        var environment = ProcessInfo.processInfo.environment
        for key in [
            "GIT_DIR",
            "GIT_WORK_TREE",
            "GIT_COMMON_DIR",
            "GIT_INDEX_FILE",
            "GIT_OBJECT_DIRECTORY",
            "GIT_ALTERNATE_OBJECT_DIRECTORIES",
            "GIT_CEILING_DIRECTORIES"
        ] {
            environment.removeValue(forKey: key)
        }
        environment["GIT_OPTIONAL_LOCKS"] = "0"
        environment["GIT_TERMINAL_PROMPT"] = "0"
        environment["LC_ALL"] = "C"
        process.environment = environment

        do {
            try process.run()
            process.waitUntilExit()
        } catch {
            return .failed
        }

        let output = String(
            data: standardOutput.fileHandleForReading.readDataToEndOfFile(),
            encoding: .utf8
        )?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let error = String(
            data: standardError.fileHandleForReading.readDataToEndOfFile(),
            encoding: .utf8
        ) ?? ""

        if process.terminationStatus == 0 {
            guard !output.isEmpty,
                  !output.contains("\n"),
                  let canonicalRoot = canonicalDirectory(output)
            else {
                return .failed
            }
            return .root(canonicalRoot)
        }
        if error.contains("not a git repository") {
            return .notARepository
        }
        return .failed
    }

    private static let cache = ProjectIdentityCache()
}

private final class ProjectIdentityCache: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: (signature: String, key: String)] = [:]

    func value(for cwd: String, signature: String, resolve: () -> String) -> String {
        lock.lock()
        if let cached = values[cwd], cached.signature == signature {
            lock.unlock()
            return cached.key
        }
        lock.unlock()

        let resolved = resolve()
        lock.lock()
        let value: String
        if let cached = values[cwd], cached.signature == signature {
            value = cached.key
        } else {
            value = resolved
            values[cwd] = (signature, resolved)
        }
        lock.unlock()
        return value
    }
}
