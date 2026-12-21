import Charts
import SwiftUI
import ThermalKit

enum ChartRange: Int, CaseIterable, Identifiable {
    case oneMinute = 60, fiveMinutes = 300, fifteenMinutes = 900
    var id: Int { rawValue }
    var seconds: TimeInterval { TimeInterval(rawValue) }
    /// 15 m is drawn from 3-second buckets (300 points); shorter ranges use raw 1 s samples.
    var bucketSeconds: TimeInterval { self == .fifteenMinutes ? 3 : 1 }
    var title: String {
        switch self {
        case .oneMinute: return tr("1m")
        case .fiveMinutes: return tr("5m")
        case .fifteenMinutes: return tr("15m")
        }
    }
}

enum ChartPalette {
    static let cpu = Color.orange
    static let gpu = Color.teal
    static let limit = Color.red
    static let fans: [Color] = [.blue, .purple]
    static func fan(_ index: Int) -> Color { fans[index % fans.count] }
}

/// One point of one fan line (fans are kept by id, so a failed read never shifts another fan).
private struct FanPoint: Identifiable {
    let id: String
    let timestamp: Date
    let fan: Int
    let rpm: Double
    let segment: Int
}

/// Temperature chart over an RPM mini chart. Both share the X domain, the Y-axis label width
/// (so their plot areas line up) and the hover crosshair.
struct HistoryCharts: View {
    let samples: [ThermalSample]
    let domain: ClosedRange<Date>
    let range: ChartRange
    /// Data stays in °C; only the axis labels change with the unit.
    let unit: TemperatureUnit
    let fanMax: Double
    /// False on Macs without fans: no rpm chart, and the time labels move to the temperature chart.
    let showFans: Bool
    /// Snapped timestamp of the hovered sample, for the crosshair.
    let hoverDate: Date?
    /// Hover position as a fraction of the plot width, so a still cursor stays put as time moves.
    @Binding var hoverFraction: Double?

    static let yDomain: ClosedRange<Double> = 30...115
    /// The emergency limit the user set: the dashed line shows where fans go to maximum.
    @MainActor static var warningLine: Double { HelperClient.shared.effectiveEmergencyLimit }
    private static let axisLabelWidth: CGFloat = 30

    var body: some View {
        let _ = DebugProbe.enabled ? DebugProbe.dashboardBodies += 1 : ()
        VStack(spacing: 8) {   // keeps the 40° and rpm axis labels apart
            temperatureChart.frame(height: showFans ? 150 : 166)
            if showFans { rpmChart.frame(height: 54) }
        }
    }

    // MARK: Temperature

