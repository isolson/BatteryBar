import Foundation
import Darwin

/// Spawns an event-driven watcher process that relaunches the app after a crash.
///
/// The watcher blocks in `/bin/sh`'s builtin `read` on a pipe whose write end is
/// held open exclusively by the app process (`FD_CLOEXEC`). While running, it
/// performs zero polling and zero CPU wakeups. On intentional quit, the app
/// writes a clean-exit token to the pipe (non-blocking) so the shell exits
/// directly without spawning the recovery helper. When the main process crashes,
/// the kernel closes the pipe immediately (EOF without the clean-exit token) and
/// the watcher invokes the app binary in helper mode.
enum CrashGuard {
    struct RestartPolicyState: Equatable {
        var attempts: [TimeInterval] = []
    }

    enum RecoveryOutcome: Equatable {
        case cleanExit
        case relaunched
        case suppressed
    }

    static let maxRestartAttempts = 3
    static let restartWindow: TimeInterval = 60
    private static let helperArgument = "--crashguard-recover"
    private static let cleanExitToken = "clean-exit"
    private static let sessionID = UUID()
    @MainActor private static var watcher: Process?
    @MainActor private static var watcherPipe: FileHandle?

    private static let supportDir: URL = {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("BatteryBar")
    }()

    private static let restartStateURL = supportDir.appendingPathComponent(".restart_state")

    @discardableResult
    static func handleHelperInvocationIfNeeded(arguments: [String] = CommandLine.arguments) -> Bool {
        guard arguments.dropFirst().contains(helperArgument) else { return false }
        // Older watchers used no session argument. Reject malformed helper input.
        guard arguments.count == 2 || (arguments.count == 3 && UUID(uuidString: arguments[2]) != nil),
              arguments[1] == helperArgument else { Foundation.exit(1) }
        let session = arguments.count == 3 ? UUID(uuidString: arguments[2]) : nil
        _ = recoverIfNeeded(sessionID: session)
        Foundation.exit(0)
    }

    /// Call once at app launch to start an event-driven background watcher.
    @MainActor
    static func install() {
        guard watcher == nil else { return }
        try? FileManager.default.createDirectory(at: supportDir, withIntermediateDirectories: true, attributes: nil)

        guard let executablePath = Bundle.main.executablePath else { return }

        guard let started = startPipeWatcher(
            executablePath: executablePath,
            arguments: [helperArgument, sessionID.uuidString]
        ) else { return }
        watcher = started.process
        watcherPipe = started.writeHandle
    }

