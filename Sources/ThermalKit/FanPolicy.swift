import Foundation

/// Which temperature a rule watches.
public enum TemperatureSource: String, Codable, CaseIterable, Sendable {
    case cpu, gpu, hottest

    public var title: String {
        switch self {
        case .cpu: return "CPU"
        case .gpu: return "GPU"
        case .hottest: return "Hottest"
        }
    }
}

/// "When <source> reaches <threshold> °C, run every fan at <percent> %."
public struct TemperatureRule: Codable, Identifiable, Equatable, Sendable {
    public var id: UUID
    public var enabled: Bool
    public var source: TemperatureSource
    public var threshold: Double
    /// 0 % = the fan's minimum RPM, 100 % = its maximum RPM.
    public var percent: Double

    public init(id: UUID = UUID(), enabled: Bool = true, source: TemperatureSource, threshold: Double, percent: Double) {
        self.id = id
        self.enabled = enabled
        self.source = source
        self.threshold = threshold
        self.percent = percent
    }
}

/// What the user asked for. Sent from the app to the helper as JSON.
public struct FanPolicy: Codable, Equatable, Sendable {
    public enum Mode: String, Codable, CaseIterable, Sendable { case systemAuto, fixed, rules }

    public var mode: Mode
    public var fixedPercent: Double
    public var rules: [TemperatureRule]
    /// A triggered rule stays on until the temperature drops this far below its threshold.
    public var hysteresis: Double
    /// Emergency protection: the smoothed CPU/GPU temperature at which every fan goes to maximum.
    /// The raw-peak limit is this + 10 and the clear level this − 5 (see `SafetyGovernor`).
    public var emergencyLimit: Double

    public init(mode: Mode = .systemAuto, fixedPercent: Double = 50,
                rules: [TemperatureRule] = FanPolicy.defaultRules, hysteresis: Double = 4,
                emergencyLimit: Double = FanPolicy.defaultEmergencyLimit) {
        self.mode = mode
        self.fixedPercent = fixedPercent
        self.rules = rules
        self.hysteresis = hysteresis
        self.emergencyLimit = emergencyLimit
    }

    /// Policies saved or sent before `emergencyLimit` existed decode with the default.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        mode = try c.decode(Mode.self, forKey: .mode)
        fixedPercent = try c.decode(Double.self, forKey: .fixedPercent)
        rules = try c.decode([TemperatureRule].self, forKey: .rules)
        hysteresis = try c.decode(Double.self, forKey: .hysteresis)
        emergencyLimit = try c.decodeIfPresent(Double.self, forKey: .emergencyLimit) ?? Self.defaultEmergencyLimit
    }

    public static let defaultEmergencyLimit: Double = 100
    /// Whole degrees only. Above 105 (115 raw) the override would come too late to matter.
    public static let emergencyLimitRange: ClosedRange<Double> = 95...105

    public static let maxRules = 8
    public static let thresholdRange: ClosedRange<Double> = 40...105
    public static let hysteresisRange: ClosedRange<Double> = 1...10

    /// Nil when anything is out of range. The helper rejects such policies outright,
    /// so a bad or hostile client cannot crash it or set nonsense targets.
    public func validated() -> FanPolicy? {
        let percentOK: (Double) -> Bool = { $0.isFinite && (0...100).contains($0) }
        guard percentOK(fixedPercent),
              hysteresis.isFinite, Self.hysteresisRange.contains(hysteresis),
              emergencyLimit.isFinite, Self.emergencyLimitRange.contains(emergencyLimit),
              emergencyLimit == emergencyLimit.rounded(),
              rules.count <= Self.maxRules,
              Set(rules.map(\.id)).count == rules.count,
              rules.allSatisfy({ percentOK($0.percent) && $0.threshold.isFinite && Self.thresholdRange.contains($0.threshold) })
        else { return nil }
        return self
    }

    public static let defaultRules: [TemperatureRule] = [
        TemperatureRule(source: .cpu, threshold: 80, percent: 40),
        TemperatureRule(source: .cpu, threshold: 90, percent: 70),
        TemperatureRule(source: .gpu, threshold: 85, percent: 60),
    ]
}

/// The temperatures a decision is based on (already smoothed by the caller).
public struct ThermalInputs: Equatable, Sendable {
    public var cpu: Double?
    public var gpu: Double?
    public init(cpu: Double?, gpu: Double?) { self.cpu = cpu; self.gpu = gpu }

    public func value(for source: TemperatureSource) -> Double? {
        switch source {
        case .cpu: return cpu
        case .gpu: return gpu
        case .hottest: return [cpu, gpu].compactMap { $0 }.max()
        }
    }
}

/// Decision for every fan in one control tick.
public enum FanCommand: Equatable, Sendable {
    case systemAuto
    case percent(Double, reason: String)
    case maximum(reason: String)
}

/// Evaluates rules with hysteresis. Pure apart from the set of currently active rules.
public struct RuleEngine: Sendable {
    public private(set) var active: Set<UUID> = []

    public init() {}

    public mutating func reset() { active.removeAll() }

