@main
struct TestRunner {
    @MainActor
    static func main() async throws {
        var assertionsEnabled = false
        assert({ assertionsEnabled = true; return true }())
        precondition(assertionsEnabled, "Tests must be compiled with assertions enabled.")

        CrashGuardTests.runAll()
        TextLengthTests.runAll()
        try await BatteryServiceTests.runAll()
        try await HistoryStoreTests.runAll()
        try await UpdateCheckerTests.runAll()
        await EnergyHogsTests.runAll()
        print("All BatteryBar tests passed.")
    }
}
