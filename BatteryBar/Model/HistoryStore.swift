import Foundation
import AppKit

@MainActor
final class HistoryStore {
    private(set) var readings: [BatteryReading] = []
    private let persistenceURL: URL
    private let persistenceQueue = DispatchQueue(label: "com.isolson.BatteryBar.history", qos: .utility)
    private let clock: () -> ContinuousClock.Instant
    private let writer: @Sendable ([BatteryReading], URL) -> Bool
    private nonisolated(unsafe) var saveTimer: DispatchSourceTimer?
    private nonisolated(unsafe) var resignObserver: Any?
    private var canSaveHistory = true
    private var revision: UInt64 = 0
    private var savedRevision: UInt64 = 0
    // Only accessed on `persistenceQueue` to coordinate background writes with sync flushes.
    private nonisolated(unsafe) var lastWrittenRevisionOnQueue: UInt64 = 0
    private var saveInFlight = false
    private var pendingMinimumInterval: Duration?
    private var lastPruneInstant: ContinuousClock.Instant?
    private var lastSaveSuccessInstant: ContinuousClock.Instant?
    private var lastSaveFailureInstant: ContinuousClock.Instant?

    // 7 days max. Downsampling keeps this manageable:
    // ~720 (1h@5s) + ~1380 (23h@1min) + ~1728 (6d@5min) ≈ 3828 max
    private let maxAge: TimeInterval = 7 * 24 * 3600
    private let maxReadings = 10_000
    private let maxFileSize = 16 * 1024 * 1024
    private let pruneInterval: Duration = .seconds(60)
    private let resignSaveInterval: Duration = .seconds(60)
    private let failureBackoff: Duration = .seconds(5)

