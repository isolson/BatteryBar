import AppKit

struct EnergyHog: Identifiable {
    let id: pid_t
    let name: String
    let icon: NSImage?
}

struct EnergyProcessSample: Sendable, Equatable {
    let pid: pid_t
    let cpu: Double
    let comm: String
}

/// Owns only this query's child process. Cancellation never targets another app.
final class EnergyProcessQuery: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var cancelled = false

    static func output(executable: String = "/bin/ps",
                       arguments: [String] = ["-eo", "pid,pcpu,comm", "-r"],
                       timeout: TimeInterval = 2) async -> Data? {
        let query = EnergyProcessQuery()
        return await withTaskCancellationHandler {
            if Task.isCancelled { query.cancel() }
            return await Task.detached(priority: .utility) {
                query.run(executable: executable, arguments: arguments, timeout: timeout)
            }.value
        } onCancel: {
            query.cancel()
        }
    }

    private func run(executable: String, arguments: [String], timeout: TimeInterval) -> Data? {
        guard timeout.isFinite, timeout > 0 else { return nil }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: executable)
        task.arguments = arguments
        var environment = ProcessInfo.processInfo.environment
        environment["LC_ALL"] = "C"
        task.environment = environment
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        lock.lock()
        guard !cancelled else { lock.unlock(); return nil }
        process = task
        do { try task.run() }
        catch { process = nil; lock.unlock(); return nil }
        lock.unlock()

        let deadline = DispatchWorkItem { [weak self] in self?.cancel() }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: deadline)
        defer {
            deadline.cancel()
            try? pipe.fileHandleForReading.close()
            lock.lock()
            process = nil
            lock.unlock()
        }

        var output = Data()
        do {
            while let chunk = try pipe.fileHandleForReading.read(upToCount: 64 * 1024), !chunk.isEmpty {
                // A normal process list is small; cap unexpected output as well as runtime.
                guard output.count + chunk.count <= 4 * 1024 * 1024 else { cancel(); break }
                output.append(chunk)
            }
        } catch { cancel() }
        task.waitUntilExit()
        lock.lock()
        let succeeded = !cancelled && task.terminationStatus == 0
        lock.unlock()
        return succeeded ? output : nil
    }

    private func cancel() {
        lock.lock()
        cancelled = true
        if let task = process, task.isRunning {
            task.terminate()
            // A child can ignore SIGTERM. Bound that case too.
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.2) { [self] in
                lock.lock()
                if let task = process, task.isRunning {
                    kill(task.processIdentifier, SIGKILL)
                }
                lock.unlock()
            }
        }
        lock.unlock()
    }
}

@MainActor
final class EnergyHogMonitor: ObservableObject {
    @Published private(set) var hogs: [EnergyHog] = []
    private let query: @Sendable () async -> [EnergyProcessSample]?
    private let clock: () -> ContinuousClock.Instant
    private let refreshInterval: Duration
    private var isRefreshing = false
    private var lastRefreshInstant: ContinuousClock.Instant?
    private var isPanelVisible = false
    private var isDetailsExpanded = true
    private var isPollingActive = false
    private var pollTask: Task<Void, Never>?

    init(
        query: @escaping @Sendable () async -> [EnergyProcessSample]? = { await EnergyHogMonitor.readProcesses() },
        clock: @escaping () -> ContinuousClock.Instant = { .now },
        refreshInterval: Duration = .seconds(10)
    ) {
        self.query = query
        self.clock = clock
        self.refreshInterval = refreshInterval
    }

    var isPolling: Bool { isPollingActive }

    func setPanelVisible(_ visible: Bool) {
        guard isPanelVisible != visible else { return }
        isPanelVisible = visible
        updatePollingState()
    }

    func setDetailsExpanded(_ expanded: Bool) {
        guard isDetailsExpanded != expanded else { return }
        isDetailsExpanded = expanded
        updatePollingState()
    }

    func stopPolling() {
        isPollingActive = false
        pollTask?.cancel()
    }

    private func updatePollingState() {
        if isPanelVisible && isDetailsExpanded {
            guard !isPollingActive else { return }
            isPollingActive = true
            let previousTask = pollTask
            // Await any cancelling prior task so rapid close/reopen never spins
            // waiting for `isRefreshing` to clear, and capture `self` weakly per turn.
            pollTask = Task { [weak self] in
                await previousTask?.value
                while !Task.isCancelled {
                    guard let self else { return }
                    await self.refresh()
                    guard !Task.isCancelled else { return }
                    let delay = self.nextPollDelay()
                    do { try await Task.sleep(for: delay, clock: .continuous) }
                    catch { return }
                }
            }
        } else {
            stopPolling()
        }
    }

