import Foundation

/// A quota window reported by the provider. Percentages are in the inclusive 0...100 range.
struct QuotaBucket: Equatable {
    let id: String
    let windowID: String
    let usedPercent: Double
    let resetAt: Date
    let duration: TimeInterval
    let sourceLoggedAt: Date
    let isValid: Bool
}

/// A completed turn's usage increase. `windowID` and `resetAt` deliberately make
/// reset boundaries explicit instead of inferring them from timestamps.
struct TurnDelta: Equatable, Codable {
    let accountFingerprint: String?
    let bucketID: String
    let windowID: String
    let resetAt: Date
    let recordedAt: Date
    let percent: Double

    init(
        accountFingerprint: String? = nil,
        bucketID: String,
        windowID: String,
        resetAt: Date,
        recordedAt: Date,
        percent: Double
    ) {
        self.accountFingerprint = accountFingerprint
        self.bucketID = bucketID
        self.windowID = windowID
        self.resetAt = resetAt
        self.recordedAt = recordedAt
        self.percent = percent
    }
}

enum GovernorState: String, Equatable {
    case hold = "Hold"
    case conserve = "Conserve"
    case normal = "Normal"
    case boost = "Boost"
    case sprint = "Sprint"
}

struct QuotaPolicyConfig: Equatable {
    var reservePercent = 2.5
    var minimumFloorPercent = 4.0
    var defaultTurnCostPercent = 4.0
    var staleAfter: TimeInterval = 10 * 60
    var transitionInterval: TimeInterval = 60
    var exitHysteresisPercent = 2.0
    var sprintResetWindow: TimeInterval = 12 * 60 * 60

    static let `default` = QuotaPolicyConfig()
}

struct GovernorDecision: Equatable {
    let state: GovernorState
    let fast: Bool
    let maxActive: Int
    let limitingBucketID: String?
    let limitingLagPercent: Double?
    let limitingFloorPercent: Double?
    let reason: String
}

/// Persist this compact value between observations. It contains no hidden clock,
/// so evaluation remains deterministic and straightforward to test.
struct GovernorObservation: Equatable {
    let decision: GovernorDecision
    let pendingState: GovernorState?
    let pendingSince: Date?
    let resetAtByBucket: [String: Date]
}

struct QuotaPolicyResult: Equatable {
    let decision: GovernorDecision
    let observation: GovernorObservation
}

