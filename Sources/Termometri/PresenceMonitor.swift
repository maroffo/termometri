// ABOUTME: Listens to Bluetooth advertisements of nearby Apple devices, without connecting, for the heater's presence check
// ABOUTME: Publishes named devices with their live signal for the choice, and whether the user is near the Mac
import Combine
import CoreBluetooth
import Foundation
import ThermometerCore

/// Starts and stops listening. The Bluetooth one reports sightings and its state to the monitor.
@MainActor
protocol PresenceScanner: AnyObject {
    func start()
    func stop()
}

@MainActor
final class PresenceMonitor: ObservableObject {
    struct NearbyDevice: Identifiable, Equatable {
        let id: UUID
        let name: String
        /// Average over the last minute; nil when not heard in that minute.
        let signal: Int?
        let isChosen: Bool
    }

    nonisolated static let preferenceKey = "presence.v1"
    static let delayMinutes = Int(PresenceConfiguration.delayRange.lowerBound / 60) ... Int(PresenceConfiguration.delayRange.upperBound / 60)

    @Published private(set) var configuration: PresenceConfiguration
    @Published private(set) var state = PresenceState(isPresent: false, since: nil)
    @Published private(set) var nearby: [NearbyDevice] = []
    @Published private(set) var bluetoothMessage: String?

    private let defaults: UserDefaults
    private let now: () -> Date
    private let makeScanner: (PresenceMonitor) -> any PresenceScanner
    /// Created on first need: without a chosen device and with the list closed, no second Bluetooth listener exists.
    private lazy var scanner: any PresenceScanner = makeScanner(self)
    private var tracker = PresenceTracker()
    /// Names macOS gave the devices heard so far; only named devices can be chosen.
    private var names: [UUID: String] = [:]
    private var isListing = false
    private var isScanning = false
    private var timer: Timer?

    init(defaults: UserDefaults = .standard, now: @escaping () -> Date = Date.init,
         makeScanner: ((PresenceMonitor) -> any PresenceScanner)? = nil) {
        self.defaults = defaults
        self.now = now
        self.makeScanner = makeScanner ?? { BluetoothPresenceScanner(monitor: $0) }
        configuration = defaults.data(forKey: Self.preferenceKey)
            .flatMap { try? JSONDecoder().decode(PresenceConfiguration.self, from: $0) } ?? PresenceConfiguration()
        updateScanning()
    }

    /// The choice is on screen: listen even when no device is chosen yet.
    func setListing(_ visible: Bool) {
        isListing = visible
        updateScanning()
        tick()
    }

    func toggle(_ device: NearbyDevice) {
        if let index = configuration.devices.firstIndex(where: { $0.id == device.id }) {
            configuration.devices.remove(at: index)
        } else {
            configuration.devices.append(PresenceDevice(id: device.id, name: device.name))
        }
        settingsChanged()
    }

    /// A chosen device that is silent while one with the same name is heard: after a macOS update the identifier
    /// of the same iPhone or Watch can change.
    func replacement(for device: PresenceDevice) -> NearbyDevice? {
        guard tracker.averageSignal(of: device.id, now: now()) == nil else { return nil }
        return nearby.first { $0.name == device.name && $0.id != device.id && !$0.isChosen && $0.signal != nil }
    }

    func reselect(_ device: PresenceDevice, with replacement: NearbyDevice) {
        guard let index = configuration.devices.firstIndex(of: device) else { return }
        configuration.devices[index] = PresenceDevice(id: replacement.id, name: replacement.name)
        settingsChanged()
    }

    /// Kept inside `PresenceConfiguration.thresholdRange`.
    func setThreshold(_ dBm: Int) {
        configuration.threshold = dBm
        settingsChanged()
    }

    /// Kept inside `PresenceConfiguration.delayRange`.
    func setAbsenceDelay(minutes: Int) {
        configuration.absenceDelay = TimeInterval(minutes * 60)
        settingsChanged()
    }

    /// The last moment a chosen device was near; not published, it changes at every tick while the user is near.
    var lastNear: Date? { tracker.lastNear }

    /// The timer that evaluates presence runs while listening.
    var isTicking: Bool { timer != nil }

