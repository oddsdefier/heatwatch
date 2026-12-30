import Foundation
import HeatWatchCore

enum ThermalAssessmentChecks {
    static func run() throws {
        // 1. HeatStatus classification boundaries & authoritative macOS pressure overrides.
        for (temperature, expected): (Double, HeatStatus) in [
            (10, .ok), (40, .ok), (49.9, .ok), (50, .warm),
            (79.9, .warm), (80, .hot), (105, .hot), (110, .hot), (149.9, .hot)
        ] {
            precondition(HeatStatus.evaluate(cpuTemperature: temperature, thermalState: .normal) == expected)
        }
        for temperature: Double? in [40, 65, 90, nil] {
            precondition(HeatStatus.evaluate(cpuTemperature: temperature, thermalState: .warm) == .warning)
            precondition(HeatStatus.evaluate(cpuTemperature: temperature, thermalState: .high) == .warning)
            precondition(HeatStatus.evaluate(cpuTemperature: temperature, thermalState: .critical) == .critical)
        }
        for temperature: Double? in [nil, 0, 9.9, 150, .nan, .infinity, -.infinity] {
            precondition(HeatStatus.evaluate(cpuTemperature: temperature, thermalState: .normal) == .unavailable)
        }
        precondition(HeatStatus.evaluate(cpuTemperature: 40, thermalState: .unknown) == .unavailable)
        for status in HeatStatus.allCases {
            precondition(!status.rawValue.isEmpty && !status.guidance.isEmpty)
        }

        // 2. Typed ThermalPressure and MemoryPressure JSON compatibility & unknown fallback.
        let decodedUnknownPressure = try JSONDecoder().decode(ThermalPressure.self, from: Data("\"FutureState\"".utf8))
        precondition(decodedUnknownPressure == .unknown)
        let decodedUnknownMem = try JSONDecoder().decode(MemoryPressure.self, from: Data("\"Other\"".utf8))
        precondition(decodedUnknownMem == .unavailable)
        let encodedHigh = try JSONEncoder().encode(ThermalPressure.high)
        let encodedWarn = try JSONEncoder().encode(MemoryPressure.warning)
        precondition(String(decoding: encodedHigh, as: UTF8.self) == "\"High\"")
        precondition(String(decoding: encodedWarn, as: UTF8.self) == "\"Warning\"")

        // 3. TemperatureUnit, HeatScale, MemoryPressure, & SamplingProfile pure rules.
        precondition(abs(TemperatureUnit.fahrenheit.convert(0) - 32) < 0.001)
        precondition(abs(TemperatureUnit.fahrenheit.convert(100) - 212) < 0.001)
        precondition(TemperatureUnit.celsius.format(55.4, decimals: 1, includeUnit: true) == "55.4°C")
        precondition(TemperatureUnit.fahrenheit.format(50.0, decimals: 0, includeUnit: true) == "122°F")
        precondition(TemperatureUnit.celsius.format(.nan, decimals: 1, includeUnit: true) == "—°C")
        precondition(TemperatureUnit.celsius.format(.infinity, decimals: 1, includeUnit: true) == "—°C")
        precondition(TemperatureUnit.celsius.format(-0.0, decimals: 1, includeUnit: false) == "0.0°")
        precondition(TemperatureUnit.celsius.format(42.0, decimals: -2, includeUnit: false) == "42°")
        precondition(TemperatureUnit.celsius.formatSlope(.nan) == "—°/m")
        precondition(TemperatureUnit.celsius.formatSlope(-0.01) == "+0.0°/m")
        precondition(TemperatureUnit.fahrenheit.formatSlope(1.0) == "+1.8°/m")
        precondition(HeatScale.cpu.fraction(.nan) == 0 && HeatScale.cpu.fraction(.infinity) == 0 && HeatScale.cpu.fraction(-.infinity) == 0)
        precondition(HeatScale.cpu.band(for: .nan).tone == .low)
        precondition(HeatScale.cpu.formatValue(.nan, temperatureUnit: .celsius) == "—°C")
        let fanScale = HeatScale.fan(minimum: 5000, maximum: 1200) // inverted bounds must not crash
        precondition(fanScale.maximum > fanScale.minimum && !fanScale.bands.isEmpty)
        precondition(fanScale.rangeText(fanScale.bands[0], temperatureUnit: .celsius).contains("rpm"))
        precondition(MemoryPressure.warning.isElevated && MemoryPressure.critical.isElevated)
        precondition(!MemoryPressure.normal.isElevated && !MemoryPressure.unavailable.isElevated)
        precondition(SamplingProfile.smart.interval(panelVisible: false, status: .ok, warmingUp: false) == 10)
        precondition(SamplingProfile.smart.interval(panelVisible: false, status: .warm, warmingUp: false) == 5)
        precondition(SamplingProfile.smart.interval(panelVisible: true, status: .ok, warmingUp: false) == 5)
        precondition(SamplingProfile.fast.interval(panelVisible: true, status: .ok, warmingUp: false) == 2)
        precondition(SamplingProfile.balanced.interval(panelVisible: true, status: .ok, warmingUp: false) == 5)
        precondition(SamplingProfile.saver.interval(panelVisible: false, status: .ok, warmingUp: false) == 10)

        // 4. ThermalBudget, slope, and GateResult.
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        func snap(
            cpu: Double? = 45,
            thermal: ThermalPressure = .normal,
            mem: MemoryPressure = .normal,
            slope: Double? = nil,
            battery: Double? = 32,
            charging: Bool? = false,
            fan: Double? = 1800,
            fanMax: Double? = 6000,
            cores: Int = 10,
            contributors: [Contributor] = []
        ) -> Snapshot {
            Snapshot(
                date: now, chip: "Apple M4", sensors: [], cpuTemperature: cpu, cpuPeak: cpu,
                gpuTemperature: 40, batteryTemperature: battery, fanRPM: fan, fanCount: 1,
                fanMinimum: 1200, fanMaximum: fanMax, gpuUsage: 10, charging: charging,
                systemPowerWatts: 12.5, memoryPressure: mem, cpuCores: cores,
                performanceCores: 4, efficiencyCores: 6, cpuTrendPerMinute: slope,
                thermalState: thermal, contributors: contributors, treeContributors: [], processes: [],
                orphanedProcesses: [], observedProcesses: 10, sampleSeconds: 5,
                evidenceSeconds: 30, explanation: "OK", notice: nil
            )
        }

        let full = ThermalAssessment.budget(for: snap(cpu: 42))
        precondition(full.level == .full && full.concurrencyFactor == 1.0 && full.recommendedWorkers == 10 && full.exitCode == 0)
        precondition(ThermalAssessment.budget(for: snap(cpu: 42, mem: .critical)).level == .reduced)
        precondition(ThermalAssessment.budget(for: snap(cpu: 62, slope: 0.3)).level == .full)
        precondition(ThermalAssessment.budget(for: snap(cpu: 62, slope: 4.5)).level == .reduced)
        precondition(ThermalAssessment.budget(for: snap(cpu: 62, battery: 43, charging: true)).level == .reduced)
        precondition(ThermalAssessment.budget(for: snap(cpu: 62, fan: 5600, fanMax: 6000)).level == .reduced)
        precondition(ThermalAssessment.budget(for: snap(cpu: 84, slope: 0.2)).level == .reduced)
        precondition(ThermalAssessment.budget(for: snap(cpu: 84, slope: 2.5)).level == .cooldown)
        precondition(ThermalAssessment.budget(for: snap(cpu: 93)).level == .cooldown)
        precondition(ThermalAssessment.budget(for: snap(cpu: 55, thermal: .high)).level == .cooldown)
        let critical = ThermalAssessment.budget(for: snap(cpu: 55, thermal: .critical))
        precondition(critical.level == .stop && critical.recommendedWorkers == 0 && critical.exitCode == 30)
        precondition(ThermalAssessment.budget(for: snap(cpu: nil, thermal: .normal)).level == .unknown)
        for badCPU: Double in [.nan, .infinity, -.infinity, 0, 155] {
            let badBudget = ThermalAssessment.budget(for: snap(cpu: badCPU, thermal: .normal))
            precondition(badBudget.level == .unknown && !badBudget.reason.lowercased().contains("nan"),
                         "Invalid CPU temp \(badCPU) must yield .unknown, got \(badBudget)")
            let badGate = ThermalAssessment.gate(for: snap(cpu: badCPU, thermal: .normal), maxTempC: 80)
            precondition(!badGate.allowed, "Invalid CPU temp \(badCPU) must never bypass gate maxTempC")
        }

        let history = [
            HistoryPoint(date: now.addingTimeInterval(-60), cpu: 50, gpu: nil),
            HistoryPoint(date: now.addingTimeInterval(-40), cpu: 52, gpu: nil),
            HistoryPoint(date: now.addingTimeInterval(-20), cpu: 54, gpu: nil),
            HistoryPoint(date: now, cpu: 56, gpu: nil)
        ]
        precondition(ThermalAssessment.trendSlopePerMinute(history: history) == 6.0)
        precondition(ThermalAssessment.trendSlopePerMinute(history: Array(history.prefix(2))) == nil)
        precondition(ThermalAssessment.trendSlopePerMinute(history: history.reversed()) == 6.0,
                     "Out-of-order history must still compute accurate slope")
        precondition(ThermalAssessment.trendSlopePerMinute(history: history, windowSeconds: 0) == nil)
        let flatHistory = [
            HistoryPoint(date: now.addingTimeInterval(-40), cpu: 50, gpu: nil),
            HistoryPoint(date: now.addingTimeInterval(-20), cpu: 50, gpu: nil),
            HistoryPoint(date: now, cpu: 50, gpu: nil)
        ]
        let flatSlope = ThermalAssessment.trendSlopePerMinute(history: flatHistory)
        precondition(flatSlope == 0 && flatSlope?.sign == .plus, "Flat slope must normalize -0.0 to +0.0")

        precondition(ThermalAssessment.gate(for: snap(cpu: 72), maxTempC: 80).allowed)
        precondition(!ThermalAssessment.gate(for: snap(cpu: 84), maxTempC: 80).allowed)
        precondition(!ThermalAssessment.gate(for: snap(cpu: 84), maxTempC: nil, allowReduced: false).allowed)
        precondition(!ThermalAssessment.gate(for: snap(cpu: nil), maxTempC: 80).allowed)
        precondition(!ThermalAssessment.gate(for: snap(cpu: 50), maxTempC: .nan).allowed)

        // 5. Contributor display projection (macOS system rollup, normalization, and severity).
        let sys1 = Contributor(id: "WindowServer", name: "WindowServer", cpu: 30, averageCPU: 25, processCount: 1)
        let sys2 = Contributor(id: "mds_stores", name: "mds_stores", cpu: 15, averageCPU: 20, processCount: 1)
        let app1 = Contributor(id: "Editor", name: "Editor", cpu: 80, averageCPU: 70, processCount: 4, memoryMB: 1200, burnSeconds: 180)
        let obs = SampleObservation(
            snapshot: snap(cpu: 65, cores: 10, contributors: [app1, sys1, sys2]),
            controls: ControlIndex(
                byApp: [
                    "WindowServer": ContributorControl(isSystem: true),
                    "mds_stores": ContributorControl(isSystem: true),
                    "Editor": ContributorControl(applicationPaths: ["/Applications/Editor.app"], isOwnUser: true)
                ],
                byTreeApp: [:],
                byPID: [:]
            )
        )
        let projected = ThermalAssessment.projectContributors(from: obs, treeMode: false, normalizeByChip: true, limit: 5)
        precondition(projected.rows.count == 2)
        precondition(projected.rows[0].contributor.name == "Editor" && projected.rows[0].displayedCPU == 7.0)
        precondition(projected.rows[0].severity == .hot && projected.rows[0].subtitle == "3m hot")
        let sysRow = projected.rows[1]
        precondition(sysRow.isSystemSummary && sysRow.contributor.averageCPU == 45 && sysRow.displayedCPU == 4.5)
        precondition(sysRow.subtitle == "incl. WindowServer")
        precondition(ThermalAssessment.projectContributors(from: obs, treeMode: false, normalizeByChip: true, limit: 0).rows.isEmpty)
        precondition(ThermalAssessment.projectAgents(from: obs, normalizeByChip: true, limit: 0).rows.isEmpty)
        precondition(ThermalAssessment.projectProcesses(from: obs, normalizeByChip: true, limit: 0).isEmpty)

        // Plausible sensor temperature helper rejects 0°C, negative, >=150°C, and non-finite values.
        for badTemp: Double? in [nil, 0, -5, 9.9, 150, 155, .nan, .infinity, -.infinity] {
            precondition(ThermalAssessment.validTemperature(badTemp) == nil)
        }
        precondition(ThermalAssessment.validTemperature(10) == 10)
        precondition(ThermalAssessment.validTemperature(149.9) == 149.9)

        // Double(Int.max) rounds up to 2^63 in binary64 and must never trap in Int(...) formatters.
        precondition(TemperatureUnit.celsius.format(Double(Int.max), decimals: 0, includeUnit: true) == "—°C")
        let percentScale = HeatScale(0, 100, unit: "%", source: "test", [("Low", 50, "", .low), ("High", 100, "", .high)])
        precondition(percentScale.formatValue(Double(Int.max)) == "—%")
        precondition(percentScale.rangeText(Band(name: "Max", lower: 0, upper: Double(Int.max), scenario: "", tone: .high)) == "0–—%")

        print("Passed thermal assessment, typed pressure, budget, gate, and display projection checks.")
    }
}
