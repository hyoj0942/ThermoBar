import Foundation

// MARK: - Ring buffer

/// Fixed-capacity FIFO: once full, each append overwrites the oldest element. O(1) append.
public struct RingBuffer<Element>: RandomAccessCollection {
    public let capacity: Int
    private var storage: [Element] = []
    private var head = 0   // index of the oldest element once full

    public init(capacity: Int) {
        precondition(capacity > 0)
        self.capacity = capacity
        storage.reserveCapacity(capacity)
    }

    public var startIndex: Int { 0 }
    public var endIndex: Int { storage.count }
    public subscript(position: Int) -> Element { storage[(head + position) % storage.count] }

    public mutating func append(_ element: Element) {
        if storage.count < capacity {
            storage.append(element)
        } else {
            storage[head] = element
            head = (head + 1) % capacity
        }
    }
}

extension RingBuffer: Sendable where Element: Sendable {}

// MARK: - Samples

/// One 1-second sample. Raw values come from the sensors; the EMA values are for display only.
public struct ThermalSample: Sendable, Equatable, Identifiable {
    public var id: Date { timestamp }
    public let timestamp: Date
    /// Mean of all valid CPU sensors (SoC sensors if every core is gated).
    public let cpuAvg: Double?
    /// Hottest single CPU sensor (raw max).
    public let cpuPeak: Double?
    public let gpuAvg: Double?
    public let gpuPeak: Double?
    /// Indexed by fan id; nil when that fan's speed could not be read this sample.
    public let fanRPMs: [Int?]
    /// EMA(α) of `cpuAvg` / `gpuAvg`: the numbers shown in the UI and the main chart lines.
    public let cpuEMA: Double?
    public let gpuEMA: Double?
    /// Increments after a sampling gap (sleep, stall) so charts can break their lines there.
    public let segment: Int

    public init(timestamp: Date, cpuAvg: Double?, cpuPeak: Double?, gpuAvg: Double?, gpuPeak: Double?,
                fanRPMs: [Int?], cpuEMA: Double?, gpuEMA: Double?, segment: Int = 0) {
        self.timestamp = timestamp
        self.cpuAvg = cpuAvg
        self.cpuPeak = cpuPeak
        self.gpuAvg = gpuAvg
        self.gpuPeak = gpuPeak
        self.fanRPMs = fanRPMs
        self.cpuEMA = cpuEMA
        self.gpuEMA = gpuEMA
        self.segment = segment
    }
}

/// Sample-count EMA: value += α · (x − value). With 1 s samples, α = 0.25 ≈ 3.5 s time constant.
/// A missing sample keeps the last value for up to `maxMissing` samples, then forgets it, so a
/// power-gated sensor cannot freeze an old reading.
public struct ExponentialAverage: Sendable, Equatable {
    public let alpha: Double
    public let maxMissing: Int
    public private(set) var value: Double?
    private var missing = 0

    public init(alpha: Double = 0.25, maxMissing: Int = 5) {
        precondition(alpha > 0 && alpha <= 1)
        self.alpha = alpha
        self.maxMissing = maxMissing
    }

    @discardableResult
    public mutating func add(_ sample: Double?) -> Double? {
        guard let sample, sample.isFinite else {
            missing += 1
            if missing > maxMissing { value = nil }
            return value
        }
        missing = 0
        value = value.map { $0 + alpha * (sample - $0) } ?? sample
        return value
    }

    /// Forget the past, e.g. after a sampling gap: the next sample starts fresh.
    public mutating func reset() {
        value = nil
        missing = 0
    }
}

// MARK: - History

/// The last 15 minutes of 1-second samples, in memory only.
public struct ThermalHistory: Sendable {
    public static let capacity = 900
    public static let emaAlpha = 0.25
    /// A gap longer than this between samples (sleep, stall) restarts the EMA and breaks the lines.
    public static let gapSeconds: TimeInterval = 3

    public private(set) var samples = RingBuffer<ThermalSample>(capacity: ThermalHistory.capacity)
    private var cpuAverage = ExponentialAverage(alpha: ThermalHistory.emaAlpha)
    private var gpuAverage = ExponentialAverage(alpha: ThermalHistory.emaAlpha)
    private var segment = 0

    public init() {}

    public var latest: ThermalSample? { samples.last }

    @discardableResult
    public mutating func append(_ snapshot: ThermalSnapshot) -> ThermalSample {
        append(timestamp: snapshot.date,
               cpuAvg: snapshot.cpuAverage, cpuPeak: snapshot.cpuCelsius,
               gpuAvg: snapshot.gpuAverage, gpuPeak: snapshot.gpuCelsius,
               fanRPMs: snapshot.fans.map { $0.currentRPM.map { Int($0.rounded()) } })
    }