    /// Highest triggered rule wins. No triggered rule → macOS keeps control.
    public mutating func command(policy: FanPolicy, inputs: ThermalInputs) -> FanCommand {
        switch policy.mode {
        case .systemAuto:
            reset()
            return .systemAuto
        case .fixed:
            reset()
            return .percent(policy.fixedPercent, reason: "manual \(Int(policy.fixedPercent))%")
        case .rules:
            var best: TemperatureRule?
            for rule in policy.rules where rule.enabled {
                guard let t = inputs.value(for: rule.source) else { active.remove(rule.id); continue }
                let wasActive = active.contains(rule.id)
                let on = wasActive ? t > rule.threshold - policy.hysteresis : t >= rule.threshold
                if on {
                    active.insert(rule.id)
                    if best == nil || rule.percent > best!.percent { best = rule }
                } else {
                    active.remove(rule.id)
                }
            }
            // Forget rules that were deleted or disabled.
            active.formIntersection(policy.rules.filter(\.enabled).map(\.id))
            guard let rule = best else { return .systemAuto }
            return .percent(rule.percent, reason: "\(rule.source.title) ≥ \(Int(rule.threshold))° → \(Int(rule.percent))%")
        }
    }
}

/// Emergency protection, evaluated before the user's policy on every tick.
///
/// Apple Silicon P-cores touch 95–106 °C in normal bursts (measured on M4 Pro), so the trigger
/// uses a smoothed value held for a while, plus an instant ceiling above normal peaks. The action never reduces cooling: fans go to maximum.
public struct SafetyGovernor: Sendable {
    public enum State: Equatable, Sendable {
        case normal
        case emergency(reason: String)
        /// No usable CPU temperature: hand control back to macOS, which has its own sensors.
        case sensorLoss
    }

    public var smoothedLimit: Double = FanPolicy.defaultEmergencyLimit
    public var sustainSeconds: TimeInterval = 10
    /// Raw peak tier: the hottest sensor must stay at or above this for `peakSustainSeconds`.
    public var instantLimit: Double = FanPolicy.defaultEmergencyLimit + 10
    public var peakSustainSeconds: TimeInterval = 3
    /// Clearing: smoothed at or below this, and no raw peak at `instantLimit`, for `clearAfter`.
    public var clearBelow: Double = FanPolicy.defaultEmergencyLimit - 5
    public var clearAfter: TimeInterval = 30
    public var sensorLossAfter: TimeInterval = 5

    public private(set) var state: State = .normal
    private var aboveSince: Date?
    private var peakAboveSince: Date?
    private var belowSince: Date?
    private var missingSince: Date?

    public init(limit: Double = FanPolicy.defaultEmergencyLimit) { setLimit(limit) }

    /// The user's emergency limit (already validated to 95…105): raw peak at limit + 10,
    /// clear at limit − 5. Timers and state are kept, so a change never drops an emergency.
    public mutating func setLimit(_ limit: Double) {
        smoothedLimit = limit
        instantLimit = limit + 10
        clearBelow = limit - 5
    }

    /// Forget timers and state, e.g. when the loop stops driving the fans.
    public mutating func reset() {
        state = .normal
        aboveSince = nil
        peakAboveSince = nil
        belowSince = nil
        missingSince = nil
    }

    public mutating func update(smoothedCPU: Double?, instantCPU: Double?, now: Date) -> State {
        guard let smoothed = smoothedCPU, let instant = instantCPU else {
            // An unobserved interval never counts toward clearing an emergency. The trigger timers
            // are kept on purpose (fail-safe): a short read gap inside a real overheat must not
            // restart the 3 s / sustain count.
            belowSince = nil
            missingSince = missingSince ?? now
            if now.timeIntervalSince(missingSince!) >= sensorLossAfter { state = .sensorLoss }
            return state
        }
        missingSince = nil
        if state == .sensorLoss { state = .normal }

        // Raw peak tier: not smoothed, but a single-sample spike is ignored.
        if instant >= instantLimit {
            peakAboveSince = peakAboveSince ?? now
        } else {
            peakAboveSince = nil
        }
        if let since = peakAboveSince, now.timeIntervalSince(since) >= peakSustainSeconds {
            state = .emergency(reason: "peak \(Int(instant))° ≥ \(Int(instantLimit))° for \(Int(peakSustainSeconds)) s")
        } else if smoothed >= smoothedLimit {
            aboveSince = aboveSince ?? now
            if now.timeIntervalSince(aboveSince!) >= sustainSeconds {
                state = .emergency(reason: "average \(Int(smoothed))° ≥ \(Int(smoothedLimit))° for \(Int(sustainSeconds)) s")
            }
        } else {
            aboveSince = nil
        }

        if case .emergency = state {
            // Clearing needs the average down AND no raw peak at the limit: a peak still at or
            // above the raw limit restarts the cool-down timer.
            if smoothed <= clearBelow, instant < instantLimit {
                belowSince = belowSince ?? now
                if now.timeIntervalSince(belowSince!) >= clearAfter { state = .normal; belowSince = nil }
            } else {
                belowSince = nil
            }
        }
        return state
    }
}

/// Exponential moving average with a time constant, robust to irregular sampling.
public struct Smoother: Sendable {
    public var timeConstant: TimeInterval
    /// A missing sample keeps the last value only this long (a power-gated GPU sensor must not
    /// freeze a hot reading forever).
    public var staleAfter: TimeInterval
    public private(set) var value: Double?
    private var last: Date?

    public mutating func reset() { value = nil; last = nil }

    public init(timeConstant: TimeInterval, staleAfter: TimeInterval = 5) {
        self.timeConstant = timeConstant
        self.staleAfter = staleAfter
    }

    public mutating func add(_ sample: Double?, at now: Date) -> Double? {
        guard let sample else {
            if let t = last, now.timeIntervalSince(t) > staleAfter { value = nil; last = nil }
            return value
        }
        if let v = value, let t = last {
            let alpha = 1 - exp(-max(0, now.timeIntervalSince(t)) / timeConstant)
            value = v + alpha * (sample - v)
        } else {
            value = sample
        }
        last = now
        return value
    }
}