    init(
        persistenceURL: URL? = nil,
        clock: @escaping () -> ContinuousClock.Instant = { .now },
        writer: @escaping @Sendable ([BatteryReading], URL) -> Bool = { HistoryStore.writeSnapshot($0, to: $1) }
    ) {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        self.persistenceURL = persistenceURL ?? appSupport.appendingPathComponent("BatteryBar/history.json")
        self.clock = clock
        self.writer = writer
        try? FileManager.default.createDirectory(
            at: self.persistenceURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        loadFromDisk()
        startPeriodicSave()

        resignObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willResignActiveNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.saveToDiskInBackground(minimumInterval: self.resignSaveInterval)
            }
        }
    }

    func append(_ reading: BatteryReading) {
        let now = Date()
        guard isValid(reading, now: now) else { return }
        let outOfOrder = readings.last.map { $0.timestamp > reading.timestamp } ?? false
        readings.append(reading)
        if outOfOrder { readings.sort { $0.timestamp < $1.timestamp } }
        revision &+= 1

        let instant = clock()
        let pruneDue = lastPruneInstant.map { $0.duration(to: instant) >= pruneInterval } ?? true
        if outOfOrder
            || now.timeIntervalSince(reading.timestamp) > 3600
            || readings.count > maxReadings
            || pruneDue {
            pruneAndDownsample(now: now)
            lastPruneInstant = instant
        }
    }

    var graphReadings: [BatteryReading] {
        downsampleForDisplay(readingsForTimeframe(.threeHours), targetCount: 30)
    }

    var hasUnsavedChanges: Bool {
        revision != savedRevision
    }

    var isBackgroundSaveInFlight: Bool {
        saveInFlight
    }

    func stop() {
        saveTimer?.cancel()
        saveTimer = nil
        if let obs = resignObserver {
            NotificationCenter.default.removeObserver(obs)
            resignObserver = nil
        }
    }

    /// Synchronously flush history to disk (used on termination and in tests).
    /// Waits for any in-flight background write first, then skips rewriting when clean.
    func saveToDisk() {
        // Never replace the user's only copy if preserving a damaged file failed.
        guard canSaveHistory else { return }

        let persistedOnQueue = persistenceQueue.sync { lastWrittenRevisionOnQueue }
        if persistedOnQueue > savedRevision {
            savedRevision = persistedOnQueue
        }
        pendingMinimumInterval = nil

        guard hasUnsavedChanges else { return }

        pruneAndDownsample()
        lastPruneInstant = clock()

        let snapshot = readings
        let targetRevision = revision
        let url = persistenceURL
        let writer = self.writer
        let wrote = persistenceQueue.sync { () -> Bool in
            guard writer(snapshot, url) else { return false }
            if targetRevision > lastWrittenRevisionOnQueue {
                lastWrittenRevisionOnQueue = targetRevision
            }
            return true
        }
        if wrote {
            savedRevision = max(savedRevision, targetRevision)
            lastSaveSuccessInstant = clock()
            lastSaveFailureInstant = nil
        } else {
            lastSaveFailureInstant = clock()
        }
    }

    /// Coalesced off-main-thread atomic write. At most one write is active on
    /// `persistenceQueue` at a time, with at most one follow-up request pending.
    func saveToDiskInBackground(minimumInterval: Duration = .zero) {
        guard canSaveHistory, hasUnsavedChanges else { return }
        if saveInFlight {
            pendingMinimumInterval = pendingMinimumInterval.map { min($0, minimumInterval) } ?? minimumInterval
            return
        }

        let instant = clock()
        if let lastFailure = lastSaveFailureInstant,
           lastFailure.duration(to: instant) < failureBackoff {
            return
        }
        if minimumInterval > .zero,
           let lastSuccess = lastSaveSuccessInstant,
           lastSuccess.duration(to: instant) < minimumInterval {
            return
        }

        let pruneDue = lastPruneInstant.map { $0.duration(to: instant) >= pruneInterval } ?? true
        if pruneDue {
            pruneAndDownsample()
            lastPruneInstant = instant
        }

        saveInFlight = true
        pendingMinimumInterval = nil
        let snapshot = readings
        let targetRevision = revision
        let url = persistenceURL
        let writer = self.writer
        persistenceQueue.async { [weak self] in
            let wrote = writer(snapshot, url)
            if wrote, let self, targetRevision > self.lastWrittenRevisionOnQueue {
                self.lastWrittenRevisionOnQueue = targetRevision
            }
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.saveInFlight = false
                if wrote {
                    if self.savedRevision < targetRevision {
                        self.savedRevision = targetRevision
                        self.lastSaveSuccessInstant = self.clock()
                        self.lastSaveFailureInstant = nil
                    }
                } else if self.savedRevision < targetRevision {
                    self.lastSaveFailureInstant = self.clock()
                }
                if let nextInterval = self.pendingMinimumInterval {
                    self.pendingMinimumInterval = nil
                    if wrote && self.hasUnsavedChanges {
                        self.saveToDiskInBackground(minimumInterval: nextInterval)
                    }
                }
            }
        }
    }

    nonisolated static func writeSnapshot(_ readings: [BatteryReading], to url: URL) -> Bool {
        do {
            let data = try JSONEncoder().encode(readings)
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            print("BatteryBar: Failed to save history: \(error)")
            return false
        }
    }

    func readingsForTimeframe(_ timeframe: Timeframe) -> [BatteryReading] {
        let cutoff = Date().addingTimeInterval(-timeframe.seconds)
        return readings.filter { $0.timestamp > cutoff }
    }

    func readingsSinceLastFull() -> [BatteryReading] {
        let twoDaysAgo = Date().addingTimeInterval(-2 * 24 * 3600)
        let recent = readings.filter { $0.timestamp > twoDaysAgo }

        // Some Macs report 99% as full, so use >= 99
        guard let lastFullIdx = recent.lastIndex(where: { $0.socPercent >= 99 }) else {
            return recent
        }

        // If the most recent reading is full, show just the last hour
        if lastFullIdx == recent.count - 1 {
            let oneHourAgo = Date().addingTimeInterval(-3600)
            return recent.filter { $0.timestamp > oneHourAgo }
        }

        // Otherwise, show from the last full point onward (current discharge)
        return Array(recent[lastFullIdx...])
    }

    // MARK: - Downsampling

    private func pruneAndDownsample(now: Date = Date()) {

        // Readings are sorted. Keep the first sample in each fixed time bucket
        // so a newly aged sample cannot move the previous bucket's boundary.
        var lastMinute: Double?
        var lastFiveMinutes: Double?
        readings.removeAll { reading in
            let age = now.timeIntervalSince(reading.timestamp)
            guard isValid(reading, now: now), age <= maxAge else { return true }
            let seconds = reading.timestamp.timeIntervalSinceReferenceDate
            if age > 24 * 3600 {
                let bucket = floor(seconds / 300)
                if bucket == lastFiveMinutes { return true }
                lastFiveMinutes = bucket
            } else if age > 3600 {
                let bucket = floor(seconds / 60)
                if bucket == lastMinute { return true }
                lastMinute = bucket
            }
            return false
        }
        if readings.count > maxReadings { readings.removeFirst(readings.count - maxReadings) }
    }

    // MARK: - Persistence

    private func startPeriodicSave() {
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 300, repeating: 300, leeway: .seconds(30))
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                self?.saveToDiskInBackground()
            }
        }
        timer.resume()
        saveTimer = timer
    }

    private func loadFromDisk() {
        guard FileManager.default.fileExists(atPath: persistenceURL.path) else { return }
        do {
            // Query the file itself; URL resource values can retain an earlier file size.
            let attributes = try FileManager.default.attributesOfItem(atPath: persistenceURL.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular,
                  (attributes[.size] as? UInt64 ?? 0) <= UInt64(maxFileSize) else {
                canSaveHistory = false
                print("BatteryBar: History is too large or is not a regular file; kept the original file.")
                return
            }
            let data = try Data(contentsOf: persistenceURL)
            let loaded = try JSONDecoder().decode([HistoryEntry].self, from: data)
            let now = Date()
            let valid = loaded.compactMap(\.reading).filter { isValid($0, now: now) }
            if valid.count != loaded.count {
                preserveInvalidHistory()
                revision &+= 1
            }
            readings = valid.sorted { $0.timestamp < $1.timestamp }
            let beforePrune = readings.count
            pruneAndDownsample(now: now)
            lastPruneInstant = clock()
            if readings.count != beforePrune { revision &+= 1 }
        } catch {
            preserveInvalidHistory()
            print("BatteryBar: Failed to load history: \(error)")
        }
    }

    private struct HistoryEntry: Decodable {
        let reading: BatteryReading?

        init(from decoder: Decoder) throws {
            reading = try? BatteryReading(from: decoder)
        }
    }

    private func isValid(_ reading: BatteryReading, now: Date) -> Bool {
        reading.timestamp.timeIntervalSinceReferenceDate.isFinite
            && reading.timestamp <= now.addingTimeInterval(60)
            && (0...100).contains(reading.socPercent)
    }

    private func preserveInvalidHistory() {
        let backup = persistenceURL.deletingPathExtension()
            .appendingPathExtension("unreadable-\(UUID().uuidString).json")
        do {
            try FileManager.default.copyItem(at: persistenceURL, to: backup)
            print("BatteryBar: Preserved the original history as \(backup.lastPathComponent).")
        } catch {
            canSaveHistory = false
            print("BatteryBar: Cannot preserve unreadable history; automatic saves are disabled.")
        }
    }

    deinit {
        saveTimer?.cancel()
        if let obs = resignObserver { NotificationCenter.default.removeObserver(obs) }
    }
}

enum Timeframe: String, CaseIterable, Identifiable {
    case oneHour = "1h"
    case threeHours = "3h"
    case sixHours = "6h"
    case twelveHours = "12h"
    case oneDay = "24h"
    case sevenDays = "7d"

    var id: String { rawValue }

    var seconds: TimeInterval {
        switch self {
        case .oneHour: return 3600
        case .threeHours: return 3 * 3600
        case .sixHours: return 6 * 3600
        case .twelveHours: return 12 * 3600
        case .oneDay: return 24 * 3600
        case .sevenDays: return 7 * 24 * 3600
        }
    }

    var gapThreshold: TimeInterval {
        switch self {
        case .oneHour: return 120
        case .threeHours: return 180
        case .sixHours: return 300
        case .twelveHours: return 600
        case .oneDay: return 600
        case .sevenDays: return 1800
        }
    }

    var axisFormat: Date.FormatStyle {
        switch self {
        case .oneHour:
            return .dateTime.hour().minute()
        case .threeHours, .sixHours, .twelveHours, .oneDay:
            return .dateTime.hour(.defaultDigits(amPM: .abbreviated))
        case .sevenDays:
            return .dateTime.weekday(.abbreviated)
        }
    }
}
