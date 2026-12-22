import Foundation
import Testing
@testable @_spi(Privileged) import ThermalKit

// Byte fixtures are real values read from an M4 Pro (Mac16,8, macOS 26.3) unless noted.

@Suite struct FourCCTests {
    @Test func roundTrip() {
        #expect(FourCC("FNum").description == "FNum")
        #expect(FourCC("flt").description == "flt ")      // space-padded
        #expect(FourCC("FNum").rawValue == 0x464E_756D)
    }
}

@Suite struct CodecTests {
    @Test func appleSiliconFloatIsLittleEndian() {
        // F0Mn = 2317.0, F0Mx = 7826.0
        #expect(SMCCodec.decode(type: "flt ", bytes: [0x00, 0xd0, 0x10, 0x45]) == 2317.0)
        #expect(SMCCodec.decode(type: "flt ", bytes: [0x00, 0x90, 0xf4, 0x45]) == 7826.0)
    }

    @Test func unsignedIntegersAreBigEndian() {
        #expect(SMCCodec.decode(type: "ui8 ", bytes: [0x02]) == 2)             // FNum
        #expect(SMCCodec.decode(type: "ui32", bytes: [0, 0, 0x0c, 0x96]) == 3222) // #KEY
    }

    @Test func intelFixedPoint() {
        // fpe2: 14.2 unsigned big-endian; 0x1F40 / 4 = 2000 rpm (synthetic)
        #expect(SMCCodec.decode(type: "fpe2", bytes: [0x1f, 0x40]) == 2000)
        // sp78: 8.8 signed big-endian; 0x2D80 = 45.5 °C, 0xFF00 = -1 °C (synthetic)
        #expect(SMCCodec.decode(type: "sp78", bytes: [0x2d, 0x80]) == 45.5)
        #expect(SMCCodec.decode(type: "sp78", bytes: [0xff, 0x00]) == -1)
    }

    @Test func ioftIsLittleEndian48dot16() {
        #expect(SMCCodec.decode(type: "ioft", bytes: [0, 0, 0x22, 0, 0, 0, 0, 0]) == 34)  // TG0B
    }

    @Test func unknownAndShortInputsReturnNil() {
        #expect(SMCCodec.decode(type: "{fds", bytes: [1, 2, 3]) == nil)
        #expect(SMCCodec.decode(type: "flt ", bytes: [1, 2]) == nil)
        #expect(SMCCodec.decode(type: "ch8*", bytes: [0x41]) == nil)
    }

    @Test func valueTruncatesToDeclaredSize() {
        let value = SMCValue(key: "FNum", info: SMCKeyInfo(size: 1, type: "ui8 ", attributes: 0x80),
                             bytes: [0x02] + Array(repeating: 0xff, count: 31))
        #expect(value.bytes == [0x02])
        #expect(value.number == 2)
    }
}

@Suite struct CatalogTests {
    @Test func appleSiliconFamilies() {
        #expect(SensorCatalog.category(forSMCKey: "Tp0D", platform: .appleSilicon) == .cpuPerformance)
        #expect(SensorCatalog.category(forSMCKey: "Te05", platform: .appleSilicon) == .cpuEfficiency)
        #expect(SensorCatalog.category(forSMCKey: "Tg0K", platform: .appleSilicon) == .gpu)
        #expect(SensorCatalog.category(forSMCKey: "Ts0P", platform: .appleSilicon) == .other)
        #expect(SensorCatalog.category(forSMCKey: "F0Ac", platform: .appleSilicon) == nil)
    }

    @Test func intelFamilies() {
        #expect(SensorCatalog.category(forSMCKey: "TC0P", platform: .intel) == .cpu)
        #expect(SensorCatalog.category(forSMCKey: "TG0D", platform: .intel) == .gpu)
    }

    @Test func placeholdersAreRejected() {
        for sentinel in [-4.0, 0, 1.5, 2.2, 5.2, 40.0, -9201.14] {
            #expect(!SensorCatalog.isValid(sentinel, coreFloatKey: true))
        }
        #expect(SensorCatalog.isValid(40.25, coreFloatKey: true))
        #expect(SensorCatalog.isValid(87.1, coreFloatKey: true))
    }

    @Test func quantizedSensorsMayReadExactly40() {
        // Battery (0.1 °C steps), NAND (1 °C) and ioft keys are not core placeholders.
        #expect(SensorCatalog.isValid(40.0))
        #expect(SensorCatalog.isCoreFamily("Tp0D") && SensorCatalog.isCoreFamily("Te05"))
        #expect(!SensorCatalog.isCoreFamily("TB0T") && !SensorCatalog.isCoreFamily("TG0C"))
    }

    @Test func m3FallbackWhenNoTpKeys() {
        #expect(SensorCatalog.category(forSMCKey: "Tf04", platform: .appleSilicon, hasTpFamily: false) == .cpu)
        #expect(SensorCatalog.category(forSMCKey: "Tf14", platform: .appleSilicon, hasTpFamily: false) == .gpu)
        #expect(SensorCatalog.category(forSMCKey: "TfC0", platform: .appleSilicon, hasTpFamily: true) == .other)
    }

    @Test func hidNames() {
        #expect(SensorCatalog.category(forHIDName: "PMU tdie3") == .soc)
        #expect(SensorCatalog.category(forHIDName: "pACC MTR Temp Sensor2") == .cpuPerformance)
        #expect(SensorCatalog.category(forHIDName: "NAND CH0 temp") == .storage)
        #expect(SensorCatalog.category(forHIDName: "gas gauge battery") == .battery)
    }
}