    private func nextPollDelay() -> Duration {
        guard let lastRefreshInstant else { return refreshInterval }
        let elapsed = lastRefreshInstant.duration(to: clock())
        if elapsed < .zero { return refreshInterval }
        if elapsed >= refreshInterval { return .milliseconds(100) }
        return max(refreshInterval - elapsed, .milliseconds(100))
    }

    func refresh() async {
        guard !Task.isCancelled, !isRefreshing else { return }
        if let lastRefreshInstant, lastRefreshInstant.duration(to: clock()) < refreshInterval {
            return
        }
        isRefreshing = true
        defer { isRefreshing = false }
        let processes = await query()
        guard !Task.isCancelled else { return }
        hogs = processes.map(Self.identifyApps) ?? []
        lastRefreshInstant = clock()
    }

    nonisolated static func readProcesses() async -> [EnergyProcessSample]? {
        guard let data = await EnergyProcessQuery.output(),
              let output = String(data: data, encoding: .utf8) else { return nil }
        return parse(output)
    }

    nonisolated static func parse(_ output: String) -> [EnergyProcessSample] {
        output.split(separator: "\n").dropFirst().compactMap { line in
            let parts = line.split(maxSplits: 2, omittingEmptySubsequences: true,
                                   whereSeparator: { $0 == " " || $0 == "\t" })
            guard parts.count >= 3, let pid = Int32(parts[0]), pid > 0,
                  let cpu = Double(parts[1]), cpu.isFinite, cpu >= 0 else { return nil }
            return EnergyProcessSample(pid: pid, cpu: cpu, comm: parts[2].trimmingCharacters(in: .whitespaces))
        }
    }

    private static func identifyApps(_ processes: [EnergyProcessSample]) -> [EnergyHog] {
        var byPID: [pid_t: NSRunningApplication] = [:]
        var byPath: [String: NSRunningApplication] = [:]
        var byName: [String: NSRunningApplication] = [:]
        for app in NSWorkspace.shared.runningApplications where app.bundleIdentifier != nil {
            byPID[app.processIdentifier] = app
            if let path = app.bundleURL?.path { byPath[path] = app }
            if let name = app.localizedName { byName[name] = app }
        }

        var apps: [String: NSRunningApplication] = [:]
        let ranked = rankedBundleIDs(processes) { sample in
            // A nested helper can have its own PID and bundle identifier.
            var owner: NSRunningApplication?
            if let end = sample.comm.range(of: ".app/")?.upperBound {
                owner = byPath[String(sample.comm[..<end].dropLast())]
            }
            let name = (sample.comm as NSString).lastPathComponent
                .replacingOccurrences(of: " Helper", with: "")
                .replacingOccurrences(of: " (Renderer)", with: "")
                .replacingOccurrences(of: " (GPU)", with: "")
            guard let app = owner ?? byPID[sample.pid] ?? byName[name],
                  let id = app.bundleIdentifier else { return nil }
            apps[id] = app
            return id
        }
        return ranked.compactMap { id in
            guard let app = apps[id] else { return nil }
            return EnergyHog(id: app.processIdentifier, name: app.localizedName ?? id, icon: app.icon)
        }
    }

    static func rankedBundleIDs(_ processes: [EnergyProcessSample],
                                resolve: (EnergyProcessSample) -> String?) -> [String] {
        // System processes to exclude
        let excludedNames: Set<String> = [
            "WindowServer", "kernel_task", "loginwindow", "launchd",
            "BatteryBar", "syslogd", "opendirectoryd", "mds", "mds_stores",
            "hidd", "coreaudiod", "bluetoothd", "diskarbitrationd"
        ]

        let selfBundleID = Bundle.main.bundleIdentifier
        var totals: [String: Double] = [:]
        for sample in processes where sample.cpu > 0 {
            guard !excludedNames.contains((sample.comm as NSString).lastPathComponent),
                  let id = resolve(sample), id != selfBundleID else { continue }
            totals[id, default: 0] += sample.cpu
        }
        return totals.filter { $0.value >= 5 }
            .sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
            .prefix(3)
            .map(\.key)
    }
}
