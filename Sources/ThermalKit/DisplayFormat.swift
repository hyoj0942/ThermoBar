import Foundation

/// Display unit. Everything is measured, stored and compared in Celsius; only text changes.
public enum TemperatureUnit: String, CaseIterable, Identifiable, Sendable {
    case celsius, fahrenheit

    public var id: String { rawValue }
    public var symbol: String { self == .celsius ? "°C" : "°F" }

    /// An absolute temperature in this unit.
    public func value(_ celsius: Double) -> Double {
        self == .celsius ? celsius : celsius * 9 / 5 + 32
    }

    /// A temperature difference (e.g. hysteresis) in this unit.
    public func delta(_ celsius: Double) -> Double {
        self == .celsius ? celsius : celsius * 9 / 5
    }

    public func celsius(from value: Double) -> Double {
        self == .celsius ? value : (value - 32) * 5 / 9
    }

    /// "88°" (rounded), or "—" when there is no reading.
    public func degrees(_ celsius: Double?) -> String {
        guard let celsius, celsius.isFinite else { return "—" }
        return "\(Int(value(celsius).rounded()))°"
    }
}

/// Status text from the helper is English with Celsius values ("CPU ≥ 80° → 40%"). The helper
/// is not changed for display; the app rewrites the text it shows. Tests feed this function
/// the strings that `RuleEngine`, `SafetyGovernor` and `ControlLoop` actually produce.
public enum HelperText {
    public static func display(_ text: String, unit: TemperatureUnit, korean: Bool) -> String {
        var result = renumberFans(convertDegrees(text, unit: unit))
        if korean { result = translate(result) }
        return result
    }

    /// Every "<number>°" in helper text is an absolute temperature.
    static func convertDegrees(_ text: String, unit: TemperatureUnit) -> String {
        guard unit != .celsius else { return text }
        return replace(#"(-?\d+(?:\.\d+)?)°"#, in: text) { groups in
            "\(Int(unit.value(Double(groups[1]) ?? 0).rounded()))°"
        }
    }

    /// The helper counts fans from 0; the UI says "Fan 1", "Fan 2".
    static func renumberFans(_ text: String) -> String {
        replace(#"\bfan (\d+)\b"#, in: text) { groups in "Fan \((Int(groups[1]) ?? 0) + 1)" }
    }

    /// Exact helper phrases (sentences and fragments) and their Korean text.
    private static let phrases: [String: String] = [
        "System Auto": "시스템 자동",
        "app not connected": "앱 연결 안 됨",
        "no fans": "팬 없음",
        "FNum unreadable": "FNum을 읽을 수 없음",
        "no writable fan mode key": "쓸 수 있는 팬 모드 키 없음",
        "no CPU/GPU temperature: macOS keeps control": "CPU/GPU 온도를 읽을 수 없음: macOS가 제어",
        "cancelled": "취소됨",
        "invalid policy": "잘못된 정책",
        "policy values out of range": "정책 값이 범위를 벗어남",
    ]

    /// Patterns, tried in order; `$n` are capture groups, `{n}` are groups translated recursively.
    private static let patterns: [(pattern: String, template: String)] = [
        (#"^Maximum \((.*)\)$"#, "최대 ({1})"),
        (#"^System Auto \(macOS reclaimed the fans; retry in (\d+) s\)$"#, "시스템 자동 (macOS가 팬을 되찾음, $1초 후 다시 시도)"),
        (#"^System Auto \((.*)\)$"#, "시스템 자동 ({1})"),
        (#"^fan control unavailable: (.*)$"#, "팬 제어 불가: {1}"),
        (#"^Fan (\d+): macOS did not hand over control within the timeout$"#, "팬 $1: macOS가 제한 시간 안에 제어를 넘기지 않음"),
        (#"^Fan (\d+): macOS took control back$"#, "팬 $1: macOS가 제어를 되찾음"),
        (#"^Fan (\d+) does not exist$"#, "팬 $1 없음"),
        (#"^Fan (\d+) limits unreadable or invalid \((.*)\)$"#, "팬 $1 속도 한계를 읽을 수 없거나 잘못됨 ($2)"),
        (#"^refusing target (.*)$"#, "목표값 $1 거부"),
        (#"^manual (\d+)%$"#, "수동 $1%"),
        (#"^peak (\S+) ≥ (\S+) for (\d+) s$"#, "피크 $1 ≥ $2, $3초 지속"),
        (#"^average (\S+) ≥ (\S+) for (\d+) s$"#, "평균 $1 ≥ $2, $3초 지속"),
        (#"^Hottest ≥ (.*)$"#, "최고 센서 ≥ $1"),
    ]

    static func translate(_ text: String) -> String {
        if let exact = phrases[text] { return exact }
        let range = NSRange(location: 0, length: (text as NSString).length)
        for rule in patterns {
            let regex = try! NSRegularExpression(pattern: rule.pattern)
            guard let match = regex.firstMatch(in: text, range: range) else { continue }
            let ns = text as NSString
            var out = rule.template
            for i in stride(from: match.numberOfRanges - 1, through: 1, by: -1) {
                let group = match.range(at: i).location == NSNotFound ? "" : ns.substring(with: match.range(at: i))
                out = out.replacingOccurrences(of: "{\(i)}", with: translate(group))
                    .replacingOccurrences(of: "$\(i)", with: group)
            }
            return out
        }
        return text   // unknown (e.g. a raw SMC error): show as is
    }

    private static func replace(_ pattern: String, in text: String, with transform: ([String]) -> String) -> String {
        let regex = try! NSRegularExpression(pattern: pattern)
        let ns = text as NSString
        var out = ""
        var cursor = 0
        for match in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            out += ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            let groups = (0..<match.numberOfRanges).map {
                match.range(at: $0).location == NSNotFound ? "" : ns.substring(with: match.range(at: $0))
            }
            out += transform(groups)
            cursor = match.range.location + match.range.length
        }
        return out + ns.substring(from: cursor)
    }
}