@Suite struct SnapshotTests {
    func reading(_ id: String, _ category: SensorCategory, _ celsius: Double) -> SensorReading {
        SensorReading(id: id, label: id, category: category, source: .smc, celsius: celsius)
    }

    func snapshot(_ sensors: [SensorReading], availability: FanAvailability = .none) -> ThermalSnapshot {
        ThermalSnapshot(date: Date(), platform: .appleSilicon, model: "test", sensors: sensors,
                        fanAvailability: availability, fans: [], fanTestFlag: 0)
    }

    @Test func cpuIsHottestCoreAndFallsBackToSoC() {
        let busy = snapshot([reading("a", .cpuPerformance, 80), reading("b", .cpuEfficiency, 85), reading("c", .soc, 60)])
        #expect(busy.cpuCelsius == 85)
        let gated = snapshot([reading("c", .soc, 60), reading("g", .gpu, 55)])
        #expect(gated.cpuCelsius == 60)
        #expect(gated.gpuCelsius == 55)
        #expect(snapshot([]).cpuCelsius == nil)
    }

    @Test func fanAvailabilityIsTriState() {
        #expect(!snapshot([], availability: .none).hasFans)
        #expect(!snapshot([], availability: .unknown("SMC unavailable")).hasFans)
        #expect(snapshot([], availability: .present(2)).hasFans)
    }

    @Test func systemModeCountsAsAutomatic() {
        #expect(FanMode.system.isAutomatic && FanMode.auto.isAutomatic && !FanMode.forced.isAutomatic)
    }
}

// MARK: - Phase 3: encoding, rules, protection

@Suite struct EncodeTests {
    @Test func roundTripsWritableTypes() {
        let flt = SMCCodec.encode(type: "flt ", size: 4, value: 2317)!
        #expect(flt == [0x00, 0xd0, 0x10, 0x45])                      // matches F0Mn bytes read on M4 Pro
        #expect(SMCCodec.decode(type: "flt ", bytes: flt) == 2317)
        #expect(SMCCodec.encode(type: "ui8 ", size: 1, value: 1) == [0x01])
        #expect(SMCCodec.encode(type: "ui16", size: 2, value: 0b101) == [0x00, 0x05])  // FS! mask
        #expect(SMCCodec.encode(type: "fpe2", size: 2, value: 2000) == [0x1f, 0x40])
    }

    @Test func rejectsValuesThatDoNotFit() {
        #expect(SMCCodec.encode(type: "ui8 ", size: 1, value: 256) == nil)
        #expect(SMCCodec.encode(type: "ui8 ", size: 1, value: -1) == nil)
        #expect(SMCCodec.encode(type: "ui8 ", size: 1, value: 1.5) == nil)
        #expect(SMCCodec.encode(type: "flt ", size: 4, value: .nan) == nil)
        #expect(SMCCodec.encode(type: "sp78", size: 2, value: 40) == nil)  // not a writable fan type
    }
}

@Suite struct RuleEngineTests {
    let low = TemperatureRule(source: .cpu, threshold: 80, percent: 40)
    let high = TemperatureRule(source: .cpu, threshold: 90, percent: 70)
    let gpu = TemperatureRule(source: .gpu, threshold: 85, percent: 60)

    func policy(_ rules: [TemperatureRule]) -> FanPolicy { FanPolicy(mode: .rules, rules: rules, hysteresis: 4) }

    @Test func nothingTriggeredMeansSystemAuto() {
        var engine = RuleEngine()
        #expect(engine.command(policy: policy([low, high]), inputs: .init(cpu: 70, gpu: 60)) == .systemAuto)
    }

    @Test func highestTriggeredRuleWins() {
        var engine = RuleEngine()
        guard case .percent(let p, _) = engine.command(policy: policy([low, high, gpu]), inputs: .init(cpu: 92, gpu: 88))
        else { Issue.record("expected percent"); return }
        #expect(p == 70)
    }

    @Test func hysteresisKeepsRuleUntilDropBelowThresholdMinusGap() {
        var engine = RuleEngine()
        let p = policy([low])
        #expect(engine.command(policy: p, inputs: .init(cpu: 80, gpu: nil)) != .systemAuto)   // on at threshold
        #expect(engine.command(policy: p, inputs: .init(cpu: 77, gpu: nil)) != .systemAuto)   // 77 > 76: stays on
        #expect(engine.command(policy: p, inputs: .init(cpu: 76, gpu: nil)) == .systemAuto)   // released
        #expect(engine.command(policy: p, inputs: .init(cpu: 79, gpu: nil)) == .systemAuto)   // must reach 80 again
    }

    @Test func disabledRulesAndMissingSensorsAreIgnored() {
        var engine = RuleEngine()
        var off = high
        off.enabled = false
        #expect(engine.command(policy: policy([off]), inputs: .init(cpu: 99, gpu: nil)) == .systemAuto)
        #expect(engine.command(policy: policy([gpu]), inputs: .init(cpu: 99, gpu: nil)) == .systemAuto)
    }

    @Test func hottestUsesMaxOfCPUAndGPU() {
        var engine = RuleEngine()
        let rule = TemperatureRule(source: .hottest, threshold: 85, percent: 50)
        #expect(engine.command(policy: policy([rule]), inputs: .init(cpu: 70, gpu: 86)) != .systemAuto)
    }

    @Test func fixedAndAutoModes() {
        var engine = RuleEngine()
        #expect(engine.command(policy: FanPolicy(mode: .systemAuto), inputs: .init(cpu: 99, gpu: 99)) == .systemAuto)
        guard case .percent(let p, _) = engine.command(policy: FanPolicy(mode: .fixed, fixedPercent: 35), inputs: .init(cpu: nil, gpu: nil))
        else { Issue.record("expected percent"); return }
        #expect(p == 35)
    }

