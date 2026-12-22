import Foundation
@_spi(Privileged) import ThermalKit

/// The decision loop shared by the root helper and the sudo CLI.
/// Call every method from one serial queue.
public final class ControlLoop {
    public let controller: FanController
    private let sampler: ThermalSampler
    public var log: (String) -> Void { didSet { controller.log = log } }

    public private(set) var policy = FanPolicy()
    private var engine = RuleEngine()
    private var governor = SafetyGovernor()
    private var emergencySince: Date?
    private var emergencyIsSensorLoss = false
    private var cpuSmoother = Smoother(timeConstant: 4)
    private var gpuSmoother = Smoother(timeConstant: 4)

    private var appliedPercent: Double?
    private var lastRaise = Date.distantPast
    /// After macOS takes a fan back, wait before trying again (30 s → 2 min → 5 min).
    private var backoffUntil: Date?
    private var backoffStep = 0
    private static let backoffSteps: [TimeInterval] = [30, 120, 300]
    /// Lowering speed waits this long after the last raise, so fans do not hunt.
    public var lowerDwell: TimeInterval = 15

    /// Set once on shutdown: no further tick may take a fan.
    public private(set) var terminated = false
    public private(set) var decision = "System Auto"
    public private(set) var emergency: String?
    public private(set) var lastError: String?

    public init(smc: SMCConnection, log: @escaping (String) -> Void = { _ in }) {
        self.controller = FanController(smc: smc)
        self.sampler = ThermalSampler()
        self.log = log
        controller.log = log
    }

    public func setPolicy(_ policy: FanPolicy) {
        if policy != self.policy { log("policy: \(policy.mode.rawValue)") }
        if policy.emergencyLimit != self.policy.emergencyLimit {
            log("emergency limit: \(Int(policy.emergencyLimit))° average, \(Int(policy.emergencyLimit) + 10)° peak")
        }
        governor.setLimit(policy.emergencyLimit)
        // No governor reset here: switching Manual <-> Temp Rules during an emergency must not
        // drop protection. The governor resets only when the loop stops driving the fans.
        self.policy = policy
        backoffUntil = nil
        backoffStep = 0
    }

    /// Final release for process exit. After this, `tick` never acquires again.
    public func terminate() {
        terminated = true
        if emergency != nil {
            log("emergency off: helper exiting")
            emergency = nil
            emergencySince = nil
        }
        releaseAll()
    }

    /// Releases held fans (blocking briefly), or only re-checks pending releases (non-blocking).
    private func ensureReleased() {
        if !controller.held.isEmpty {
            releaseAll()
        } else if controller.needsCleanup {
            controller.checkPendingReleases()
        }
    }

    /// Hands everything back to macOS and forgets transient state.
    public func releaseAll(force: Bool = false, confirmWithin: TimeInterval = 1.5) {
        controller.releaseAll(force: force, confirmWithin: confirmWithin)
        engine.reset()
        appliedPercent = nil
        decision = "System Auto"
    }

    /// One control step. `sessionActive` is false when no client holds a valid lease.
    public func tick(sessionActive: Bool, now: Date = Date()) {
        if terminated { return }
        guard sessionActive, policy.mode != .systemAuto, controller.canControl else {
            ensureReleased()
            engine.reset()
            governor.reset()
            cpuSmoother.reset()
            gpuSmoother.reset()
            if emergency != nil {
                log("emergency off: fan control stopped, macOS has the fans")
                emergencySince = nil
            }
            emergency = nil
            if case .unsupported(let why) = controller.style, sessionActive, policy.mode != .systemAuto {
                decision = "System Auto (\(why))"
            } else {
                decision = sessionActive ? "System Auto" : "System Auto (app not connected)"
            }
            return
        }

        if controller.held.isEmpty, controller.needsCleanup { controller.checkPendingReleases(now: now) }
        let snapshot = sampler.sample()
        let cpu = cpuSmoother.add(snapshot.cpuCelsius, at: now)
        let gpu = gpuSmoother.add(snapshot.gpuCelsius, at: now)

        // Protection watches the hotter of CPU and GPU, so a GPU-bound load is covered too.
        let hottestSmoothed = [cpu, gpu].compactMap { $0 }.max()
        let hottestInstant = [snapshot.cpuCelsius, snapshot.gpuCelsius].compactMap { $0 }.max()
        let command: FanCommand
        let previous = emergency.map { _ in emergencyIsSensorLoss }
        defer { logEmergencyChange(from: previous, now: now, cpu: cpu, gpu: gpu, peak: hottestInstant) }
        switch governor.update(smoothedCPU: hottestSmoothed, instantCPU: hottestInstant, now: now) {
        case .sensorLoss:
            emergencyIsSensorLoss = true
            emergency = "no CPU/GPU temperature: macOS keeps control"
            command = .systemAuto
        case .emergency(let reason):
            emergencyIsSensorLoss = false
            emergency = reason
            command = .maximum(reason: reason)
        case .normal:
            emergency = nil
            command = engine.command(policy: policy, inputs: ThermalInputs(cpu: cpu, gpu: gpu))
        }
        apply(command, now: now)
    }

