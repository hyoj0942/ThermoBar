import AppKit
import SwiftUI
import ThermalKit

extension FanPolicy.Mode {
    var title: String {
        switch self {
        case .systemAuto: return tr("System Auto")
        case .fixed: return tr("Manual")
        case .rules: return tr("Temp Rules")
        }
    }
}

struct PopoverView: View {
    @ObservedObject var monitor: ThermalMonitor
    @ObservedObject var helper: HelperClient = .shared
    @ObservedObject private var settings = AppSettings.shared
    @State private var expanded: Set<SensorCategory>
    private let previewHover: Double?
    @ObservedObject private var updater = Updater.shared
    private let onSettings: (() -> Void)?
    private let onQuit: (() -> Void)?
    private let onUpdate: (() -> Void)?

    init(monitor: ThermalMonitor, initiallyExpanded: Set<SensorCategory> = [], previewHover: Double? = nil,
         onSettings: (() -> Void)? = nil, onQuit: (() -> Void)? = nil, onUpdate: (() -> Void)? = nil) {
        self.onQuit = onQuit
        self.onUpdate = onUpdate
        self.monitor = monitor
        _expanded = State(initialValue: initiallyExpanded)
        self.previewHover = previewHover
        self.onSettings = onSettings
    }

    private var unit: TemperatureUnit { settings.unit }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            DashboardSection(monitor: monitor, previewHover: previewHover)
            if let error = monitor.smcError {
                Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).font(.caption)
            }
            if let snapshot = monitor.snapshot {
                fanSection(snapshot)
                Divider()
                sensorSection(snapshot)
            } else {
                ProgressView(tr("Reading sensors…")).frame(maxWidth: .infinity)
            }
            Divider()
            updateRow
            footer
        }
        .padding(14)
        .frame(width: 400)
    }

    // MARK: Fans

    @ViewBuilder
    private func fanSection(_ s: ThermalSnapshot) -> some View {
        switch s.fanAvailability {
        case .none:
            Label(tr("No fans detected. Monitoring only."), systemImage: "fanblades.slash")
                .font(.callout).foregroundStyle(.secondary)
        case .unknown(let reason):
            Label(tr("Fan state unavailable (%@). Fan control is disabled.", reason), systemImage: "exclamationmark.triangle")
                .font(.callout).foregroundStyle(.orange)
        case .present:
            VStack(alignment: .leading, spacing: 6) {
                ForEach(s.fans) { fan in fanRow(fan) }
                controlSection(s)
            }
        }
    }

    // MARK: Fan control

    @ViewBuilder
    private func controlSection(_ s: ThermalSnapshot) -> some View {
        let mode = helper.displayedMode
        HStack(spacing: 6) {
            Picker(tr("Mode"), selection: Binding(get: { helper.displayedMode }, set: { helper.selectMode($0) })) {
                ForEach(FanPolicy.Mode.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .disabled(!s.hasFans || helper.installing)
            .help(tr("Manual and Temp Rules can only make the fans faster than macOS would, never quieter."))
            if let busy = busyText {
                ProgressView().controlSize(.small).help(busy)
            }
            Spacer(minLength: 0)
        }

        if let notice = helper.notice {
            HStack(alignment: .top, spacing: 4) {
                Label(notice.text, systemImage: "exclamationmark.circle")
                    .foregroundStyle(.orange)
                    .lineLimit(3).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button { helper.dismissNotice() } label: { Image(systemName: "xmark") }
                    .buttonStyle(.borderless).foregroundStyle(.secondary)
                    .accessibilityLabel(tr("Dismiss"))
            }
            .font(.caption)
        }
        switch mode {
        case .systemAuto:
            if helper.notice == nil {
                Text(tr("macOS controls the fans.")).font(.caption).foregroundStyle(.secondary)
                if !helper.isInstalled {
                    // Say it before the password dialog appears out of nowhere.
                    Text(tr("Choosing Manual or Temp Rules the first time installs a fan helper; macOS asks for your password."))
                        .font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
        case .fixed, .rules:
            Text(tr("Fans never run slower than macOS would; this can only speed them up."))
                .font(.caption).foregroundStyle(.secondary)
            if notAppliedReason != nil { notAppliedLine }
            if mode == .fixed { fixedEditor(s) } else { rulesEditor }
        }
        if helper.state == .connected { statusLine }
        if let message = helper.message {
            Text(helperText(message)).font(.caption2).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
        }
    }

    /// Shown beside the picker while the helper is being installed or connected.
    private var busyText: String? {
        if helper.installing { return tr("Installing the fan helper…") }
        if helper.pendingMode != nil || (helper.policy.mode != .systemAuto && helper.state == .connecting) {
            return tr("Connecting to the fan helper…")
        }
        return nil
    }

    /// Manual / Temp Rules was saved earlier, but the helper is gone now (removed, or rejects this build).
    private var notAppliedReason: String? {
        guard helper.pendingMode == nil, !helper.installing, helper.policy.mode != .systemAuto else { return nil }
        switch helper.state {
        case .notInstalled: return tr("the fan helper is not installed")
        case .failed(let reason): return tr(reason)
        case .connecting, .connected: return nil
        }
    }

    private var notAppliedLine: some View {
        HStack(spacing: 6) {
            Label(tr("Not applied: %@", notAppliedReason ?? ""), systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange).lineLimit(2).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button(tr("Reinstall…")) { helper.reinstall() }.buttonStyle(.link)
        }
        .font(.caption)
    }

    private func fixedEditor(_ s: ThermalSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(tr("Speed"))
                Slider(value: $helper.policy.fixedPercent, in: 0...100, step: 5)
                Text("\(Int(helper.policy.fixedPercent))%").monospacedDigit().frame(width: 40, alignment: .trailing)
            }
            Text(rpmSummary(percent: helper.policy.fixedPercent, fans: s.fans))
                .font(.caption2).foregroundStyle(.secondary)
        }
    }

    private var rulesEditor: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(tr("Compares the hottest CPU/GPU sensor (smoothed) · highest match wins · none: macOS"))
                .font(.caption2).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            ForEach($helper.policy.rules) { $rule in
                ruleRow($rule)
            }
            HStack {
                Button {
                    helper.policy.rules.append(TemperatureRule(source: .cpu, threshold: 85, percent: 60))
                } label: { Label(tr("Add Rule"), systemImage: "plus") }
                    .disabled(helper.policy.rules.count >= 8)
                Spacer()
                Stepper(tr("Rule off %@ below its temperature", "\(Int(unit.delta(helper.policy.hysteresis).rounded()))\(unit.symbol)"),
                        value: $helper.policy.hysteresis, in: 1...10)
                    .font(.caption)
                    .fixedSize()
            }
        }
    }

    private func ruleRow(_ rule: Binding<TemperatureRule>) -> some View {
        // The rule the helper chose: same text as RuleEngine's reason, and only if enabled.
        let r = rule.wrappedValue
        let isActive = r.enabled && helper.status?.decision == "\(r.source.title) ≥ \(Int(r.threshold))° → \(Int(r.percent))%"
        return HStack(spacing: 6) {
            Toggle("", isOn: rule.enabled).labelsHidden().toggleStyle(.checkbox)
            // A button that cycles CPU → GPU → Hottest. A pop-up menu cannot open from inside the
            // menu bar menu that hosts this dashboard.
            Button {
                let all = TemperatureSource.allCases
                let next = all[(all.firstIndex(of: rule.wrappedValue.source)! + 1) % all.count]
                rule.wrappedValue.source = next
            } label: {
                HStack(spacing: 3) {
                    Text(tr(rule.wrappedValue.source.title)).lineLimit(1)
                    Spacer(minLength: 0)
                    Image(systemName: "arrow.triangle.2.circlepath").font(.caption2).foregroundStyle(.secondary)
                }
                .frame(width: 76)   // fixed: rows line up whatever the source
            }
            .fixedSize()
            .accessibilityLabel(tr("Source: %@", tr(rule.wrappedValue.source.title)))
            Text("≥")
            // Thresholds stay whole °C (what the helper compares and reports); °F shows the converted value.
            Stepper(value: rule.threshold, in: 40...105, step: 1) {
                Text("\(Int(unit.value(rule.wrappedValue.threshold).rounded()))\(unit.symbol)")
                    .frame(width: 44, alignment: .trailing)
            }
            .monospacedDigit().fixedSize()
            Text("→")
            Stepper(value: rule.percent, in: 0...100, step: 5) {
                Text("\(Int(rule.wrappedValue.percent))%").frame(width: 38, alignment: .trailing)
            }
            .monospacedDigit().fixedSize()
            Spacer(minLength: 0)
            Button {
                helper.policy.rules.removeAll { $0.id == rule.wrappedValue.id }
            } label: { Image(systemName: "minus.circle") }
                .buttonStyle(.borderless)
        }
        .font(.callout)
        .padding(.vertical, 2)
        .padding(.horizontal, 4)
        .background(isActive ? Color.accentColor.opacity(0.15) : Color.clear, in: RoundedRectangle(cornerRadius: 6))
        .opacity(rule.wrappedValue.enabled ? 1 : 0.5)
    }

    @ViewBuilder
    private var statusLine: some View {
        if let status = helper.status {
            VStack(alignment: .leading, spacing: 2) {
                if let emergency = status.emergency {
                    Label(tr("Protection: %@", helperText(emergency)), systemImage: "flame").foregroundStyle(.red)
                }
                Label(helperText(status.decision), systemImage: status.fans.contains(where: \.held) ? "fanblades.fill" : "fanblades")
                    .foregroundStyle(.secondary)
                if let error = status.lastError, status.lostControlUntil != nil {
                    Text(helperText(error)).foregroundStyle(.orange)
                }
            }
            .font(.caption)
        }
    }

    private func helperText(_ text: String) -> String {
        HelperText.display(text, unit: unit, korean: L10n.korean)
    }

    private func rpmSummary(percent: Double, fans: [FanStatus]) -> String {
        fans.compactMap { fan -> String? in
            guard let lo = fan.minRPM, let hi = fan.maxRPM else { return nil }
            return tr("Fan %ld: %@ rpm", fan.id + 1, Self.rpm(lo + percent / 100 * (hi - lo), locale: settings.locale))
        }.joined(separator: " · ")
    }

    private func fanRow(_ fan: FanStatus) -> some View {
        HStack(spacing: 8) {
            Circle().fill(ChartPalette.fan(fan.id)).frame(width: 6, height: 6)
            Text(tr("Fan %ld", fan.id + 1)).frame(width: 38, alignment: .leading)
            ProgressView(value: progress(fan)).controlSize(.small)
            Text(fan.currentRPM.map { $0 < 1 ? tr("stopped") : "\(Self.rpm($0, locale: settings.locale)) rpm" } ?? "—")
                .monospacedDigit().frame(width: 70, alignment: .trailing)
            Text(fan.mode.isAutomatic ? tr("auto") : fan.mode == .forced ? tr("manual") : "?")
                .foregroundStyle(fan.mode == .forced ? Color.accentColor : .secondary)
                .frame(width: 44, alignment: .trailing)
        }
        .font(.caption)
        .help(tr("min %@ · max %@ rpm", fan.minRPM.map { String(Int($0)) } ?? "?", fan.maxRPM.map { String(Int($0)) } ?? "?"))
    }

    /// 0…max, so a stopped fan (0 rpm) and one at minimum speed look different.
    private func progress(_ fan: FanStatus) -> Double {
        guard let current = fan.currentRPM, let hi = fan.maxRPM, hi > 0 else { return 0 }
        return min(1, max(0, current / hi))
    }

    /// One rpm format everywhere: whole numbers with grouping (4,545).
    static func rpm(_ value: Double, locale: Locale) -> String {
        Int(value.rounded()).formatted(.number.grouping(.automatic).locale(locale))   // follows the app language
    }

    // MARK: Sensors

    private func sensorSection(_ s: ThermalSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(tr("Sensors (%ld)", s.sensors.count)).font(.subheadline.weight(.semibold))
            // No inner scroll view: the whole dashboard scrolls when it is taller than the screen.
            VStack(alignment: .leading, spacing: 4) {
                ForEach(s.grouped(), id: \.0) { category, readings in
                    categoryRow(category, readings)
                }
            }
        }
    }

    /// "CPU P-cores · Tp00" under the CPU P-cores group reads as just "Tp00".
    static func shortLabel(_ label: String, in category: SensorCategory) -> String {
        let prefix = category.title + " · "
        return label.hasPrefix(prefix) ? String(label.dropFirst(prefix.count)) : label
    }

    private func categoryRow(_ category: SensorCategory, _ readings: [SensorReading]) -> some View {
        let hottest = readings.map(\.celsius).max()
        return DisclosureGroup(isExpanded: Binding(
            get: { expanded.contains(category) },
            set: { if $0 { expanded.insert(category) } else { expanded.remove(category) } }
        )) {
            ForEach(readings) { reading in
                HStack {
                    Text(Self.shortLabel(reading.label, in: category)).font(.caption)
                    Spacer()
                    Text(String(format: "%.1f°", unit.value(reading.celsius))).font(.caption).monospacedDigit()
                        .foregroundStyle(color(for: reading.celsius))
                }
            }
        } label: {
            HStack {
                Text(tr(category.title))
                Text("\(readings.count)").font(.caption2).foregroundStyle(.secondary)
                Spacer()
                Text(hottest == nil ? "—" : tr("max %@", unit.degrees(hottest))).monospacedDigit()
                    .foregroundStyle(color(for: hottest))
            }
            .font(.callout)
        }
    }

    // MARK: Update

    @ViewBuilder
    private var updateRow: some View {
        if let release = updater.available {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Label(tr("ThermoBar %@ is available", release.version), systemImage: "arrow.down.circle")
                    Spacer()
                    if updater.phase == .downloading {
                        ProgressView().controlSize(.small)
                        Text(tr("Downloading the update…")).foregroundStyle(.secondary)
                    } else {
                        Button(tr("Update")) { onUpdate?() }
                            .disabled(updater.isBusy || updater.blockedByHelper)
                    }
                }
                if helper.isInstalled, helper.policy.mode != .systemAuto {
                    Text(tr("After the update, macOS asks for your password once to reconnect the fan helper."))
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if case .failed(let why) = updater.phase {
                    Text(why).font(.caption).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .font(.callout)
        }
    }

    // MARK: Footer

    private var footer: some View {
        HStack {
            Button {
                onSettings?()
            } label: {
                Label(tr("Settings…"), systemImage: "gearshape")
            }
            .keyboardShortcut(",")
            Spacer()
            Button(tr("Quit")) {
                if let onQuit { onQuit() } else { NSApplication.shared.terminate(nil) }
            }
                .keyboardShortcut("q")
        }
    }

    private func color(for celsius: Double?) -> Color {
        guard let c = celsius else { return .secondary }
        switch c {
        case ..<70: return .primary
        case ..<90: return .orange
        default: return .red
        }
    }
}


