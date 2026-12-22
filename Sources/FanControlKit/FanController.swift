import Foundation
@_spi(Privileged) import ThermalKit

/// Thread-safe flag that aborts long waits inside `FanController` (SIGTERM, sleep).
public final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    public init() {}
    public var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
    public func set(_ newValue: Bool) { lock.lock(); value = newValue; lock.unlock() }
}

/// Owns every SMC fan write. Must run as root and from one serial queue
/// (except `cancel`, which any thread may set).
///
/// Sequences (see ARCHITECTURE.md):
/// `Md` below is the fan mode key: `F%dMd`, or `F%dmd` on M5 (see `FanModeKey`).
///
/// - acquire:  record system Tg → Md=1 directly → else Ftst=1, wait, retry Md=1 (≤ 10 s, cancellable)
/// - hold:     write Tg only while Md==1 (and Ftst still set if we set it); else release that fan
/// - release:  for every fan Tg = recorded system value (≥ Mn) → Md=0; then Ftst=0 once no fan
///             is held; then confirm Md reads 0 within one shared time budget. On M4 Pro the Md=0
///             write is accepted at once but reads back as 1 for a moment, so confirmation is by
///             reading, and fans not yet confirmed stay pending and are re-checked without blocking.
///
/// Invariant: every fan we ever wrote Md=1 (or an FS! bit) for is in `touched` until it is read
/// back as automatic, so no exit path can skip a fan. Its recorded system target stays in
/// `restoreTarget` until then, so a retried release never writes a lower target.
public final class FanController {
    public enum Style: Equatable {
        case modeKey(hasFtst: Bool)   // Apple Silicon, T2 Intel: F%dMd (+ Ftst on M-series)
        case forceMask                // older Intel: "FS! " bitmask
        case unsupported(String)
    }

    public enum ControlError: Error, CustomStringConvertible, Equatable {
        case unsupported(String)
        case acquireTimeout(fan: Int)
        case lostControl(fan: Int)
        case invalidFan(Int)
        case cancelled

        public var description: String {
            switch self {
            case .unsupported(let why): return "fan control unavailable: \(why)"
            case .acquireTimeout(let fan): return "fan \(fan): macOS did not hand over control within the timeout"
            case .lostControl(let fan): return "fan \(fan): macOS took control back"
            case .invalidFan(let fan): return "fan \(fan) does not exist"
            case .cancelled: return "cancelled"
            }
        }
    }

    public struct FanLimits: Equatable { public let min: Double; public let max: Double }

    public let smc: SMCConnection
    public let style: Style
    public let fanCount: Int
    public let limits: [FanLimits]
    public let cancel = CancelFlag()
    public var log: (String) -> Void = { _ in }

    /// Fans currently forced by us, with the system target read just before we took them.
    public private(set) var held: [Int: Double] = [:]
    /// Fans we have written a manual-mode value for and not yet released.
    public private(set) var touched: Set<Int> = []
    /// The target macOS was using before we first touched the fan; kept until confirmed released.
    private var restoreTarget: [Int: Double] = [:]
    /// Fans whose Md=0 was written but not yet read back as automatic, with the time of the write.
    private var pendingRelease: [Int: Date] = [:]
    private var ftstSetByUs = false
    /// Which keys a release writes, fixed at startup (a failed read must never change the branch).
    private enum ReleaseKeys { case modeKey(FanModeKey), forceMask, none }
    private let releaseKeys: ReleaseKeys
    private let hasFtstKey: Bool
    /// The fan mode key's spelling, fixed at startup; nil when the Mac has none.
    public let modeKey: FanModeKey?
    /// Fans force-recovered without a known system target: until macOS has driven them for a few
    /// seconds after the release is confirmed, their Tg is a leftover, not a system value.
    private var leftoverTargetUntil: [Int: Date] = [:]
    public var leftoverTargetGrace: TimeInterval = 10
    /// How long to wait for Md to read back the value we wrote.
    public var acquireConfirmWindow: TimeInterval = 1.5
    /// Pending releases are re-written at most this often by `checkPendingReleases`.
    public var pendingRewriteInterval: TimeInterval = 10

