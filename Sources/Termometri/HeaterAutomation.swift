// ABOUTME: Runs the heater rule in the app: reads the outlet every minute, decides, switches, keeps the hub's safety scenes
// ABOUTME: Records heating sessions, asks for five-minute readings during a session, switches off before sleep and quit
import AppKit
import Foundation
import ThermometerCore

@MainActor
final class HeaterAutomation: ObservableObject {
    /// What the automation needs from the rest of the app, as closures so that the tests can stand in for each.
    struct Environment {
        var hub: () -> (any DirigeraHubAPI)?
        var outletID: () -> String?
        var meterID: () -> String?
        var reading: (UUID) -> SensorReading?
        var outdoorTemperature: () -> Double?
        var isPresent: () -> Bool
        var readNow: (UUID) -> Void
        /// The hub refused the token or showed another certificate: the connection stops using it.
        var hubFailed: (DirigeraError) -> Void
        var store: () -> HistoryStore?
        var now: () -> Date
        var calendar: Calendar
    }

    /// What survives a restart besides the settings: the rule's state and a manual switch-on still running.
    private struct Saved: Codable {
        var state = HeaterRuleState()
        var manualStartedAt: Date?
    }

    static let configurationKey = "heaterRule.v1"
    static let stateKey = "heaterRuleState.v1"
    /// The scenes are checked again after this long, and at once when what they should be changes.
    static let sceneCheckInterval: TimeInterval = 10 * 60

    @Published private(set) var configuration: HeaterRuleConfiguration
    @Published private(set) var state: HeaterRuleState
    @Published private(set) var outletIsOn: Bool?
    @Published private(set) var lastAction: String?
    @Published private(set) var problem: String?
    @Published private(set) var nextSessionRead: Date?

