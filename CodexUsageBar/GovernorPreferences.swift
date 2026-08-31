import Foundation

@MainActor
final class GovernorPreferences: ObservableObject {
    @Published private(set) var isManagedModeEnabled: Bool
    @Published private(set) var pauseUntil: Date?
    @Published private(set) var isControllerCalibrated: Bool

    private let defaults: UserDefaults
    private let calibrationIdentityProvider: () -> String?
    private let managedKey = "governor.managedModeEnabled"
    private let pauseKey = "governor.pauseUntil"
    private let calibrationVersionKey = "governor.controllerCalibrationVersion"
    private let calibrationAccountKey = "governor.controllerCalibrationAccountFingerprint"

    init(
        defaults: UserDefaults = .standard,
        calibrationIdentityProvider: @escaping () -> String? = {
            ControllerCalibrationIdentity.currentToken()
        }
    ) {
        self.defaults = defaults
        self.calibrationIdentityProvider = calibrationIdentityProvider
        self.isManagedModeEnabled = defaults.bool(forKey: managedKey)
        self.pauseUntil = defaults.object(forKey: pauseKey) as? Date
        // Account identity arrives only after a full account/read. Never show
        // or authorize a persisted calibration before that owner is verified.
        self.isControllerCalibrated = false
        clearExpiredPauseIfNeeded()
    }

    var isTemporarilyPaused: Bool {
        guard let pauseUntil else { return false }
        return pauseUntil > Date()
    }

    var canAct: Bool {
        isManagedModeEnabled && !isTemporarilyPaused && !ControllerCalibrationInterlock.isLocked
    }

    var isCalibrationInterlocked: Bool { ControllerCalibrationInterlock.isLocked }

    func setManagedModeEnabled(_ enabled: Bool) {
        isManagedModeEnabled = enabled
        defaults.set(enabled, forKey: managedKey)
        if !enabled {
            clearPause()
        }
    }

    func toggleManagedMode() {
        setManagedModeEnabled(!isManagedModeEnabled)
    }

    func pauseForThirtyMinutes() {
        guard isManagedModeEnabled else { return }
        let date = Date().addingTimeInterval(30 * 60)
        pauseUntil = date
        defaults.set(date, forKey: pauseKey)
    }

    func clearPause() {
        pauseUntil = nil
        defaults.removeObject(forKey: pauseKey)
    }

    func clearExpiredPauseIfNeeded(now: Date = Date()) {
        if let pauseUntil, pauseUntil <= now {
            clearPause()
        }
    }

    func markControllerCalibrated(accountFingerprint: String) {
        guard let currentIdentity = calibrationIdentityProvider() else {
            clearControllerCalibration()
            return
        }
        defaults.set(currentIdentity, forKey: calibrationVersionKey)
        defaults.set(accountFingerprint, forKey: calibrationAccountKey)
        isControllerCalibrated = true
    }

    func clearControllerCalibration() {
        defaults.removeObject(forKey: calibrationVersionKey)
        defaults.removeObject(forKey: calibrationAccountKey)
        isControllerCalibrated = false
    }

    func refreshControllerCalibration(accountFingerprint: String?) {
        _ = validatedControllerCalibrationToken(accountFingerprint: accountFingerprint)
    }

    @discardableResult
    func validatedControllerCalibrationToken(accountFingerprint: String?) -> String? {
        let currentIdentity = calibrationIdentityProvider()
        let calibrated = currentIdentity != nil
            && accountFingerprint != nil
            && defaults.string(forKey: calibrationVersionKey) == currentIdentity
            && defaults.string(forKey: calibrationAccountKey) == accountFingerprint
        if isControllerCalibrated != calibrated {
            isControllerCalibrated = calibrated
        }
        return calibrated ? currentIdentity : nil
    }
}