    @Test func policyRoundTripsThroughJSON() throws {
        let original = FanPolicy(mode: .rules, fixedPercent: 20, rules: [low, gpu], hysteresis: 3)
        let data = try HelperCoding.encoder.encode(original)
        #expect(try HelperCoding.decoder.decode(FanPolicy.self, from: data) == original)
    }
}

@Suite struct SafetyGovernorTests {
    let t0 = Date(timeIntervalSince1970: 1_000_000)

    @Test func defaultsMatchChosenLimits() {
        let g = SafetyGovernor()
        #expect(g.smoothedLimit == 100 && g.instantLimit == 110 && g.clearBelow == 95 && g.clearAfter == 30)
    }

    @Test func limitScalesPeakAndClearLevels() {
        let low = SafetyGovernor(limit: 95), high = SafetyGovernor(limit: 105)
        #expect(low.smoothedLimit == 95 && low.instantLimit == 105 && low.clearBelow == 90)
        #expect(high.smoothedLimit == 105 && high.instantLimit == 115 && high.clearBelow == 100)
    }

    @Test func changingTheLimitKeepsAnActiveEmergency() {
        var g = SafetyGovernor(limit: 95)
        for i in 0...10 { _ = g.update(smoothedCPU: 96, instantCPU: 97, now: t0.addingTimeInterval(Double(i))) }
        guard case .emergency = g.state else { Issue.record("expected an emergency at limit 95"); return }
        g.setLimit(100)
        for i in 11...50 {   // 97 °C is above the new clear level (95): stays on
            guard case .emergency = g.update(smoothedCPU: 97, instantCPU: 97, now: t0.addingTimeInterval(Double(i))) else {
                Issue.record("a limit change dropped the emergency at \(i) s"); return
            }
        }
        _ = g.update(smoothedCPU: 95, instantCPU: 95, now: t0.addingTimeInterval(51))
        #expect(g.update(smoothedCPU: 95, instantCPU: 95, now: t0.addingTimeInterval(81)) == .normal)
    }

    @Test func higherLimitIgnoresAnM4ProAverageOf100() {
        // Measured today: the smoothed hottest sensor reaches 99.8 °C under ordinary load.
        var g = SafetyGovernor(limit: 103)
        for i in 0..<60 {
            #expect(g.update(smoothedCPU: 100, instantCPU: 108, now: t0.addingTimeInterval(Double(i))) == .normal)
        }
    }

    @Test func emergencyLimitIsValidatedAndDecodedWithDefault() throws {
        #expect(FanPolicy(emergencyLimit: 95).validated() != nil)
        #expect(FanPolicy(emergencyLimit: 105).validated() != nil)
        #expect(FanPolicy(emergencyLimit: 94).validated() == nil)
        #expect(FanPolicy(emergencyLimit: 106).validated() == nil)
        #expect(FanPolicy(emergencyLimit: .nan).validated() == nil)
        #expect(FanPolicy(emergencyLimit: 100.5).validated() == nil)
        // A policy saved by 0.5.0 has no emergencyLimit key.
        var old = try JSONSerialization.jsonObject(with: JSONEncoder().encode(FanPolicy())) as! [String: Any]
        old.removeValue(forKey: "emergencyLimit")
        let decoded = try JSONDecoder().decode(FanPolicy.self, from: JSONSerialization.data(withJSONObject: old))
        #expect(decoded.emergencyLimit == 100)
    }

    @Test func normalAppleSiliconPeaksDoNotTrigger() {
        var g = SafetyGovernor()
        // Measured on M4 Pro in ordinary use: P-core max 101–106 °C, average below 100.
        for i in 0..<30 {
            #expect(g.update(smoothedCPU: 98, instantCPU: 106, now: t0.addingTimeInterval(Double(i))) == .normal)
        }
    }

    @Test func rawPeakMustHoldThreeSeconds() {
        var g = SafetyGovernor()
        #expect(g.update(smoothedCPU: 95, instantCPU: 111, now: t0) == .normal)
        #expect(g.update(smoothedCPU: 95, instantCPU: 112, now: t0.addingTimeInterval(2)) == .normal)
        guard case .emergency = g.update(smoothedCPU: 95, instantCPU: 110, now: t0.addingTimeInterval(3))
        else { Issue.record("expected emergency after 3 s at ≥110"); return }
    }

    @Test func rawPeakDipRestartsTheThreeSeconds() {
        var g = SafetyGovernor()
        _ = g.update(smoothedCPU: 95, instantCPU: 115, now: t0)
        _ = g.update(smoothedCPU: 95, instantCPU: 108, now: t0.addingTimeInterval(1))   // dip
        #expect(g.update(smoothedCPU: 95, instantCPU: 115, now: t0.addingTimeInterval(2)) == .normal)
        #expect(g.update(smoothedCPU: 95, instantCPU: 115, now: t0.addingTimeInterval(4)) == .normal)
        guard case .emergency = g.update(smoothedCPU: 95, instantCPU: 115, now: t0.addingTimeInterval(5))
        else { Issue.record("expected emergency 3 s after the dip"); return }
    }

    @Test func smoothedLimitMustBeSustained() {
        var g = SafetyGovernor()
        #expect(g.update(smoothedCPU: 101, instantCPU: 105, now: t0) == .normal)
        #expect(g.update(smoothedCPU: 101, instantCPU: 105, now: t0.addingTimeInterval(9)) == .normal)
        guard case .emergency = g.update(smoothedCPU: 101, instantCPU: 105, now: t0.addingTimeInterval(10))
        else { Issue.record("expected emergency after 10 s"); return }
    }