    private var temperatureChart: some View {
        Chart {
            ForEach(samples) { s in temperatureMarks(s) }
            RuleMark(y: .value("Limit", Self.warningLine))
                .foregroundStyle(ChartPalette.limit.opacity(0.75))
                .lineStyle(StrokeStyle(lineWidth: 0.8, dash: [4, 3]))
            if let hoverDate { crosshair(hoverDate) }
        }
        .chartXScale(domain: domain)
        .chartYScale(domain: Self.yDomain)
        .chartYAxis {
            AxisMarks(position: .leading, values: yTicks) { value in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5)).foregroundStyle(Color.secondary.opacity(0.25))
                AxisValueLabel { axisLabel(unit.degrees(value.as(Double.self))) }
            }
        }
        .chartXAxis {
            AxisMarks(values: xTicks) { value in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5)).foregroundStyle(Color.secondary.opacity(0.15))
                if !showFans { AxisValueLabel { timeLabel(value.as(Date.self)) } }
            }
        }
        .chartLegend(.hidden)
        .chartPlotStyle { $0.clipped() }
        .chartOverlay { proxy in hoverLayer(proxy) }
    }

    @ChartContentBuilder
    private func temperatureMarks(_ s: ThermalSample) -> some ChartContent {
        let time = PlottableValue.value("Time", s.timestamp)
        if let cpu = s.cpuEMA {
            AreaMark(x: time, yStart: .value("Base", Self.yDomain.lowerBound), yEnd: .value("CPU", clamp(cpu)),
                     series: .value("Series", "area-\(s.segment)"))
                .foregroundStyle(areaGradient)
                .interpolationMethod(.monotone)
            LineMark(x: time, y: .value("CPU", clamp(cpu)), series: .value("Series", "cpu-\(s.segment)"))
                .foregroundStyle(ChartPalette.cpu)
                .lineStyle(StrokeStyle(lineWidth: 1.8, lineCap: .round))
                .interpolationMethod(.monotone)
        }
        if let peak = s.cpuPeak {
            LineMark(x: time, y: .value("Peak", clamp(peak)), series: .value("Series", "peak-\(s.segment)"))
                .foregroundStyle(ChartPalette.cpu.opacity(0.5))
                .lineStyle(StrokeStyle(lineWidth: 0.8, dash: [2, 2.5]))
        }
        if let gpu = s.gpuEMA {
            LineMark(x: time, y: .value("GPU", clamp(gpu)), series: .value("Series", "gpu-\(s.segment)"))
                .foregroundStyle(ChartPalette.gpu)
                .lineStyle(StrokeStyle(lineWidth: 1.4, lineCap: .round))
                .interpolationMethod(.monotone)
        }
    }

    private var areaGradient: LinearGradient {
        LinearGradient(colors: [ChartPalette.cpu.opacity(0.18), ChartPalette.cpu.opacity(0)],
                       startPoint: .top, endPoint: .bottom)
    }

    // MARK: Fans

    private var fanPoints: [FanPoint] {
        samples.flatMap { s in
            s.fanRPMs.enumerated().compactMap { index, rpm in
                rpm.map { FanPoint(id: "\(s.timestamp.timeIntervalSince1970)-\(index)", timestamp: s.timestamp,
                                   fan: index, rpm: min(fanMax, Double($0)), segment: s.segment) }
            }
        }
    }

    private var rpmChart: some View {
        Chart {
            ForEach(fanPoints) { p in
                LineMark(x: .value("Time", p.timestamp), y: .value("RPM", p.rpm),
                         series: .value("Fan", "fan\(p.fan)-\(p.segment)"))
                    .foregroundStyle(ChartPalette.fan(p.fan))
                    .lineStyle(StrokeStyle(lineWidth: 1.2, lineCap: .round))
                    .interpolationMethod(.monotone)
            }
            if let hoverDate { crosshair(hoverDate) }
        }
        .chartXScale(domain: domain)
        .chartYScale(domain: 0...fanMax)   // from 0: fans that stop at idle stay visible
        .chartYAxis {
            AxisMarks(position: .leading, values: [0, fanMax]) { value in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5)).foregroundStyle(Color.secondary.opacity(0.2))
                AxisValueLabel { axisLabel(Self.kilo(value.as(Double.self) ?? 0)) }
            }
        }
        .chartXAxis {
            AxisMarks(values: xTicks) { value in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5)).foregroundStyle(Color.secondary.opacity(0.15))
                AxisValueLabel { timeLabel(value.as(Date.self)) }
            }
        }
        .chartLegend(.hidden)
        .chartPlotStyle { $0.clipped() }
        .chartOverlay { proxy in hoverLayer(proxy) }
    }

    /// 5 and 15 minutes: clock time (HH:mm). 1 minute: seconds before now ("-45s"), because
    /// mm:ss would read like a clock time.
    @ViewBuilder
    private func timeLabel(_ date: Date?) -> some View {
        if let date {
            if range == .oneMinute {
                Text(tr("-%lds", Int(domain.upperBound.timeIntervalSince(date).rounded()))).monospacedDigit()
            } else {
                Text(Self.minutesFormatter.string(from: date)).monospacedDigit()
            }
        }
    }

    /// Grid lines at round values of the chosen unit: 40/60/80/100 °C or 100/140/180/220 °F.
    private var yTicks: [Double] {
        switch unit {
        case .celsius: return [40, 60, 80, 100]
        case .fahrenheit: return [100.0, 140, 180, 220].map { unit.celsius(from: $0) }
        }
    }

    /// Round-time ticks (15 s / 1 min / 5 min) kept clear of both edges so no label is clipped.
    /// Both charts use the same ticks, so their grid lines line up.
    private var xTicks: [Date] {
        // 1 minute: fixed offsets from now, so the "-45s / -30s / -15s" labels stay put.
        if range == .oneMinute { return [45, 30, 15].map { domain.upperBound.addingTimeInterval(-$0) } }
        let step: TimeInterval = range == .oneMinute ? 15 : range == .fiveMinutes ? 60 : 300
        let span = domain.upperBound.timeIntervalSince(domain.lowerBound)
        let first = (domain.lowerBound.timeIntervalSince1970 / step).rounded(.up) * step
        return stride(from: first, through: domain.upperBound.timeIntervalSince1970, by: step)
            .map { Date(timeIntervalSince1970: $0) }
            .filter { $0.timeIntervalSince(domain.lowerBound) > span * 0.06 && domain.upperBound.timeIntervalSince($0) > span * 0.12 }
    }

    // MARK: Hover

    private func crosshair(_ date: Date) -> some ChartContent {
        RuleMark(x: .value("Hover", date))
            .foregroundStyle(Color.primary.opacity(0.45))
            .lineStyle(StrokeStyle(lineWidth: 0.8))
    }

    private func hoverLayer(_ proxy: ChartProxy) -> some View {
        GeometryReader { geometry in
            Rectangle().fill(Color.clear).contentShape(Rectangle())
                .onContinuousHover { phase in
                    switch phase {
                    case .active(let location):
                        let plot = geometry[plotFrame(proxy)]
                        guard plot.width > 0 else { return }
                        hoverFraction = min(1, max(0, (location.x - plot.minX) / plot.width))
                    case .ended:
                        hoverFraction = nil
                    }
                }
        }
    }

    private func plotFrame(_ proxy: ChartProxy) -> Anchor<CGRect> {
        if #available(macOS 14, *), let frame = proxy.plotFrame { return frame }
        return proxy.plotAreaFrame
    }

    // MARK: Helpers

    private func axisLabel(_ text: String) -> some View {
        Text(text).monospacedDigit().frame(width: Self.axisLabelWidth, alignment: .trailing)
    }

    /// Keeps out-of-range values on the plot edge instead of letting them vanish.
    private func clamp(_ v: Double) -> Double { min(Self.yDomain.upperBound, max(Self.yDomain.lowerBound, v)) }

    /// 24-hour clock labels: "19:46" (5m/15m) and "46:30" (1m). Fixed format, not locale 12-hour.
    private static let minutesFormatter: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "HH:mm"; return f
    }()

    static func kilo(_ rpm: Double) -> String {
        rpm == 0 ? "0" : String(format: "%.1fk", rpm / 1000)
    }
}