enum QuotaPolicy {
    static func evaluate(
        buckets: [QuotaBucket],
        history: [TurnDelta],
        now: Date,
        externalBlocked: Bool = false,
        previousObservation: GovernorObservation? = nil,
        config: QuotaPolicyConfig = .default
    ) -> QuotaPolicyResult {
        let currentResetAt = Dictionary(uniqueKeysWithValues: buckets.map { ($0.id, $0.resetAt) })
        let resetChanged = previousObservation.map { old in
            Set(old.resetAtByBucket.keys) != Set(currentResetAt.keys)
                || old.resetAtByBucket.contains { id, priorReset in currentResetAt[id] != priorReset }
        } ?? false

        let invalidBucket = buckets.first { !isStructurallyValid($0) || $0.resetAt <= now }
        let stale = buckets.contains { now.timeIntervalSince($0.sourceLoggedAt) > config.staleAfter }

        let raw: GovernorDecision
        let sprintEntryLag: Double
        if externalBlocked {
            raw = hold(reason: "external-blocked")
            sprintEntryLag = 15
        } else if buckets.isEmpty {
            raw = hold(reason: "no-valid-bucket")
            sprintEntryLag = 15
        } else if let invalidBucket {
            raw = hold(reason: "invalid-bucket", bucket: invalidBucket, history: history, config: config, now: now)
            sprintEntryLag = 15
        } else if stale {
            raw = hold(reason: "stale-data")
            sprintEntryLag = 15
        } else if let exhausted = buckets.first(where: { bucket in
            bucket.usedPercent >= 100 || (100 - bucket.usedPercent) <= floor(for: bucket, history: history, config: config)
        }) {
            raw = hold(reason: "reserve-floor", bucket: exhausted, history: history, config: config, now: now)
            sprintEntryLag = 15
        } else {
            let scored = buckets.map { bucket -> (QuotaBucket, Double, Double) in
                let progress = min(1, max(0, now.timeIntervalSince(bucket.resetAt.addingTimeInterval(-bucket.duration)) / bucket.duration))
                let lag = (97.5 * progress) - bucket.usedPercent
                return (bucket, lag, floor(for: bucket, history: history, config: config))
            }
            let limiting = scored.min { $0.1 < $1.1 }!
            let state = state(for: limiting.1, resetAt: limiting.0.resetAt, now: now, config: config)
            raw = decision(state: state, bucketID: limiting.0.id, lag: limiting.1, floor: limiting.2, reason: "lag")
            sprintEntryLag = limiting.0.resetAt.timeIntervalSince(now) <= config.sprintResetWindow ? 8 : 15
        }

        let selected: GovernorDecision
        let pending: GovernorState?
        let pendingSince: Date?
        if raw.state == .hold || previousObservation == nil || resetChanged {
            selected = raw
            pending = nil
            pendingSince = nil
        } else {
            let previous = previousObservation!.decision
            let candidate = hysteresisTarget(
                current: previous.state,
                raw: raw.state,
                lag: raw.limitingLagPercent,
                sprintEntryLag: sprintEntryLag,
                config: config
            )
            if candidate == previous.state {
                selected = previous
                pending = nil
                pendingSince = nil
            } else if previousObservation!.pendingState == candidate,
                      let since = previousObservation!.pendingSince,
                      now.timeIntervalSince(since) >= config.transitionInterval {
                selected = raw
                pending = nil
                pendingSince = nil
            } else {
                selected = previous
                pending = candidate
                pendingSince = previousObservation!.pendingState == candidate ? previousObservation!.pendingSince : now
            }
        }

        let capacityCapped = capConcurrency(
            selected,
            buckets: buckets,
            history: history,
            config: config
        )
        let observation = GovernorObservation(decision: capacityCapped, pendingState: pending, pendingSince: pendingSince, resetAtByBucket: currentResetAt)
        return QuotaPolicyResult(decision: capacityCapped, observation: observation)
    }

    private static func isStructurallyValid(_ bucket: QuotaBucket) -> Bool {
        bucket.isValid && !bucket.id.isEmpty && !bucket.windowID.isEmpty && bucket.duration > 0 && bucket.usedPercent.isFinite && bucket.usedPercent >= 0 && bucket.usedPercent <= 100
    }

    private static func turnCost(for bucket: QuotaBucket, history: [TurnDelta], config: QuotaPolicyConfig) -> Double {
        let samples = history.compactMap { item -> Double? in
            guard item.bucketID == bucket.id, item.windowID == bucket.windowID, item.resetAt == bucket.resetAt,
                  item.percent.isFinite, item.percent > 0 else { return nil }
            return item.percent
        }.sorted()
        guard samples.count >= 5 else { return config.defaultTurnCostPercent }
        return samples[Int(ceil(Double(samples.count) * 0.9)) - 1]
    }

    private static func reserveBuffer(for bucket: QuotaBucket, history: [TurnDelta], config: QuotaPolicyConfig) -> Double {
        let cost = turnCost(for: bucket, history: history, config: config)
        return max(config.reservePercent, config.minimumFloorPercent - cost)
    }

    private static func floor(for bucket: QuotaBucket, history: [TurnDelta], config: QuotaPolicyConfig) -> Double {
        reserveBuffer(for: bucket, history: history, config: config)
            + turnCost(for: bucket, history: history, config: config)
    }

