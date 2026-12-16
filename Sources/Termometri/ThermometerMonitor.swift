import AppKit
import Combine
import CoreBluetooth
import Foundation
import OSLog
import ThermometerCore

@MainActor
// Core Bluetooth delivers both delegates on the central manager's .main queue.
final class ThermometerMonitor: NSObject, ObservableObject, @preconcurrency CBCentralManagerDelegate, @preconcurrency CBPeripheralDelegate {
    enum BluetoothState {
        case starting, ready, poweredOff, unauthorized, unsupported

        var message: String {
            switch self {
            case .starting: return "Avvio del Bluetooth…"
            case .ready: return "Controllo automatico ogni 15 minuti"
            case .poweredOff: return "Attiva il Bluetooth del Mac."
            case .unauthorized: return "Consenti il Bluetooth in Impostazioni di Sistema > Privacy e sicurezza > Bluetooth."
            case .unsupported: return "Bluetooth non disponibile in questa sessione."
            }
        }
    }

    @Published private(set) var sensors: [SensorSnapshot] = []
    @Published private(set) var bluetoothState: BluetoothState = .starting
    @Published private(set) var isScanning = false
    @Published private(set) var activeSensorID: UUID?
    @Published private(set) var errors: [UUID: String] = [:]
    @Published private(set) var seenThisScan = Set<UUID>()
    @Published private(set) var attemptedThisScan = Set<UUID>()
    @Published private(set) var nextRefreshAt: Date?
    @Published private(set) var storageError: String?
    let sharing = PWSSharing()
    let windySharing = PWSSharing(service: .windy)
    let dirigera = DirigeraConnection()
    let presence = PresenceMonitor()
    private(set) lazy var heater = HeaterAutomation(environment: HeaterAutomation.Environment(
        hub: { [unowned self] in self.dirigera.hubAPI() },
        outletID: { [unowned self] in self.dirigera.configuration.outletID },
        meterID: { [unowned self] in self.dirigera.meter?.id },
        reading: { [unowned self] id in self.sensors.first { $0.id == id }?.measurement },
        outdoorTemperature: { [unowned self] in
            self.sensors.featuredOutdoor?.measurement.flatMap { $0.isStale() ? nil : $0.temperature }
        },
        isPresent: { [unowned self] in self.presence.state.isPresent },
        readNow: { [unowned self] id in self.readNow(id) },
        hubFailed: { [unowned self] error in self.dirigera.hubFailed(error) },
        store: { [unowned self] in self.historyStore },
        now: { Date() },
        calendar: .current
    ))
    private(set) lazy var weather = AppleWeather(environment: AppleWeather.Environment(
        client: WeatherKitClient(),
        keys: WeatherKeychain(),
        locate: { try await MacLocation().coordinate() },
        store: { [unowned self] in self.historyStore },
        now: { Date() },
        timeZone: .autoupdatingCurrent,
        calendar: .autoupdatingCurrent
    ))
    private(set) lazy var roomLog = RoomLog(environment: RoomLog.Environment(
        presence: { [unowned self] in
            RoomLog.Presence(isPresent: self.presence.state.isPresent, since: self.presence.state.since,
                             lastNear: self.presence.lastNear)
        },
        readLight: { await AmbientLight.read() },
        location: { [unowned self] in self.weather.configuration.location },
        store: { [unowned self] in self.historyStore },
        now: { Date() }
    ))
    private var presenceObserver: AnyCancellable?

    private var central: CBCentralManager!
    private var peripherals: [UUID: CBPeripheral] = [:]
    private var queue = ReadQueue()
    private var isFinishing = false
    private var scanTimer: Timer?
    private var refreshTimer: Timer?
    private var readTimer: Timer?
    private var disconnectTimer: Timer?
    private var historyStore: HistoryStore?
    private var lastCheckStartedAt: Date?
    private var wakeObserver: NSObjectProtocol?
    private var clockObserver: NSObjectProtocol?
    private let logger = Logger(subsystem: "local.max.Termometri", category: "Bluetooth")
    private let cacheKey = "thermometers.v1"
    private let serviceID = CBUUID(string: "EBE0CCB0-7A0A-4B0C-8A1A-6FF2997DA3A6")
    private let measurementID = CBUUID(string: "EBE0CCC1-7A0A-4B0C-8A1A-6FF2997DA3A6")

