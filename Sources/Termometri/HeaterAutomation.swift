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
        /// The outlet `state` describes. It moves to the chosen outlet only once the old one is seen off, so a
        /// change of outlet never leaves a running heater without the rule or without its scenes.
        var outletID: String?
        /// Every outlet the rule has followed: Termometri deletes safety scenes only for these.
        var outlets: Set<String> = []
        /// The session closed last, while its end counter settles; kept across a quit, which takes no reading.
        var meterFollowUp: HeaterMeterFollowUp?

        init(state: HeaterRuleState = HeaterRuleState(), outletID: String? = nil, outlets: Set<String> = [],
             meterFollowUp: HeaterMeterFollowUp? = nil) {
            self.state = state
            self.outletID = outletID
            self.outlets = outlets
            self.meterFollowUp = meterFollowUp
        }

        /// State saved by an earlier version lacks the newer keys: they take their defaults.
        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            state = try container.decodeIfPresent(HeaterRuleState.self, forKey: .state) ?? HeaterRuleState()
            outletID = try container.decodeIfPresent(String.self, forKey: .outletID)
            outlets = try container.decodeIfPresent(Set<String>.self, forKey: .outlets) ?? []
            // A follow-up that cannot be read is dropped alone: losing it costs one end counter, not the rule's state.
            meterFollowUp = (try? container.decodeIfPresent(HeaterMeterFollowUp.self, forKey: .meterFollowUp)) ?? nil
        }
    }

    static let configurationKey = "heaterRule.v1"
    static let stateKey = "heaterRuleState.v1"
    /// The scenes are checked again after this long, and at once when what they should be changes.
    static let sceneCheckInterval: TimeInterval = 10 * 60
    /// The hub's scene list shows a change only a moment later: a list is trusted only this long after Termometri's
    /// last change to the scenes.
    static let sceneSettle: TimeInterval = 30

    @Published private(set) var configuration: HeaterRuleConfiguration
    @Published private(set) var state: HeaterRuleState
    /// Grows after each session written to the history, so the charts reload once the row is there.
    @Published private(set) var sessionsRevision = 0
    /// The outlet as the rule last read it, and when; nil when the hub could not say.
    @Published private(set) var outletIsOn: Bool?
    @Published private(set) var outletReadAt: Date?
    @Published private(set) var lastAction: String?
    @Published private(set) var problem: String?
    @Published private(set) var nextSessionRead: Date?
    /// The outlet the rule follows: the chosen one, or the one chosen before until it is seen off or leaves the hub.
    @Published private(set) var outletID: String?

    private let defaults: UserDefaults
    private let environment: Environment
    private var outlets: Set<String>
    private var meterFollowUp: HeaterMeterFollowUp?
    /// Readings in a row that found the follow-up's meter missing from the hub.
    private var meterMissingReads = 0
    private var sceneCheck: (wanted: [DirigeraSafetyScene], at: Date)?
    private var lastSceneWrite: Date?
    /// Readings in a row that found the outlet missing from the hub.
    private var missingReads = 0
    /// A switch-on being prepared or on its way to the hub, not yet in `state`.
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
        // State saved before `outlets` was kept has only the followed outlet.
        outlets = saved.outlets.union(saved.outletID.map { [$0] } ?? [])
        meterFollowUp = saved.meterFollowUp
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

    /// The thermometer that leads the rule, nil with the rule off.
    var leadingSensorID: UUID? { configuration.isEnabled ? configuration.sensorID : nil }

    /// The settings menu: a thermometer moves the rule there and turns it on, none turns it off; the current choice again
    /// changes nothing.
    func setLeadingSensor(_ sensorID: UUID?) {
        guard sensorID != leadingSensorID else { return }
        if let sensorID {
            setRule(on: sensorID, true)
        } else if let leading = leadingSensorID {
            setRule(on: leading, false)
        }
    }

    /// The thermometers the settings menu offers: the indoor ones, and the leading one even if it was set as outdoor since.
    /// With no outlet only the leading one, so the menu can turn the rule off but not move it.
    func menuChoices(among sensors: [SensorSnapshot], hasOutlet: Bool) -> [SensorSnapshot] {
        sensors.filter { $0.id == leadingSensorID || (hasOutlet && $0.placement != .outdoor) }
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

    /// After the hub is forgotten: what is running can no longer be read or switched, so it is closed here, and a
    /// switch-on on its way stops or is undone. The heater, if on, is switched off by the hub's scene B.
    func forgetHub() {
        endLocally(.hubForgotten)
        // Without a hub nothing would see the heater switched on by hand: a counter still settling is given up.
        if let followUp = meterFollowUp { endFollowUp(followUp) }
        problem = nil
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

    /// Something the rule must follow on the outlet, even with the rule off: an on-period, or a switch-off still to confirm.
    private var isOpen: Bool { state.session != nil || state.manualSince != nil || state.pendingOff != nil }

    private func step() async {
        let chosen = environment.outletID()
        // Nothing followed yet, or state saved by a version that did not keep the outlet: take the chosen one.
        if outletID == nil, let chosen {
            follow(chosen)
        }
        var isActive: Bool {
            configuration.isEnabled && configuration.sensorID != nil && outletID != nil && outletID == chosen
        }
        let isMoving = outletID != chosen
        // The rule off for this outlet, also while moving to another one, and nothing running: the next activation
        // starts from a fresh reading.
        if !isActive, !isOpen, state.expectedIsOn != nil { forgetObservations() }
        let wanted = isActive ? safetyScenes(for: outletID ?? "") : []
        // Nothing to switch, no outlet to leave and nothing left on the hub: the hub is not asked anything. Without the
        // minute reads a switch-on by hand would go unseen, so a counter still settling is given up: the session keeps
        // the end it has.
        guard isActive || isOpen || isMoving || sceneCheck?.wanted != wanted else {
            if let followUp = meterFollowUp { endFollowUp(followUp) }
            return
        }
        guard let hub = environment.hub() else {
            if isActive || isOpen {
                problem = "DIRIGERA non disponibile: Termometri non può comandare il termoventilatore. Controlla l’abbinamento in Impostazioni › DIRIGERA."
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
        // While the reading is still the followed outlet's, before a move to another one, and before deciding: a
        // switch-on in this step would put the heater's draw on the counter.
        await settleMeter(hub: hub)
        // Another outlet chosen: the rule moves there once nothing runs on the old one and it is seen off, or gone.
        if outletID != chosen, !isOpen, outletIsOn == false || missingReads >= 2 {
            outletID = nil
            outlet = nil
            if let chosen {
                follow(chosen)
                outlet = await read(chosen, hub: hub)
            } else {
                forgetObservations()
            }
        }
        let wantedNow = isActive ? safetyScenes(for: outletID ?? "") : []
        if let outletID, isActive || isOpen {
            await decideAndSwitch(hub: hub, outletID: outletID, outlet: outlet, isActive: isActive, wanted: wantedNow)
        }
        // Scenes leave the hub only once the heater is known to be off: an on-period keeps the scenes it started with.
        let mayBeOn = isOpen || (outletID != nil && outletIsOn != false)
        await keepScenes(hub: hub, wanted: wantedNow, deleting: !mayBeOn)
    }

    private func follow(_ outlet: String) {
        outletID = outlet
        outlets.insert(outlet)
        missingReads = 0
        if !isOpen { forgetObservations() }
        save()
    }

    private func read(_ outletID: String, hub: any DirigeraHubAPI) async -> HeaterOutletReading? {
        let isLeaving = outletID != environment.outletID()
        do {
            let device = try await hub.device(id: outletID)
            outletReadAt = environment.now()
            missingReads = 0
            guard device.isReachable, let isOn = device.isOn else {
                outletIsOn = nil
                problem = isLeaving
                    ? "La presa scelta prima non risponde al DIRIGERA: la regola la lascia quando la vede spenta, o quando la togli dal DIRIGERA nell’app IKEA."
                    : "La presa del termoventilatore non risponde al DIRIGERA: la regola non può comandarla. Controlla che sia collegata alla corrente."
                return nil
            }
            outletIsOn = isOn
            return HeaterOutletReading(isOn: isOn, at: environment.now())
        } catch {
            outletIsOn = nil
            let isMissing = error as? DirigeraError == .deviceNotFound
            if isMissing { noteMissing() } else { missingReads = 0 }
            report(error)
            if isMissing, isLeaving {
                problem = "La presa scelta prima non risulta più sul DIRIGERA: la regola la lascia se lo conferma anche la lettura successiva."
            }
            return nil
        }
    }

    /// The hub says the outlet is not there. Two readings in a row, with nothing else in between, and what runs on it
    /// is closed: the hub can neither switch it nor run its scenes any more.
    private func noteMissing() {
        missingReads += 1
        if missingReads >= 2 { endLocally(.outletRemoved) }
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
            // The reading behind it found the outlet off as expected: that holds even if this switch-on stops here.
            var settled = before
            HeaterPolicy.agree(&settled)
            if settled != state { commit(settled) }
            // From here a stop switches the heater off and changes the state, so this switch-on stops or is undone.
            switchingOn = true
            defer { switchingOn = false }
            // Never on unless both scenes are on the hub now, in a list it can be trusted for: they switch the heater
            // off even when the Mac cannot.
            guard now.timeIntervalSince(lastSceneWrite ?? .distantPast) >= Self.sceneSettle else { return }
            do {
                let listed = try await hub.scenes()
                guard !wanted.isEmpty, DirigeraSafetyScene.changes(current: listed, wanted: wanted, outlets: outlets).create.isEmpty else {
                    sceneCheck = nil
                    return
                }
            } catch {
                report(error)
                return
            }
            // The meter's counter before the heater draws anything.
            let energy = await meterEnergy(hub: hub, outletID: outletID)
            guard state == settled else { return }
            do {
                try await hub.setOutlet(id: outletID, isOn: true)
            } catch {
                report(error)
                return
            }
            guard state == settled, let session = next.session, let sensorID = configuration.sensorID else {
                // A stop came while the command was on its way, and its switch-off may have reached the hub first.
                try? await hub.setOutlet(id: outletID, isOn: false)
                return
            }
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
                    let conditions = await measure(hub: hub, outletID: outletID)
                    record {
                        try $0.openHeaterSession(outletID: outletID, sensorID: sensorID, origin: .manual, at: since,
                                                 conditions: conditions)
                    }
                }
            }
        }
    }

    /// Makes the hub hold the wanted safety scenes, creating before deleting. Deleting waits until the heater is known
    /// to be off, and until then the check stays due. A check never reads a list taken within `sceneSettle` of
    /// Termometri's last change: it waits for a later step.
    private func keepScenes(hub: any DirigeraHubAPI, wanted: [DirigeraSafetyScene], deleting: Bool) async {
        let now = environment.now()
        if let check = sceneCheck, check.wanted == wanted, now.timeIntervalSince(check.at) < Self.sceneCheckInterval { return }
        if let last = lastSceneWrite, now.timeIntervalSince(last) < Self.sceneSettle { return }
        do {
            let listed = try await hub.scenes()
            let changes = DirigeraSafetyScene.changes(current: listed, wanted: wanted, outlets: outlets)
            // A scene listed under the very name Termometri gives it, in a shape it does not recognize: created and
            // then changed in the IKEA app or by a hub update. Creating another would only add copies.
            let unseen = changes.create.filter { scene in listed.contains { $0.name == scene.name && $0.safety == nil } }
            for scene in changes.create where !unseen.contains(scene) {
                try await hub.createScene(scene)
                lastSceneWrite = now
            }
            if deleting {
                for id in changes.delete {
                    try await hub.deleteScene(id: id)
                    lastSceneWrite = now
                }
            }
            let done = (deleting || changes.delete.isEmpty) && unseen.isEmpty
            sceneCheck = done ? (wanted, now) : nil
            if !unseen.isEmpty {
                problem = "Sul DIRIGERA c’è una scena di sicurezza di Termometri in una forma che non riconosce, cambiata nell’app IKEA o da un aggiornamento dell’hub: il termoventilatore resta spento. Cancellala nell’app IKEA e Termometri la ricrea."
            }
        } catch {
            sceneCheck = nil
            report(error)
            problem = "Le scene di sicurezza non sono pronte sul DIRIGERA: \(problem ?? "")"
        }
    }

    private func safetyScenes(for outletID: String) -> [DirigeraSafetyScene] {
        [.maxDuration(outletID: outletID, seconds: configuration.safetyOffAfter),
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
            // The switch-on never reached the rule's state, which still has the heater off. The changed state keeps
            // it from going on; should it land anyway, the next reading that finds the heater on switches it off.
            next.pendingOff = reason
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
        // No meter reading here: there is no time to wait for the hub again. The steps after the wake or the restart
        // try to read it while the outlet stays off: see HeaterMeterFollowUp.
        let conditions = HeaterSessionRecord.Conditions(energy: nil, indoor: reading?.temperature,
                                                        outdoor: environment.outdoorTemperature())
        record {
            try $0.closeHeaterSession(outletID: outletID, startedAt: session.startedAt, at: now, reason: reason,
                                      conditions: conditions)
        }
        followMeter(outletID: outletID, startedAt: session.startedAt, closedAt: now)
        lastAction = "Spento alle \(clock(now)): \(Self.describe(reason))."
    }

    // MARK: Helpers

    /// Closes what is running without a command, when the outlet can no longer be reached through this hub, and
    /// forgets what was observed on it. The changed state also stops a switch-on on its way.
    private func endLocally(_ reason: HeaterOffReason) {
        let start = state.session?.startedAt ?? state.manualSince
        let now = environment.now()
        var next = state
        next.session = nil
        next.manualSince = nil
        next.expectedIsOn = nil
        next.mismatchAt = nil
        next.pendingOff = nil
        if next != state { commit(next) }
        guard let start else { return }
        let reading = configuration.sensorID.flatMap(environment.reading)
        let conditions = HeaterSessionRecord.Conditions(energy: nil, indoor: reading?.temperature,
                                                        outdoor: environment.outdoorTemperature())
        if let outletID {
            record {
                try $0.closeHeaterSession(outletID: outletID, startedAt: start, at: now, reason: reason, conditions: conditions)
            }
        }
        lastAction = reason == .outletRemoved
            ? "Accensione chiusa alle \(clock(now)): la presa non è più sul DIRIGERA, che non può più spegnerla. Se è accesa, spegnila a mano."
            : "Accensione chiusa alle \(clock(now)) senza comandare la presa: \(Self.describe(reason))."
    }

    /// The rule's own reading of `outlet`, while it reads it every minute and when it is newer than `date`.
    func reading(of outlet: String?, newerThan date: Date?) -> Date? {
        guard configuration.isEnabled || isOpen, outlet == outletID, let readAt = outletReadAt,
              readAt > (date ?? .distantPast) else { return nil }
        return readAt
    }

    /// Whether the rule still follows an outlet other than `outlet`: it leaves it once it is seen off or leaves the hub.
    func followsAnother(than outlet: String?) -> Bool {
        outletID != nil && outletID != outlet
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
        let conditions = await measure(hub: hub, outletID: outletID)
        record {
            try $0.closeHeaterSession(outletID: outletID, startedAt: startedAt, at: date, reason: reason,
                                      conditions: conditions)
        }
        followMeter(outletID: outletID, startedAt: startedAt, closedAt: date)
    }

    /// The end counter of a session just closed is read again while it settles, from the chosen outlet's meter: for a
    /// session on the outlet chosen before, none, as in `meterEnergy`.
    private func followMeter(outletID: String, startedAt: Date, closedAt: Date) {
        guard outletID == environment.outletID(), let meterID = environment.meterID() else { return }
        meterFollowUp = HeaterMeterFollowUp(outletID: outletID, meterID: meterID, startedAt: startedAt, closedAt: closedAt)
        meterMissingReads = 0
        save()
    }

    /// Reads the meter again for the session closed last and keeps a counter that grew as its end. Anything open on
    /// the outlet ends it: a session, a switch-on by hand, or a switch-on cut short by sleep or quit, which may have
    /// drawn for a moment.
    private func settleMeter(hub: any DirigeraHubAPI) async {
        guard let followUp = meterFollowUp else { return }
        switch followUp.step(at: environment.now(), outlet: outletID, outletIsOn: outletIsOn, isOpen: isOpen) {
        case .wait:
            return
        case .drop:
            endFollowUp(followUp)
        case .read(let last):
            let meter: DirigeraDevice
            do {
                meter = try await hub.device(id: followUp.meterID)
            } catch DirigeraError.deviceNotFound {
                // The meter left the hub, for example after pairing it again, once two readings in a row say so, as for
                // the outlet: no later step would find it.
                meterMissingReads += 1
                if meterMissingReads >= 2 { endFollowUp(followUp) }
                return
            } catch {
                // A hub that did not answer: a later step tries again.
                meterMissingReads = 0
                return
            }
            meterMissingReads = 0
            // A meter the hub cannot reach may report an old counter: a later step tries again.
            guard meter.isReachable, let energy = meter.totalEnergy, meterFollowUp == followUp,
                  let store = environment.store() else { return }
            do {
                if try store.settleHeaterSessionEnergy(outletID: followUp.outletID, startedAt: followUp.startedAt,
                                                       energy: energy) {
                    sessionsRevision += 1
                }
            } catch {
                problem = "Impossibile salvare l’accensione del termoventilatore nello storico."
                return
            }
            if last { endFollowUp(followUp) }
        }
    }

    private func endFollowUp(_ followUp: HeaterMeterFollowUp) {
        guard meterFollowUp == followUp else { return }
        meterFollowUp = nil
        save()
    }

    private func measure(hub: any DirigeraHubAPI, outletID: String) async -> HeaterSessionRecord.Conditions {
        let energy = await meterEnergy(hub: hub, outletID: outletID)
        let reading = configuration.sensorID.flatMap(environment.reading)
        return HeaterSessionRecord.Conditions(energy: energy, indoor: reading?.temperature,
                                              outdoor: environment.outdoorTemperature())
    }

    /// The meter belongs to the chosen outlet: for a session on the outlet chosen before, no counter rather than another
    /// outlet's, which would make up its consumption.
    private func meterEnergy(hub: any DirigeraHubAPI, outletID: String) async -> Double? {
        guard outletID == environment.outletID(), let meterID = environment.meterID() else { return nil }
        return try? await hub.device(id: meterID).totalEnergy
    }

    private func record(_ write: (HistoryStore) throws -> Void) {
        guard let store = environment.store() else { return }
        do {
            try write(store)
            sessionsRevision += 1
        } catch {
            problem = "Impossibile salvare l’accensione del termoventilatore nello storico."
        }
    }

    private func commit(_ next: HeaterRuleState) {
        state = next
        save()
    }

    private func save() {
        if let data = try? JSONEncoder().encode(Saved(state: state, outletID: outletID, outlets: outlets,
                                                     meterFollowUp: meterFollowUp)) {
            defaults.set(data, forKey: Self.stateKey)
        }
    }

    /// Shown in the panel too, so a refused token or another certificate also says where to pair again.
    private func report(_ error: Error) {
        let text = (error as? LocalizedError)?.errorDescription ?? DirigeraError.unreachable.errorDescription
        if let error = error as? DirigeraError, error == .unauthorized || error == .certificateMismatch {
            environment.hubFailed(error)
            problem = text.map { "\($0) Abbina di nuovo è in Impostazioni › DIRIGERA." }
        } else {
            problem = text
        }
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
        case .hubForgotten: return "DIRIGERA dimenticato"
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
