@main
struct Checks {
    static func main() async throws {
        HardwareChecks.run()
        try ThermalAssessmentChecks.run()
        SamplingEngineChecks.run()
        await ProcessControllerChecks.run()
        await MonitorAndAlertsChecks.run()
        CLIChecks.run()
        try SharingChecks.run()
        print("All deterministic core interface checks passed.")
    }
}