    private let defaults: UserDefaults
    private let environment: Environment
    private var manualStartedAt: Date?
    private var sceneCheck: (wanted: [DirigeraSafetyScene], at: Date)?
    private var isTicking = false
    private var tickAgain = false
    private var isRunning = false
    private var timer: Timer?
    private var readTimer: Timer?
    private var observers: [NSObjectProtocol] = []
    private lazy var clockFormat: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "it_IT")
        formatter.dateFormat = "HH:mm"
        formatter.timeZone = environment.calendar.timeZone
        return formatter
    }()

    init(defaults: UserDefaults = .standard, environment: Environment) {
        self.defaults = defaults
        self.environment = environment
        configuration = defaults.data(forKey: Self.configurationKey)
            .flatMap { try? JSONDecoder().decode(HeaterRuleConfiguration.self, from: $0) } ?? HeaterRuleConfiguration()
        let saved = defaults.data(forKey: Self.stateKey).flatMap { try? JSONDecoder().decode(Saved.self, from: $0) } ?? Saved()
        state = saved.state
        manualStartedAt = saved.manualStartedAt
    }

    /// The minute timer, and the switch-off before sleep, shutdown and quit.
    func start() {
        guard !isRunning else { return }
        isRunning = true
        let timer = Timer(timeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        let workspace = NSWorkspace.shared.notificationCenter
        observers = [
            workspace.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.switchOffBeforeStopping(.sleep) }
            },
            workspace.addObserver(forName: NSWorkspace.willPowerOffNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.switchOffBeforeStopping(.quit) }
            },
            NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil,
                                                   queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.switchOffBeforeStopping(.quit) }
            },
            workspace.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in await self?.tick() }
            }
        ]
        Task { await tick() }
    }

    // MARK: Settings

    /// Turning it on for a thermometer moves the rule there; turning it off on a thermometer that does not lead does nothing.
    func setRule(on sensorID: UUID, _ enabled: Bool) {
        if enabled {
            configuration.sensorID = sensorID
            configuration.isEnabled = true
        } else if configuration.sensorID == sensorID {
            configuration.isEnabled = false
        } else {
            return
        }
        settingsChanged()
    }

    func setOnBelow(_ value: Double) {
        configuration.onBelow = value
        settingsChanged()
    }

    func setHysteresis(_ value: Double) {
        configuration.hysteresis = value
        settingsChanged()
    }

    func setMaxOnMinutes(_ minutes: Int) {
        configuration.maxOnDuration = TimeInterval(minutes) * 60
        settingsChanged()
    }

    private func settingsChanged() {
        if let data = try? JSONEncoder().encode(configuration) {
            defaults.set(data, forKey: Self.configurationKey)
        }
        if isRunning { Task { await tick() } }
    }

    // MARK: Each minute

    /// One step: read the outlet, decide, switch, record, keep the safety scenes. A request that arrives while a step
    /// runs makes it run once more afterwards, so steps never overlap.
    func tick() async {
        if isTicking {
            tickAgain = true
            return
        }
        isTicking = true
        repeat {
            tickAgain = false
            await step()
        } while tickAgain
        isTicking = false
        scheduleSessionRead()
    }

    /// The five-minute read of the rule's thermometer during a session; the reading arrives through the monitor.
    func requestSessionRead() {
        guard state.session != nil, let sensorID = configuration.sensorID else { return }
        environment.readNow(sensorID)
    }

    private func step() async {
        let outletID = environment.outletID()
        let isActive = configuration.isEnabled && configuration.sensorID != nil && outletID != nil
        let wanted = isActive ? safetyScenes(for: outletID ?? "") : []
        // Nothing to switch and nothing left on the hub: the hub is not asked anything.
        guard isActive || state.session != nil || sceneCheck?.wanted != wanted else { return }
        guard let hub = environment.hub() else {
            if isActive || state.session != nil {
                problem = "DIRIGERA non disponibile: Termometri non può comandare il termoventilatore. Controlla l’abbinamento."
            }
            return
        }
        problem = nil
        if let outletID, isActive || state.session != nil {
            await decideAndSwitch(hub: hub, outletID: outletID, wanted: wanted)
        }
        await keepScenes(hub: hub, wanted: wanted)
    }

    private func decideAndSwitch(hub: any DirigeraHubAPI, outletID: String, wanted: [DirigeraSafetyScene]) async {
        var outlet: HeaterOutletReading?
        do {
            let device = try await hub.device(id: outletID)
            outletIsOn = device.isOn
            if device.isReachable, let isOn = device.isOn { outlet = HeaterOutletReading(isOn: isOn, at: environment.now()) }
        } catch {
            outletIsOn = nil
            report(error)
        }
        let before = state
        var next = state
        let now = environment.now()
        let reading = configuration.sensorID.flatMap(environment.reading)
        let inputs = HeaterInputs(now: now, temperature: reading?.temperature, temperatureAt: reading?.timestamp,
                                  isPresent: environment.isPresent(), outlet: outlet)
        let decision = HeaterPolicy.decide(configuration, &next, inputs, calendar: environment.calendar)

        switch decision.command {
        case .turnOn?:
            // Never on without the hub's own way to switch off.
            guard sceneCheck?.wanted == wanted, !wanted.isEmpty else {
                problem = "Le scene di sicurezza non sono ancora sul DIRIGERA: il termoventilatore resta spento."
                return
            }
            do {
                try await hub.setOutlet(id: outletID, isOn: true)
            } catch {
                report(error)
                return
            }
            guard state == before, let session = next.session, let sensorID = configuration.sensorID else { return }
            commit(next)
            outletIsOn = true
            let conditions = await measure(hub: hub, reading: reading)
            record {
                try $0.openHeaterSession(outletID: outletID, sensorID: sensorID, origin: .automatic, at: session.startedAt,
                                         conditions: conditions)
            }
            lastAction = "Acceso alle \(clock(now)): \(Self.celsius(reading?.temperature)), sotto \(Self.celsius(configuration.onBelow))."
        case .turnOff(let reason)?:
            do {
                try await hub.setOutlet(id: outletID, isOn: false)
            } catch {
                report(error)
                return
            }
            guard state == before else { return }
            commit(next)
            outletIsOn = false
            await close(before.session, outletID: outletID, at: now, reason: reason, hub: hub, reading: reading)
            lastAction = "Spento alle \(clock(now)): \(Self.describe(reason))."
        case nil:
            commit(next)
            if let reason = decision.endedSession {
                await close(before.session, outletID: outletID, at: outlet?.at ?? now, reason: reason, hub: hub, reading: reading)
                lastAction = "Spento alle \(clock(outlet?.at ?? now)): \(Self.describe(reason))."
            }
            if decision.manualChange, let outlet {
                await recordManual(outlet, outletID: outletID, hub: hub, reading: reading)
            }
        }
    }

    /// A switch-on by hand opens a manual session; the switch-off by hand that follows closes it.
    private func recordManual(_ outlet: HeaterOutletReading, outletID: String, hub: any DirigeraHubAPI,
                              reading: SensorReading?) async {
        let pause = state.pausedUntil.map { ": automazione in pausa fino alle \(clock($0))" } ?? ""
        if outlet.isOn {
            if let sensorID = configuration.sensorID {
                let conditions = await measure(hub: hub, reading: reading)
                record {
                    try $0.openHeaterSession(outletID: outletID, sensorID: sensorID, origin: .manual, at: outlet.at,
                                             conditions: conditions)
                }
                manualStartedAt = outlet.at
                save()
            }
            lastAction = "Acceso a mano alle \(clock(outlet.at))\(pause)."
        } else {
            if let started = manualStartedAt {
                await close(HeaterSession(startedAt: started), outletID: outletID, at: outlet.at, reason: .manual, hub: hub,
                            reading: reading)
                manualStartedAt = nil
                save()
            }
            lastAction = "Spento a mano alle \(clock(outlet.at))\(pause)."
        }
    }

    /// Makes the hub hold exactly the wanted safety scenes, creating before deleting. The hub's list shows a change
    /// only a moment later, so a check never follows its own changes: the next one comes minutes later.
    private func keepScenes(hub: any DirigeraHubAPI, wanted: [DirigeraSafetyScene]) async {
        let now = environment.now()
        if let check = sceneCheck, check.wanted == wanted, now.timeIntervalSince(check.at) < Self.sceneCheckInterval { return }
        do {
            let changes = DirigeraSafetyScene.changes(current: try await hub.scenes(), wanted: wanted)
            for scene in changes.create { try await hub.createScene(scene) }
            for id in changes.delete { try await hub.deleteScene(id: id) }
            sceneCheck = (wanted, now)
        } catch {
            sceneCheck = nil
            report(error)
            problem = "Non riesco a preparare le scene di sicurezza sul DIRIGERA: \(problem ?? "")"
        }
    }

    private func safetyScenes(for outletID: String) -> [DirigeraSafetyScene] {
        [.maxDuration(outletID: outletID, seconds: configuration.maxOnDuration + HeaterRuleConfiguration.sceneExtra),
         .dailyOff(outletID: outletID, minute: configuration.window.endMinute)]
    }

    // MARK: Sleep, shutdown, quit

    /// Switches off an automatic session before the Mac sleeps or the app quits, waiting at most `limit` for the hub.
    /// Without an answer in time the session stays as it is: scene B switches the heater off on the hub.
    func switchOffBeforeStopping(_ reason: HeaterOffReason, limit: TimeInterval = 2) {
        guard let session = state.session, let hub = environment.hub(), let outletID = environment.outletID() else { return }
        let outcome = SwitchOutcome()
        Task.detached {
            do {
                try await hub.setOutlet(id: outletID, isOn: false)
                outcome.finish(true)
            } catch {
                outcome.finish(false)
            }
        }
        guard outcome.wait(limit) else { return }
        let now = environment.now()
        var next = state
        next.session = nil
        next.expectedIsOn = false
        next.lastCommandAt = now
        next.lastSwitchAt = now
        next.mismatchAt = nil
        commit(next)
        outletIsOn = false
        let reading = configuration.sensorID.flatMap(environment.reading)
        // No meter reading here: there is no time to wait for the hub again.
        let conditions = HeaterSessionRecord.Conditions(energy: nil, indoor: reading?.temperature,
                                                        outdoor: environment.outdoorTemperature())
        record {
            try $0.closeHeaterSession(outletID: outletID, startedAt: session.startedAt, at: now, reason: reason,
                                      conditions: conditions)
        }
        lastAction = "Spento alle \(clock(now)): \(Self.describe(reason))."
    }

    // MARK: Helpers

    private func close(_ session: HeaterSession?, outletID: String, at date: Date, reason: HeaterOffReason,
                       hub: any DirigeraHubAPI, reading: SensorReading?) async {
        guard let session else { return }
        let conditions = await measure(hub: hub, reading: reading)
        record {
            try $0.closeHeaterSession(outletID: outletID, startedAt: session.startedAt, at: date, reason: reason,
                                      conditions: conditions)
        }
    }

    private func measure(hub: any DirigeraHubAPI, reading: SensorReading?) async -> HeaterSessionRecord.Conditions {
        var energy: Double?
        if let meterID = environment.meterID() { energy = try? await hub.device(id: meterID).totalEnergy }
        return HeaterSessionRecord.Conditions(energy: energy, indoor: reading?.temperature,
                                              outdoor: environment.outdoorTemperature())
    }

    private func record(_ write: (HistoryStore) throws -> Void) {
        guard let store = environment.store() else { return }
        do {
            try write(store)
        } catch {
            problem = "Impossibile salvare la sessione del termoventilatore nello storico."
        }
    }

    private func commit(_ next: HeaterRuleState) {
        state = next
        save()
    }

    private func save() {
        if let data = try? JSONEncoder().encode(Saved(state: state, manualStartedAt: manualStartedAt)) {
            defaults.set(data, forKey: Self.stateKey)
        }
    }

    private func report(_ error: Error) {
        if let error = error as? DirigeraError, error == .unauthorized || error == .certificateMismatch {
            environment.hubFailed(error)
        }
        problem = (error as? LocalizedError)?.errorDescription ?? DirigeraError.unreachable.errorDescription
    }

    private func scheduleSessionRead() {
        let next = state.session == nil ? nil : SamplingPolicy.nextSessionRead(after: environment.now())
        guard next != nextSessionRead else { return }
        nextSessionRead = next
        readTimer?.invalidate()
        readTimer = nil
        guard isRunning, let next else { return }
        let timer = Timer(fire: next, interval: 0, repeats: false) { [weak self] _ in
            Task { @MainActor in
                self?.requestSessionRead()
                self?.scheduleSessionRead()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        readTimer = timer
    }

    static func describe(_ reason: HeaterOffReason) -> String {
        switch reason {
        case .temperatureReached: return "temperatura raggiunta"
        case .outsideWindow: return "fuori dalla fascia oraria"
        case .presenceLost: return "non sei più vicino al Mac"
        case .maxDuration: return "durata massima raggiunta"
        case .staleReading: return "nessuna misura recente del termometro"
        case .sleep: return "il Mac va in stop"
        case .quit: return "Termometri si chiude"
        case .disabled: return "automazione disattivata"
        case .failsafe: return "spento dal DIRIGERA con la scena di sicurezza"
        case .manual: return "spento a mano"
        }
    }

    /// Hours and minutes in the rule's time zone, the one its window and the hub's scenes use.
    private func clock(_ date: Date) -> String {
        clockFormat.string(from: date)
    }

    static func celsius(_ value: Double?) -> String {
        value.map { "\($0.formatted(.number.precision(.fractionLength(1)))) °C" } ?? "temperatura sconosciuta"
    }
}

/// The answer to a switch-off sent while the main thread waits for it.
private final class SwitchOutcome: @unchecked Sendable {
    private let done = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var succeeded = false

    func finish(_ success: Bool) {
        lock.withLock { succeeded = success }
        done.signal()
    }

    /// True only if the switch-off succeeded within `limit` seconds.
    func wait(_ limit: TimeInterval) -> Bool {
        guard done.wait(timeout: .now() + limit) == .success else { return false }
        return lock.withLock { succeeded }
    }
}
