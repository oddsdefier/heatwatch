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

        func snapshot(
            temperature: Double?,
            contributors: [Contributor] = [contributor],
            agents: [AgentContributor] = []
        ) -> Snapshot {
            Snapshot(date: date, chip: "Test chip", sensors: [], cpuTemperature: temperature,
                     cpuPeak: temperature, gpuTemperature: nil, batteryTemperature: nil,
                     fanRPM: nil, gpuUsage: nil, charging: nil, systemPowerWatts: 15.2,
                     memoryPressure: .normal, cpuCores: 10, thermalState: .normal,
                     contributors: contributors, treeContributors: contributors, agents: agents,
                     processes: [orphan], orphanedProcesses: [orphan], observedProcesses: 3,
                     sampleSeconds: 5, evidenceSeconds: 30,
                     explanation: "Likely contributors, not proven causes.",
                     notice: temperature == nil ? "CPU temperature unavailable." : nil)
        }
        let reading = snapshot(temperature: 40)
        let obs = SampleObservation(snapshot: reading, controls: controls)
        let payload = SharedReadings(
            snapshot: reading,
            history: [
                HistoryPoint(
                    date: date,
                    cpu: 40,
                    gpu: nil,
                    powerWatts: 15.2,
                    likelyContributors: [HistoryContributor(name: "Editor", cpu: 125)]
                )
            ]
        )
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
        let exportedHistory = root["history"] as! [[String: Any]]
        precondition(exportedHistory.count == 1)
        precondition(exportedHistory[0]["likelyContributors"] == nil && exportedHistory[0]["powerWatts"] == nil
                     && exportedHistory[0]["memoryPressure"] == nil && exportedHistory[0]["swapUsedBytes"] == nil,
                     "HistoryPoint spike attribution must remain UI-only and not alter v1 Full JSON history")
        let exported = root["snapshot"] as! [String: Any]
        precondition(exported["date"] is String && exported["cpuTemperature"] as? Double == 40)
        precondition(exported["thermalState"] as? String == "Normal")
        precondition(exported["memoryPressure"] as? String == "Normal")

        let decoded = try JSONDecoder.iso8601.decode(Snapshot.self, from: JSONEncoder.iso8601.encode(reading))
        precondition(decoded == reading, "Snapshot must round-trip cleanly")

        // Memory telemetry round-trips. Unavailable fields stay absent, never zero.
        var withMemory = reading
        withMemory.memory = MemoryStats(physicalBytes: 17_179_869_184, swapUsedBytes: 4_900_000_000)
        withMemory.memoryLeaders = [MemoryLeader(name: "Brave Browser", memoryMB: 2048.5, processCount: 14, isSystem: false)]
        let memoryData = try JSONEncoder.iso8601.encode(withMemory)
        let decodedMemory = try JSONDecoder.iso8601.decode(Snapshot.self, from: memoryData)
        precondition(decodedMemory == withMemory, "Memory telemetry must round-trip cleanly")
        let memoryRoot = try JSONSerialization.jsonObject(with: memoryData) as! [String: Any]
        let memoryObject = memoryRoot["memory"] as! [String: Any]
        precondition(memoryObject["swapUsedBytes"] as? Int == 4_900_000_000)
        precondition(memoryObject["compressedBytes"] == nil, "Unavailable compressed memory must not become zero")
        let leaderObjects = memoryRoot["memoryLeaders"] as! [[String: Any]]
        precondition(leaderObjects.count == 1 && leaderObjects[0]["name"] as? String == "Brave Browser")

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

        // Redaction must strip "Process <pid>" placeholder names and sanitize agent IDs.
        let pidNamedSnap = snapshot(
            temperature: 40,
            contributors: [
                Contributor(id: "p:4242", name: "Process 4242", cpu: 50, averageCPU: 50, processCount: 1)
            ],
            agents: [
                AgentContributor(id: "bad\nid\u{202E}", name: "Agent\t1", kind: .codingAgent, cpu: 30, averageCPU: 30, processCount: 1, memoryMB: 100)
            ]
        )
        let pidNamedRedacted = String(decoding: try CompactReport(snapshot: pidNamedSnap, redacted: true).jsonData(pretty: false), as: UTF8.self)
        precondition(!pidNamedRedacted.contains("4242"), "Redacted compact report must strip PIDs embedded in Process <pid> names: \(pidNamedRedacted)")
        precondition(!pidNamedRedacted.contains("\\n") && !pidNamedRedacted.contains("\u{202E}"),
                     "Compact report must sanitize agent IDs: \(pidNamedRedacted)")

        // Non-finite contributor sub-metrics must not crash Int(...) conversions during CompactReport construction.
        let nonFiniteSub = snapshot(
            temperature: 40,
            contributors: [
                Contributor(id: "c", name: "App", cpu: 20, averageCPU: 20, processCount: 1, memoryMB: 100, diskMBPerSec: .nan, burnSeconds: .infinity, gpuPercent: .infinity, wakeupsPerSec: .infinity)
            ]
        )
        let safeSub = CompactReport(snapshot: nonFiniteSub, redacted: false)
        precondition(safeSub.likelyContributors.count == 1 && safeSub.likelyContributors[0].memMB == 100)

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
