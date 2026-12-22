import FanControlKit
import Foundation
@_spi(Privileged) import ThermalKit

// Read commands need no privileges. fan-test / fan-release write the SMC and need sudo.

func usage() -> Never {
    print("""
    usage: tbctl <command>
      status            platform, CPU/GPU summary and fans (default)
      sensors           every valid temperature sensor, grouped by category
      fans              per-fan current / min / max / target RPM and mode
      watch [seconds]   print the summary repeatedly (default every 2 s, Ctrl-C to stop)
      json              one full snapshot as JSON
      keys [prefix]     dump raw SMC keys with type, value and bytes
      hid               raw Apple Silicon HID thermal sensors (unfiltered)

    root only (sudo), for checking the write sequence on this Mac:
      fan-test <rpm> [seconds]   take every fan, hold <rpm> (clamped to min…max) for [seconds]
                                 (default 20), print each second, then hand fans back to macOS.
                                 Ctrl-C also hands them back.
      fan-release                return every fan to macOS, including leftovers from a crash
    """)
    exit(64)
}

func fmt(_ value: Double?, _ unit: String = "°C") -> String {
    value.map { String(format: "%.1f%@", $0, unit) } ?? "—"
}

func pad(_ s: String, _ width: Int) -> String {
    s.count >= width ? s : s + String(repeating: " ", count: width - s.count)
}

func printFans(_ snapshot: ThermalSnapshot, modeKey: FanModeKey?) {
    switch snapshot.fanAvailability {
    case .unknown(let reason):
        print("Fans: unknown (\(reason)) → fan control stays disabled")
        return
    case .none:
        print("Fans: none (FNum = 0) → monitoring-only mode")
        return
    case .present:
        break
    }
    let ftst = snapshot.fanTestFlag.map(String.init) ?? "absent"
    func rpm(_ v: Double?) -> String { v.map { String(format: "%5.0f", $0) } ?? "    ?" }
    print("Fans: \(snapshot.fans.count)   Ftst=\(ftst)   mode key \(modeKey?.pattern ?? "none")")
    for fan in snapshot.fans {
        print("  Fan \(fan.id)  current \(rpm(fan.currentRPM)) rpm   min \(rpm(fan.minRPM))   max \(rpm(fan.maxRPM))   target \(rpm(fan.targetRPM))   mode \(fan.mode) (\(fan.mode.rawValue))")
    }
}

func printStatus(_ snapshot: ThermalSnapshot, sampler: ThermalSampler) {
    print("Model \(snapshot.model)  platform \(snapshot.platform.rawValue)  SMC temperature keys \(sampler.temperatureKeyCount)  valid sensors now \(snapshot.sensors.count)")
    print("CPU \(fmt(snapshot.cpuCelsius))   GPU \(fmt(snapshot.gpuCelsius))")
    printFans(snapshot, modeKey: sampler.modeKey)
}

let args = Array(CommandLine.arguments.dropFirst())
let command = args.first ?? "status"

