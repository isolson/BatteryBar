import Foundation
import IOKit
import Combine
import AppKit

@MainActor
class BatteryService: ObservableObject {
    struct RegistryProperties {
        let battery: [String: Any]
        var packs: [[String: Any]] = []
    }

    @Published var latestReading: BatteryReading?
    private nonisolated(unsafe) var timer: DispatchSourceTimer?
    private var pollInterval: TimeInterval = 5.0
    private nonisolated(unsafe) var sleepObserver: Any?
    private nonisolated(unsafe) var wakeObserver: Any?
    private var isPolling = false
    private let readProperties: () -> RegistryProperties?

    init(readProperties: @escaping () -> RegistryProperties? = BatteryService.readRegistryProperties) {
        self.readProperties = readProperties
    }

    func startPolling(interval: TimeInterval = 5.0) {
        guard !isPolling else { return }
        let validatedInterval = (interval.isFinite && interval > 0) ? interval : 5.0
        isPolling = true
        pollInterval = validatedInterval
        readBattery()
        scheduleTimer(interval: validatedInterval)

        sleepObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.timer?.cancel()
                self?.timer = nil
            }
        }

        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self = self else { return }
                self.readBattery()
                self.scheduleTimer(interval: self.pollInterval)
            }
        }
    }

    func stopPolling() {
        timer?.cancel()
        timer = nil
        isPolling = false

        if let obs = sleepObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
            sleepObserver = nil
        }
        if let obs = wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
            wakeObserver = nil
        }
    }

    private func scheduleTimer(interval: TimeInterval) {
        timer?.cancel()
        let validatedInterval = (interval.isFinite && interval > 0) ? interval : 5.0
        let source = DispatchSource.makeTimerSource(queue: .main)
        let leewayMs = Int(min(validatedInterval * 0.2, 1.0) * 1000)
        source.schedule(
            deadline: .now() + validatedInterval,
            repeating: validatedInterval,
            leeway: .milliseconds(max(leewayMs, 1))
        )
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                self?.readBattery()
            }
        }
        source.resume()
        timer = source
    }

    // Polling and publication run on the main run loop.
    func readBattery() {
        latestReading = readProperties().flatMap { Self.reading(from: $0.battery, packs: $0.packs) }
    }

    nonisolated static func readRegistryProperties() -> RegistryProperties? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        guard service != IO_OBJECT_NULL else { return nil }
        defer { IOObjectRelease(service) }
        guard let battery = properties(of: service) else { return nil }

        // Only enumerate child battery packs when the aggregate battery lacks temperature
        // (macOS 27 fallback), avoiding unnecessary IORegistry copies on every poll.
        var packs: [[String: Any]] = []
        if measurement("Temperature", in: battery) == nil {
            var iterator: io_iterator_t = 0
            if IORegistryEntryGetChildIterator(service, kIOServicePlane, &iterator) == KERN_SUCCESS {
                defer { IOObjectRelease(iterator) }
                while case let child = IOIteratorNext(iterator), child != IO_OBJECT_NULL {
                    defer { IOObjectRelease(child) }
                    if IOObjectConformsTo(child, "AppleSmartBatteryPack") != 0,
                       let pack = properties(of: child) {
                        packs.append(pack)
                    }
                }
            }
        }
        return RegistryProperties(battery: battery, packs: packs)
    }

    private nonisolated static func properties(of entry: io_registry_entry_t) -> [String: Any]? {
        var propsUnmanaged: Unmanaged<CFMutableDictionary>?
        let result = IORegistryEntryCreateCFProperties(entry, &propsUnmanaged, kCFAllocatorDefault, 0)
        let properties = propsUnmanaged?.takeRetainedValue()
        guard result == KERN_SUCCESS else { return nil }
        return properties as? [String: Any]
    }

    private nonisolated static func measurement(_ key: String, in source: [String: Any]) -> Int? {
        if let value = source[key] as? Int, value > 0 { return value }
        let batteryData = source["BatteryData"] as? [String: Any]
        if let value = batteryData?[key] as? Int, value > 0 { return value }
        return nil
    }

    nonisolated static func reading(from props: [String: Any], packs: [[String: Any]] = []) -> BatteryReading? {
        guard props["BatteryInstalled"] as? Bool != false,
              let currentCapacity = props["CurrentCapacity"] as? Int,
              (0...100).contains(currentCapacity) else { return nil }

        // Use the aggregate reading when supplied; otherwise use the hottest pack.
        let temperature = measurement("Temperature", in: props)
            ?? packs.compactMap { measurement("Temperature", in: $0) }.max()

        let telemetry = props["PowerTelemetryData"] as? [String: Any]
        let chargerData = props["ChargerData"] as? [String: Any]

        let signedBatteryPower = telemetry?["BatteryPower"] as? Int64
            ?? Int64(bitPattern: telemetry?["BatteryPower"] as? UInt64 ?? 0)

        func signedCurrent(_ key: String) -> Int? {
            if let value = props[key] as? Int { return value }
            // IOKit can expose a negative signed value as its unsigned bit pattern.
            return (props[key] as? UInt64).map { Int(truncatingIfNeeded: $0) }
        }

        let powerIn = (telemetry?["SystemPowerIn"] as? Int).flatMap { $0 >= 0 ? $0 : nil }

        // Adapter details: array of dicts, take first entry
        var adapterWatts: Int? = nil
        var adapterName: String? = nil
        if let adapterDetails = props["AppleRawAdapterDetails"] as? [[String: Any]],
           let first = adapterDetails.first {
            adapterWatts = first["Watts"] as? Int
            adapterName = first["Description"] as? String ?? first["Name"] as? String
        }

        return BatteryReading(
            id: UUID(),
            timestamp: Date(),
            currentCapacity: currentCapacity,
            maxCapacity: props["MaxCapacity"] as? Int ?? 100,
            voltage: (props["Voltage"] as? Int).flatMap { $0 > 0 ? $0 : nil },
            amperage: signedCurrent("Amperage"),
            instantAmperage: signedCurrent("InstantAmperage"),
            isCharging: props["IsCharging"] as? Bool ?? false,
            externalConnected: props["ExternalConnected"] as? Bool ?? false,
            cycleCount: props["CycleCount"] as? Int ?? 0,
            temperature: temperature,
            avgTimeToFull: props["AvgTimeToFull"] as? Int ?? 65535,
            avgTimeToEmpty: props["AvgTimeToEmpty"] as? Int ?? 65535,
            designCapacity: measurement("DesignCapacity", in: props),
            nominalChargeCapacity: measurement("NominalChargeCapacity", in: props),
            systemPowerIn: powerIn,
            systemEnergyConsumed: telemetry?["SystemEnergyConsumed"] as? Int ?? 0,
            batteryPower: signedBatteryPower,
            adapterWatts: adapterWatts,
            adapterName: adapterName,
            chargingCurrent: chargerData?["ChargingCurrent"] as? Int ?? 0,
            slowChargingReason: chargerData?["SlowChargingReason"] as? Int ?? 0,
            notChargingReason: chargerData?["NotChargingReason"] as? Int ?? 0,
            thermallyLimited: chargerData?["TimeChargingThermallyLimited"] as? Int ?? 0,
            adapterEfficiencyLoss: telemetry?["AdapterEfficiencyLoss"] as? Int ?? 0
        )
    }

    deinit {
        timer?.cancel()
        if let obs = sleepObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
        }
        if let obs = wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
        }
    }
}
