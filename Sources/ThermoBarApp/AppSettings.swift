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
    /// Look for a new release on GitHub at launch and every 6 hours.
    @Published var checkForUpdates: Bool {
        didSet { if persists { UserDefaults.standard.set(checkForUpdates, forKey: Keys.checkForUpdates) } }
    }

    private enum Keys {
        static let language = "language"
        static let unit = "temperatureUnit"
        static let menuBarStyle = MenuBarStyle.defaultsKey
        static let checkForUpdates = "checkForUpdates"
    }
    private let persists: Bool

    private init() {
        let args = CommandLine.arguments
        persists = !args.contains("--render-popover") && !args.contains("--render-settings")
        let defaults = UserDefaults.standard
        language = defaults.string(forKey: Keys.language).flatMap(AppLanguage.init(rawValue:)) ?? .system
        unit = defaults.string(forKey: Keys.unit).flatMap(TemperatureUnit.init(rawValue:)) ?? .celsius
        menuBarStyle = defaults.string(forKey: Keys.menuBarStyle).flatMap(MenuBarStyle.init(rawValue:)) ?? .sparkline
        checkForUpdates = defaults.object(forKey: Keys.checkForUpdates) as? Bool ?? true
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
    "No fans detected. Monitoring only.": "팬이 없습니다. 온도만 표시합니다.",
    "ThermoBar %@ is available.": "ThermoBar %@ 버전이 나왔습니다.",
    "ThermoBar %@ is available": "ThermoBar %@ 업데이트",
    "Update": "업데이트",
    "Downloading the update…": "업데이트를 내려받는 중…",
    "Couldn't check for updates: %@": "업데이트를 확인하지 못했습니다: %@",
    "ThermoBar is up to date.": "최신 버전입니다.",
    "Move ThermoBar.app to the Applications folder, open it from there, then try again.": "ThermoBar.app을 응용 프로그램 폴더로 옮기고 거기서 연 뒤 다시 시도하세요.",
    "ThermoBar can't replace itself in %@. Download the update from GitHub instead.": "%@ 안의 ThermoBar를 바꿀 권한이 없습니다. GitHub에서 직접 내려받으세요.",
    "Update failed: %@": "업데이트 실패: %@",
    "Updated. Open ThermoBar again to finish.": "업데이트했습니다. ThermoBar를 다시 열어 주세요.",
    "After the update, macOS asks for your password once to reconnect the fan helper.": "업데이트 후 팬 헬퍼를 다시 연결하려고 암호를 한 번 묻습니다.",
    "Updates": "업데이트",
    "Emergency protection": "비상 보호",
    "The installed fan helper is older and still uses 100 °C. Reinstall it to apply this limit.": "설치된 팬 헬퍼가 이전 버전이라 아직 100°C 기준을 씁니다. 다시 설치해야 이 기준이 적용됩니다.",
    "All fans to maximum at": "모든 팬 최대 속도 기준",
    "%@ average · %@ peak": "평균 %@ · 피크 %@",
    "Applies in Manual and Temp Rules. Triggers when the hottest CPU/GPU average stays at this level for 10 s, or a single sensor stays at the peak level for 3 s. Ends after 30 s at least %@ below it with no sensor at the peak level.": "수동·온도 규칙 모드에서 동작합니다. 가장 뜨거운 CPU/GPU 평균이 이 온도에 10초, 또는 센서 하나가 피크 기준에 3초 머물면 켜집니다. 평균이 %@ 이상 내려가고 피크 기준에 닿는 센서가 없는 상태가 30초 이어지면 꺼집니다.",
    "Finish setting up the fan helper, then update again.": "팬 헬퍼 설정을 마친 뒤 다시 업데이트하세요.",
    "no usable release was found": "쓸 수 있는 릴리스가 없습니다",
    "the server answered HTTP %@": "서버 응답 HTTP %@",
    "the checksum file does not list %@": "체크섬 파일에 %@ 항목이 없습니다",
    "checksum mismatch": "체크섬이 일치하지 않습니다",
    "the downloaded app is not ThermoBar %@": "내려받은 앱이 ThermoBar %@이 아닙니다",
    "download timed out": "다운로드 시간이 초과되었습니다",
    "could not unzip the update": "업데이트 압축을 풀지 못했습니다",
    "the update's code signature is not valid": "업데이트의 코드 서명이 올바르지 않습니다",
    "Check for updates automatically": "업데이트 자동 확인",
    "Check Now": "지금 확인",
    "Checks GitHub at launch and every 6 hours. Nothing is sent but the request itself.": "실행할 때와 6시간마다 GitHub를 확인합니다. 요청 외에 아무것도 보내지 않습니다.",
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
