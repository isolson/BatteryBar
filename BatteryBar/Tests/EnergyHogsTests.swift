import Foundation

@MainActor
enum EnergyHogsTests {
    static func runAll() async {
        testProcessParsing()
        testAppTotals()
        await testSuccessfulQuery()
        await testTimeoutAndCancellation()
        await testRefreshDoesNotOverlap()
        await testPopoverAndDetailsLifecycleGating()
        await testRapidCloseReopenAwaitsCancellationWithoutSpinning()
        print("Energy query timeout, cancellation, parsing, and refresh tests passed.")
    }

    private static func testProcessParsing() {
        let samples = EnergyHogMonitor.parse("""
          PID %CPU COMM
          123 12.5 /Applications/Example  App.app/Contents/MacOS/Example  App
          124 nan /bad
          125 inf /bad
          -1 20 /bad
          126 -4 /bad
          invalid line
          127 0 /idle
        """)
        assert(samples == [
            EnergyProcessSample(pid: 123, cpu: 12.5, comm: "/Applications/Example  App.app/Contents/MacOS/Example  App"),
            EnergyProcessSample(pid: 127, cpu: 0, comm: "/idle")
        ])
    }

    private static func testAppTotals() {
        var samples = (1...10).map {
            EnergyProcessSample(pid: Int32($0), cpu: 4, comm: "Browser Helper")
        }
        samples += [
            .init(pid: 11, cpu: 30, comm: "Editor"),
            .init(pid: 12, cpu: 5, comm: "Mail"),
            .init(pid: 13, cpu: 4, comm: "Idle"),
            .init(pid: 14, cpu: 90, comm: "WindowServer")
        ]
        let ranked = EnergyHogMonitor.rankedBundleIDs(samples) {
            $0.pid <= 10 ? "Browser" : $0.comm
        }
        assert(ranked == ["Browser", "Editor", "Mail"])
        assert(EnergyHogMonitor.rankedBundleIDs([samples[0]]) { $0.comm }.isEmpty)
    }

    private static func testSuccessfulQuery() async {
        let output = await EnergyProcessQuery.output(executable: "/usr/bin/printf", arguments: ["sample"])
        assert(output == Data("sample".utf8))
        let environment = await EnergyProcessQuery.output(executable: "/usr/bin/env", arguments: [])
        let environmentLines = String(data: environment!, encoding: .utf8)!.split(separator: "\n")
        assert(environmentLines.contains("LC_ALL=C"), "CPU parsing must not depend on the user's locale")
        let failure = await EnergyProcessQuery.output(executable: "/usr/bin/false", arguments: [])
        assert(failure == nil)
        let missing = await EnergyProcessQuery.output(executable: "/does/not/exist", arguments: [])
        assert(missing == nil)
        let oversized = await EnergyProcessQuery.output(executable: "/usr/bin/head",
                                                        arguments: ["-c", "5000000", "/dev/zero"])
        assert(oversized == nil, "Unexpected process output must have a fixed size limit")
    }

    private static func testTimeoutAndCancellation() async {
        let started = Date()
        // This child has no descendants and deliberately ignores graceful termination.
        let output = await EnergyProcessQuery.output(executable: "/bin/sh", arguments: [
            "-c", "trap '' TERM; while :; do :; done"
        ], timeout: 0.1)
        assert(output == nil)
        assert(Date().timeIntervalSince(started) < 3, "An unresponsive child must have a bounded lifetime")

        let queryStarted = Date()
        let cancelled = Task {
            await EnergyProcessQuery.output(executable: "/bin/sleep", arguments: ["10"], timeout: 10)
        }
        try? await Task.sleep(nanoseconds: 50_000_000)
        assert(Date().timeIntervalSince(queryStarted) < 3,
               "The main actor must remain available while the process is running")
        let cancellationStarted = Date()
        cancelled.cancel()
        let cancelledOutput = await cancelled.value
        assert(cancelledOutput == nil)
        assert(Date().timeIntervalSince(cancellationStarted) < 3)

        let alreadyCancelled = Task {
            await EnergyProcessQuery.output(executable: "/bin/sleep", arguments: ["10"], timeout: 10)
        }
        alreadyCancelled.cancel()
        let preCancelledOutput = await alreadyCancelled.value
        assert(preCancelledOutput == nil)
    }

    private static func waitUntil(timeout: Duration = .seconds(2), _ condition: () async -> Bool) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline {
            if await condition() { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return await condition()
    }

    private static func testRefreshDoesNotOverlap() async {
        let fixture = PendingQuery()
        let monitor = EnergyHogMonitor(query: { await fixture.run() })
        let first = Task { await monitor.refresh() }
        let started = await waitUntil { await fixture.count == 1 }
        assert(started)
        await monitor.refresh()
        let countDuringRefresh = await fixture.count
        assert(countDuringRefresh == 1, "Opening the panel again must not overlap a pending query")
        await fixture.finish()
        await first.value
        await monitor.refresh()
        let countAfterRefresh = await fixture.count
        assert(countAfterRefresh == 1, "A fresh result should be reused")
    }

    private static func testPopoverAndDetailsLifecycleGating() async {
        let fixture = PendingQuery()
        var now = ContinuousClock.now
        let monitor = EnergyHogMonitor(
            query: { await fixture.run() },
            clock: { now },
            refreshInterval: .seconds(10)
        )
        assert(!monitor.isPolling, "Monitor must not poll while popover is closed")

        monitor.setPanelVisible(true)
        assert(monitor.isPolling, "Opening popover with expanded details should start polling")
        let firstStarted = await waitUntil { await fixture.count == 1 }
        assert(firstStarted)
        await fixture.finish()

        monitor.setDetailsExpanded(false)
        assert(!monitor.isPolling, "Collapsing details must stop polling immediately")

        // ContinuousClock advances across sleep, expiring pre-sleep cached results.
        now = now.advanced(by: .seconds(11))
        monitor.setDetailsExpanded(true)
        assert(monitor.isPolling, "Re-expanding details while popover is open should resume polling")
        let secondStarted = await waitUntil { await fixture.count == 2 }
        assert(secondStarted)
        await fixture.finish()

        monitor.setPanelVisible(false)
        assert(!monitor.isPolling, "Closing popover must stop polling immediately")
    }

    private static func testRapidCloseReopenAwaitsCancellationWithoutSpinning() async {
        let fixture = PendingQuery()
        let monitor = EnergyHogMonitor(
            query: { await fixture.run() },
            refreshInterval: .seconds(10)
        )
        monitor.setPanelVisible(true)
        let firstStarted = await waitUntil { await fixture.count == 1 }
        assert(firstStarted)

        // Rapid close + reopen while query #1 is still winding down.
        monitor.setPanelVisible(false)
        monitor.setPanelVisible(true)
        try? await Task.sleep(nanoseconds: 50_000_000)
        let countWhileCancelling = await fixture.count
        assert(countWhileCancelling == 1, "Reopening must await the cancelling query instead of overlapping")

        await fixture.finish()
        let secondStarted = await waitUntil { await fixture.count == 2 }
        assert(secondStarted, "Reopened monitor should query once prior cancellation completes")
        await fixture.finish()
        monitor.setPanelVisible(false)
    }
}

private actor PendingQuery {
    private(set) var count = 0
    private var continuation: CheckedContinuation<[EnergyProcessSample]?, Never>?

    func run() async -> [EnergyProcessSample]? {
        count += 1
        return await withCheckedContinuation { continuation = $0 }
    }

    func finish() {
        continuation?.resume(returning: [])
        continuation = nil
    }
}
