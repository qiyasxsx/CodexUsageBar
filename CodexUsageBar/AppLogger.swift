import Foundation

enum AppLogger {
    private static let lock = NSLock()
    private static let maxBytes: UInt64 = 2 * 1_024 * 1_024

    static func write(_ message: String) {
        lock.lock()
        defer { lock.unlock() }

        guard let directory = try? applicationSupportDirectory() else {
            return
        }
        let fileURL = directory.appendingPathComponent("CodexUsageBar.log")
        let rotatedURL = directory.appendingPathComponent("CodexUsageBar.log.1")
        rotateIfNeeded(fileURL: fileURL, rotatedURL: rotatedURL)

        let line = "\(ISO8601DateFormatter().string(from: Date())) \(redacted(message))\n"
        guard let data = line.data(using: .utf8) else { return }

        if FileManager.default.fileExists(atPath: fileURL.path),
           let handle = try? FileHandle(forWritingTo: fileURL) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: fileURL, options: .atomic)
        }
    }

    static func applicationSupportDirectory() throws -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let directory = base.appendingPathComponent("CodexUsageBar", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private static func rotateIfNeeded(fileURL: URL, rotatedURL: URL) {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
              let size = attributes[.size] as? NSNumber,
              size.uint64Value >= maxBytes
        else {
            return
        }
        try? FileManager.default.removeItem(at: rotatedURL)
        try? FileManager.default.moveItem(at: fileURL, to: rotatedURL)
    }

    private static func redacted(_ message: String) -> String {
        message
            .replacingOccurrences(of: #"sk-[A-Za-z0-9_-]+"#, with: "sk-[REDACTED]", options: .regularExpression)
            .replacingOccurrences(
                of: #"(?i)\b(token|cookie|authorization)(?:\s*[:=]\s*|\s+)(?:bearer\s+)?[^\r\n]+"#,
                with: "$1=[REDACTED]",
                options: .regularExpression
            )
    }

    static func redactedForTesting(_ message: String) -> String {
        redacted(message)
    }
}