/// Header + charts. Owns the hover state, so moving the mouse redraws only this section.
private struct DashboardSection: View {
    @ObservedObject var monitor: ThermalMonitor
    @AppStorage("chartRange") private var range: ChartRange = .fiveMinutes
    @ObservedObject private var settings = AppSettings.shared
    @State private var hoverFraction: Double?

    init(monitor: ThermalMonitor, previewHover: Double?) {
        self.monitor = monitor
        _hoverFraction = State(initialValue: previewHover)
    }

    var body: some View {
        // Computed once per update and shared by the header and both charts.
        let end = monitor.history.latest?.timestamp ?? Date()
        let domain = end.addingTimeInterval(-range.seconds)...end
        let samples = ThermalHistory.downsample(monitor.history.window(last: range.seconds, endingAt: end),
                                                bucketSeconds: range.bucketSeconds)
        let hovered = hoverFraction.flatMap { f in
            ThermalHistory.nearest(to: domain.lowerBound.addingTimeInterval(f * range.seconds), in: samples)
        }
        return VStack(alignment: .leading, spacing: 10) {
            header(shown: hovered ?? monitor.history.latest, hovered: hovered)
            if monitor.snapshot != nil {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        legend
                        Spacer()
                        Picker(tr("Range"), selection: $range) {
                            ForEach(ChartRange.allCases) { Text($0.title).tag($0) }
                        }
                        .pickerStyle(.segmented).labelsHidden().controlSize(.small).fixedSize()
                    }
                    HistoryCharts(samples: samples, domain: domain, range: range, unit: settings.unit, fanMax: fanMax,
                                  showFans: monitor.snapshot?.hasFans == true,
                                  hoverDate: hovered?.timestamp, hoverFraction: $hoverFraction)
                }
                .padding(8)
                .background(Color.secondary.opacity(0.07), in: RoundedRectangle(cornerRadius: 8))
            }
        }
    }

    /// "Apple M4 Pro" rather than the model identifier (Mac16,8).
    static let chipName: String = {
        var size = 0
        guard sysctlbyname("machdep.cpu.brand_string", nil, &size, nil, 0) == 0, size > 1 else { return "Mac" }
        var buffer = [CChar](repeating: 0, count: size)
        sysctlbyname("machdep.cpu.brand_string", &buffer, &size, nil, 0)
        return String(cString: buffer).trimmingCharacters(in: .whitespaces)
    }()

    private var fanMax: Double {
        let reported = monitor.snapshot?.fans.compactMap(\.maxRPM).max() ?? 0
        return reported.isFinite && reported >= 1000 ? reported : 6000   // bogus Mx must not break the scale
    }

    // MARK: Header

    private func header(shown: ThermalSample?, hovered: ThermalSample?) -> some View {
        HStack(alignment: .center, spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text("ThermoBar").font(.headline)
                if let hovered {
                    // Fan speeds go on this line, not at the right: the metrics must not shift on hover.
                    let time = hovered.timestamp.formatted(.dateTime.hour().minute().second().locale(settings.locale))
                    let fans = hovered.fanRPMs.isEmpty ? ""
                        : " · " + tr("Fans %@", hovered.fanRPMs.map { $0.map { HistoryCharts.kilo(Double($0)) } ?? "—" }.joined(separator: " / "))
                    Text(time + fans)
                        .font(.caption).monospacedDigit().foregroundStyle(.secondary).lineLimit(1)
                } else if monitor.snapshot != nil {
                    Text(Self.chipName).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            metric("CPU", shown?.cpuEMA, tint: ChartPalette.cpu)
            metric("GPU", shown?.gpuEMA, tint: ChartPalette.gpu)
            peakBadge(shown?.cpuPeak)
        }
    }

    private func metric(_ title: String, _ value: Double?, tint: Color) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 3) {
            Circle().fill(tint).frame(width: 6, height: 6).alignmentGuide(.firstTextBaseline) { $0[.bottom] }
            Text(title).font(.caption2).foregroundStyle(.secondary)
            Text(settings.unit.degrees(value))
                .font(.system(.body, design: .rounded).weight(.semibold)).monospacedDigit()
                .foregroundStyle(color(for: value))
        }
    }

    private func peakBadge(_ value: Double?) -> some View {
        Text(tr("Peak %@", settings.unit.degrees(value)))
            .font(.caption2.weight(.medium)).monospacedDigit()
            .padding(.horizontal, 5).padding(.vertical, 1)
            .foregroundStyle(color(for: value))
            .background(color(for: value).opacity(0.16), in: Capsule())   // tinted: readable in dark mode
            .help(tr("Hottest single CPU sensor (raw)"))
    }

    private var legend: some View {
        HStack(spacing: 8) {
            legendItem(tr("CPU avg"), ChartPalette.cpu, dashed: false)
            legendItem(tr("peak"), ChartPalette.cpu.opacity(0.6), dashed: true)
            legendItem("GPU", ChartPalette.gpu, dashed: false)
            legendItem(settings.unit.degrees(HistoryCharts.warningLine), ChartPalette.limit, dashed: true)
        }
        .font(.caption2).foregroundStyle(.secondary)
    }

    private func legendItem(_ title: String, _ color: Color, dashed: Bool) -> some View {
        HStack(spacing: 3) {
            Path { p in p.move(to: CGPoint(x: 0, y: 3)); p.addLine(to: CGPoint(x: 12, y: 3)) }
                .stroke(color, style: StrokeStyle(lineWidth: 1.5, dash: dashed ? [2, 2] : []))
                .frame(width: 12, height: 6)
            Text(title)
        }
    }

    private func color(for celsius: Double?) -> Color {
        guard let c = celsius else { return .secondary }
        switch c {
        case ..<70: return .primary
        case ..<90: return .orange
        default: return .red
        }
    }
}