    @Test func shortSpikeBelowCeilingDoesNotTrigger() {
        var g = SafetyGovernor()
        #expect(g.update(smoothedCPU: 101, instantCPU: 109, now: t0) == .normal)
        #expect(g.update(smoothedCPU: 95, instantCPU: 97, now: t0.addingTimeInterval(5)) == .normal)
        #expect(g.update(smoothedCPU: 101, instantCPU: 104, now: t0.addingTimeInterval(8)) == .normal)  // timer restarted
    }

    @Test func clearsOnlyAfterThirtySecondsFiveBelowTheLimit() {
        var g = SafetyGovernor()
        _ = g.update(smoothedCPU: 95, instantCPU: 111, now: t0.addingTimeInterval(-3))
        _ = g.update(smoothedCPU: 95, instantCPU: 111, now: t0)
        for i in 1...40 {   // 96 °C: above limit − 5, never clears
            guard case .emergency = g.update(smoothedCPU: 96, instantCPU: 97, now: t0.addingTimeInterval(Double(i))) else {
                Issue.record("cleared above 95 °C"); return
            }
        }
        guard case .emergency = g.update(smoothedCPU: 95, instantCPU: 96, now: t0.addingTimeInterval(41)) else { Issue.record("cleared too early"); return }
        guard case .emergency = g.update(smoothedCPU: 95, instantCPU: 96, now: t0.addingTimeInterval(70)) else { Issue.record("cleared too early"); return }
        #expect(g.update(smoothedCPU: 95, instantCPU: 96, now: t0.addingTimeInterval(71)) == .normal)
    }

    @Test func rawPeakAtLimitKeepsEmergencyEvenWhenAverageIsCool() {
        // One core stuck at ≥110 °C while the smoothed value is cool: the cool-down never starts.
        var g = SafetyGovernor()
        for i in 0...3 { _ = g.update(smoothedCPU: 85, instantCPU: 112, now: t0.addingTimeInterval(Double(i))) }
        for i in 4...130 {
            guard case .emergency = g.update(smoothedCPU: 85, instantCPU: 112, now: t0.addingTimeInterval(Double(i))) else {
                Issue.record("emergency cleared at \(i) s while the raw peak stayed at 112 °C"); return
            }
        }
    }

    @Test func peakDuringCoolDownRestartsTheCoolDown() {
        var g = SafetyGovernor()
        for i in 0...3 { _ = g.update(smoothedCPU: 95, instantCPU: 111, now: t0.addingTimeInterval(Double(i))) }
        for i in 4...32 { _ = g.update(smoothedCPU: 85, instantCPU: 85, now: t0.addingTimeInterval(Double(i))) }
        // A peak just before the 30 s mark must not let that mark clear it.
        for i in 33...37 {
            guard case .emergency = g.update(smoothedCPU: 85, instantCPU: 112, now: t0.addingTimeInterval(Double(i))) else {
                Issue.record("cleared during a raw peak at \(i) s"); return
            }
        }
        _ = g.update(smoothedCPU: 85, instantCPU: 85, now: t0.addingTimeInterval(38))   // cool-down restarts here
        guard case .emergency = g.update(smoothedCPU: 85, instantCPU: 85, now: t0.addingTimeInterval(67)) else {
            Issue.record("cleared less than 30 s after the last peak"); return
        }
        #expect(g.update(smoothedCPU: 85, instantCPU: 85, now: t0.addingTimeInterval(68)) == .normal)
    }

    @Test func sensorGapDoesNotCountTowardClearing() {
        var g = SafetyGovernor()
        for i in 0...3 { _ = g.update(smoothedCPU: 95, instantCPU: 111, now: t0.addingTimeInterval(Double(i))) }
        _ = g.update(smoothedCPU: 85, instantCPU: 85, now: t0.addingTimeInterval(4))
        _ = g.update(smoothedCPU: nil, instantCPU: nil, now: t0.addingTimeInterval(30))   // gap
        // 4 s → 40 s spans the gap: it must not count, so the cool-down starts again at 40 s.
        guard case .emergency = g.update(smoothedCPU: 85, instantCPU: 85, now: t0.addingTimeInterval(40)) else {
            Issue.record("a read gap counted toward the 30 s cool-down"); return
        }
        guard case .emergency = g.update(smoothedCPU: 85, instantCPU: 85, now: t0.addingTimeInterval(69)) else {
            Issue.record("a read gap counted toward the 30 s cool-down"); return
        }
        #expect(g.update(smoothedCPU: 85, instantCPU: 85, now: t0.addingTimeInterval(70)) == .normal)
    }

    @Test func missingSensorsBecomeSensorLoss() {
        var g = SafetyGovernor()
        #expect(g.update(smoothedCPU: nil, instantCPU: nil, now: t0) == .normal)
        #expect(g.update(smoothedCPU: nil, instantCPU: nil, now: t0.addingTimeInterval(5)) == .sensorLoss)
        #expect(g.update(smoothedCPU: 60, instantCPU: 60, now: t0.addingTimeInterval(6)) == .normal)
    }

    @Test func smootherConvergesWithTimeConstant() {
        var s = Smoother(timeConstant: 4)
        #expect(s.add(60, at: t0) == 60)
        let after4 = s.add(100, at: t0.addingTimeInterval(4))!
        #expect(abs(after4 - (60 + 40 * (1 - exp(-1)))) < 0.001)
        #expect(s.add(nil, at: t0.addingTimeInterval(5)) == after4)
    }
}

