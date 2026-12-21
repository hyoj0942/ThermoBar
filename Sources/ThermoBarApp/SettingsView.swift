import AppKit
import Combine
import SwiftUI
import ThermalKit

/// Settings window: opened from the popover footer. Accessory apps have no app menu, so this is a
/// plain window we own (SwiftUI's Settings scene cannot be opened reliably from a menu bar item).
@MainActor
final class SettingsWindowController {
    static let shared = SettingsWindowController()
    private var window: NSWindow?
    private var cancellable: AnyCancellable?

    func show() {
        if window == nil {
            let host = NSHostingController(rootView: SettingsView())
            let window = NSWindow(contentViewController: host)
            window.styleMask = [.titled, .closable]
            window.isReleasedWhenClosed = false
            // Open over a full-screen app instead of switching Spaces.
            window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
            window.center()
            self.window = window
            cancellable = AppSettings.shared.$language.sink { [weak window] _ in
                DispatchQueue.main.async { window?.title = tr("ThermoBar Settings") }
            }
        }
        window?.title = tr("ThermoBar Settings")
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}

struct SettingsView: View {
    @ObservedObject private var settings = AppSettings.shared
    @ObservedObject private var helper = HelperClient.shared
    @ObservedObject private var updater = Updater.shared

    var body: some View {
        Form {
            Section(tr("General")) {
                Picker(tr("Language"), selection: $settings.language) {
                    ForEach(AppLanguage.allCases) { Text($0.displayName).tag($0) }
                }
                Picker(tr("Temperature unit"), selection: $settings.unit) {
                    Text(tr("Celsius (°C)")).tag(TemperatureUnit.celsius)
                    Text(tr("Fahrenheit (°F)")).tag(TemperatureUnit.fahrenheit)
                }
                .pickerStyle(.radioGroup)
            }
            Section {
                Picker(tr("Style"), selection: $settings.menuBarStyle) {
                    ForEach(MenuBarStyle.allCases) { Text($0.title).tag($0) }
                }
                LabeledContent(tr("Preview")) { MenuBarPreview(style: settings.menuBarStyle, unit: settings.unit) }
            } header: {
                Text(tr("Menu bar"))
            } footer: {
                Text(tr("Menu bar temperatures are the smoothed CPU and GPU averages."))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                LabeledContent(tr("Status")) {
                    Text(helperStatus).foregroundStyle(helper.state == .connected ? Color.primary : Color.secondary)
                }
                HStack {
                    if helper.isInstalled {
                        Button(tr("Reinstall Fan Helper…")) { helper.reinstall() }
                        Spacer()
                        Button(tr("Remove Fan Helper…"), role: .destructive) { helper.uninstall() }
                    } else {
                        // Installs without changing the mode (System Auto until you pick one).
                        Button(tr("Install Fan Helper…")) { helper.reinstall() }
                    }
                }
                .disabled(helper.installing || helper.pendingMode != nil)
                if let notice = helper.notice {
                    Label(notice.text, systemImage: "exclamationmark.circle")
                        .font(.caption).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } header: {
                Text(tr("Fan helper"))
            } footer: {
                Text(helper.isInstalled ? tr("Removing the helper hands the fans back to macOS.")
                                        : tr("It installs when you first choose Manual or Temp Rules; macOS asks for your password once."))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                Stepper(value: $helper.policy.emergencyLimit, in: FanPolicy.emergencyLimitRange, step: 1) {
                    LabeledContent(tr("All fans to maximum at"),
                                   value: tr("%@ average · %@ peak", degrees(helper.policy.emergencyLimit),
                                             degrees(helper.policy.emergencyLimit + 10)))
                }
                if helper.helperIgnoresEmergencyLimit {
                    Label(tr("The installed fan helper is older and still uses 100 °C. Reinstall it to apply this limit."),
                          systemImage: "exclamationmark.circle")
                        .font(.caption).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } header: {
                Text(tr("Emergency protection"))
            } footer: {
                Text(tr("Applies in Manual and Temp Rules. Triggers when the hottest CPU/GPU average stays at this level for 10 s, or a single sensor stays at the peak level for 3 s. Ends after 30 s at least %@ below it with no sensor at the peak level.",
                        delta(5)))
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Section {
                Toggle(tr("Check for updates automatically"), isOn: $settings.checkForUpdates)
                HStack {
                    Button(tr("Check Now")) { updater.check(userInitiated: true) }
                        .disabled(updater.isBusy)
                    if updater.phase == .checking { ProgressView().controlSize(.small) }
                    Spacer()
                    if let release = updater.available {
                        Button(tr("Update")) { updater.install() }.disabled(updater.isBusy || updater.blockedByHelper)
                            .help(release.page.absoluteString)
                    }
                }
                if let result = updater.checkResult {
                    Text(result).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if case .failed(let why) = updater.phase {
                    Text(why).font(.caption).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } header: {
                Text(tr("Updates"))
            } footer: {
                Text(tr("Checks GitHub at launch and every 6 hours. Nothing is sent but the request itself."))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section(tr("About")) {
                LabeledContent(tr("Version"), value: Self.version)
            }
        }
        .formStyle(.grouped)
        .frame(width: 460)
        .fixedSize(horizontal: false, vertical: true)
        .environment(\.locale, settings.locale)
    }

    private func degrees(_ celsius: Double) -> String {
        "\(Int(settings.unit.value(celsius).rounded()))\(settings.unit.symbol)"
    }

    private func delta(_ celsius: Double) -> String {
        "\(Int(settings.unit.delta(celsius).rounded()))\(settings.unit.symbol)"
    }

    private var helperStatus: String {
        switch helper.state {
        case .connected: return tr("Connected")
        case .connecting: return tr("Connecting…")
        case .notInstalled: return tr("Not installed")
        case .failed(let reason): return tr("Unavailable: %@", tr(reason))
        }
    }

    private static var version: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "dev"
        let build = info?["CFBundleVersion"] as? String
        return build.map { "\(short) (\($0))" } ?? short
    }
}

/// What the menu bar item looks like in the chosen style, drawn from made-up but typical values
/// (the menu bar itself may be hidden while Settings is open over a full-screen app).
private struct MenuBarPreview: View {
    let style: MenuBarStyle
    let unit: TemperatureUnit

    var body: some View {
        Group {
            switch MenuBarRenderer.content(history: Self.sample, style: style, unit: unit) {
            case .image(let image):
                Image(nsImage: image).renderingMode(.template)
            case .text(let text):
                Text(text).font(.system(size: 13).monospacedDigit())
            case .placeholder:
                Image(systemName: "thermometer.medium")
            }
        }
        .foregroundStyle(.primary)
        .padding(.horizontal, 8).padding(.vertical, 3)
        .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 5))
        .accessibilityLabel(style.title)
    }

    private static let sample: ThermalHistory = {
        var h = ThermalHistory()
        let end = Date()
        for i in 0..<120 {
            let t = Double(i)
            let cpu = 62 + 12 * sin(t / 9)
            h.append(timestamp: end.addingTimeInterval(t - 119), cpuAvg: cpu, cpuPeak: cpu + 9,
                     gpuAvg: 55 + 6 * sin(t / 13), gpuPeak: 61, fanRPMs: [3100, 3400])
        }
        return h
    }()
}
