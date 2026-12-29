import XCTest

/// Launch and memory benchmark. `testColdLaunchAndFirstFrame` runs only with
/// `TEST_RUNNER_FATLINE_LAUNCH_BENCH=1`.
final class PerfBenchTests: XCTestCase {
    @MainActor
    func testColdLaunchAndFirstFrame() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["FATLINE_LAUNCH_BENCH"] == "1",
                          "Five launches run in the benchmark and release passes.")
        let options = XCTMeasureOptions()
        options.iterationCount = 5
        measure(metrics: [XCTApplicationLaunchMetric(), XCTClockMetric(), XCTMemoryMetric()], options: options) {
            let app = XCUIApplication()
            app.launchArguments += ["-FatlineProfile", "perf-bench", "-FatlineForgetNetworks", "YES"]
            app.launch()
            XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
        }
    }

    #if targetEnvironment(simulator)
    /// The existing first-run test only waits for foreground. Exercise two separate
    /// processes here to prove the app restored a populated feed before any read.
    @MainActor
    func testSavedHomeRestoresFirstRowOffline() throws {
        try XCTSkipUnless(_isDebugAssertConfiguration())
        let app = XCUIApplication()
        for seed in ["YES", "NO"] {
            app.launchArguments = ["-FatlineProfile", "perf-saved-home", "-FatlineSeedHome", seed]
            app.launch()
            let first = app.descendants(matching: .any)
                .matching(NSPredicate(format: "label CONTAINS %@", "Saved Home benchmark")).firstMatch
            XCTAssertTrue(first.waitForExistence(timeout: 10))
            XCTAssertTrue(first.isHittable)
            app.terminate()
        }
    }
    #endif
}
