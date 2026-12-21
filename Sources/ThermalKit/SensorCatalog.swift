import Foundation

public enum Platform: String, Sendable, Codable {
    case appleSilicon
    case intel

    /// Hardware, not process, architecture: a Rosetta-translated build still reports Apple Silicon.
    public static let current: Platform = {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        let ok = sysctlbyname("hw.optional.arm64", &value, &size, nil, 0) == 0
        return ok && value == 1 ? .appleSilicon : .intel
    }()

    public static var modelIdentifier: String {
        var size = 0
        sysctlbyname("hw.model", nil, &size, nil, 0)
        var buffer = [CChar](repeating: 0, count: max(size, 1))
        sysctlbyname("hw.model", &buffer, &size, nil, 0)
        return String(cString: buffer)
    }
}

public enum SensorCategory: String, CaseIterable, Sendable, Codable {
    case cpuPerformance, cpuEfficiency, cpu, gpu, soc, memory, storage, battery, wireless, ambient, other

    public var title: String {
        switch self {
        case .cpuPerformance: return "CPU P-cores"
        case .cpuEfficiency: return "CPU E-cores"
        case .cpu: return "CPU"
        case .gpu: return "GPU"
        case .soc: return "SoC"
        case .memory: return "Memory"
        case .storage: return "Storage"
        case .battery: return "Battery"
        case .wireless: return "Wireless"
        case .ambient: return "Ambient"
        case .other: return "Other"
        }
    }

    /// Categories that drive the single "CPU" number in the menu bar and the fan curve.
    public var isCPU: Bool { self == .cpuPerformance || self == .cpuEfficiency || self == .cpu }
}

/// Maps raw sensor identities to categories.
///
/// Apple Silicon SMC key families were confirmed on an M4 Pro (Mac16,8) with a 20 s all-core
/// CPU load: `Tp` (+47 °C, P-cores), `Te` (+6 °C, E-cores), `Tg` (+2 °C, heat soak only → GPU).
/// Families that were not exercised stay in `.other` or a broad category rather than a guessed name.
public enum SensorCatalog {
    /// Readings outside this range are placeholders (power-gated cores report -4…5 °C,
    /// `PMU tdev*` reports about -9200 °C) and are dropped.
    public static let plausibleRange: ClosedRange<Double> = 10...130

    /// Power-gated Apple Silicon core sensors also report a bit-exact 40.0 (float 0x42200000),
    /// in groups of three, alongside the -4.0 / 0 / 1.5 / 2.2 / 5.2 sentinels (observed on M4 Pro).
    /// Those core keys are continuous floats, so an exact 40.000000 there is a placeholder.
    /// Quantized sensors (battery 0.1 °C, NAND 1 °C, ioft 0.5 °C) legitimately read 40.0, so the
    /// rule is applied only when `coreFloatKey` is true.
    public static func isValid(_ celsius: Double, coreFloatKey: Bool = false) -> Bool {
        guard plausibleRange.contains(celsius) else { return false }
        if coreFloatKey, celsius == 40.0 { return false }
        return true
    }

    /// SMC families whose `flt ` keys are per-core die sensors that emit placeholders when gated.
    public static func isCoreFamily(_ key: String) -> Bool {
        ["Tp", "Te", "Tf"].contains(String(key.prefix(2)))
    }

    /// - Parameter hasTpFamily: whether this machine exposes any `Tp*` key. M3 has none and
    ///   reports cores under `Tf*` instead (per exelban/stats key tables; not verified on M3 hardware).
    public static func category(forSMCKey key: String, platform: Platform, hasTpFamily: Bool = true) -> SensorCategory? {
        guard key.hasPrefix("T"), key.count == 4 else { return nil }
        let family = String(key.prefix(2))
        switch platform {
        case .appleSilicon:
            if !hasTpFamily, family == "Tf" {
                // M3 layout: Tf0x/Tf4x/Tf9x CPU, Tf1x/Tf2x GPU. Unknown sub-ranges count as generic CPU.
                let third = key[key.index(key.startIndex, offsetBy: 2)]
                return third == "1" || third == "2" ? .gpu : .cpu
            }
            switch family {
            case "Tp": return .cpuPerformance
            case "Te": return .cpuEfficiency
            case "Tg": return .gpu
            // Ts0P/Ts1P read ~30 °C and do not follow CPU load: not SoC sensors.
            case "Ts": return key.hasSuffix("P") ? .other : .soc
            case "TB": return .battery
            case "TH": return .storage
            case "TW": return .wireless
            default: return .other
            }
        case .intel:
            switch family {
            case "TC": return .cpu
            case "TG": return .gpu
            case "Tm", "TM": return .memory
            case "TH": return .storage
            case "TB": return .battery
            case "TW": return .wireless
            case "TA": return .ambient
            default: return .other
            }
        }
    }

    public static func category(forHIDName name: String) -> SensorCategory {
        let lower = name.lowercased()
        if lower.hasPrefix("pacc") { return .cpuPerformance }   // M1/M2 "pACC MTR Temp Sensor…"
        if lower.hasPrefix("eacc") { return .cpuEfficiency }    // M1/M2 "eACC MTR Temp Sensor…"
        if lower.hasPrefix("gpu") { return .gpu }
        if lower.contains("tdie") || lower.hasPrefix("soc") { return .soc }
        if lower.contains("nand") { return .storage }
        if lower.contains("battery") { return .battery }
        return .other
    }

    /// Readable label. SMC keys keep their code because Apple does not publish their meaning.
    public static func label(forSMCKey key: String, category: SensorCategory) -> String {
        "\(category.title) · \(key)"
    }
}