    public init(smc: SMCConnection) {
        self.smc = smc
        func present(_ key: FourCC) -> Bool { smc.isPresent(key) }
        modeKey = FanModeKey.detect(present)
        if let modeKey { releaseKeys = .modeKey(modeKey) } else { releaseKeys = present("FS! ") ? .forceMask : .none }
        hasFtstKey = present("Ftst")
        // Read the fan inventory carefully: a wrong limit would turn into a wrong RPM.
        func stable(_ key: FourCC) -> Double? {
            for _ in 0..<5 {
                if let v = smc.number(key), v.isFinite { return v }
                Thread.sleep(forTimeInterval: 0.02)
            }
            return nil
        }
        guard let count = stable("FNum").map({ Int($0) }) else {
            // Keep a fan count for recovery even when FNum is unreadable: probe mode keys directly.
            fanCount = (0..<10).filter { fan in
                FanModeKey.allCases.contains { smc.readIfPresent($0.key(fan)) != nil }
            }.count
            limits = []
            style = .unsupported("FNum unreadable")
            return
        }
        fanCount = count
        var limits: [FanLimits] = []
        var problem: String?
        for i in 0..<count {
            let lo = stable(FourCC("F\(i)Mn")), hi = stable(FourCC("F\(i)Mx"))
            guard let lo, let hi, lo > 0, hi > lo else {
                problem = "fan \(i) limits unreadable or invalid (min \(lo.map { "\($0)" } ?? "?"), max \(hi.map { "\($0)" } ?? "?"))"
                limits.append(FanLimits(min: lo ?? 0, max: hi ?? 0))
                continue
            }
            limits.append(FanLimits(min: lo, max: hi))
        }
        self.limits = limits
        if count == 0 {
            style = .unsupported("no fans")
        } else if let problem {
            style = .unsupported(problem)
        } else {
            // One probe decides both how we take fans and how we give them back.
            switch releaseKeys {
            case .modeKey: style = .modeKey(hasFtst: hasFtstKey)
            case .forceMask: style = .forceMask
            case .none: style = .unsupported("no writable fan mode key")
            }
        }
    }

    // MARK: Queries

    public var canControl: Bool {
        if case .unsupported = style { return false }
        return true
    }

    /// 1 = forced/manual, 0 = automatic (3 "system" counts as automatic), nil = unreadable.
    public func mode(_ fan: Int) -> Int? {
        if let modeKey, let raw = smc.number(modeKey.key(fan)) { return Int(raw) == 1 ? 1 : 0 }
        if let mask = smc.number("FS! ") { return Int(mask) & (1 << fan) != 0 ? 1 : 0 }
        return nil
    }

    public func currentRPM(_ fan: Int) -> Double? { smc.number(FourCC("F\(fan)Ac")) }

    /// True when the SMC still shows manual control (e.g. after a crash). Works even when the
    /// style is `.unsupported`, so startup recovery never depends on a successful inventory.
    public func isDirty() -> Bool {
        if (smc.number("Ftst") ?? 0) != 0 { return true }
        if (smc.number("FS! ") ?? 0) != 0 { return true }
        // If startup detection failed, try both spellings now, so a crash leftover is still reported.
        let spellings = modeKey.map { [$0] } ?? FanModeKey.allCases
        return (0..<max(fanCount, 1)).contains { fan in
            spellings.contains { smc.number($0.key(fan)).map { Int($0) == 1 } ?? false }
        }
    }

    /// Maps 0…100 % onto the fan's own [min, max] RPM.
    public func rpm(forPercent percent: Double, fan: Int) -> Double {
        let l = limits[fan]
        let p = Swift.min(100, Swift.max(0, percent)) / 100
        return (l.min + p * (l.max - l.min)).rounded()
    }

    // MARK: Acquire / hold