/// Talks to real hardware; opt in with THERMOBAR_HW_TESTS=1. Writes the value the key already holds.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["THERMOBAR_HW_TESTS"] == "1" && getuid() != 0))
struct HardwareTests {
    @Test func unprivilegedWriteIsRejectedByTheKernel() throws {
        let smc = try SMCConnection()
        let current = try smc.read("F1Tg")
        #expect(throws: SMCError.notPrivileged("F1Tg")) {
            try smc.write("F1Tg", bytes: current.bytes)
        }
    }
}

@Suite struct PolicyValidationTests {
    @Test func defaultsAreValid() { #expect(FanPolicy().validated() != nil) }

    @Test func rejectsOutOfRangeValues() {
        #expect(FanPolicy(fixedPercent: 1e300).validated() == nil)
        #expect(FanPolicy(fixedPercent: -1).validated() == nil)
        #expect(FanPolicy(hysteresis: .infinity).validated() == nil)
        #expect(FanPolicy(rules: [TemperatureRule(source: .cpu, threshold: 500, percent: 50)]).validated() == nil)
        #expect(FanPolicy(rules: [TemperatureRule(source: .cpu, threshold: 80, percent: 101)]).validated() == nil)
        let many = (0..<9).map { _ in TemperatureRule(source: .cpu, threshold: 80, percent: 50) }
        #expect(FanPolicy(rules: many).validated() == nil)
        let dup = TemperatureRule(source: .cpu, threshold: 80, percent: 50)
        #expect(FanPolicy(rules: [dup, dup]).validated() == nil)
    }
}

@Suite struct SmootherStalenessTests {
    let t0 = Date(timeIntervalSince1970: 2_000_000)

    @Test func briefGapKeepsValueLongGapDropsIt() {
        var s = Smoother(timeConstant: 4, staleAfter: 5)
        _ = s.add(101, at: t0)
        #expect(s.add(nil, at: t0.addingTimeInterval(3)) == 101)   // one missed sample: keep
        #expect(s.add(nil, at: t0.addingTimeInterval(6)) == nil)   // power-gated sensor: forget
        #expect(s.add(50, at: t0.addingTimeInterval(7)) == 50)     // restarts from the fresh sample
    }

    @Test func gpuGoneLetsEmergencyClear() {
        var gpu = Smoother(timeConstant: 4, staleAfter: 5)
        var g = SafetyGovernor()
        _ = gpu.add(115, at: t0)
        _ = g.update(smoothedCPU: gpu.value, instantCPU: 115, now: t0.addingTimeInterval(-3))
        guard case .emergency = g.update(smoothedCPU: gpu.value, instantCPU: 115, now: t0) else { Issue.record("expected emergency"); return }
        var state = g.state
        for i in 1...80 {
            let t = t0.addingTimeInterval(Double(i))
            let hottest = [gpu.add(nil, at: t), 45].compactMap { $0 }.max()
            state = g.update(smoothedCPU: hottest, instantCPU: 45, now: t)
        }
        #expect(state == .normal)
    }
}

// MARK: - Time series

@Suite struct RingBufferTests {
    @Test func keepsTheNewestInOrder() {
        var r = RingBuffer<Int>(capacity: 3)
        for i in 1...5 { r.append(i) }
        #expect(Array(r) == [3, 4, 5])
        #expect(r.count == 3 && r.first == 3 && r.last == 5)
    }

    @Test func historyCapsAtFifteenMinutes() {
        var h = ThermalHistory()
        let t0 = Date(timeIntervalSince1970: 3_000_000)
        for i in 0..<1000 {
            h.append(timestamp: t0.addingTimeInterval(Double(i)), cpuAvg: 50, cpuPeak: 60, gpuAvg: 40, gpuPeak: 45, fanRPMs: [2000])
        }
        #expect(h.samples.count == 900)
        #expect(h.samples.first?.timestamp == t0.addingTimeInterval(100))
        #expect(h.window(last: 60, endingAt: t0.addingTimeInterval(999)).count == 60)
    }
}

@Suite struct EMATests {
    @Test func alphaQuarterDampsASpike() {
        var e = ExponentialAverage(alpha: 0.25)
        e.add(90)
        #expect(e.add(110) == 95)        // 90 + 0.25·20: a 20° spike moves the number by 5°
        #expect(e.add(90) == 93.75)
    }

    @Test func forgetsAfterFiveMissingSamples() {
        var e = ExponentialAverage(alpha: 0.25, maxMissing: 5)
        e.add(80)
        for _ in 0..<5 { #expect(e.add(nil) == 80) }
        #expect(e.add(nil) == nil)
        #expect(e.add(60) == 60)
    }

    @Test func historyRecordsEMAOfTheAverage() {
        var h = ThermalHistory()
        let t0 = Date(timeIntervalSince1970: 4_000_000)
        h.append(timestamp: t0, cpuAvg: 80, cpuPeak: 100, gpuAvg: nil, gpuPeak: nil, fanRPMs: [])
        let s = h.append(timestamp: t0.addingTimeInterval(1), cpuAvg: 100, cpuPeak: 116, gpuAvg: nil, gpuPeak: nil, fanRPMs: [])
        #expect(s.cpuEMA == 85 && s.cpuPeak == 116 && s.gpuEMA == nil)
    }
}

@Suite struct DownsampleTests {
    @Test func keepsPeaksAndAveragesMeansInTimeAlignedBuckets() {
        let t0 = Date(timeIntervalSince1970: 5_000_001)   // 5_000_001 / 3 → bucket starts at 5_000_001
        let raw = (0..<6).map { i in
            ThermalSample(timestamp: t0.addingTimeInterval(Double(i)), cpuAvg: Double(60 + i), cpuPeak: i == 1 ? 115 : 90,
                          gpuAvg: nil, gpuPeak: nil, fanRPMs: [2000 + i * 100, i == 0 ? nil : 3000], cpuEMA: 60, gpuEMA: nil)
        }
        let d = ThermalHistory.downsample(raw, bucketSeconds: 3)
        #expect(d.count == 2)
        #expect(d[0].cpuPeak == 115)                      // the spike survives
        #expect(d[0].cpuAvg == 61)
        #expect(d[0].fanRPMs == [2100, 3000])             // fan 2's missing read does not shift fans
        #expect(d[0].timestamp == t0)
    }

