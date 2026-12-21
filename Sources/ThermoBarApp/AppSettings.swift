import Combine
import Foundation
import ThermalKit

enum AppLanguage: String, CaseIterable, Identifiable {
    case system, english, korean
    var id: String { rawValue }

    var isKorean: Bool {
        switch self {
        case .english: return false
        case .korean: return true
        case .system: return Locale.preferredLanguages.first?.hasPrefix("ko") ?? false
        }
    }

    /// Each language names itself, so it can be found whatever the current language is.
    var displayName: String {
        switch self {
        case .system: return tr("System (%@)", AppLanguage.systemResolved.selfName)
        case .english: return "English"
        case .korean: return "한국어"
        }
    }

    private static var systemResolved: AppLanguage {
        (Locale.preferredLanguages.first?.hasPrefix("ko") ?? false) ? .korean : .english
    }
    private var selfName: String { self == .korean ? "한국어" : "English" }
}

/// User settings. Changes apply at once and are saved to UserDefaults (never in preview runs).
@MainActor
final class AppSettings: ObservableObject {
    static let shared = AppSettings()

    @Published var language: AppLanguage {
        didSet { L10n.korean = language.isKorean; save(language.rawValue, Keys.language) }
    }
    @Published var unit: TemperatureUnit {
        didSet { save(unit.rawValue, Keys.unit) }
    }
    @Published var menuBarStyle: MenuBarStyle {
        didSet { save(menuBarStyle.rawValue, Keys.menuBarStyle) }
    }

    private enum Keys {
        static let language = "language"
        static let unit = "temperatureUnit"
        static let menuBarStyle = MenuBarStyle.defaultsKey
    }
    private let persists: Bool

    private init() {
        let args = CommandLine.arguments
        persists = !args.contains("--render-popover") && !args.contains("--render-settings")
        let defaults = UserDefaults.standard
        language = defaults.string(forKey: Keys.language).flatMap(AppLanguage.init(rawValue:)) ?? .system
        unit = defaults.string(forKey: Keys.unit).flatMap(TemperatureUnit.init(rawValue:)) ?? .celsius
        menuBarStyle = defaults.string(forKey: Keys.menuBarStyle).flatMap(MenuBarStyle.init(rawValue:)) ?? .sparkline
        // Preview-only overrides: --lang en|ko, --unit c|f (not saved).
        if !persists {
            if let i = args.firstIndex(of: "--lang"), i + 1 < args.count {
                language = args[i + 1] == "ko" ? .korean : .english
            }
            if let i = args.firstIndex(of: "--unit"), i + 1 < args.count {
                unit = args[i + 1] == "f" ? .fahrenheit : .celsius
            }
        }
        L10n.korean = language.isKorean
        // "System" follows a change of the macOS language without a restart.
        localeObserver = NotificationCenter.default.addObserver(
            forName: NSLocale.currentLocaleDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.language == .system else { return }
                L10n.korean = self.language.isKorean
                self.objectWillChange.send()
            }
        }
    }
    private var localeObserver: NSObjectProtocol?

    /// Locale for dates and numbers, matching the chosen language.
    var locale: Locale {
        switch language {
        case .system: return Locale(identifier: Locale.preferredLanguages.first ?? Locale.current.identifier)
        case .english: return Locale(identifier: "en_US")
        case .korean: return Locale(identifier: "ko_KR")
        }
    }

    private func save(_ value: String, _ key: String) {
        if persists { UserDefaults.standard.set(value, forKey: key) }
    }
}

// MARK: - Localization

/// English text is the key; Korean comes from the table below. Missing keys fall back to English.
enum L10n {
    static var korean = false
}

func tr(_ english: String) -> String {
    L10n.korean ? (koreanStrings[english] ?? english) : english
}

func tr(_ englishFormat: String, _ args: CVarArg...) -> String {
    String(format: tr(englishFormat), arguments: args)
}

