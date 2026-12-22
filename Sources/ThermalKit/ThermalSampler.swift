import Foundation

public struct SensorReading: Identifiable, Hashable, Sendable, Codable {
    public enum Source: String, Sendable, Codable { case smc, hid }

    public let id: String          // "smc:Tp0D" / "hid:PMU tdie1"
    public let label: String
    public let category: SensorCategory
    public let source: Source
    public let celsius: Double
}

public enum FanMode: Int, Sendable, Codable {
    case auto = 0
    case forced = 1
    /// Apple Silicon "system" state (thermalmonitord in charge). Automatic for every UI purpose.
    case system = 3
    case unknown = -1

    public var isAutomatic: Bool { self == .auto || self == .system }
}

/// One fan. RPM fields are nil when that key could not be read this sample;
/// the fan is still listed so a transient read error never looks like a missing fan.
public struct FanStatus: Identifiable, Hashable, Sendable, Codable {
    public let id: Int
    public let currentRPM: Double?
    public let minRPM: Double?
    public let maxRPM: Double?
    public let targetRPM: Double?
    public let mode: FanMode
}

/// Whether the machine has fans. Only a successfully read `FNum == 0` means fanless.
public enum FanAvailability: Equatable, Sendable, Codable {
    case unknown(String)   // SMC unavailable or FNum unreadable: do not claim "no fans"
    case none              // FNum read as 0 → monitoring-only
    case present(Int)
}

public struct ThermalSnapshot: Sendable, Codable {
    public let date: Date
    public let platform: Platform
    public let model: String
    public let sensors: [SensorReading]
    public let fanAvailability: FanAvailability
    public let fans: [FanStatus]
    /// SMC "Ftst" (Apple Silicon fan unlock flag), nil when absent.
    public let fanTestFlag: Int?

    public init(date: Date, platform: Platform, model: String, sensors: [SensorReading],
                fanAvailability: FanAvailability, fans: [FanStatus], fanTestFlag: Int?) {
        self.date = date
        self.platform = platform
        self.model = model
        self.sensors = sensors
        self.fanAvailability = fanAvailability
        self.fans = fans
        self.fanTestFlag = fanTestFlag
    }

    public var hasFans: Bool {
        if case .present(let n) = fanAvailability { return n > 0 }
        return false
    }

    /// Hottest valid CPU core; falls back to the SoC die sensors when every core is power-gated.
    public var cpuCelsius: Double? {
        max(in: sensors.filter { $0.category.isCPU }) ?? max(in: sensors.filter { $0.category == .soc })
    }

    public var gpuCelsius: Double? { max(in: sensors.filter { $0.category == .gpu }) }

    public func grouped() -> [(SensorCategory, [SensorReading])] {
        let groups = Dictionary(grouping: sensors, by: \.category)
        return SensorCategory.allCases.compactMap { category in
            groups[category].map { (category, $0.sorted { $0.label.localizedStandardCompare($1.label) == .orderedAscending }) }
        }
    }

    /// Mean of all valid CPU sensors; falls back to the SoC sensors like `cpuCelsius`.
    public var cpuAverage: Double? {
        mean(of: sensors.filter { $0.category.isCPU }) ?? mean(of: sensors.filter { $0.category == .soc })
    }

    public var gpuAverage: Double? { mean(of: sensors.filter { $0.category == .gpu }) }

    private func max(in readings: [SensorReading]) -> Double? { readings.map(\.celsius).max() }
    private func mean(of readings: [SensorReading]) -> Double? {
        readings.isEmpty ? nil : readings.map(\.celsius).reduce(0, +) / Double(readings.count)
    }
}

/// Collects one snapshot of every temperature and fan value. Read-only; safe without root.
///
/// Not thread-safe by design: own one instance per polling queue.
public final class ThermalSampler {
    public let platform: Platform
    private let smc: SMCConnection?
    private let hid: HIDThermalSensors?
    private let temperatureKeys: [(key: FourCC, category: SensorCategory, coreFloat: Bool)]
    private let fanAvailability: FanAvailability
    /// `F%dMd` or, on M5, `F%dmd`; nil on older Intel Macs (`FS! ` mask) and fanless Macs.
    public let modeKey: FanModeKey?
    public let smcError: String?