    @Test func finishedBucketsDoNotChangeAsTheWindowSlides() {
        let t0 = Date(timeIntervalSince1970: 7_000_000)
        let all = (0..<20).map { i in
            ThermalSample(timestamp: t0.addingTimeInterval(Double(i)), cpuAvg: Double(i % 7), cpuPeak: Double(i % 5),
                          gpuAvg: nil, gpuPeak: nil, fanRPMs: [], cpuEMA: nil, gpuEMA: nil)
        }
        let a = ThermalHistory.downsample(Array(all[0..<15]), bucketSeconds: 3)
        let b = ThermalHistory.downsample(Array(all[1..<16]), bucketSeconds: 3)
        // Buckets fully inside both windows are identical.
        let shared = Set(a.dropFirst().dropLast().map(\.timestamp)).intersection(b.dropFirst().dropLast().map(\.timestamp))
        #expect(!shared.isEmpty)
        for t in shared { #expect(a.first { $0.timestamp == t } == b.first { $0.timestamp == t }) }
    }

    @Test func gapRestartsEMAAndSegment() {
        var h = ThermalHistory()
        let t0 = Date(timeIntervalSince1970: 8_000_000)
        h.append(timestamp: t0, cpuAvg: 95, cpuPeak: 100, gpuAvg: nil, gpuPeak: nil, fanRPMs: [])
        let after = h.append(timestamp: t0.addingTimeInterval(300), cpuAvg: 45, cpuPeak: 50, gpuAvg: nil, gpuPeak: nil, fanRPMs: [])
        #expect(after.cpuEMA == 45 && after.segment == 1)
    }

    @Test func nearestPicksClosestSample() {
        let t0 = Date(timeIntervalSince1970: 6_000_000)
        let raw = (0..<10).map { i in
            ThermalSample(timestamp: t0.addingTimeInterval(Double(i)), cpuAvg: nil, cpuPeak: nil,
                          gpuAvg: nil, gpuPeak: nil, fanRPMs: [], cpuEMA: nil, gpuEMA: nil)
        }
        #expect(ThermalHistory.nearest(to: t0.addingTimeInterval(4.4), in: raw)?.timestamp == t0.addingTimeInterval(4))
        #expect(ThermalHistory.nearest(to: t0.addingTimeInterval(4.6), in: raw)?.timestamp == t0.addingTimeInterval(5))
        #expect(ThermalHistory.nearest(to: t0.addingTimeInterval(-9), in: raw)?.timestamp == t0)
        #expect(ThermalHistory.nearest(to: t0.addingTimeInterval(99), in: raw)?.timestamp == t0.addingTimeInterval(9))
    }
}

// MARK: - Picking a mode installs the helper on demand

@Suite struct ModeSelectionTests {
    @Test func manualWithoutHelperOpensPasswordDialog() {
        #expect(ModeSelection.select(.fixed, helper: .notInstalled, installing: false) == .installThenApply(.fixed))
        #expect(ModeSelection.select(.rules, helper: .failed, installing: false) == .installThenApply(.rules))
    }

    @Test func connectedHelperAppliesImmediately() {
        #expect(ModeSelection.select(.fixed, helper: .connected, installing: false) == .apply(.fixed))
        #expect(ModeSelection.select(.rules, helper: .connecting, installing: false) == .awaitConnection(.rules))
    }

    @Test func systemAutoNeverNeedsTheHelper() {
        #expect(ModeSelection.select(.systemAuto, helper: .notInstalled, installing: false) == .apply(.systemAuto))
        #expect(ModeSelection.select(.systemAuto, helper: .notInstalled, installing: true) == .apply(.systemAuto))
    }

    @Test func secondPickWhileInstallingIsIgnored() {
        #expect(ModeSelection.select(.rules, helper: .notInstalled, installing: true) == .ignore)
    }

    @Test func cancelOrFailureRevertsToSystemAuto() {
        #expect(ModeSelection.installFinished(.installed, requested: .fixed) == .apply(.fixed))
        #expect(ModeSelection.installFinished(.cancelled, requested: .fixed) == .revertToAuto(.passwordCancelled))
        #expect(ModeSelection.installFinished(.failed("disk full"), requested: .rules) == .revertToAuto(.installFailed("disk full")))
        #expect(ModeSelection.connectionFailed(reason: "x") == .revertToAuto(.helperUnreachable("x")))
    }