    /// One advertisement. Called for every packet, so it only stores, and only what is needed: every device while
    /// the choice is on screen, otherwise the chosen ones. `tick` publishes.
    func record(id: UUID, name: String?, rssi: Int) {
        guard isListing || configuration.devices.contains(where: { $0.id == id }) else { return }
        if let name, !name.isEmpty { names[id] = name }
        tracker.record(id, rssi: rssi, at: now())
    }

    func bluetoothChanged(_ message: String?) {
        bluetoothMessage = message
    }

    /// Evaluates presence and refreshes the list; runs every two seconds while listening. Publishes only changes.
    func tick() {
        let date = now()
        let updated = tracker.update(configuration, now: date)
        if updated != state { state = updated }
        let chosen = Set(configuration.devices.map(\.id))
        var listed = names.compactMap { id, name -> NearbyDevice? in
            let signal = tracker.averageSignal(of: id, now: date)
            guard signal != nil || chosen.contains(id) else { return nil }
            return NearbyDevice(id: id, name: name, signal: signal, isChosen: chosen.contains(id))
        }
        for device in configuration.devices where names[device.id] == nil {
            listed.append(NearbyDevice(id: device.id, name: device.name, signal: nil, isChosen: true))
        }
        // A stable order, chosen first and then by name: rows must not move under the pointer as signals change.
        let sorted = listed.sorted { first, second in
            if first.isChosen != second.isChosen { return first.isChosen }
            if first.name != second.name { return first.name < second.name }
            return first.id.uuidString < second.id.uuidString
        }
        if sorted != nearby { nearby = sorted }
    }

    private func settingsChanged() {
        if let data = try? JSONEncoder().encode(configuration) {
            defaults.set(data, forKey: Self.preferenceKey)
        }
        updateScanning()
        tick()
    }

    private func updateScanning() {
        let wanted = isListing || !configuration.devices.isEmpty
        guard wanted != isScanning else { return }
        isScanning = wanted
        if wanted {
            scanner.start()
            timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.tick() }
            }
        } else {
            scanner.stop()
            timer?.invalidate()
            timer = nil
        }
    }
}

/// A second Core Bluetooth central that listens to Apple devices' advertisements (Apple's company identifier
/// 0x004C in the manufacturer data) and never connects, so keyboards, mice and the thermometer reads are not disturbed.
@MainActor
final class BluetoothPresenceScanner: NSObject, PresenceScanner, @preconcurrency CBCentralManagerDelegate {
    private weak var monitor: PresenceMonitor?
    private var central: CBCentralManager?
    private var wanted = false

    init(monitor: PresenceMonitor) {
        self.monitor = monitor
    }

    func start() {
        wanted = true
        if let central {
            if central.state == .poweredOn { scan(central) }
        } else {
            // The thermometer monitor already asks to turn Bluetooth on: no second alert.
            central = CBCentralManager(delegate: self, queue: .main,
                                       options: [CBCentralManagerOptionShowPowerAlertKey: false])
        }
    }

    func stop() {
        wanted = false
        central?.stopScan()
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            monitor?.bluetoothChanged(nil)
            if wanted { scan(central) }
        case .poweredOff:
            monitor?.bluetoothChanged("Attiva il Bluetooth del Mac per riconoscere iPhone e Apple Watch.")
        case .unauthorized:
            monitor?.bluetoothChanged("Consenti il Bluetooth a Termometri in Impostazioni di Sistema > Privacy e sicurezza > Bluetooth.")
        case .unsupported:
            monitor?.bluetoothChanged("Bluetooth non disponibile su questo Mac o in questa sessione (per esempio da Condivisione schermo): la presenza non può essere rilevata.")
        default:
            break
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard let data = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data, data.count >= 2,
              data[data.startIndex] == 0x4C, data[data.startIndex + 1] == 0x00 else { return }
        // Only the name macOS knows for the device: a name in the advertisement can be anything.
        monitor?.record(id: peripheral.identifier, name: peripheral.name, rssi: RSSI.intValue)
    }

    private func scan(_ central: CBCentralManager) {
        central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
    }
}
