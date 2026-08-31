import CryptoKit
import Foundation

enum ControllerCalibrationIdentity {
    private static let controllerBuildToken: String? = {
        guard let executableURL = Bundle.main.executableURL,
              let executableData = try? Data(contentsOf: executableURL, options: .mappedIfSafe)
        else {
            return nil
        }
        let shortVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
            ?? "unknown"
        let buildVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
            ?? "unknown"
        let digest = SHA256.hash(data: executableData).map { String(format: "%02x", $0) }.joined()
        return "controller:\(shortVersion):\(buildVersion):sha256-\(digest)"
    }()

    static func currentToken() -> String? {
        guard let codexExecutable = CodexExecutableResolver.currentIdentity() else { return nil }
        return token(for: codexExecutable)
    }

    static func token(for codexExecutable: CodexExecutableIdentity) -> String? {
        guard let desktop = CodexDesktopResolver.runningIdentity(),
              let controllerBuildToken
        else { return nil }
        return "\(desktop.calibrationToken):\(controllerBuildToken):\(codexExecutable.calibrationToken)"
    }
}

enum ControllerCalibrationInterlock {
    static var lockURL: URL {
        URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("local.codex.usagebar-controller-calibration.lock", isDirectory: true)
    }

    static var isLocked: Bool {
        FileManager.default.fileExists(atPath: lockURL.path)
    }
}
