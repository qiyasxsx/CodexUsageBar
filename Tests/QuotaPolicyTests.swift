import Foundation

@main
struct QuotaPolicyTests {
    static let t0 = Date(timeIntervalSince1970: 1_000_000)
    static var failures = 0

    static func bucket(_ id: String = "week", used: Double, resetHours: Double = 24, durationHours: Double = 24, stale: Bool = false, valid: Bool = true) -> QuotaBucket {
        QuotaBucket(id: id, windowID: id + "-window", usedPercent: used, resetAt: t0.addingTimeInterval(resetHours * 3600), duration: durationHours * 3600, sourceLoggedAt: stale ? t0.addingTimeInterval(-601) : t0.addingTimeInterval(12 * 3600), isValid: valid)
    }
    static func check(_ condition: @autoclosure () -> Bool, _ message: String) { if !condition() { failures += 1; fputs("FAIL: \(message)\n", stderr) } }
    static func result(_ buckets: [QuotaBucket], history: [TurnDelta] = [], now: Date = t0, blocked: Bool = false, prior: GovernorObservation? = nil) -> QuotaPolicyResult { QuotaPolicy.evaluate(buckets: buckets, history: history, now: now, externalBlocked: blocked, previousObservation: prior) }

    static func main() {
        // Progress is duration-based (not a five-hour assumption); at 12/24h target is 48.75.
        let halfNow = t0.addingTimeInterval(12 * 3600)
        let half = result([bucket(used: 50)], now: halfNow)
        check(half.decision.state == .normal, "duration based progress")
        check(abs((half.decision.limitingLagPercent ?? 99) + 1.25) < 0.001, "target 97.5*progress")

        let tight = result([bucket("week", used: 10), bucket("short", used: 60, resetHours: 2, durationHours: 4)], now: t0)
        check(tight.decision.limitingBucketID == "short" && tight.decision.state == .conserve, "tightest of multiple buckets")
        check(result([bucket(used: 97.5)]).decision.state == .hold, "2.5 percent reserve holds")

        let b = bucket(used: 90)
        let deltas = [1.0, 2, 3, 4, 10].enumerated().map { i, value in TurnDelta(bucketID: "week", windowID: "week-window", resetAt: b.resetAt, recordedAt: t0.addingTimeInterval(Double(i)), percent: value) }
        check(result([b], history: deltas).decision.limitingFloorPercent == 12.5, "P90 plus reserve floor")
        check(result([bucket(used: 10)], history: Array(deltas.prefix(4))).decision.limitingFloorPercent == 6.5, "fewer than five samples use a conservative turn cost plus reserve")
        let old = TurnDelta(bucketID: "week", windowID: "week-window", resetAt: b.resetAt.addingTimeInterval(-1), recordedAt: t0, percent: 99)
        check(result([b], history: Array(deltas.prefix(4)) + [old]).decision.limitingFloorPercent == 6.5, "cross reset history excluded")

        check(result([bucket(used: 10, stale: true)]).decision.reason == "stale-data", "stale is hold")
        check(result([bucket(used: 10, valid: false)]).decision.reason == "invalid-bucket", "invalid is hold")
        check(
            result([bucket("valid", used: 10), bucket("invalid", used: 1, valid: false)]).decision.reason == "invalid-bucket",
            "one invalid declared window must hold even when another window is valid"
        )
        let expired = QuotaBucket(
            id: "expired",
            windowID: "expired-window",
            usedPercent: 1,
            resetAt: t0,
            duration: 24 * 3600,
            sourceLoggedAt: t0,
            isValid: true
        )
        check(result([expired], now: t0).decision.reason == "invalid-bucket", "a reset at or before now must hold")
        check(result([bucket(used: 10)], blocked: true).decision.reason == "external-blocked", "external block is hold")

        let conserve = result([bucket(used: 56)], now: halfNow).decision
        let normal = result([bucket(used: 55)], now: halfNow).decision
        let boost = result([bucket(used: 43.75)], now: halfNow).decision
        let sprint = result([bucket(used: 33.75)], now: halfNow).decision
        check(conserve.state == .conserve && !conserve.fast && conserve.maxActive == 1, "conserve threshold and controls")
        check(normal.state == .normal && !normal.fast && normal.maxActive == 1, "normal threshold and controls")
        check(boost.state == .boost && boost.fast && boost.maxActive == 2, "boost threshold and controls")
        check(sprint.state == .sprint && sprint.fast && sprint.maxActive == 3, "sprint threshold and controls")
        check(result([bucket(used: 48, resetHours: 10, durationHours: 24)]).decision.state == .sprint, "sprint near reset")

        let nearFloorBoost = result([bucket(used: 92, resetHours: 0.01, durationHours: 24)]).decision
        check(nearFloorBoost.state == .boost, "near-floor lag may still select a multi-slot boost speed")
        check(nearFloorBoost.maxActive == 1, "near-floor boost must fund only one conservative turn, not both slots")

        let first = result([bucket(used: 56)], now: halfNow)
        let pending = result([bucket(used: 31.75)], now: halfNow, prior: first.observation)
        check(pending.decision.state == .conserve && pending.observation.pendingState == .sprint, "transition waits for second observation")
        let advanced = result([bucket(used: 31.75)], now: halfNow.addingTimeInterval(60), prior: pending.observation)
        check(advanced.decision.state == .sprint && advanced.decision.fast && advanced.decision.maxActive == 3, "transition confirms at 60 seconds")

        let nearResetAt = t0.addingTimeInterval(10 * 3600)
        let nearDuration = 24 * 3600.0
        func nearResetBucket(lag: Double, now: Date) -> QuotaBucket {
            let progress = now.timeIntervalSince(nearResetAt.addingTimeInterval(-nearDuration)) / nearDuration
            let used = (97.5 * progress) - lag
            return QuotaBucket(
                id: "near-reset",
                windowID: "near-reset-window",
                usedPercent: used,
                resetAt: nearResetAt,
                duration: nearDuration,
                sourceLoggedAt: now,
                isValid: true
            )
        }
        let nearBoost = result([nearResetBucket(lag: 7, now: t0)], now: t0)
        let nearSprintPending = result(
            [nearResetBucket(lag: 11, now: t0.addingTimeInterval(1))],
            now: t0.addingTimeInterval(1),
            prior: nearBoost.observation
        )
        check(
            nearSprintPending.decision.state == .boost && nearSprintPending.observation.pendingState == .sprint,
            "near-reset Boost to Sprint uses the 8 percent threshold plus hysteresis"
        )
        let nearSprint = result(
            [nearResetBucket(lag: 11, now: t0.addingTimeInterval(61))],
            now: t0.addingTimeInterval(61),
            prior: nearSprintPending.observation
        )
        check(nearSprint.decision.state == .sprint, "near-reset Sprint confirms after 60 seconds")
        let nearSprintHeld = result(
            [nearResetBucket(lag: 7, now: t0.addingTimeInterval(62))],
            now: t0.addingTimeInterval(62),
            prior: nearSprint.observation
        )
        check(
            nearSprintHeld.decision.state == .sprint && nearSprintHeld.observation.pendingState == nil,
            "near-reset Sprint stays selected above the 8 percent threshold minus hysteresis"
        )
        let nearSprintExitPending = result(
            [nearResetBucket(lag: 5, now: t0.addingTimeInterval(63))],
            now: t0.addingTimeInterval(63),
            prior: nearSprintHeld.observation
        )
        check(
            nearSprintExitPending.decision.state == .sprint && nearSprintExitPending.observation.pendingState == .boost,
            "near-reset Sprint starts exiting only below the 8 percent threshold minus hysteresis"
        )
        let nearSprintExited = result(
            [nearResetBucket(lag: 5, now: t0.addingTimeInterval(123))],
            now: t0.addingTimeInterval(123),
            prior: nearSprintExitPending.observation
        )
        check(nearSprintExited.decision.state == .boost, "near-reset Sprint exit confirms after 60 seconds")

        let resetBucket = bucket(used: 50, resetHours: 12 + (61.0 / 3600))
        let reset = result([resetBucket], now: t0.addingTimeInterval(61), prior: advanced.observation)
        check(reset.decision.state == .normal && reset.observation.pendingState == nil, "reset immediately recalculates")

        let oneWindowSprint = result([bucket("week", used: 1)], now: halfNow)
        let newTightWindow = bucket("new-short", used: 80, resetHours: 14, durationHours: 4)
        let addedWindow = result(
            [bucket("week", used: 1), newTightWindow],
            now: halfNow,
            prior: oneWindowSprint.observation
        )
        check(
            addedWindow.decision.state == .conserve && addedWindow.decision.limitingBucketID == "new-short",
            "a newly declared tighter window must bypass hysteresis immediately"
        )

        if failures == 0 { print("QuotaPolicyTests passed") } else { exit(1) }
    }
}