    /// One line when protection starts, changes kind (overheat ↔ sensor loss) or ends, so its
    /// frequency can be measured from the helper log. `previous`: nil = none, else whether it was
    /// sensor loss. Temperatures are °C: smoothed CPU and GPU, and the raw peak.
    private func logEmergencyChange(from previous: Bool?, now: Date, cpu: Double?, gpu: Double?, peak: Double?) {
        func t(_ value: Double?) -> String { value.map { String(format: "%.1f°", $0) } ?? "—" }
        let temps = "avg CPU \(t(cpu)) GPU \(t(gpu)), peak \(t(peak))"
        let lasted = emergencySince.map { " after \(Int(now.timeIntervalSince($0))) s" } ?? ""
        let current = emergency.map { _ in emergencyIsSensorLoss }
        switch (previous, current) {
        case (nil, .some):
            emergencySince = now
            log("emergency on: \(emergency ?? ""); \(temps)")
        case (.some, nil):
            emergencySince = nil
            log("emergency off\(lasted); \(temps)")
        case (.some(let was), .some(let isNow)) where was != isNow:
            emergencySince = now
            log("emergency changed\(lasted): \(emergency ?? ""); \(temps)")
        default:
            break
        }
    }

    private func apply(_ command: FanCommand, now: Date) {
        let percent: Double
        switch command {
        case .systemAuto:
            ensureReleased()
            appliedPercent = nil
            decision = "System Auto"
            return
        case .maximum(let reason):
            percent = 100
            decision = "Maximum (\(reason))"
        case .percent(let p, let reason):
            // Hold a higher speed for a while before stepping down.
            if let current = appliedPercent, p < current, now.timeIntervalSince(lastRaise) < lowerDwell {
                percent = current
            } else {
                percent = p
            }
            decision = reason
        }
        if let until = backoffUntil {
            if now < until {
                // Invariant: nothing is held while we are not driving the fans.
                ensureReleased()
                decision = "System Auto (macOS reclaimed the fans; retry in \(Int(until.timeIntervalSince(now))) s)"
                return
            }
            backoffUntil = nil
        }

        for fan in 0..<controller.fanCount {
            do {
                if controller.held[fan] == nil { try controller.acquire(fan) }
                // Raise-only: never below what macOS itself was asking for when we took over.
                let floor = controller.held[fan] ?? 0
                try controller.setTarget(fan, rpm: max(floor, controller.rpm(forPercent: percent, fan: fan)))
            } catch {
                lastError = "\(error)"
                log("fan \(fan): \(error)")
                switch error {
                case FanController.ControlError.cancelled:
                    releaseAll()
                case SMCError.notPrivileged, FanController.ControlError.unsupported:
                    releaseAll()
                default:
                    // Lost control, timeout or a write error: give every fan back and wait.
                    startBackoff(now)
                }
                return
            }
        }
        if (appliedPercent ?? -1) < percent { lastRaise = now }
        appliedPercent = percent
        if controller.held.count == controller.fanCount { backoffStep = 0; lastError = nil }
    }

    private func startBackoff(_ now: Date) {
        let delay = Self.backoffSteps[min(backoffStep, Self.backoffSteps.count - 1)]
        backoffStep += 1
        backoffUntil = now.addingTimeInterval(delay)
        releaseAll()
        log("backing off \(Int(delay)) s before taking the fans again")
    }

    public func status() -> HelperStatus {
        let style: String
        switch controller.style {
        case .modeKey(let hasFtst):
            let key = controller.modeKey?.pattern ?? "mode key"
            style = hasFtst ? "\(key) + Ftst" : key
        case .forceMask: style = "FS! mask"
        case .unsupported(let why): style = "unsupported: \(why)"
        }
        return HelperStatus(
            protocolVersion: HelperConstants.protocolVersion, controlStyle: style, policyMode: policy.mode,
            decision: decision, emergency: emergency, lostControlUntil: backoffUntil.flatMap { $0 > Date() ? $0 : nil }, lastError: lastError,
            fans: (0..<controller.fanCount).map { fan in
                HelperStatus.Fan(id: fan, held: controller.held[fan] != nil,
                                 targetRPM: controller.smc.number(FourCC("F\(fan)Tg")))
            }
        )
    }
}