    /// Takes manual control of `fan`. On M3/M4 this can take several seconds; `cancel` aborts it.
    public func acquire(_ fan: Int, timeout: TimeInterval = 10) throws {
        // Sleep or shutdown already asked us to stop: no Md write, and no stale restoreTarget.
        if cancel.isSet { throw ControlError.cancelled }
        if case .unsupported(let why) = style { throw ControlError.unsupported(why) }
        guard fan >= 0, fan < fanCount else { throw ControlError.invalidFan(fan) }
        if held[fan] != nil, mode(fan) == 1 { return }
        // If a release is still pending, the current Tg may be ours: keep the older system value.
        let leftover = leftoverTargetUntil[fan].map { Date() < $0 } ?? false
        // Raise-only: with a leftover Tg, use the fan's actual speed rather than the minimum. It
        // errs high (still decaying from the old manual speed), never below what macOS wanted.
        let observed = leftover ? smc.number(FourCC("F\(fan)Ac")) : smc.number(FourCC("F\(fan)Tg"))
        let systemTarget = max(limits[fan].min, restoreTarget[fan] ?? observed ?? limits[fan].min)
        restoreTarget[fan] = systemTarget

        do {
            switch style {
            case .unsupported:
                return
            case .forceMask:
                touched.insert(fan)
                let mask = Int(smc.number("FS! ") ?? 0) | (1 << fan)
                try smc.write("FS! ", value: Double(mask))
            case .modeKey(let hasFtst):
                touched.insert(fan)
                let direct = writeMode(fan, 1) && waitForMode(fan, 1, within: acquireConfirmWindow)
                if !direct, mode(fan) != 1 {   // re-read: a slow latch is still a success
                    // waitForMode gives up early on cancel: that is not a timeout (no backoff).
                    if cancel.isSet { throw ControlError.cancelled }
                    guard hasFtst else { throw ControlError.acquireTimeout(fan: fan) }
                    if (smc.number("Ftst") ?? 0) != 1 {
                        try retry(10, every: 0.05) { try smc.write("Ftst", value: 1) }
                        ftstSetByUs = true
                        log("Ftst=1 written; waiting for thermalmonitord to yield")
                        try sleep(3)
                    }
                    let deadline = Date().addingTimeInterval(timeout)
                    var ok = false
                    while Date() < deadline {
                        if cancel.isSet { throw ControlError.cancelled }
                        if writeMode(fan, 1), waitForMode(fan, 1, within: 0.2) { ok = true; break }
                        try sleep(0.1)
                    }
                    guard ok || mode(fan) == 1 else { throw ControlError.acquireTimeout(fan: fan) }
                }
            }
        } catch {
            // Undo anything that may have latched late, then report.
            releaseFans([fan], confirmWithin: 1)
            throw error
        }
        pendingRelease[fan] = nil
        held[fan] = systemTarget
        log("fan \(fan): manual control acquired (system target was \(Int(systemTarget)) rpm)")
    }

    /// Writes the target RPM, clamped to [Mn, Mx]. If macOS took the fan back, releases it fully.
    public func setTarget(_ fan: Int, rpm: Double) throws {
        guard held[fan] != nil else { throw ControlError.lostControl(fan: fan) }
        guard stillInControl(fan) else {
            releaseFans([fan], confirmWithin: 1)
            throw ControlError.lostControl(fan: fan)
        }
        let l = limits[fan]
        let clamped = Swift.min(l.max, Swift.max(l.min, rpm))
        guard clamped >= l.min, clamped > 0 else { throw ControlError.unsupported("refusing target \(clamped)") }
        if let current = smc.number(FourCC("F\(fan)Tg")), abs(current - clamped) < 1 { return }
        try retry(10, every: 0.05) { try smc.write(FourCC("F\(fan)Tg"), value: clamped) }
    }

    // MARK: Release

