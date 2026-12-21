import Combine
import Foundation
import ThermalKit

/// Owns the sampler on one serial background queue; only that queue touches it.
private final class SamplerWorker {
    let queue = DispatchQueue(label: "ThermoBar.sampler", qos: .utility)
    private var sampler: ThermalSampler?
    private var samplesSinceOpen = 0

    /// Runs on `queue`. The first call enumerates SMC keys (a few hundred ms).
    /// If the SMC could not be opened, a fresh sampler is tried again every 15 samples.
    func sample() -> (ThermalSnapshot, String?) {
        if let current = sampler, current.smcError != nil, samplesSinceOpen >= 15 {
            sampler = nil
        }
        let sampler = self.sampler ?? { samplesSinceOpen = 0; return ThermalSampler() }()
        self.sampler = sampler
        samplesSinceOpen += 1
        return (sampler.sample(), sampler.smcError)
    }
}

/// Samples once per second and keeps the last 15 minutes in `history`.
/// Sampling never runs on the main thread.
@MainActor
final class ThermalMonitor: ObservableObject {
    static let interval: TimeInterval = 1

    @Published private(set) var snapshot: ThermalSnapshot?
    @Published private(set) var history = ThermalHistory()
    @Published private(set) var smcError: String?

    private let worker = SamplerWorker()
    private var timer: DispatchSourceTimer?

    init(start: Bool = true) {
        if start { self.start() }
    }

    private func start() {
        let worker = self.worker
        let timer = DispatchSource.makeTimerSource(queue: worker.queue)
        timer.schedule(deadline: .now(), repeating: Self.interval, leeway: .milliseconds(100))
        timer.setEventHandler { [weak self] in
            let (snapshot, error) = worker.sample()
            let apply: @MainActor () -> Void = { [weak self] in
                guard let self else { return }
                self.snapshot = snapshot
                self.smcError = error
                self.history.append(snapshot)
            }
            MainRunLoop.perform(apply)
        }
        timer.resume()
        self.timer = timer
    }

    /// Offscreen previews only: fills 15 minutes of made-up but plausible samples ending now,
    /// so the charts can be checked without waiting. Never used in normal runs.
    func seedPreviewHistory() {
        timer?.cancel()   // freeze: no live sample may land on top of the made-up history
        var h = ThermalHistory()
        let end = Date()
        let n = ThermalHistory.capacity
        for i in 0..<n {
            let t = Double(i)
            let load = 0.5 + 0.5 * sin(t / 70) * cos(t / 23)
            let avg = 62 + 28 * load + 2 * sin(t * 1.7)
            let peak = avg + 10 + 8 * max(0, sin(t * 0.9)) + (i % 97 == 0 ? 9 : 0)
            let gpu = 55 + 20 * (0.5 + 0.5 * sin(t / 110)) + 1.5 * sin(t * 2.3)
            let fan = 2400 + Int(2600 * max(0, load - 0.2))
            h.append(timestamp: end.addingTimeInterval(Double(i - n + 1)), cpuAvg: avg, cpuPeak: peak,
                     gpuAvg: gpu, gpuPeak: gpu + 6, fanRPMs: [fan, fan + 300])
        }
        history = h
    }
}

/// Runs work on the main thread in every common run-loop mode.
///
/// While the menu bar dashboard is open, AppKit tracks the menu in a nested run loop that does
/// not service the main dispatch queue, so `DispatchQueue.main.async` and `Task { @MainActor }`
/// wait until the menu closes. Anything the open dashboard must show goes through here.
enum MainRunLoop {
    static func perform(_ body: @escaping @MainActor () -> Void) {
        let loop = CFRunLoopGetMain()
        CFRunLoopPerformBlock(loop, CFRunLoopMode.commonModes.rawValue) {
            MainActor.assumeIsolated { body() }
        }
        CFRunLoopWakeUp(loop)
    }

    /// Like `perform`, after a delay. Invalidate the returned timer to cancel.
    @discardableResult
    static func after(_ seconds: TimeInterval, _ body: @escaping @MainActor () -> Void) -> Timer {
        let timer = Timer(timeInterval: seconds, repeats: false) { _ in MainActor.assumeIsolated { body() } }
        RunLoop.main.add(timer, forMode: .common)
        return timer
    }
}