    @Test func failureReasonIsOneShortLine() {
        #expect(ModeSelection.shortReason("codesign: a sealed resource is missing\nhelper install failed\n\n") == "helper install failed")
        #expect(ModeSelection.shortReason("") == "unknown error")
        let long = ModeSelection.shortReason(String(repeating: "x", count: 200))
        #expect(long.count == 90 && long.hasSuffix("…"))
    }
}


// MARK: - Display units and helper text

@Suite struct PrivilegedResultTests {
    @Test func success() {
        #expect(ModeSelection.privilegedResult(exitStatus: 0, stderr: "") == .installed)
    }
    @Test func cancelInAnyLanguage() {
        #expect(ModeSelection.privilegedResult(exitStatus: 1, stderr: "6:22: execution error: User canceled. (-128)\n") == .cancelled)
        #expect(ModeSelection.privilegedResult(exitStatus: 1, stderr: "0:9: execution error: 사용자가 취소했습니다. (-128)") == .cancelled)
    }
    @Test func scriptErrorKeepsItsLastLine() {
        let raw = "0:80: execution error: first\rhelper binary not found in /x (3)\n"
        #expect(ModeSelection.privilegedResult(exitStatus: 1, stderr: raw) == .failed("helper binary not found in /x"))
    }
    @Test func unparseableOutputStillFails() {
        #expect(ModeSelection.privilegedResult(exitStatus: 1, stderr: "") == .failed("helper command failed (exit 1)"))
        #expect(ModeSelection.privilegedResult(exitStatus: 2, stderr: "osascript: weird") == .failed("osascript: weird"))
    }
}

@Suite struct ReleaseInfoTests {
    private func json(tag: String = "v0.5.0", prerelease: Bool = false, host: String = "https://github.com/hyoj0942/ThermoBar",
                      names: [String] = ["ThermoBar-0.5.0.zip", "ThermoBar-0.5.0.zip.sha256"]) -> Data {
        let assets = names.map { #"{"name":"\#($0)","browser_download_url":"\#(host)/releases/download/\#(tag)/\#($0)"}"# }
        return Data(#"{"tag_name":"\#(tag)","html_url":"https://github.com/hyoj0942/ThermoBar/releases/tag/\#(tag)","draft":false,"prerelease":\#(prerelease),"assets":[\#(assets.joined(separator: ","))]}"#.utf8)
    }
    @Test func parsesLatestRelease() {
        let r = ReleaseInfo.parse(json(), repository: "hyoj0942/ThermoBar")
        #expect(r?.version == "0.5.0")
        #expect(r?.zip.lastPathComponent == "ThermoBar-0.5.0.zip")
        #expect(r?.checksum.lastPathComponent == "ThermoBar-0.5.0.zip.sha256")
    }
    @Test func rejectsWhatItShouldNotTrust() {
        #expect(ReleaseInfo.parse(json(prerelease: true), repository: "hyoj0942/ThermoBar") == nil)
        #expect(ReleaseInfo.parse(json(host: "https://evil.example/hyoj0942/ThermoBar"), repository: "hyoj0942/ThermoBar") == nil)
        #expect(ReleaseInfo.parse(json(names: ["ThermoBar-0.5.0.zip"]), repository: "hyoj0942/ThermoBar") == nil)
        #expect(ReleaseInfo.parse(json(tag: "nightly"), repository: "hyoj0942/ThermoBar") == nil)
        #expect(ReleaseInfo.parse(Data("{}".utf8), repository: "hyoj0942/ThermoBar") == nil)
    }
    @Test func versionOrder() {
        #expect(ReleaseInfo.isNewer("0.4.1", than: "0.4.0"))
        #expect(ReleaseInfo.isNewer("0.10.0", than: "0.9.9"))
        #expect(ReleaseInfo.isNewer("1.0", than: "0.9.9"))
        #expect(!ReleaseInfo.isNewer("0.4.0", than: "0.4.0"))
        #expect(!ReleaseInfo.isNewer("0.4", than: "0.4.0"))
        #expect(!ReleaseInfo.isNewer("0.3.9", than: "0.4.0"))
        #expect(!ReleaseInfo.isNewer("0.5.0-beta", than: "0.4.0"))
        #expect(!ReleaseInfo.isNewer("0.5.0", than: "dev"))
    }
    @Test func checksumLine() {
        let hex = String(repeating: "aB", count: 32)
        #expect(ReleaseInfo.expectedDigest(in: "\(hex)  ThermoBar-0.5.0.zip\n", for: "ThermoBar-0.5.0.zip") == hex.lowercased())
        #expect(ReleaseInfo.expectedDigest(in: "\(hex) *ThermoBar-0.5.0.zip", for: "ThermoBar-0.5.0.zip") == hex.lowercased())
        #expect(ReleaseInfo.expectedDigest(in: "\(hex)  other.zip", for: "ThermoBar-0.5.0.zip") == nil)
        #expect(ReleaseInfo.expectedDigest(in: "abc  ThermoBar-0.5.0.zip", for: "ThermoBar-0.5.0.zip") == nil)
    }
}

@Suite struct DisplayFormatTests {
    @Test func fahrenheitConversion() {
        #expect(TemperatureUnit.fahrenheit.value(100) == 212)
        #expect(TemperatureUnit.fahrenheit.value(0) == 32)
        #expect(TemperatureUnit.fahrenheit.delta(5) == 9)
        #expect(abs(TemperatureUnit.fahrenheit.celsius(from: 212) - 100) < 1e-9)
        #expect(TemperatureUnit.celsius.degrees(87.6) == "88°")
        #expect(TemperatureUnit.fahrenheit.degrees(87.6) == "190°")
        #expect(TemperatureUnit.fahrenheit.degrees(nil) == "—")
    }

    /// Real rule text from the engine, so a wording change in the helper breaks this test.
    @Test func ruleDecisionText() {
        var engine = RuleEngine()
        let policy = FanPolicy(mode: .rules, rules: [TemperatureRule(source: .cpu, threshold: 80, percent: 40)])
        guard case .percent(_, let reason) = engine.command(policy: policy, inputs: .init(cpu: 85, gpu: nil)) else {
            Issue.record("rule should match"); return
        }
        #expect(reason == "CPU ≥ 80° → 40%")
        #expect(HelperText.display(reason, unit: .fahrenheit, korean: false) == "CPU ≥ 176° → 40%")
        #expect(HelperText.display(reason, unit: .celsius, korean: true) == "CPU ≥ 80° → 40%")
    }

    @Test func manualAndEmergencyText() {
        var engine = RuleEngine()
        guard case .percent(_, let manual) = engine.command(policy: FanPolicy(mode: .fixed, fixedPercent: 55),
                                                           inputs: .init(cpu: 50, gpu: nil)) else {
            Issue.record("manual should give a percent"); return
        }
        #expect(HelperText.display(manual, unit: .celsius, korean: true) == "수동 55%")

        var g = SafetyGovernor()
        let t0 = Date()
        _ = g.update(smoothedCPU: 95, instantCPU: 112, now: t0)
        guard case .emergency(let reason) = g.update(smoothedCPU: 95, instantCPU: 112, now: t0.addingTimeInterval(3)) else {
            Issue.record("peak tier should trip"); return
        }
        #expect(HelperText.display(reason, unit: .celsius, korean: true) == "피크 112° ≥ 110°, 3초 지속")
        #expect(HelperText.display("Maximum (\(reason))", unit: .fahrenheit, korean: true) == "최대 (피크 234° ≥ 230°, 3초 지속)")
    }

    @Test func autoDecisionText() {
        #expect(HelperText.display("System Auto", unit: .celsius, korean: true) == "시스템 자동")
        #expect(HelperText.display("System Auto (app not connected)", unit: .celsius, korean: true) == "시스템 자동 (앱 연결 안 됨)")
        #expect(HelperText.display("System Auto (macOS reclaimed the fans; retry in 12 s)", unit: .celsius, korean: true)
                == "시스템 자동 (macOS가 팬을 되찾음, 12초 후 다시 시도)")
        #expect(HelperText.display("some raw error 0x1", unit: .fahrenheit, korean: true) == "some raw error 0x1")
    }

    @Test func protectionAndErrorText() {
        #expect(HelperText.display("no CPU/GPU temperature: macOS keeps control", unit: .celsius, korean: true)
                == "CPU/GPU 온도를 읽을 수 없음: macOS가 제어")
        #expect(HelperText.display("fan 0: macOS took control back", unit: .celsius, korean: false) == "Fan 1: macOS took control back")
        #expect(HelperText.display("fan 1: macOS took control back", unit: .celsius, korean: true) == "팬 2: macOS가 제어를 되찾음")
        #expect(HelperText.display("System Auto (no writable fan mode key)", unit: .celsius, korean: true)
                == "시스템 자동 (쓸 수 있는 팬 모드 키 없음)")
        #expect(HelperText.display("fan control unavailable: no fans", unit: .celsius, korean: true) == "팬 제어 불가: 팬 없음")
        #expect(HelperText.display("invalid policy", unit: .celsius, korean: true) == "잘못된 정책")
        #expect(HelperText.display("fan control unavailable: fan 0 limits unreadable or invalid (min ?, max 7826.0)",
                                   unit: .celsius, korean: true) == "팬 제어 불가: 팬 1 속도 한계를 읽을 수 없거나 잘못됨 (min ?, max 7826.0)")
    }