    static func startPipeWatcher(
        executablePath: String,
        arguments: [String]
    ) -> (process: Process, writeHandle: FileHandle)? {
        let pipe = Pipe()
        let writeHandle = pipe.fileHandleForWriting
        let readHandle = pipe.fileHandleForReading

        // Require FD_CLOEXEC so unrelated child processes (e.g. ps) cannot inherit
        // the write end and keep the pipe open after a crash, O_NONBLOCK so
        // clean-exit signaling never stalls app termination, and F_SETNOSIGPIPE so
        // writing after an unexpected watcher exit returns EPIPE instead of SIGPIPE.
        let writeFD = writeHandle.fileDescriptor
        let fdFlags = fcntl(writeFD, F_GETFD)
        let statusFlags = fcntl(writeFD, F_GETFL)
        guard fdFlags >= 0,
              fcntl(writeFD, F_SETFD, fdFlags | FD_CLOEXEC) == 0,
              statusFlags >= 0,
              fcntl(writeFD, F_SETFL, statusFlags | O_NONBLOCK) == 0,
              fcntl(writeFD, F_SETNOSIGPIPE, 1) == 0 else {
            try? readHandle.close()
            try? writeHandle.close()
            return nil
        }

        let command = ([executablePath] + arguments).map(shellQuote).joined(separator: " ")
        let script = """
        if IFS= read -r line && [ "$line" = \(shellQuote(cleanExitToken)) ]; then
            exit 0
        fi
        exec \(command)
        """

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script]
        process.standardInput = pipe
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
            // Close the parent's copy of the read end; the child owns its descriptor.
            try? readHandle.close()
            return (process, writeHandle)
        } catch {
            try? readHandle.close()
            try? writeHandle.close()
            return nil
        }
    }

    /// Non-blocking clean shutdown signal for a pipe watcher.
    /// Returns true if the entire clean-exit token was written immediately.
    /// Leaves the handle open on failure so the caller can write a fallback marker
    /// before triggering pipe EOF.
    @discardableResult
    static func signalCleanExit(writeHandle: FileHandle) -> Bool {
        let payload = Array((cleanExitToken + "\n").utf8)
        let fd = writeHandle.fileDescriptor
        let written = payload.withUnsafeBytes { bytes -> Int in
            guard let baseAddress = bytes.baseAddress else { return -1 }
            return Darwin.write(fd, baseAddress, bytes.count)
        }
        guard written == payload.count else { return false }
        try? writeHandle.close()
        return true
    }

    /// Call before any intentional termination so the watcher doesn't relaunch.
    /// Never blocks the main actor waiting on the watcher process.
    @MainActor
    static func markCleanExit() {
        let activeWatcher = watcher
        let activePipe = watcherPipe
        watcher = nil
        watcherPipe = nil

        if let activePipe {
            let signaled = signalCleanExit(writeHandle: activePipe)
            if !signaled {
                // Keep the pipe open until the fallback marker is written and the
                // watcher is signalled, preventing an EOF-before-marker race.
                try? FileManager.default.createDirectory(at: supportDir, withIntermediateDirectories: true, attributes: nil)
                let marker = cleanExitURL(in: supportDir, sessionID: sessionID)
                try? Data().write(to: marker, options: .atomic)
                if activeWatcher?.isRunning == true {
                    activeWatcher?.terminate()
                }
                try? activePipe.close()
            }
        } else if activeWatcher?.isRunning == true {
            try? FileManager.default.createDirectory(at: supportDir, withIntermediateDirectories: true, attributes: nil)
            let marker = cleanExitURL(in: supportDir, sessionID: sessionID)
            try? Data().write(to: marker, options: .atomic)
            activeWatcher?.terminate()
        }
        resetRestartState()
    }

    @discardableResult
    static func recoverIfNeeded(
        supportDirectory: URL = supportDir,
        sessionID: UUID? = nil,
        bundlePath: String = Bundle.main.bundlePath,
        now: TimeInterval = Date().timeIntervalSince1970,
        beforeRelaunch: () -> Void = { Thread.sleep(forTimeInterval: 1) },
        relaunch: (String) -> Void = relaunchApp
    ) -> RecoveryOutcome {
        let cleanExitURL = cleanExitURL(in: supportDirectory, sessionID: sessionID)
        let restartStateURL = restartStateURL(in: supportDirectory)

        if FileManager.default.fileExists(atPath: cleanExitURL.path) {
            try? FileManager.default.removeItem(at: cleanExitURL)
            return .cleanExit
        }

        guard now.isFinite else { return .suppressed }
        // Serialize helpers from separate launches. If state cannot be locked or
        // written, stop recovery rather than risk an unlimited restart loop.
        do {
            try FileManager.default.createDirectory(at: supportDirectory, withIntermediateDirectories: true)
        } catch { return .suppressed }
        let lockURL = supportDirectory.appendingPathComponent(".restart_lock")
        let lock = Darwin.open(lockURL.path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        guard lock >= 0 else { return .suppressed }
        defer { Darwin.close(lock) }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { return .suppressed }
        defer { flock(lock, LOCK_UN) }

        let state = normalizedState(loadRestartState(from: restartStateURL), now: now)
        guard shouldRelaunch(state, now: now) else {
            saveRestartState(state, to: restartStateURL)
            return .suppressed
        }

        let updatedState = stateByRecordingRelaunch(state, now: now)
        guard saveRestartState(updatedState, to: restartStateURL) else { return .suppressed }

        beforeRelaunch()
        relaunch(bundlePath)
        return .relaunched
    }

    static func normalizedState(_ state: RestartPolicyState, now: TimeInterval) -> RestartPolicyState {
        let cutoff = now - restartWindow
        return RestartPolicyState(attempts: state.attempts.filter { $0.isFinite && $0 >= cutoff && $0 <= now }.sorted())
    }

    static func shouldRelaunch(_ state: RestartPolicyState, now: TimeInterval) -> Bool {
        now.isFinite && normalizedState(state, now: now).attempts.count < maxRestartAttempts
    }

    static func stateByRecordingRelaunch(_ state: RestartPolicyState, now: TimeInterval) -> RestartPolicyState {
        var trimmed = normalizedState(state, now: now)
        trimmed.attempts.append(now)
        return trimmed
    }

    static func loadRestartState() -> RestartPolicyState {
        loadRestartState(from: restartStateURL)
    }

    static func loadRestartState(from url: URL) -> RestartPolicyState {
        guard let contents = try? String(contentsOf: url, encoding: .utf8) else {
            return RestartPolicyState()
        }
        return parseRestartState(contents)
    }

    @discardableResult
    static func saveRestartState(_ state: RestartPolicyState) -> Bool {
        saveRestartState(state, to: restartStateURL)
    }

    @discardableResult
    static func saveRestartState(_ state: RestartPolicyState, to url: URL) -> Bool {
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true,
                attributes: nil
            )
            try serializeRestartState(state).write(to: url, atomically: true, encoding: .utf8)
            return true
        } catch { return false }
    }

    static func resetRestartState() {
        try? FileManager.default.removeItem(at: restartStateURL)
    }

    static func parseRestartState(_ contents: String) -> RestartPolicyState {
        let attempts = contents
            .split(whereSeparator: \.isNewline)
            .compactMap { TimeInterval(String($0)) }
            .filter(\.isFinite)
        return RestartPolicyState(attempts: attempts)
    }

    static func serializeRestartState(_ state: RestartPolicyState) -> String {
        let trimmed = state.attempts.filter(\.isFinite).sorted().map { String($0.rounded(.down)) }
        guard !trimmed.isEmpty else { return "" }
        return trimmed.joined(separator: "\n") + "\n"
    }

    private static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\"'\"'") + "'"
    }

    private static func cleanExitURL(in supportDirectory: URL, sessionID: UUID?) -> URL {
        let suffix = sessionID.map { ".\($0.uuidString)" } ?? ""
        return supportDirectory.appendingPathComponent(".clean_exit\(suffix)")
    }

    private static func restartStateURL(in supportDirectory: URL) -> URL {
        supportDirectory.appendingPathComponent(".restart_state")
    }

    private static func relaunchApp(at bundlePath: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = [bundlePath]
        try? process.run()
    }
}