do {
    switch command {
    case "status":
        let sampler = ThermalSampler()
        if let error = sampler.smcError { print("SMC unavailable: \(error)") }
        printStatus(sampler.sample(), sampler: sampler)

    case "sensors":
        let snapshot = ThermalSampler().sample()
        for (category, readings) in snapshot.grouped() {
            let temps = readings.map(\.celsius)
            print("\n\(category.title)  (\(readings.count))  max \(fmt(temps.max()))  avg \(fmt(temps.reduce(0, +) / Double(temps.count)))")
            for reading in readings {
                print("  \(pad(reading.label, 34)) \(pad(reading.source.rawValue, 4)) \(fmt(reading.celsius))")
            }
        }

    case "fans":
        let sampler = ThermalSampler()
        printFans(sampler.sample(), modeKey: sampler.modeKey)

    case "watch":
        let interval = args.count > 1 ? (Double(args[1]) ?? 2) : 2
        let sampler = ThermalSampler()
        while true {
            let s = sampler.sample()
            let fans = s.fans.map { "F\($0.id) \($0.currentRPM.map { String(format: "%4.0f", $0) } ?? "?")rpm" }.joined(separator: "  ")
            let time = DateFormatter.localizedString(from: s.date, dateStyle: .none, timeStyle: .medium)
            print("\(time)  CPU \(fmt(s.cpuCelsius))  GPU \(fmt(s.gpuCelsius))  \(fans.isEmpty ? "no fans" : fans)")
            fflush(stdout)
            Thread.sleep(forTimeInterval: max(0.5, interval))
        }

    case "json":
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        print(String(decoding: try encoder.encode(ThermalSampler().sample()), as: UTF8.self))

    case "keys":
        let smc = try SMCConnection()
        let prefix = args.count > 1 ? args[1] : ""
        let keys = smc.allKeys().filter { $0.description.hasPrefix(prefix) }
        print("#KEY = \(smc.keyCount), listed \(keys.count)")
        for key in keys {
            guard let value = smc.readIfPresent(key) else {
                let info = try? smc.keyInfo(key)
                print("\(key)  [\(info?.type.description ?? "????")] size=\(info?.size ?? 0)  <unreadable>")
                continue
            }
            let number = value.number.map { String(format: "%.3f", $0) } ?? "-"
            print("\(key)  [\(value.info.type)] size=\(value.info.size) attr=\(String(format: "%02x", value.info.attributes))  \(number)  (\(value.hex))")
        }

    case "fan-test":
        guard args.count >= 2, let rpm = Double(args[1]) else { usage() }
        let seconds = args.count > 2 ? (Double(args[2]) ?? 20) : 20
        try runFanTest(rpm: rpm, seconds: seconds)

    case "fan-release":
        let controller = FanController(smc: try SMCConnection())
        controller.log = { print($0) }
        print("dirty before: \(controller.isDirty())")
        controller.releaseAll(force: true, confirmWithin: 10)
        print("dirty after:  \(controller.isDirty())")

    case "hid":
        for reading in HIDThermalSensors().read().sorted(by: { $0.name < $1.name }) {
            print("\(pad(reading.name, 28)) \(String(format: "%9.2f", reading.celsius)) °C")
        }

    default:
        usage()
    }
} catch {
    FileHandle.standardError.write("error: \(error)\n".data(using: .utf8)!)
    exit(1)
}

// MARK: - Fan test (root)

func runFanTest(rpm: Double, seconds: Double) throws {
    guard getuid() == 0 else {
        print("fan-test writes the SMC: run it with sudo")
        exit(77)
    }
    let controller = FanController(smc: try SMCConnection())
    let start = Date()
    controller.log = { print(String(format: "[%5.1fs] ", Date().timeIntervalSince(start)) + $0) }
    print("style \(controller.style), mode key \(controller.modeKey?.pattern ?? "none"), fans \(controller.fanCount), limits \(controller.limits.map { "\(Int($0.min))…\(Int($0.max))" })")
    guard controller.fanCount > 0 else { print("no fans"); return }

    // Ctrl-C / SIGTERM / SIGHUP / SIGQUIT: stop the test loop (and any acquire wait) within
    // ~50 ms; the loop's own exit path then hands the fans back.
    let queue = DispatchQueue(label: "fan-test")
    let stop = CancelFlag()
    var sources: [DispatchSourceSignal] = []
    for sig in [SIGINT, SIGTERM, SIGHUP, SIGQUIT] {
        signal(sig, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
        source.setEventHandler {
            print("interrupted: returning fans to macOS…")
            stop.set(true)
            controller.cancel.set(true)
        }
        source.resume()
        sources.append(source)
    }

    queue.async {
        defer {
            controller.releaseAll(confirmWithin: 10)   // long budget: measures the read-back delay
            print("released; mode now \((0..<controller.fanCount).map { controller.mode($0) ?? -1 }), dirty \(controller.isDirty())")
            for i in 0..<5 {
                Thread.sleep(forTimeInterval: 1)
                print("  +\(i + 1)s after release: actual \((0..<controller.fanCount).map { Int(controller.currentRPM($0) ?? -1) })")
            }
            exit(0)
        }
        do {
            for fan in 0..<controller.fanCount {
                let t0 = Date()
                try controller.acquire(fan)
                print(String(format: "fan %d acquired in %.2f s", fan, Date().timeIntervalSince(t0)))
            }
            let end = Date().addingTimeInterval(seconds)
            while Date() < end, !stop.isSet {
                for fan in 0..<controller.fanCount { try controller.setTarget(fan, rpm: rpm) }
                let actual = (0..<controller.fanCount).map { Int(controller.currentRPM($0) ?? -1) }
                let modes = (0..<controller.fanCount).map { controller.mode($0) ?? -1 }
                print(String(format: "[%4.0fs] target %.0f  actual %@  mode %@", Date().timeIntervalSince(start), rpm, "\(actual)", "\(modes)"))
                for _ in 0..<20 where !stop.isSet { Thread.sleep(forTimeInterval: 0.05) }
            }
        } catch {
            print("error: \(error)")
        }
    }
    dispatchMain()
}
