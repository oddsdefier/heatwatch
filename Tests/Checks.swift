@main
struct Checks {
    static func main() async throws {
        HardwareChecks.run()
        try ThermalAssessmentChecks.run()
        SamplingEngineChecks.run()
        await ProcessControllerChecks.run()
        try await AgentMonitorChecks.run()
        await AgentGuardChecks.run()
        await RowActionsChecks.run()
        try WorkloadInspectorChecks.run()
        await MonitorAndAlertsChecks.run()
        CLIChecks.run()
        try SharingChecks.run()
        print("All deterministic core interface checks passed.")
    }
}
