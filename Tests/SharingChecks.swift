import Foundation
import HeatWatchCore

enum SharingChecks {
    static func run() throws {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let contributor = Contributor(
            id: "Editor", name: "Editor\nInjected", cpu: 125, averageCPU: 45,
            processCount: 3, memoryMB: 1200, diskMBPerSec: 2.5, burnSeconds: 90
        )
        let orphan = ProcessReading(
            pid: 9001, name: "node", app: "node", cpu: 75, memoryMB: 400,
            burnSeconds: 180, isOrphaned: true
        )
        let controls = ControlIndex(
            byApp: [
                "Editor": ContributorControl(
                    applicationPaths: ["/Users/private-example/Applications/Editor.app"],
                    executablePath: "/Users/private-example/Applications/Editor.app/Contents/MacOS/Editor",
                    isOwnUser: true
                )
            ],
            byTreeApp: [:],
            byPID: [
                9001: ProcessControl(
                    ppid: 1, bsdBirth: 12345,
                    executablePath: "/Users/private-example/.nvm/node", isOwnUser: true
                )
            ]
        )

        func snapshot(temperature: Double?) -> Snapshot {
            Snapshot(date: date, chip: "Test chip", sensors: [], cpuTemperature: temperature,
                     cpuPeak: temperature, gpuTemperature: nil, batteryTemperature: nil,
                     fanRPM: nil, gpuUsage: nil, charging: nil, systemPowerWatts: 15.2,
                     memoryPressure: .normal, cpuCores: 10, thermalState: .normal,
                     contributors: [contributor], treeContributors: [contributor],
                     processes: [orphan], orphanedProcesses: [orphan], observedProcesses: 3,
                     sampleSeconds: 5, evidenceSeconds: 30,
                     explanation: "Likely contributors, not proven causes.",
                     notice: temperature == nil ? "CPU temperature unavailable." : nil)
        }
        let reading = snapshot(temperature: 40)
        let obs = SampleObservation(snapshot: reading, controls: controls)
        let payload = SharedReadings(snapshot: reading, history: [HistoryPoint(date: date, cpu: 40, gpu: nil)])
        let data = try payload.jsonData()
        let text = String(decoding: data, as: UTF8.self)
        precondition(!text.contains("applicationPaths"), "App paths must not exist in exported JSON")
        precondition(!text.contains("executablePath"), "Executable paths must not exist in exported JSON")
        precondition(!text.contains("private-example"), "Private path components must not exist in exported JSON")
        precondition(!text.contains("bsdBirth"), "Kernel birth stamps must not exist in exported JSON")
        let root = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        precondition(root["schemaVersion"] as? Int == 1)
        let units = root["units"] as! [String: String]
        precondition(units["cpu"] == "percent_one_core" && units["temperature"] == "celsius")
        precondition((root["history"] as! [[String: Any]]).count == 1)
        let exported = root["snapshot"] as! [String: Any]
        precondition(exported["date"] is String && exported["cpuTemperature"] as? Double == 40)
        precondition(exported["thermalState"] as? String == "Normal")
        precondition(exported["memoryPressure"] as? String == "Normal")

        let decoded = try JSONDecoder.iso8601.decode(Snapshot.self, from: JSONEncoder.iso8601.encode(reading))
        precondition(decoded == reading, "Snapshot must round-trip cleanly")

        // CompactReport checks (small-model size, sanitization, redaction).
        let compactData = try CompactReport(observation: obs, redacted: false).jsonData(pretty: false)
        let compactText = String(decoding: compactData, as: UTF8.self)
        precondition(compactText.count < 850, "Compact report must stay small for lower/local models")
        precondition(!compactText.contains("\\n"), "Control characters must be sanitized out of process names")
        precondition(!compactText.contains("private-example"))
        precondition(compactText.contains("\"pid\":9001"))

        let redactedData = try CompactReport(observation: obs, redacted: true).jsonData(pretty: false)
        let redactedText = String(decoding: redactedData, as: UTF8.self)
        precondition(!redactedText.contains("9001"), "Redacted compact report must strip PIDs")

        let missing = try SharedReadings(snapshot: snapshot(temperature: nil), history: []).jsonData()
        let missingRoot = try JSONSerialization.jsonObject(with: missing) as! [String: Any]
        let missingSnapshot = missingRoot["snapshot"] as! [String: Any]
        precondition(missingSnapshot["cpuTemperature"] == nil, "Unavailable readings must not become zero")

        do {
            _ = try SharedReadings(snapshot: snapshot(temperature: .nan), history: []).jsonData()
            preconditionFailure("Nonfinite readings must fail encoding")
        } catch EncodingError.invalidValue { }

        do {
            _ = try CompactReport(snapshot: snapshot(temperature: .nan)).jsonData()
            preconditionFailure("Nonfinite readings must fail compact encoding too")
        } catch EncodingError.invalidValue { }

        print("Passed JSON schema, compact report, redaction, unavailable readings, round-trip, and export privacy checks.")
    }
}

private extension JSONDecoder {
    static var iso8601: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

private extension JSONEncoder {
    static var iso8601: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }
}