private let koreanStrings: [String: String] = [
    // Modes, ranges, styles, categories
    "System Auto": "시스템 자동",
    "Manual": "수동",
    "Temp Rules": "온도 규칙",
    "1m": "1분", "5m": "5분", "15m": "15분",
    "Sparkline + Temp": "스파크라인 + 온도",
    "Compact 2-Line": "2줄 요약",
    "Minimal Text": "텍스트만",
    "CPU P-cores": "CPU 성능 코어",
    "CPU E-cores": "CPU 효율 코어",
    "Memory": "메모리",
    "Storage": "저장장치",
    "Battery": "배터리",
    "Wireless": "무선",
    "Ambient": "주변 온도",
    "Other": "기타",
    "Hottest": "최고 센서",

    // Dashboard
    "Peak %@": "피크 %@",
    "Hottest single CPU sensor (raw)": "가장 뜨거운 CPU 센서 하나의 원시값",
    "CPU avg": "CPU 평균",
    "peak": "피크",
    "Range": "범위",
    "Reading sensors…": "센서 읽는 중…",

    // Fans and control
    "No fans detected (FNum = 0). Monitoring only.": "팬이 없습니다 (FNum = 0). 온도만 표시합니다.",
    "Fan state unavailable (%@). Fan control is disabled.": "팬 상태를 읽을 수 없습니다 (%@). 팬 제어를 사용할 수 없습니다.",
    "Mode": "모드",
    "Manual and Temp Rules can only make the fans faster than macOS would, never quieter.":
        "수동과 온도 규칙은 팬을 macOS보다 빠르게만 돌릴 수 있고, 더 조용하게 만들지는 못합니다.",
    "macOS controls the fans.": "macOS가 팬을 제어합니다.",
    "Fans never run slower than macOS would; this can only speed them up.":
        "팬은 macOS가 정한 속도보다 느려지지 않습니다. 속도를 올리기만 합니다.",
    "Installing the fan helper…": "팬 헬퍼 설치 중…",
    "Connecting to the fan helper…": "팬 헬퍼에 연결 중…",
    "the fan helper is not installed": "팬 헬퍼가 설치되어 있지 않음",
    "the helper refused this app build": "헬퍼가 이 앱 빌드를 거부함",
    "Not applied: %@": "적용 안 됨: %@",
    "Reinstall…": "다시 설치…",
    "Speed": "속도",
    "Add Rule": "규칙 추가",
    "Protection: %@": "보호 동작: %@",
    "Fan %ld": "팬 %ld",
    "auto": "자동",
    "manual": "수동",
    "min %@ · max %@ rpm": "최소 %@ · 최대 %@ rpm",
    "Sensors (%ld)": "센서 (%ld)",
    "max %@": "최고 %@",
    "Source: %@": "기준: %@",
    "Dismiss": "닫기",
    "Choosing Manual or Temp Rules the first time installs a fan helper; macOS asks for your password.": "수동·온도 규칙을 처음 고르면 팬 헬퍼를 설치합니다. macOS가 암호를 묻습니다.",
    "Compares the hottest CPU/GPU sensor (smoothed) · highest match wins · none: macOS": "가장 뜨거운 CPU/GPU 센서(평활값) 기준 · 높은 규칙 우선 · 해당 없으면 macOS",
    "Rule off %@ below its temperature": "기준보다 %@ 내려가면 규칙 해제",
    "Fan %ld: %@ rpm": "팬 %ld: %@ rpm",
    "stopped": "정지",
    "Fans %@": "팬 %@",
    "-%lds": "-%ld초",
    "Preview": "미리보기",
    "Install Fan Helper…": "팬 헬퍼 설치…",
    "the helper inside the app is not signed as expected. Reinstall ThermoBar.app, then try again.": "앱 안의 헬퍼 서명이 예상과 다릅니다. ThermoBar.app을 다시 설치한 뒤 다시 시도하세요.",
    "the app bundle is incomplete. Reinstall ThermoBar.app, then try again.": "앱 번들이 손상됐습니다. ThermoBar.app을 다시 설치한 뒤 다시 시도하세요.",
    "macOS could not read the app's signature. Reinstall ThermoBar.app, then try again.": "macOS가 앱 서명을 읽지 못했습니다. ThermoBar.app을 다시 설치한 뒤 다시 시도하세요.",
    "macOS did not start the helper. Restart the Mac, then try again.": "macOS가 헬퍼를 시작하지 못했습니다. Mac을 재시동한 뒤 다시 시도하세요.",
    "the app's signature is not valid. Reinstall ThermoBar.app, then try again.": "앱 서명이 올바르지 않습니다. ThermoBar.app을 다시 설치한 뒤 다시 시도하세요.",
    "Settings…": "설정…",
    "Quit": "종료",
    "no fans": "팬 없음",

    // Helper notices and password prompts
    "Password cancelled — macOS keeps control of the fans.": "암호 입력을 취소했습니다. 팬은 macOS가 계속 제어합니다.",
    "Couldn't install the fan helper: %@": "팬 헬퍼를 설치하지 못했습니다: %@",
    "Fan helper not reachable: %@": "팬 헬퍼에 연결할 수 없습니다: %@",
    "Couldn't reinstall the fan helper: %@": "팬 헬퍼를 다시 설치하지 못했습니다: %@",
    "Couldn't remove the fan helper: %@": "팬 헬퍼를 제거하지 못했습니다: %@",
    "no answer within 10 s": "10초 안에 응답 없음",
    "helper files are missing": "헬퍼 파일이 없음",
    "ThermoBar needs your password once to install its fan helper, a small system service that sets fan speeds.":
        "ThermoBar가 팬 속도를 설정하는 작은 시스템 서비스(팬 헬퍼)를 설치하려면 암호가 한 번 필요합니다.",
    "ThermoBar wants to remove its fan helper.": "ThermoBar가 팬 헬퍼를 제거하려고 합니다.",

    // Settings window
    "ThermoBar Settings": "ThermoBar 설정",
    "General": "일반",
    "Language": "언어",
    "System (%@)": "시스템 (%@)",
    "Temperature unit": "온도 단위",
    "Celsius (°C)": "섭씨 (°C)",
    "Fahrenheit (°F)": "화씨 (°F)",
    "Menu bar": "메뉴바",
    "Style": "표시 방식",
    "Menu bar temperatures are the smoothed CPU and GPU averages.": "메뉴바 온도는 CPU·GPU 평균의 평활값입니다.",
    "Fan helper": "팬 헬퍼",
    "Status": "상태",
    "Connected": "연결됨",
    "Not installed": "설치 안 됨",
    "Connecting…": "연결 중…",
    "Unavailable: %@": "사용 불가: %@",
    "It installs when you first choose Manual or Temp Rules; macOS asks for your password once.":
        "수동 또는 온도 규칙을 처음 고를 때 설치되며, macOS가 암호를 한 번 묻습니다.",
    "Removing the helper hands the fans back to macOS.": "헬퍼를 제거하면 팬 제어가 macOS로 돌아갑니다.",
    "Reinstall Fan Helper…": "팬 헬퍼 다시 설치…",
    "Remove Fan Helper…": "팬 헬퍼 제거…",
    "About": "정보",
    "Version": "버전",
]