    @discardableResult
    public mutating func append(timestamp: Date, cpuAvg: Double?, cpuPeak: Double?,
                                gpuAvg: Double?, gpuPeak: Double?, fanRPMs: [Int?]) -> ThermalSample {
        if let last = samples.last, timestamp.timeIntervalSince(last.timestamp) > Self.gapSeconds {
            // After sleep the old smoothed value is meaningless: start over and break the line.
            cpuAverage.reset()
            gpuAverage.reset()
            segment += 1
        }
        let sample = ThermalSample(timestamp: timestamp, cpuAvg: cpuAvg, cpuPeak: cpuPeak,
                                   gpuAvg: gpuAvg, gpuPeak: gpuPeak, fanRPMs: fanRPMs,
                                   cpuEMA: cpuAverage.add(cpuAvg), gpuEMA: gpuAverage.add(gpuAvg),
                                   segment: segment)
        samples.append(sample)
        return sample
    }

    /// Samples with timestamp in (end − seconds, end].
    public func window(last seconds: TimeInterval, endingAt end: Date) -> [ThermalSample] {
        let start = end.addingTimeInterval(-seconds)
        // Samples are in time order: scan back from the newest.
        var lower = samples.endIndex
        while lower > samples.startIndex, samples[lower - 1].timestamp > start { lower -= 1 }
        return samples[lower..<samples.endIndex].filter { $0.timestamp <= end }
    }

    /// The sample closest in time to `date` within `samples` (which must be in time order).
    public static func nearest(to date: Date, in samples: [ThermalSample]) -> ThermalSample? {
        guard !samples.isEmpty else { return nil }
        var lo = 0, hi = samples.count - 1
        while lo < hi {
            let mid = (lo + hi) / 2
            if samples[mid].timestamp < date { lo = mid + 1 } else { hi = mid }
        }
        if lo > 0, abs(samples[lo - 1].timestamp.timeIntervalSince(date)) < abs(samples[lo].timestamp.timeIntervalSince(date)) {
            return samples[lo - 1]
        }
        return samples[lo]
    }

    /// Aggregates into fixed time buckets of `bucketSeconds`, aligned to absolute time, so finished
    /// buckets never change as the window slides (no redraw jitter). Averages (and EMAs) are
    /// averaged, peaks keep their maximum (a spike is never hidden), fan speeds are averaged per
    /// fan. Timestamp = bucket start. A bucket never spans two segments.
    public static func downsample(_ samples: [ThermalSample], bucketSeconds: TimeInterval) -> [ThermalSample] {
        guard bucketSeconds > 1, samples.count > 1 else { return samples }
        var result: [ThermalSample] = []
        var bucket: [ThermalSample] = []
        var key: (Int, Int)?
        func flush() {
            guard let first = bucket.first, let k = key else { return }
            func mean(_ path: KeyPath<ThermalSample, Double?>) -> Double? {
                let values = bucket.compactMap { $0[keyPath: path] }
                return values.isEmpty ? nil : values.reduce(0, +) / Double(values.count)
            }
            func peak(_ path: KeyPath<ThermalSample, Double?>) -> Double? { bucket.compactMap { $0[keyPath: path] }.max() }
            let fanCount = bucket.map(\.fanRPMs.count).max() ?? 0
            let fans = (0..<fanCount).map { i -> Int? in
                let values = bucket.compactMap { $0.fanRPMs.indices.contains(i) ? $0.fanRPMs[i] : nil }
                return values.isEmpty ? nil : values.reduce(0, +) / values.count
            }
            result.append(ThermalSample(timestamp: Date(timeIntervalSince1970: Double(k.1) * bucketSeconds),
                                        cpuAvg: mean(\.cpuAvg), cpuPeak: peak(\.cpuPeak),
                                        gpuAvg: mean(\.gpuAvg), gpuPeak: peak(\.gpuPeak),
                                        fanRPMs: fans, cpuEMA: mean(\.cpuEMA), gpuEMA: mean(\.gpuEMA),
                                        segment: first.segment))
            bucket.removeAll(keepingCapacity: true)
        }
        for sample in samples {
            let k = (sample.segment, Int((sample.timestamp.timeIntervalSince1970 / bucketSeconds).rounded(.down)))
            if let key, key != k { flush() }
            key = k
            bucket.append(sample)
        }
        flush()
        return result
    }
}
