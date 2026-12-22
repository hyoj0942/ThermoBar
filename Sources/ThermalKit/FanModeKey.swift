import Foundation

/// The SMC key that switches a fan between system and manual control.
/// M1–M4 and T2 Intel Macs spell it `F%dMd` (measured on M4 Pro: 0 auto, 1 manual, 3 system).
/// M5 firmware spells it `F%dmd` (lowercase). An M5 Max report shows it writable and reading 0 while
/// macOS drives the fans; 1 = manual comes from public reports and is not measured here yet.
/// SMC keys are case-sensitive, so the spelling is probed.
public enum FanModeKey: String, CaseIterable, Sendable, Equatable {
    case upper = "Md"
    case lower = "md"

    public func key(_ fan: Int) -> FourCC { FourCC("F\(fan)\(rawValue)") }

    /// The key pattern for logs and status, e.g. `F%dmd`.
    public var pattern: String { "F%d\(rawValue)" }

    /// The spelling fan 0 answers to, `F0Md` first so Macs that already worked keep their path.
    /// `present` should already retry transient read failures.
    public static func detect(_ present: (FourCC) -> Bool) -> FanModeKey? {
        allCases.first { present($0.key(0)) }
    }
}