    public init(platform: Platform = .current) {
        self.platform = platform
        var error: String?
        let smc: SMCConnection?
        do { smc = try SMCConnection() } catch let e {
            smc = nil
            error = String(describing: e)
        }
        self.smc = smc
        self.smcError = error
        self.hid = platform == .appleSilicon ? HIDThermalSensors() : nil

        // Enumerate once: ~3000 keys on Apple Silicon, then poll only temperature keys.
        let allKeys = smc?.allKeys() ?? []
        let hasTp = allKeys.contains { $0.description.hasPrefix("Tp") }
        self.temperatureKeys = allKeys.compactMap { key in
            let name = key.description
            guard let category = SensorCatalog.category(forSMCKey: name, platform: platform, hasTpFamily: hasTp),
                  let info = try? smc?.keyInfo(key),
                  ["flt ", "sp78", "ioft", "fp88"].contains(info.type.description)
            else { return nil }
            let coreFloat = platform == .appleSilicon && info.type.description == "flt " && SensorCatalog.isCoreFamily(name)
            return (key, category, coreFloat)
        }

        if let smc {
            self.fanAvailability = Self.fanAvailability(smc)
        } else {
            self.fanAvailability = .unknown(error ?? "SMC unavailable")
        }
        self.modeKey = smc.flatMap { smc in FanModeKey.detect { smc.isPresent($0) } }
    }

    /// A missing `FNum` with no fan-0 speed key means a fanless Mac (MacBook Air), not an error.
    /// Any other failure keeps the SMC's own reason, so a report from an untested Mac says why.
    static func fanAvailability(_ smc: SMCConnection) -> FanAvailability {
        do {
            let value = try smc.read("FNum")
            guard let count = value.number else { return .unknown("FNum has unexpected type \(value.info.type)") }
            return count >= 1 ? .present(Int(count)) : .none
        } catch SMCError.keyNotFound {
            do {
                _ = try smc.read("F0Ac")
                return .unknown("FNum missing, but F0Ac present")
            } catch SMCError.keyNotFound {
                return .none
            } catch {
                return .unknown("FNum missing, F0Ac unreadable: \(error)")
            }
        } catch {
            return .unknown("FNum unreadable: \(error)")
        }
    }

    public var temperatureKeyCount: Int { temperatureKeys.count }

    public func sample() -> ThermalSnapshot {
        ThermalSnapshot(
            date: Date(),
            platform: platform,
            model: Platform.modelIdentifier,
            sensors: readSMCTemperatures() + readHIDTemperatures(),
            fanAvailability: fanAvailability,
            fans: readFans(),
            fanTestFlag: smc?.number("Ftst").map { Int($0) }
        )
    }

    private func readSMCTemperatures() -> [SensorReading] {
        guard let smc else { return [] }
        return temperatureKeys.compactMap { entry in
            guard let celsius = smc.number(entry.key),
                  SensorCatalog.isValid(celsius, coreFloatKey: entry.coreFloat)
            else { return nil }
            let key = entry.key.description
            return SensorReading(
                id: "smc:\(key)",
                label: SensorCatalog.label(forSMCKey: key, category: entry.category),
                category: entry.category, source: .smc, celsius: celsius
            )
        }
    }

    /// HID exposes several identical sensor names (one per PMU); keep the hottest per name.
    private func readHIDTemperatures() -> [SensorReading] {
        guard let hid else { return [] }
        var hottest: [String: Double] = [:]
        for reading in hid.read() where SensorCatalog.isValid(reading.celsius) {
            hottest[reading.name] = Swift.max(hottest[reading.name] ?? -.infinity, reading.celsius)
        }
        return hottest.map { name, celsius in
            SensorReading(id: "hid:\(name)", label: name, category: SensorCatalog.category(forHIDName: name),
                          source: .hid, celsius: celsius)
        }
    }

    private func readFans() -> [FanStatus] {
        guard let smc, case .present(let count) = fanAvailability else { return [] }
        // Older Intel Macs have no F%dMd; forced mode is the "FS! " bitmask (bit n = fan n).
        let forcedMask = modeKey != nil ? nil : smc.number("FS! ").map { Int($0) }
        return (0..<count).map { index in
            let mode: FanMode
            if let modeKey {
                mode = smc.number(modeKey.key(index)).flatMap { FanMode(rawValue: Int($0)) } ?? .unknown
            } else if let mask = forcedMask {
                mode = mask & (1 << index) != 0 ? .forced : .auto
            } else {
                mode = .unknown
            }
            return FanStatus(
                id: index,
                currentRPM: smc.number(FourCC("F\(index)Ac")),
                minRPM: smc.number(FourCC("F\(index)Mn")),
                maxRPM: smc.number(FourCC("F\(index)Mx")),
                targetRPM: smc.number(FourCC("F\(index)Tg")),
                mode: mode
            )
        }
    }
}
