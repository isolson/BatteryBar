import Foundation
import Darwin

@MainActor
enum HistoryStoreTests {
    private static let properties: [String: Any] = [
        "CurrentCapacity": 50, "Voltage": 12000, "Amperage": -1000,
        "ExternalConnected": false, "IsCharging": false
    ]

    static func runAll() async throws {
        try testPartialRecoveryAndBackup()
        try testTruncatedFileBackup()
        try testFailedBackupDisablesSaves()
        try testTimestampValidationAndOrdering()
        try testStorageBounds()
        try testIncrementalRetention()
        try await testBackgroundSaveAndDirtyTracking()
        try await testCoalescedBackgroundSavesAndSyncBarrier()
        try await testFailedBackgroundSaveRetriesAfterBackoff()
        testDisplayDownsampling()
        print("History recovery, storage bounds, and downsampling tests passed.")
    }

    private static func testPartialRecoveryAndBackup() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("history.json")
        let first = BatteryService.reading(from: properties)!
        let second = BatteryService.reading(from: properties)!
        var entries = try JSONSerialization.jsonObject(with: JSONEncoder().encode([first, second])) as! [[String: Any]]
        entries.insert(["amperage": "invalid"], at: 1)
        let original = try JSONSerialization.data(withJSONObject: entries)
        try original.write(to: url)
        do {
            let store = HistoryStore(persistenceURL: url)
            assert(store.readings.map(\.id) == [first.id, second.id])
            store.saveToDisk()
            let saved = try JSONDecoder().decode([BatteryReading].self, from: Data(contentsOf: url))
            assert(saved.count == 2)
            assert(tryBackup(in: directory) == original, "Keep the original file before writing recovered records")
        }
    }

    private static func testTruncatedFileBackup() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("history.json")
        let original = Data("[{\"id\":".utf8)
        try original.write(to: url)
        do {
            let store = HistoryStore(persistenceURL: url)
            assert(store.readings.isEmpty)
            store.append(BatteryService.reading(from: properties)!)
            store.saveToDisk()
            assert(tryBackup(in: directory) == original)
            let recovered = try JSONDecoder().decode([BatteryReading].self, from: Data(contentsOf: url))
            assert(recovered.count == 1)
        }
    }

    private static func testTimestampValidationAndOrdering() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("history.json")
        let now = Date().timeIntervalSinceReferenceDate
        let timestamps = [now - 5, 1e300, now - 20, now - 10, now - 8 * 24 * 3600]
        var entries = try JSONSerialization.jsonObject(with: JSONEncoder().encode(
            timestamps.map { _ in BatteryService.reading(from: properties)! }
        )) as! [[String: Any]]
        for index in entries.indices { entries[index]["timestamp"] = timestamps[index] }
        let original = try JSONSerialization.data(withJSONObject: entries)
        try original.write(to: url)
        do {
            let store = HistoryStore(persistenceURL: url)
            assert(store.readings.map { $0.timestamp.timeIntervalSinceReferenceDate } == [now - 20, now - 10, now - 5])
            assert(tryBackup(in: directory) == original)
        }
    }

    private static func testFailedBackupDisablesSaves() throws {
        guard geteuid() != 0 else { return } // Root can bypass the permission premise.
        let directory = try temporaryDirectory()
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            try? FileManager.default.removeItem(at: directory)
        }
        let url = directory.appendingPathComponent("history.json")
        let original = Data("[{\"id\":".utf8)
        try original.write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: directory.path)
        do {
            let store = HistoryStore(persistenceURL: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            store.append(BatteryService.reading(from: properties)!)
            store.saveToDisk()
            let retained = try Data(contentsOf: url)
            assert(retained == original, "A failed backup must disable later saves even after permissions recover")
        }
    }

    private static func testStorageBounds() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("history.json")
        let oversized = Data(repeating: 32, count: 16 * 1024 * 1024 + 1)
        try oversized.write(to: url)
        do {
            let store = HistoryStore(persistenceURL: url)
            assert(store.readings.isEmpty)
            store.append(BatteryService.reading(from: properties)!)
            store.saveToDisk()
            let retained = try Data(contentsOf: url)
            assert(retained == oversized, "Never replace an unprocessed oversized file")
        }

        let many = (0..<10_001).map { _ in BatteryService.reading(from: properties)! }
        var entries = try JSONSerialization.jsonObject(with: JSONEncoder().encode(many)) as! [[String: Any]]
        let start = Date().timeIntervalSinceReferenceDate.rounded(.down) - 3000
        for index in entries.indices { entries[index]["timestamp"] = start + Double(index) / 4 }
        try JSONSerialization.data(withJSONObject: entries).write(to: url)
        do {
            let store = HistoryStore(persistenceURL: url)
            assert(store.readings.count == 10_000, "Expected 10,000 retained records, got \(store.readings.count)")
            assert(store.readings.first?.id == many[1].id)
            assert(store.readings.last?.id == many.last?.id)
        }
    }

    private static func testIncrementalRetention() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("history.json")
        let store = HistoryStore(persistenceURL: url)
        let anchor = floor(Date().timeIntervalSinceReferenceDate / 300) * 300
        var entry = try JSONSerialization.jsonObject(with: JSONEncoder().encode(
            BatteryService.reading(from: properties)!
        )) as! [String: Any]
        // Feed one newly eligible reading at a time, just as continuous polling does.
        for age in [26 * 3600, 2 * 3600] {
            for offset in stride(from: 0, to: 3600, by: 5) {
                entry["timestamp"] = anchor - Double(age) + Double(offset)
                entry["id"] = UUID().uuidString
                let data = try JSONSerialization.data(withJSONObject: entry)
                store.append(try JSONDecoder().decode(BatteryReading.self, from: data))
            }
        }
        let older = store.readings.filter { $0.timestamp.timeIntervalSinceReferenceDate < anchor - 86400 }
        assert(older.count == 12, "Keep one sample every five minutes after a day")
        assert(store.readings.count == 12 + 60, "Keep one sample per minute after an hour")
        assert(store.graphReadings.count == 30)
        assert(store.graphReadings.last?.id == store.readings.last?.id)
        store.saveToDisk()
        let restored = HistoryStore(persistenceURL: url)
        assert(restored.readings.map(\.id) == store.readings.map(\.id))
    }

    private static func testBackgroundSaveAndDirtyTracking() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("history.json")
        let store = HistoryStore(persistenceURL: url)
        defer { store.stop() }
        assert(!store.hasUnsavedChanges)

        // Clean stores must not touch disk on background OR synchronous save.
        store.saveToDiskInBackground()
        store.saveToDisk()
        try await Task.sleep(nanoseconds: 50_000_000)
        assert(!FileManager.default.fileExists(atPath: url.path), "Clean store should not create an empty history file")

        let first = BatteryService.reading(from: properties)!
        store.append(first)
        assert(store.hasUnsavedChanges)
        store.saveToDiskInBackground()
        for _ in 0..<100 where store.hasUnsavedChanges {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        assert(!store.hasUnsavedChanges, "Background save should clear dirty state")
        let savedFirst = try JSONDecoder().decode([BatteryReading].self, from: Data(contentsOf: url))
        assert(savedFirst.map(\.id) == [first.id])

        // Throttled resign saves skip writing again immediately; sync save flushes immediately.
        let second = BatteryService.reading(from: properties)!
        store.append(second)
        store.saveToDiskInBackground(minimumInterval: .seconds(60))
        try await Task.sleep(nanoseconds: 50_000_000)
        assert(store.hasUnsavedChanges, "Throttled resign save should defer repeated writes")
        store.saveToDisk()
        assert(!store.hasUnsavedChanges)
        let savedBoth = try JSONDecoder().decode([BatteryReading].self, from: Data(contentsOf: url))
        assert(savedBoth.map(\.id) == [first.id, second.id])
    }

    private static func testCoalescedBackgroundSavesAndSyncBarrier() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("history.json")

        let enteredFirstWrite = DispatchSemaphore(value: 0)
        let releaseFirstWrite = DispatchSemaphore(value: 0)
        let writeCountLock = NSLock()
        nonisolated(unsafe) var writeCounts: [Int] = []

        let store = HistoryStore(persistenceURL: url, writer: { readings, target in
            let index = writeCountLock.withLock { () -> Int in
                let i = writeCounts.count
                writeCounts.append(readings.count)
                return i
            }
            if index == 0 {
                enteredFirstWrite.signal()
                _ = releaseFirstWrite.wait(timeout: .now() + 2)
            }
            return HistoryStore.writeSnapshot(readings, to: target)
        })
        defer { store.stop() }

        store.append(BatteryService.reading(from: properties)!)
        store.saveToDiskInBackground()
        assert(enteredFirstWrite.wait(timeout: .now() + 2) == .success)

        // Burst of saves while write #1 is blocked must coalesce into a single follow-up write.
        for _ in 0..<4 {
            store.append(BatteryService.reading(from: properties)!)
            store.saveToDiskInBackground()
        }
        releaseFirstWrite.signal()

        for _ in 0..<100 where store.isBackgroundSaveInFlight || store.hasUnsavedChanges {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        assert(!store.hasUnsavedChanges && !store.isBackgroundSaveInFlight)
        let recorded = writeCountLock.withLock { writeCounts }
        assert(recorded == [1, 5], "Expected exactly one coalesced follow-up write, got \(recorded)")

        // Calling synchronous saveToDisk when clean must not perform another write.
        store.saveToDisk()
        let afterCleanSync = writeCountLock.withLock { writeCounts }
        assert(afterCleanSync == [1, 5], "Clean synchronous save must not rewrite unchanged history")
    }

    private static func testFailedBackgroundSaveRetriesAfterBackoff() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("history.json")

        var now = ContinuousClock.now
        let stateLock = NSLock()
        nonisolated(unsafe) var shouldSucceed = false
        nonisolated(unsafe) var attempts = 0

        let store = HistoryStore(
            persistenceURL: url,
            clock: { now },
            writer: { readings, target in
                let ok = stateLock.withLock { () -> Bool in
                    attempts += 1
                    return shouldSucceed
                }
                return ok ? HistoryStore.writeSnapshot(readings, to: target) : false
            }
        )
        defer { store.stop() }

        store.append(BatteryService.reading(from: properties)!)
        store.saveToDiskInBackground()
        for _ in 0..<100 where store.isBackgroundSaveInFlight {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        assert(store.hasUnsavedChanges, "Failed background save must preserve dirty state")

        // Immediate retry is suppressed by short failure backoff.
        stateLock.withLock { shouldSucceed = true }
        store.saveToDiskInBackground(minimumInterval: .seconds(60))
        try await Task.sleep(nanoseconds: 30_000_000)
        assert(store.hasUnsavedChanges)

        // After the 5-second failure backoff (and well before 60s resign throttle), retry succeeds.
        now = now.advanced(by: .seconds(6))
        store.saveToDiskInBackground(minimumInterval: .seconds(60))
        for _ in 0..<100 where store.isBackgroundSaveInFlight || store.hasUnsavedChanges {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        assert(!store.hasUnsavedChanges, "Failed write must not consume the 60s resign throttle")
        let totalAttempts = stateLock.withLock { attempts }
        assert(totalAttempts == 2)
    }

    private static func testDisplayDownsampling() {
        let readings = (0..<200).map { _ in BatteryService.reading(from: properties)! }
        assert(downsampleForDisplay(readings, targetCount: 0).isEmpty)
        assert(downsampleForDisplay(readings, targetCount: Int.min).isEmpty)
        assert(downsampleForDisplay([], targetCount: 10).isEmpty)
        assert(downsampleForDisplay(readings, targetCount: 1).first?.id == readings.last?.id)
        for count in [31, 45, 60, 200] {
            let sample = Array(readings.prefix(count))
            let result = downsampleForDisplay(sample, targetCount: 30)
            assert(result.count == 30, "Use every display bucket, even when there are fewer than two inputs per bucket")
            assert(result.first?.id == sample.first?.id && result.last?.id == sample.last?.id)
            assert(Set(result.map(\.id)).count == result.count)
        }
        var peakProperties = properties
        peakProperties["Amperage"] = -9000
        let peak = BatteryService.reading(from: peakProperties)!
        var withPeak = readings
        withPeak[50] = peak
        assert(downsampleForDisplay(withPeak, targetCount: 30).contains { $0.id == peak.id })
    }

    private static func tryBackup(in directory: URL) -> Data? {
        let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        guard let backup = files?.first(where: { $0.lastPathComponent.contains(".unreadable-") }) else { return nil }
        return try? Data(contentsOf: backup)
    }

    private static func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("batterybar-history-tests-\(UUID())")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}