    /// The exact strings the control loop uses must stay in sync with the translations above.
    @Test func controlLoopStringsAreKnown() throws {
        let source = try String(contentsOfFile: #filePath.replacingOccurrences(
            of: "Tests/ThermalKitTests/ThermalKitTests.swift", with: "Sources/FanControlKit/ControlLoop.swift"), encoding: .utf8)
        #expect(source.contains("\"no CPU/GPU temperature: macOS keeps control\""))
        #expect(source.contains("\"System Auto (app not connected)\""))
        #expect(source.contains("\"System Auto (macOS reclaimed the fans; retry in "))
        // The helper applies the user's emergency limit to the governor.
        #expect(source.contains("governor.setLimit(policy.emergencyLimit)"))
    }
}

@Suite struct FanModeKeyTests {
    @Test func detectsEachSpelling() {
        #expect(FanModeKey.detect { $0 == "F0Md" } == .upper)
        #expect(FanModeKey.detect { $0 == "F0md" } == .lower)   // M5: F0md / F1md, no F0Md
        #expect(FanModeKey.detect { $0 == "F0Md" || $0 == "F0md" } == .upper)   // existing path wins
        #expect(FanModeKey.detect { _ in false } == nil)
        #expect(FanModeKey.detect { $0 == "F1md" } == nil)   // decided by fan 0
    }

    @Test func buildsPerFanKeys() {
        #expect(FanModeKey.lower.key(1) == "F1md")
        #expect(FanModeKey.upper.key(0) == "F0Md")
        #expect(FanModeKey.lower.pattern == "F%dmd")
    }

    @Test func noHardCodedModeKeySpelling() throws {
        // Every fan mode read and write must go through FanModeKey, or M5 Macs break again.
        let root = #filePath.replacingOccurrences(of: "Tests/ThermalKitTests/ThermalKitTests.swift", with: "")
        let files = (FileManager.default.enumerator(atPath: root + "Sources")?.allObjects as? [String] ?? [])
            .filter { $0.hasSuffix(".swift") && !$0.hasSuffix("FanModeKey.swift") }
        #expect(files.count > 10)
        for file in files {
            let source = try String(contentsOfFile: root + "Sources/" + file, encoding: .utf8)
            #expect(!source.contains("Md\")") && !source.contains("F0Md"), "\(file) spells the mode key directly")
        }
    }
}
