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

    /// What survives a restart besides the settings.
    private struct Saved: Codable {
        var state = HeaterRuleState()
        /// The outlet `state` describes. It follows the chosen outlet only while nothing is on, so a change of
        /// outlet never leaves a running heater without the rule.
        var outletID: String?
    }

    static let configurationKey = "heaterRule.v1"
    static let stateKey = "heaterRuleState.v1"
    /// The scenes are checked again after this long, and at once when what they should be changes.
    static let sceneCheckInterval: TimeInterval = 10 * 60

    @Published private(set) var configuration: HeaterRuleConfiguration
    @Published private(set) var state: HeaterRuleState
    /// The outlet as the rule last read it, and when; nil when the hub could not say.
    @Published private(set) var outletIsOn: Bool?
    @Published private(set) var outletReadAt: Date?
    @Published private(set) var lastAction: String?
    @Published private(set) var problem: String?
    @Published private(set) var nextSessionRead: Date?

    private let defaults: UserDefaults
    private let environment: Environment
    private var outletID: String?
    private var sceneCheck: (wanted: [DirigeraSafetyScene], at: Date)?
    /// A switch-on on its way to the hub, not yet in `state`.
    private var switchingOn = false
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
        outletID = saved.outletID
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

    /// Before the hub is forgotten: what is running can no longer be read or switched, so it is closed here.
    /// The heater, if on, is switched off by the hub's scene B.
    func forgetHub() {
        endLocally(.disabled)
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

    private var isOpen: Bool { state.session != nil || state.manualSince != nil }

    private func step() async {
        let chosen = environment.outletID()
        if outletID != chosen, !isOpen {
            outletID = chosen
            forgetObservations()
        }
        let isActive = configuration.isEnabled && configuration.sensorID != nil && outletID != nil && outletID == chosen
        // The rule off and nothing running: the next activation starts from a fresh reading.
        if !isActive, !isOpen, state.expectedIsOn != nil { forgetObservations() }
        let wanted = isActive ? safetyScenes(for: outletID ?? "") : []
        // Nothing to switch and nothing left on the hub: the hub is not asked anything.
        guard isActive || isOpen || sceneCheck?.wanted != wanted else { return }
        guard let hub = environment.hub() else {
            if isActive || isOpen {
                problem = "DIRIGERA non disponibile: Termometri non può comandare il termoventilatore. Controlla l’abbinamento."
            }
            return
        }
        problem = nil
        var outlet: HeaterOutletReading?
        if let outletID {
            outlet = await read(outletID, hub: hub)
        } else {
            outletIsOn = nil
        }
        if let outletID, isActive || isOpen {
            await decideAndSwitch(hub: hub, outletID: outletID, outlet: outlet, isActive: isActive, wanted: wanted)
        }
        // Scenes leave the hub only once the heater is known to be off: an on-period keeps the scenes it started with.
        let mayBeOn = isOpen || (outletID != nil && outletIsOn != false)
        await keepScenes(hub: hub, wanted: wanted, deleting: !mayBeOn)
    }

    private func read(_ outletID: String, hub: any DirigeraHubAPI) async -> HeaterOutletReading? {
        do {
            let device = try await hub.device(id: outletID)
            outletReadAt = environment.now()
            guard device.isReachable, let isOn = device.isOn else {
                outletIsOn = nil
                problem = "La presa del termoventilatore non risponde al DIRIGERA: la regola non può comandarla. Controlla che sia collegata alla corrente."
                return nil
            }
            outletIsOn = isOn
            return HeaterOutletReading(isOn: isOn, at: environment.now())
        } catch {
            outletIsOn = nil
            if error as? DirigeraError == .deviceNotFound { endLocally(.outletRemoved) }
            report(error)
            return nil
        }
    }

    private func decideAndSwitch(hub: any DirigeraHubAPI, outletID: String, outlet: HeaterOutletReading?, isActive: Bool,
                                 wanted: [DirigeraSafetyScene]) async {
        let before = state
        var next = state
        let now = environment.now()
        let reading = configuration.sensorID.flatMap(environment.reading)
        let inputs = HeaterInputs(now: now, temperature: reading?.temperature, temperatureAt: reading?.timestamp,
                                  isPresent: environment.isPresent(), outlet: outlet)
        // The rule counts as off also when its outlet is no longer the chosen one.
        var rule = configuration
        rule.isEnabled = isActive
        let decision = HeaterPolicy.decide(rule, &next, inputs, calendar: environment.calendar)

        switch decision.command {
        case .turnOn?:
            // Never on unless both scenes are on the hub now: they switch the heater off even when the Mac cannot.
            do {
                let missing = DirigeraSafetyScene.changes(current: try await hub.scenes(), wanted: wanted).create
                guard missing.isEmpty, !wanted.isEmpty else {
                    sceneCheck = nil
                    return
                }
            } catch {
                report(error)
                return
            }
            // The meter's counter before the heater draws anything.
            let energy = await meterEnergy(hub: hub)
            guard state == before else { return }
            switchingOn = true
            do {
                try await hub.setOutlet(id: outletID, isOn: true)
            } catch {
                switchingOn = false
                report(error)
                return
            }
            switchingOn = false
            // A stop that arrived while the command was on its way has already switched the heater off.
            guard state == before, let session = next.session, let sensorID = configuration.sensorID else { return }
            commit(next)
            outletIsOn = true
            let conditions = HeaterSessionRecord.Conditions(energy: energy, indoor: reading?.temperature,
                                                            outdoor: environment.outdoorTemperature())
            record {
                try $0.openHeaterSession(outletID: outletID, sensorID: sensorID, origin: .automatic, at: session.startedAt,
                                         conditions: conditions)
            }
            lastAction = "Acceso alle \(clock(now)): \(Self.celsius(reading?.temperature)), sotto \(Self.celsius(configuration.onBelow))."
        case .turnOff(let reason)?:
            do {
                try await hub.setOutlet(id: outletID, isOn: false)
            } catch {
                if error as? DirigeraError == .deviceNotFound { endLocally(.outletRemoved) }
                report(error)
                return
            }
            guard state == before else { return }
            commit(next)
            outletIsOn = false
            lastAction = "Spento alle \(clock(now)): \(Self.describe(reason))."
            await close(startedAt: before.session?.startedAt, outletID: outletID, at: now, reason: reason, hub: hub)
        case nil:
            commit(next)
            let at = outlet?.at ?? now
            let pause = next.pausedUntil.map { ": regola in pausa fino alle \(clock($0))" } ?? ""
            if let reason = decision.endedSession {
                lastAction = reason == .manual ? "Spento a mano alle \(clock(at))\(pause)."
                    : "Spento alle \(clock(at)): \(Self.describe(reason))."
                await close(startedAt: before.session?.startedAt ?? before.manualSince, outletID: outletID, at: at,
                            reason: reason, hub: hub)
            }
            if decision.manualChange, let since = next.manualSince {
                lastAction = "Acceso a mano alle \(clock(since))\(pause)."
                if let sensorID = configuration.sensorID {
                    let conditions = await measure(hub: hub)
                    record {
                        try $0.openHeaterSession(outletID: outletID, sensorID: sensorID, origin: .manual, at: since,
                                                 conditions: conditions)
                    }
                }
            }
        }
    }

    /// Makes the hub hold the wanted safety scenes, creating before deleting. Deleting waits until the heater is known
    /// to be off, and until then the check stays due. The hub's list shows a change only a moment later, so a check
    /// never follows its own changes: the next one comes a minute later at the earliest.
    private func keepScenes(hub: any DirigeraHubAPI, wanted: [DirigeraSafetyScene], deleting: Bool) async {
        let now = environment.now()
        if let check = sceneCheck, check.wanted == wanted, now.timeIntervalSince(check.at) < Self.sceneCheckInterval { return }
        do {
            let changes = DirigeraSafetyScene.changes(current: try await hub.scenes(), wanted: wanted)
            for scene in changes.create { try await hub.createScene(scene) }
            if deleting {
                for id in changes.delete { try await hub.deleteScene(id: id) }
            }
            sceneCheck = deleting || changes.delete.isEmpty ? (wanted, now) : nil
        } catch {
            sceneCheck = nil
            report(error)
            problem = "Le scene di sicurezza non sono pronte sul DIRIGERA: \(problem ?? "")"
        }
    }

    private func safetyScenes(for outletID: String) -> [DirigeraSafetyScene] {
        [.maxDuration(outletID: outletID, seconds: configuration.maxOnDuration + HeaterRuleConfiguration.sceneExtra),
         .dailyOff(outletID: outletID, minute: configuration.window.endMinute)]
    }

    // MARK: Sleep, shutdown, quit

    /// Switches off an automatic session, or a switch-on still on its way, before the Mac sleeps or the app quits,
    /// waiting at most `limit` for the hub. Without an answer in time the hub may still switch it off: the next reading
    /// that finds the outlet off closes the session with `reason`; otherwise scene B switches the heater off.
    func switchOffBeforeStopping(_ reason: HeaterOffReason, limit: TimeInterval = 2) {
        guard state.session != nil || switchingOn, let hub = environment.hub(), let outletID else { return }
        let outcome = SwitchOutcome()
        Task.detached {
            do {
                try await hub.setOutlet(id: outletID, isOn: false)
                outcome.finish(true)
            } catch {
                outcome.finish(false)
            }
        }
        let succeeded = outcome.wait(limit)
        let now = environment.now()
        var next = state
        next.lastCommandAt = now
        guard let session = state.session else {
            // The switch-on never reached the rule's state, which still has the heater off; the changed state also
            // keeps the switch-on from being recorded when its answer comes.
            if succeeded { next.lastSwitchAt = now }
            commit(next)
            return
        }
        guard succeeded else {
            next.pendingOff = reason
            commit(next)
            return
        }
        next.session = nil
        next.expectedIsOn = false
        next.lastSwitchAt = now
        next.mismatchAt = nil
        next.pendingOff = nil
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

    /// Closes what is running without a command, when the outlet can no longer be reached through this hub.
    private func endLocally(_ reason: HeaterOffReason) {
        guard let start = state.session?.startedAt ?? state.manualSince else { return }
        let now = environment.now()
        var next = state
        next.session = nil
        next.manualSince = nil
        next.expectedIsOn = nil
        next.mismatchAt = nil
        next.pendingOff = nil
        commit(next)
        let reading = configuration.sensorID.flatMap(environment.reading)
        let conditions = HeaterSessionRecord.Conditions(energy: nil, indoor: reading?.temperature,
                                                        outdoor: environment.outdoorTemperature())
        if let outletID {
            record {
                try $0.closeHeaterSession(outletID: outletID, startedAt: start, at: now, reason: reason, conditions: conditions)
            }
        }
        lastAction = "Accensione chiusa alle \(clock(now)) senza comandare la presa: \(Self.describe(reason))."
    }

    private func forgetObservations() {
        var next = state
        next.expectedIsOn = nil
        next.mismatchAt = nil
        next.pendingOff = nil
        commit(next)
        outletIsOn = nil
    }

    private func close(startedAt: Date?, outletID: String, at date: Date, reason: HeaterOffReason,
                       hub: any DirigeraHubAPI) async {
        guard let startedAt else { return }
        let conditions = await measure(hub: hub)
        record {
            try $0.closeHeaterSession(outletID: outletID, startedAt: startedAt, at: date, reason: reason,
                                      conditions: conditions)
        }
    }

    private func measure(hub: any DirigeraHubAPI) async -> HeaterSessionRecord.Conditions {
        let energy = await meterEnergy(hub: hub)
        let reading = configuration.sensorID.flatMap(environment.reading)
        return HeaterSessionRecord.Conditions(energy: energy, indoor: reading?.temperature,
                                              outdoor: environment.outdoorTemperature())
    }

    private func meterEnergy(hub: any DirigeraHubAPI) async -> Double? {
        guard let meterID = environment.meterID() else { return nil }
        return try? await hub.device(id: meterID).totalEnergy
    }

    private func record(_ write: (HistoryStore) throws -> Void) {
        guard let store = environment.store() else { return }
        do {
            try write(store)
        } catch {
            problem = "Impossibile salvare l’accensione del termoventilatore nello storico."
        }
    }

    private func commit(_ next: HeaterRuleState) {
        state = next
        if let data = try? JSONEncoder().encode(Saved(state: state, outletID: outletID)) {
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
        case .disabled: return "regola disattivata"
        case .failsafe: return "scena di sicurezza del DIRIGERA"
        case .manual: return "a mano"
        case .outletRemoved: return "la presa non è più sul DIRIGERA"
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
