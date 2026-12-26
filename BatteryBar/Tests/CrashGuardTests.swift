import Foundation
import Darwin

enum CrashGuardTests {
    static func runAll() {
        testAllowsUpToThreeRestartsWithinWindow()
        testOlderAttemptsFallOutOfWindow()
        testRecordingRestartTrimsExpiredAttempts()
        testStateRoundTrip()
        testRecoverIfNeededRemovesCleanExitMarker()
        testRecoverIfNeededRelaunchesAndPersistsAttempt()
        testRecoverIfNeededSuppressesWhenBudgetExhausted()
        testInvalidTimestampsDoNotCrash()
        testCleanExitMarkersAreIsolated()
        testFailedStateWriteSuppressesRecovery()
        testConcurrentRecoveryIsSuppressed()
        testPipeWatcherWakesImmediatelyOnClose()
        testPipeWatcherCleanExitDoesNotLaunchHelper()
        testBrokenPipeCleanExitReturnsFalseWithoutSigpipe()
    }

    private static func testAllowsUpToThreeRestartsWithinWindow() {
        let now: TimeInterval = 1_000
        let state = CrashGuard.RestartPolicyState(attempts: [now - 50, now - 20, now - 1])

        assert(CrashGuard.shouldRelaunch(.init(attempts: []), now: now))
        assert(CrashGuard.shouldRelaunch(.init(attempts: [now - 50, now - 20]), now: now))
        assert(!CrashGuard.shouldRelaunch(state, now: now))
    }

    private static func testOlderAttemptsFallOutOfWindow() {
        let now: TimeInterval = 1_000
        let state = CrashGuard.RestartPolicyState(attempts: [now - 120, now - 61, now - 10])
        let normalized = CrashGuard.normalizedState(state, now: now)

        assert(normalized.attempts == [now - 10], "Expected expired attempts to be removed")
        assert(CrashGuard.shouldRelaunch(state, now: now))
    }

    private static func testRecordingRestartTrimsExpiredAttempts() {
        let now: TimeInterval = 1_000
        let state = CrashGuard.RestartPolicyState(attempts: [now - 90, now - 30, now - 5])
        let updated = CrashGuard.stateByRecordingRelaunch(state, now: now)

        assert(updated.attempts == [now - 30, now - 5, now], "Expected only in-window attempts plus the new one")
    }

    private static func testStateRoundTrip() {
        let original = CrashGuard.RestartPolicyState(attempts: [10, 20, 30])
        let contents = CrashGuard.serializeRestartState(original)
        let decoded = CrashGuard.parseRestartState(contents)

        assert(decoded == original, "Expected restart policy state to round-trip through serialization")
    }

    private static func testRecoverIfNeededRemovesCleanExitMarker() {
        let supportDir = makeTempSupportDir()
        defer { try? FileManager.default.removeItem(at: supportDir) }

        let marker = supportDir.appendingPathComponent(".clean_exit")
        FileManager.default.createFile(atPath: marker.path, contents: nil)

        var relaunched = false
        let outcome = CrashGuard.recoverIfNeeded(
            supportDirectory: supportDir,
            bundlePath: "/tmp/BatteryBar.app",
            now: 1_000,
            beforeRelaunch: {},
            relaunch: { _ in relaunched = true }
        )

        assert(outcome == .cleanExit, "Expected helper path to treat marker as a clean exit")
        assert(!FileManager.default.fileExists(atPath: marker.path), "Expected clean-exit marker to be removed")
        assert(!relaunched, "Expected clean exit not to relaunch")
    }

    private static func testRecoverIfNeededRelaunchesAndPersistsAttempt() {
        let supportDir = makeTempSupportDir()
        defer { try? FileManager.default.removeItem(at: supportDir) }

        let stateURL = supportDir.appendingPathComponent(".restart_state")
        CrashGuard.saveRestartState(.init(attempts: [950]), to: stateURL)

        var relaunchedPath: String?
        let outcome = CrashGuard.recoverIfNeeded(
            supportDirectory: supportDir,
            bundlePath: "/tmp/BatteryBar.app",
            now: 1_000,
            beforeRelaunch: {},
            relaunch: { path in relaunchedPath = path }
        )

        let savedState = CrashGuard.loadRestartState(from: stateURL)
        assert(outcome == .relaunched, "Expected recovery path to relaunch when under budget")
        assert(relaunchedPath == "/tmp/BatteryBar.app", "Expected relaunch callback to receive the bundle path")
        assert(savedState.attempts == [950, 1_000], "Expected recovery path to persist the new attempt")
    }