    /// Hands every fan we touched back to macOS. Best effort: never throws, safe to repeat, never
    /// cancelled. Blocks at most about `confirmWithin` seconds (plus write retries) waiting for
    /// read-back; fans not confirmed by then stay pending for `checkPendingReleases`.
    /// With `force`, also clears manual state this process did not create (startup recovery).
    public func releaseAll(force: Bool = false, confirmWithin: TimeInterval = 1.5) {
        let fans = force ? Set(0..<max(fanCount, 1)) : touched.union(held.keys)
        if force {
            for fan in fans where restoreTarget[fan] == nil { leftoverTargetUntil[fan] = .distantFuture }
            // Unreadable counts as set, but only where the key exists at all.
            if hasFtstKey, (smc.number("Ftst") ?? 1) != 0 { ftstSetByUs = true }
        }
        if force, (smc.number("FS! ") ?? 0) != 0 { try? smc.write("FS! ", value: 0) }
        releaseFans(fans, confirmWithin: confirmWithin)
    }

    /// Non-blocking follow-up for releases that were written but not yet confirmed:
    /// one read per pending fan, and a rewrite at most every `pendingRewriteInterval`.
    public func checkPendingReleases(now: Date = Date()) {
        for (fan, written) in pendingRelease {
            if isAutomatic(fan) {
                confirmReleased(fan, after: now.timeIntervalSince(written))
            } else if now.timeIntervalSince(written) >= pendingRewriteInterval {
                log("fan \(fan): still not back under system control; writing the release again")
                writeRelease(fan, now: now)
            }
        }
        for fan in touched where held[fan] == nil && pendingRelease[fan] == nil { writeRelease(fan, now: now) }
        if !ftstSetByUs || !held.isEmpty { return }
        clearFtstIfIdle()
    }

    private func releaseFans(_ fans: Set<Int>, confirmWithin budget: TimeInterval) {
        guard !fans.isEmpty else { clearFtstIfIdle(); return }
        let start = Date()
        // 1. Write every fan first, so the confirmation wait is shared rather than per fan.
        for fan in fans.sorted() {
            held[fan] = nil
            touched.insert(fan)   // tracked until read back as automatic, even in force recovery
            writeRelease(fan, now: start)
        }
        // 2. Ftst does not wait for Md read-back: thermalmonitord may need it cleared to reclaim.
        clearFtstIfIdle()
        // 3. Confirm within one shared budget.
        let deadline = start.addingTimeInterval(budget)
        var waiting = fans.filter { pendingRelease[$0] != nil }
        while true {
            for fan in waiting where isAutomatic(fan) {
                confirmReleased(fan, after: Date().timeIntervalSince(start))
            }
            waiting = waiting.filter { pendingRelease[$0] != nil }
            if waiting.isEmpty || Date() >= deadline { break }
            Thread.sleep(forTimeInterval: 0.05)
        }
        if !waiting.isEmpty {
            log("fans \(waiting.sorted()): release written, not yet read back as automatic; will keep checking")
        }
    }

    /// True while anything we changed is not yet confirmed back to macOS.
    public var needsCleanup: Bool { !held.isEmpty || !touched.isEmpty || ftstSetByUs }

    /// Writes Tg = recorded system target (never below Mn) and Md=0 (or clears the FS! bit).
    /// Confirmation is only ever by reading the mode back as automatic.
    private func writeRelease(_ fan: Int, now: Date) {
        switch releaseKeys {
        case .modeKey(let modeKey):
            let floor = limits.indices.contains(fan) ? limits[fan].min : 0
            // Unknown system target (e.g. startup recovery): do not lower the current one.
            let restore = max(floor, restoreTarget[fan] ?? smc.number(FourCC("F\(fan)Tg")) ?? floor)
            if restore > 0 { try? smc.write(FourCC("F\(fan)Tg"), value: restore) }
            if (try? retryUncancellable(10, every: 0.05) { try smc.write(modeKey.key(fan), value: 0) }) == nil {
                log("fan \(fan): FAILED to write Md=0; will retry")
            }
            pendingRelease[fan] = now
        case .forceMask:
            if let mask = smc.number("FS! ") {
                try? smc.write("FS! ", value: Double(Int(mask) & ~(1 << fan)))
            }
            pendingRelease[fan] = now
        case .none:
            confirmReleased(fan, after: 0)   // no manual-mode key exists: nothing was ever forced
        }
    }

