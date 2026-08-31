import AppKit
import Foundation

struct CodexDesktopIdentity: Equatable {
    let bundleIdentifier: String
    let buildVersion: String
    let shortVersion: String
    let processIdentifier: pid_t

    var calibrationToken: String {
        "v2:\(bundleIdentifier):\(buildVersion):\(shortVersion)"
    }

    var calibrationSessionToken: String {
        "\(calibrationToken):pid-\(processIdentifier)"
    }
}

enum CodexDesktopResolver {
    private static let supportedBundleIdentifiers = [
        "com.openai.codex",
        "com.openai.chatgpt"
    ]

    /// The AX controller must never guess between multiple supported Desktop
    /// processes. Every caller, including calibration, uses this same resolver.
    static func controlledApplication() -> NSRunningApplication? {
        let applications = supportedBundleIdentifiers
            .flatMap { NSRunningApplication.runningApplications(withBundleIdentifier: $0) }
            .filter { !$0.isTerminated }
        let unique = Dictionary(grouping: applications, by: \.processIdentifier)
            .compactMap { $0.value.first }
        return unique.count == 1 ? unique[0] : nil
    }

    static func runningIdentity() -> CodexDesktopIdentity? {
        guard let application = controlledApplication(),
              let bundleURL = application.bundleURL,
              let bundle = Bundle(url: bundleURL),
              let bundleIdentifier = bundle.bundleIdentifier,
              supportedBundleIdentifiers.contains(bundleIdentifier),
              let buildVersion = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
              !buildVersion.isEmpty
        else {
            return nil
        }
        let shortVersion = (bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
            .flatMap { $0.isEmpty ? nil : $0 }
            ?? "unknown"
        return CodexDesktopIdentity(
            bundleIdentifier: bundleIdentifier,
            buildVersion: buildVersion,
            shortVersion: shortVersion,
            processIdentifier: application.processIdentifier
        )
    }

    static func terminateOtherUsageBarApplications(timeout: TimeInterval = 5) -> Bool {
        let currentPID = ProcessInfo.processInfo.processIdentifier
        let applications = NSRunningApplication.runningApplications(
            withBundleIdentifier: "local.codex.usagebar"
        ).filter { !$0.isTerminated && $0.processIdentifier != currentPID }
        for application in applications {
            guard application.terminate() else { return false }
        }
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let remaining = NSRunningApplication.runningApplications(
                withBundleIdentifier: "local.codex.usagebar"
            ).filter { !$0.isTerminated && $0.processIdentifier != currentPID }
            if remaining.isEmpty { return true }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return NSRunningApplication.runningApplications(
            withBundleIdentifier: "local.codex.usagebar"
        ).allSatisfy { $0.isTerminated || $0.processIdentifier == currentPID }
    }

    static func otherUsageBarApplicationCount() -> Int {
        let currentPID = ProcessInfo.processInfo.processIdentifier
        return NSRunningApplication.runningApplications(
            withBundleIdentifier: "local.codex.usagebar"
        ).filter { !$0.isTerminated && $0.processIdentifier != currentPID }.count
    }
}