    private static func testRecoverIfNeededSuppressesWhenBudgetExhausted() {
        let supportDir = makeTempSupportDir()
        defer { try? FileManager.default.removeItem(at: supportDir) }

        let stateURL = supportDir.appendingPathComponent(".restart_state")
        let now: TimeInterval = 1_000
        CrashGuard.saveRestartState(.init(attempts: [now - 50, now - 20, now - 1]), to: stateURL)

        var relaunched = false
        let outcome = CrashGuard.recoverIfNeeded(
            supportDirectory: supportDir,
            bundlePath: "/tmp/BatteryBar.app",
            now: now,
            beforeRelaunch: {},
            relaunch: { _ in relaunched = true }
        )

        let savedState = CrashGuard.loadRestartState(from: stateURL)
        assert(outcome == .suppressed, "Expected recovery path to stop relaunching once the budget is exhausted")
        assert(!relaunched, "Expected suppressed recovery not to relaunch")
        assert(savedState.attempts == [now - 50, now - 20, now - 1], "Expected suppression to preserve the normalized in-window attempts")
    }

    private static func makeTempSupportDir() -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: nil)
        return dir
    }

    private static func testInvalidTimestampsDoNotCrash() {
        let state = CrashGuard.RestartPolicyState(attempts: [.nan, .infinity, -.infinity, 1e300, 999, 1_001])
        let serialized = CrashGuard.serializeRestartState(state)
        assert(!serialized.contains("nan") && !serialized.contains("inf"))
        assert(CrashGuard.normalizedState(state, now: 1_000).attempts == [999])
        assert(!CrashGuard.shouldRelaunch(.init(), now: .nan))
        assert(CrashGuard.parseRestartState("nan\ninf\n999\ninvalid").attempts == [999])
    }

    private static func testCleanExitMarkersAreIsolated() {
        let supportDir = makeTempSupportDir()
        defer { try? FileManager.default.removeItem(at: supportDir) }
        let first = UUID()
        let second = UUID()
        let marker = supportDir.appendingPathComponent(".clean_exit.\(first.uuidString)")
        try! Data().write(to: marker)
        let secondOutcome = CrashGuard.recoverIfNeeded(
            supportDirectory: supportDir, sessionID: second, now: 1_000,
            beforeRelaunch: {}, relaunch: { _ in }
        )
        assert(secondOutcome == .relaunched)
        assert(FileManager.default.fileExists(atPath: marker.path))
        let firstOutcome = CrashGuard.recoverIfNeeded(
            supportDirectory: supportDir, sessionID: first, now: 1_000,
            beforeRelaunch: {}, relaunch: { _ in assertionFailure("Clean Quit must not restart") }
        )
        assert(firstOutcome == .cleanExit)
    }

    private static func testFailedStateWriteSuppressesRecovery() {
        let supportDir = makeTempSupportDir()
        defer { try? FileManager.default.removeItem(at: supportDir) }
        // A directory at the state-file path produces a deterministic write failure.
        try! FileManager.default.createDirectory(at: supportDir.appendingPathComponent(".restart_state"),
                                                withIntermediateDirectories: false)
        let result = CrashGuard.recoverIfNeeded(
            supportDirectory: supportDir, now: 1_000, beforeRelaunch: {},
            relaunch: { _ in assertionFailure("Recovery must stop if its budget cannot be saved") }
        )
        assert(result == .suppressed)
    }

    private static func testConcurrentRecoveryIsSuppressed() {
        let supportDir = makeTempSupportDir()
        defer { try? FileManager.default.removeItem(at: supportDir) }
        let result = CrashGuard.recoverIfNeeded(
            supportDirectory: supportDir, now: 1_000,
            beforeRelaunch: {
                let concurrent = CrashGuard.recoverIfNeeded(
                    supportDirectory: supportDir, now: 1_000, beforeRelaunch: {},
                    relaunch: { _ in assertionFailure("Another helper owns recovery") }
                )
                assert(concurrent == .suppressed)
            }, relaunch: { _ in }
        )
        assert(result == .relaunched)
    }

    private static func waitForExit(_ process: Process, timeout: TimeInterval) -> Bool {
        let semaphore = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in semaphore.signal() }
        if !process.isRunning { return true }
        return semaphore.wait(timeout: .now() + timeout) == .success
    }

    private static func testPipeWatcherWakesImmediatelyOnClose() {
        let supportDir = makeTempSupportDir()
        defer { try? FileManager.default.removeItem(at: supportDir) }
        let marker = supportDir.appendingPathComponent("woke")

        guard let started = CrashGuard.startPipeWatcher(
            executablePath: "/usr/bin/touch",
            arguments: [marker.path]
        ) else {
            assertionFailure("Expected pipe watcher to start")
            return
        }
        defer {
            try? started.writeHandle.close()
            if started.process.isRunning { started.process.terminate() }
        }

        let fdFlags = fcntl(started.writeHandle.fileDescriptor, F_GETFD)
        assert(fdFlags >= 0 && (fdFlags & FD_CLOEXEC) != 0, "Write end must set FD_CLOEXEC so child processes do not inherit it")
        let statusFlags = fcntl(started.writeHandle.fileDescriptor, F_GETFL)
        assert(statusFlags >= 0 && (statusFlags & O_NONBLOCK) != 0, "Write end must be non-blocking for safe termination")

        Thread.sleep(forTimeInterval: 0.1)
        assert(started.process.isRunning, "Watcher must stay idle while the write end is open")
        assert(!FileManager.default.fileExists(atPath: marker.path), "Watcher must not trigger before pipe EOF")

        try? started.writeHandle.close()
        assert(waitForExit(started.process, timeout: 2), "Pipe EOF should wake the watcher immediately without polling")
        assert(FileManager.default.fileExists(atPath: marker.path), "Watcher should exec the helper on EOF")
    }

    private static func testPipeWatcherCleanExitDoesNotLaunchHelper() {
        let supportDir = makeTempSupportDir()
        defer { try? FileManager.default.removeItem(at: supportDir) }
        let marker = supportDir.appendingPathComponent("should-not-run")

        guard let started = CrashGuard.startPipeWatcher(
            executablePath: "/usr/bin/touch",
            arguments: [marker.path]
        ) else {
            assertionFailure("Expected pipe watcher to start")
            return
        }
        defer {
            if started.process.isRunning { started.process.terminate() }
        }

        Thread.sleep(forTimeInterval: 0.05)
        assert(CrashGuard.signalCleanExit(writeHandle: started.writeHandle), "Clean-exit token should write without blocking")
        assert(waitForExit(started.process, timeout: 2), "Clean-exit token should terminate the watcher promptly")
        assert(started.process.terminationStatus == 0)
        assert(!FileManager.default.fileExists(atPath: marker.path), "Clean shutdown must never launch the recovery helper")
    }

    private static func testBrokenPipeCleanExitReturnsFalseWithoutSigpipe() {
        let supportDir = makeTempSupportDir()
        defer { try? FileManager.default.removeItem(at: supportDir) }
        let marker = supportDir.appendingPathComponent("should-not-run")

        guard let started = CrashGuard.startPipeWatcher(
            executablePath: "/usr/bin/touch",
            arguments: [marker.path]
        ) else {
            assertionFailure("Expected pipe watcher to start")
            return
        }
        defer { try? started.writeHandle.close() }

        started.process.terminate()
        assert(waitForExit(started.process, timeout: 2))

        // Writing to a broken pipe must return false (EPIPE) rather than terminating via SIGPIPE.
        assert(!CrashGuard.signalCleanExit(writeHandle: started.writeHandle))
    }
}