    private func isAutomatic(_ fan: Int) -> Bool {
        guard let m = mode(fan) else { return false }
        return m == 0
    }

    private func confirmReleased(_ fan: Int, after seconds: TimeInterval) {
        guard touched.contains(fan) || pendingRelease[fan] != nil else { return }
        touched.remove(fan)
        pendingRelease[fan] = nil
        restoreTarget[fan] = nil
        // The leftover grace is one-shot: only the release that follows a forced (startup)
        // recovery may leave a Tg that is not macOS's. After a normal release Tg is the value we
        // restored, so the next acquire must read it.
        if leftoverTargetUntil[fan] == .distantFuture {
            leftoverTargetUntil[fan] = Date().addingTimeInterval(leftoverTargetGrace)
        } else {
            leftoverTargetUntil[fan] = nil
        }
        log(String(format: "fan %d: returned to system control (read back after %.2f s)", fan, seconds))
    }

    /// Clears Ftst once we drive no fan. It does not wait for Md read-back (see releaseFans).
    private func clearFtstIfIdle() {
        guard hasFtstKey else { ftstSetByUs = false; return }
        guard held.isEmpty, ftstSetByUs else { return }
        // Only a successful read of 0 ends the duty; an unreadable Ftst is retried.
        if let value = smc.number("Ftst"), value == 0 { ftstSetByUs = false; return }
        if (try? retryUncancellable(10, every: 0.05) { try smc.write("Ftst", value: 0) }) != nil {
            ftstSetByUs = false
            log("Ftst=0 written; thermalmonitord owns the fans")
        } else {
            log("FAILED to clear Ftst; will retry")
        }
    }

    // MARK: Helpers

    private func stillInControl(_ fan: Int) -> Bool {
        guard mode(fan) == 1 else { return false }
        if case .modeKey(true) = style, ftstSetByUs, (smc.number("Ftst") ?? 0) != 1 { return false }
        return true
    }

    private func writeMode(_ fan: Int, _ value: Double) -> Bool {
        guard let modeKey else { return false }
        return (try? smc.write(modeKey.key(fan), value: value)) != nil
    }

    private func waitForMode(_ fan: Int, _ value: Int, within seconds: TimeInterval, cancellable: Bool = true) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        repeat {
            if mode(fan) == value { return true }
            if cancellable, cancel.isSet { return false }
            Thread.sleep(forTimeInterval: 0.05)
        } while Date() < deadline
        return false
    }

    /// Sleeps in small steps so a cancel request is honoured within ~50 ms.
    private func sleep(_ seconds: TimeInterval) throws {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if cancel.isSet { throw ControlError.cancelled }
            Thread.sleep(forTimeInterval: 0.05)
        }
        if cancel.isSet { throw ControlError.cancelled }
    }

    private func retry(_ attempts: Int, every delay: TimeInterval, _ body: () throws -> Void) throws {
        var lastError: Error = ControlError.cancelled
        for _ in 0..<attempts {
            if cancel.isSet { throw ControlError.cancelled }
            do { try body(); return } catch {
                lastError = error
                if case SMCError.notPrivileged = error { throw error }   // retrying will not help
                Thread.sleep(forTimeInterval: delay)
            }
        }
        throw lastError
    }

    /// Release paths must finish even while cancel is set.
    private func retryUncancellable(_ attempts: Int, every delay: TimeInterval, _ body: () throws -> Void) throws {
        var lastError: Error = ControlError.cancelled
        for _ in 0..<attempts {
            do { try body(); return } catch {
                lastError = error
                if case SMCError.notPrivileged = error { throw error }
                Thread.sleep(forTimeInterval: delay)
            }
        }
        throw lastError
    }
}