    /// Found by the check in progress and not read yet, or being read: an error left by an earlier
    /// check no longer describes it. A reading that fails in this check shows its error at once.
    func isAwaitingReading(_ id: UUID) -> Bool {
        guard isScanning || activeSensorID != nil, seenThisScan.contains(id) else { return false }
        return !attemptedThisScan.contains(id) || activeSensorID == id
    }

    var canRefresh: Bool {
        bluetoothState == .ready && !isScanning && activeSensorID == nil
    }

    override init() {
        super.init()
        if let data = UserDefaults.standard.data(forKey: cacheKey),
           let cached = try? JSONDecoder().decode([SensorSnapshot].self, from: data) {
            sensors = cached.sorted { $0.id.uuidString < $1.id.uuidString }
        }
        do {
            let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                      appropriateFor: nil, create: true)
                .appendingPathComponent("Termometri", isDirectory: true)
            try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
            let store = try HistoryStore(url: support.appendingPathComponent("history.sqlite"))
            // Preserve the last real measurements from the earlier app version.
            for sensor in sensors {
                if let measurement = sensor.measurement { try store.record(measurement, for: sensor.id) }
            }
            historyStore = store
        } catch {
            storageError = "Storico non disponibile. Le letture correnti restano visibili."
            logger.error("Apertura dello storico non riuscita: \(String(describing: error), privacy: .public)")
        }
        central = CBCentralManager(delegate: self, queue: .main)
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.realignSchedule() }
        }
        clockObserver = NotificationCenter.default.addObserver(
            forName: .NSSystemClockDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.realignSchedule() }
        }
        // The outlet's meter comes from the device list: the sessions record its counter.
        dirigera.refresh()
        heater.start()
        weather.start()
        roomLog.start()
        // @Published announces the new state before storing it: the log reads it once the change is done.
        presenceObserver = presence.$state.dropFirst().receive(on: DispatchQueue.main).sink { [weak self] _ in
            self?.roomLog.presenceChanged()
        }
    }

    func renameSensor(_ id: UUID, to name: String) {
        guard let index = sensors.firstIndex(where: { $0.id == id }) else { return }
        sensors[index].rename(name)
        saveSnapshots()
    }

    func setPlacement(_ id: UUID, to placement: SensorPlacement) {
        guard let index = sensors.firstIndex(where: { $0.id == id }) else { return }
        if placement == .indoor, sharing.configuration.sensorID == id { sharing.disable() }
        if placement == .indoor, windySharing.configuration.sensorID == id { windySharing.disable() }
        sensors[index].placement = placement
        saveSnapshots()
    }

    func history(for id: UUID, period: HistoryPeriod, now: Date) throws -> [HistoryPoint] {
        guard let historyStore else { throw HistoryStore.StoreError(description: "Storico non disponibile.") }
        return try historyStore.points(for: id, period: period, now: now)
    }

    func dailyTemperatures(for id: UUID, days: Int, now: Date) throws -> [DailyTemperature] {
        guard let historyStore else { throw HistoryStore.StoreError(description: "Storico non disponibile.") }
        return try historyStore.dailyTemperatures(for: id, days: days, now: now)
    }

    /// The heater sessions this thermometer led inside the window, for the bands of the 24-hour charts.
    func heaterActivity(for id: UUID, window: DateInterval, now: Date) throws -> HeaterActivity {
        guard let historyStore else { throw HistoryStore.StoreError(description: "Storico non disponibile.") }
        return HeaterActivity(sessions: try historyStore.heaterSessions(for: id, overlapping: window), window: window,
                              now: now, rule: heater.configuration)
    }

    /// Apple Weather's hours that start inside the window, for the outdoor thermometers' 24-hour charts.
    func weatherHours(startingIn window: DateInterval) throws -> [WeatherHour] {
        guard let historyStore else { throw HistoryStore.StoreError(description: "Storico non disponibile.") }
        return try historyStore.weatherHours(startingIn: window)
    }

    /// The stays near the Mac inside the window, for the charts of the Mac's room.
    func presenceIntervals(overlapping window: DateInterval) throws -> [PresenceInterval] {
        guard let historyStore else { throw HistoryStore.StoreError(description: "Storico non disponibile.") }
        return try historyStore.presenceIntervals(overlapping: window)
    }

    /// The light the Mac measured inside the window, for the chart of its room.
    func lightReadings(in window: DateInterval) throws -> [LightReading] {
        guard let historyStore else { throw HistoryStore.StoreError(description: "Storico non disponibile.") }
        return try historyStore.lightReadings(in: window)
    }

    func temperatureExtremes(for id: UUID, period: HistoryPeriod, now: Date) throws -> TemperatureExtremes? {
        guard let historyStore else { throw HistoryStore.StoreError(description: "Storico non disponibile.") }
        return try historyStore.temperatureExtremes(for: id, period: period, now: now)
    }

    private func saveSnapshots() {
        if let encoded = try? JSONEncoder().encode(sensors) {
            UserDefaults.standard.set(encoded, forKey: cacheKey)
        }
    }

    /// A manual check runs now and leaves the quarter-hour schedule where it is.
    func refresh() {
        guard canRefresh else { return }
        lastCheckStartedAt = Date()
        // The quarter shown in the panel must be one that will run after this check.
        scheduleNextRefresh()
        queue = ReadQueue()
        seenThisScan.removeAll()
        attemptedThisScan.removeAll()
        isScanning = true
        // Repeated advertisements also let us see names omitted in the first packet.
        central.scanForPeripherals(
            withServices: nil,
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: true]
        )
        logger.notice("Scansione Bluetooth avviata, durata 60 secondi.")
        scanTimer?.invalidate()
        scanTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.endScan() }
        }
    }

    /// Reads one thermometer now, by direct connection to the peripheral Core Bluetooth already knows, without a scan:
    /// the heater rule's five-minute reads. Skipped while a check runs, which reads every thermometer anyway.
    func readNow(_ id: UUID) {
        guard bluetoothState == .ready, !isScanning, activeSensorID == nil,
              let peripheral = peripherals[id] ?? central.retrievePeripherals(withIdentifiers: [id]).first else { return }
        peripherals[id] = peripheral
        queue = ReadQueue()
        queue.enqueue(id)
        readNext()
    }

    /// Automatic checks start at :00, :15, :30 and :45, skipping a quarter that comes less than half an
    /// interval after the last check. A quarter that finds a check still running is skipped too.
    private func scheduleNextRefresh(after date: Date = Date()) {
        refreshTimer?.invalidate()
        let next = SamplingPolicy.nextScheduledCheck(after: date, lastCheckStartedAt: lastCheckStartedAt)
        nextRefreshAt = next
        // Timer deadlines count time awake, not the wall clock: realignSchedule handles sleep and clock changes.
        let timer = Timer(fire: next, interval: 0, repeats: false) { [weak self] _ in
            Task { @MainActor in
                // Bluetooth may have turned off between the timer firing and this task running.
                guard let self, self.bluetoothState == .ready else { return }
                self.scheduleNextRefresh(after: max(Date(), next))
                self.refresh()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        refreshTimer = timer
    }

    /// Re-arms the schedule on the wall clock and runs a check if one is overdue: at launch, when Bluetooth
    /// turns on, after sleep and after a clock change. The spacing between checks applies here too.
    private func realignSchedule() {
        guard bluetoothState == .ready else { return }
        let overdue = nextRefreshAt.map { $0 <= Date() } ?? true
        scheduleNextRefresh()
        if overdue, SamplingPolicy.runsScheduledCheck(lastCheckStartedAt: lastCheckStartedAt, at: Date()) {
            refresh()
        }
    }

    private func endScan() {
        central.stopScan()
        isScanning = false
        for sensor in sensors where !seenThisScan.contains(sensor.id) {
            errors[sensor.id] = "Non rilevato nell’ultima scansione."
        }
        logger.notice("Scansione Bluetooth completata.")
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state != .poweredOn {
            scanTimer?.invalidate()
            readTimer?.invalidate()
            disconnectTimer?.invalidate()
            refreshTimer?.invalidate()
            nextRefreshAt = nil
            if let id = activeSensorID, let peripheral = peripherals[id] {
                central.cancelPeripheralConnection(peripheral)
            }
            queue = ReadQueue()
            activeSensorID = nil
            isFinishing = false
            isScanning = false
        }
        switch central.state {
        case .poweredOn:
            bluetoothState = .ready
            realignSchedule()
        case .poweredOff: bluetoothState = .poweredOff
        case .unauthorized: bluetoothState = .unauthorized
        case .unsupported: bluetoothState = .unsupported
        default: bluetoothState = .starting
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard isScanning else { return }
        let name = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? peripheral.name ?? ""
        let services = advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? []
        guard name.uppercased().hasPrefix("LYWSD03MMC") || services.contains(serviceID) else { return }

        let id = peripheral.identifier
        peripherals[id] = peripheral
        // The error stays until a reading succeeds: a sensor that advertises but cannot connect
        // (typically a flat battery) must keep its notice through the whole check.
        seenThisScan.insert(id)
        if !sensors.contains(where: { $0.id == id }) {
            sensors.append(SensorSnapshot(id: id, name: name.isEmpty ? "Termometro Xiaomi" : name))
            sensors.sort { $0.id.uuidString < $1.id.uuidString }
        }
        queue.enqueue(id)
        readNext()
    }

    private func readNext() {
        guard bluetoothState == .ready, activeSensorID == nil,
              let id = queue.next() else { return }
        guard let peripheral = peripherals[id] else {
            queue.complete(id)
            readNext()
            return
        }
        activeSensorID = id
        attemptedThisScan.insert(id)
        isFinishing = false
        peripheral.delegate = self
        readTimer = Timer.scheduledTimer(withTimeInterval: 20, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.activeSensorID == id else { return }
                self.finishRead(error: "Nessuna lettura entro 20 secondi. Riproverò al prossimo controllo.")
            }
        }
        central.connect(peripheral)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard activeSensorID == peripheral.identifier, !isFinishing else { return }
        peripheral.discoverServices([serviceID])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard activeSensorID == peripheral.identifier else { return }
        finishRead(error: "Connessione non riuscita. Avvicina il sensore e chiudi l’app Xiaomi.")
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        guard activeSensorID == peripheral.identifier else { return }
        if !isFinishing {
            errors[peripheral.identifier] = "Connessione interrotta prima della lettura."
        }
        releaseCurrent(peripheral.identifier)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard activeSensorID == peripheral.identifier, !isFinishing else { return }
        guard error == nil, let service = peripheral.services?.first(where: { $0.uuid == serviceID }) else {
            finishRead(error: "Questo sensore non espone il servizio di lettura previsto.")
            return
        }
        peripheral.discoverCharacteristics([measurementID], for: service)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard activeSensorID == peripheral.identifier, !isFinishing else { return }
        guard error == nil, let characteristic = service.characteristics?.first(where: { $0.uuid == measurementID }) else {
            finishRead(error: "Misura Bluetooth non disponibile su questo sensore.")
            return
        }
        if characteristic.properties.contains(.notify) || characteristic.properties.contains(.indicate) {
            peripheral.setNotifyValue(true, for: characteristic)
        } else if characteristic.properties.contains(.read) {
            peripheral.readValue(for: characteristic)
        } else {
            finishRead(error: "Il sensore non consente la lettura delle misure.")
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard activeSensorID == peripheral.identifier, !isFinishing else { return }
        if error != nil {
            finishRead(error: "Il sensore ha rifiutato la lettura Bluetooth.")
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard activeSensorID == peripheral.identifier, !isFinishing, characteristic.uuid == measurementID else { return }
        guard error == nil, let data = characteristic.value,
              let measurement = try? SensorReading.decode(data) else {
            finishRead(error: "Il sensore ha restituito una misura non leggibile.")
            return
        }
        if let index = sensors.firstIndex(where: { $0.id == peripheral.identifier }) {
            sensors[index].measurement = measurement
            saveSnapshots()
            if let historyStore {
                do {
                    try historyStore.record(measurement, for: peripheral.identifier)
                    storageError = nil
                } catch {
                    storageError = "Impossibile salvare la lettura nello storico."
                    logger.error("Salvataggio dello storico non riuscito: \(String(describing: error), privacy: .public)")
                }
            }
        }
        errors[peripheral.identifier] = nil
        logger.notice("Temperatura e umidità lette correttamente.")
        finishRead()
        if let sensor = sensors.first(where: { $0.id == peripheral.identifier }) {
            sharing.receive(measurement, from: sensor)
            windySharing.receive(measurement, from: sensor)
        }
    }

    private func finishRead(error: String? = nil) {
        guard let id = activeSensorID, !isFinishing else { return }
        isFinishing = true
        readTimer?.invalidate()
        if let error {
            errors[id] = error
            logger.error("Lettura Bluetooth non riuscita: \(error, privacy: .public)")
        }
        guard let peripheral = peripherals[id], peripheral.state != .disconnected else {
            releaseCurrent(id)
            return
        }
        central.cancelPeripheralConnection(peripheral)
        // A missing disconnect callback must not block the other thermometers.
        disconnectTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.releaseCurrent(id) }
        }
    }

    private func releaseCurrent(_ id: UUID) {
        guard activeSensorID == id, queue.complete(id) else { return }
        readTimer?.invalidate()
        disconnectTimer?.invalidate()
        activeSensorID = nil
        isFinishing = false
        readNext()
    }
}