    /// Caps the state's nominal concurrency by the number of complete turns
    /// that every quota window can still fund. The coordinator subtracts all
    /// currently active/reserved turns from this total before dispatching, so
    /// a Boost/Sprint batch cannot spend the same headroom two or three times.
    private static func capConcurrency(
        _ decision: GovernorDecision,
        buckets: [QuotaBucket],
        history: [TurnDelta],
        config: QuotaPolicyConfig
    ) -> GovernorDecision {
        let nominalControls = controls(for: decision.state)
        guard decision.state != .hold, nominalControls.maxActive > 0 else { return decision }

        let safeCapacity = buckets.map { bucket -> Int in
            let remaining = 100 - bucket.usedPercent
            let cost = turnCost(for: bucket, history: history, config: config)
            let reserve = reserveBuffer(for: bucket, history: history, config: config)
            guard cost.isFinite, cost > 0 else { return 0 }

            var slots = 0
            while slots < nominalControls.maxActive,
                  remaining > reserve + (cost * Double(slots + 1)) {
                slots += 1
            }
            return slots
        }.min() ?? 0

        return GovernorDecision(
            state: decision.state,
            fast: nominalControls.fast,
            maxActive: min(nominalControls.maxActive, safeCapacity),
            limitingBucketID: decision.limitingBucketID,
            limitingLagPercent: decision.limitingLagPercent,
            limitingFloorPercent: decision.limitingFloorPercent,
            reason: decision.reason
        )
    }

    private static func state(for lag: Double, resetAt: Date, now: Date, config: QuotaPolicyConfig) -> GovernorState {
        if lag >= 15 || (resetAt.timeIntervalSince(now) <= config.sprintResetWindow && lag >= 8) { return .sprint }
        if lag >= 5 { return .boost }
        if lag >= -7 { return .normal }
        return .conserve
    }

    private static func hysteresisTarget(
        current: GovernorState,
        raw: GovernorState,
        lag: Double?,
        sprintEntryLag: Double,
        config: QuotaPolicyConfig
    ) -> GovernorState {
        guard let lag, current != raw else { return raw }
        let h = config.exitHysteresisPercent
        switch current {
        case .hold: return raw
        case .conserve:
            if raw == .sprint { return lag >= sprintEntryLag + h ? raw : .conserve }
            return lag >= -7 + h ? raw : .conserve
        case .normal:
            if raw == .conserve { return lag < -7 - h ? raw : .normal }
            if raw == .sprint { return lag >= sprintEntryLag + h ? raw : .normal }
            if raw == .boost { return lag >= 5 + h ? raw : .normal }
            return raw
        case .boost:
            if raw == .sprint { return lag >= sprintEntryLag + h ? raw : .boost }
            if raw == .normal || raw == .conserve { return lag < 5 - h ? raw : .boost }
            return raw
        case .sprint:
            return lag < sprintEntryLag - h ? raw : .sprint
        }
    }

    private static func hold(reason: String, bucket: QuotaBucket? = nil, history: [TurnDelta] = [], config: QuotaPolicyConfig = .default, now: Date = .distantPast) -> GovernorDecision {
        decision(state: .hold, bucketID: bucket?.id, lag: nil, floor: bucket.map { floor(for: $0, history: history, config: config) }, reason: reason)
    }

    private static func decision(state: GovernorState, bucketID: String?, lag: Double?, floor: Double?, reason: String) -> GovernorDecision {
        let selectedControls = controls(for: state)
        return GovernorDecision(state: state, fast: selectedControls.fast, maxActive: selectedControls.maxActive, limitingBucketID: bucketID, limitingLagPercent: lag, limitingFloorPercent: floor, reason: reason)
    }

    private static func controls(for state: GovernorState) -> (fast: Bool, maxActive: Int) {
        switch state {
        case .hold: return (false, 0)
        case .conserve: return (false, 1)
        case .normal: return (false, 1)
        case .boost: return (true, 2)
        case .sprint: return (true, 3)
        }
    }
}
