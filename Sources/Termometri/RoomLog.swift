// ABOUTME: Writes to the history what the Mac knows about its room: the user's stays near it and the daytime light
// ABOUTME: Stays follow the heater's presence check; the light sensor is read once a quarter hour while the sun is up
import AppKit
import Foundation
import os
import ThermometerCore

@MainActor
final class RoomLog: ObservableObject {
    /// The presence check as the log needs it: the state, when it began and the last moment a device was near.
    struct Presence: Equatable {
        var isPresent: Bool
        var since: Date?
        var lastNear: Date?
    }

    /// What the Mac's light sensor answered.
    enum SensorAnswer: Equatable {
        case lux(Double)
        case lidClosed
        case unavailable
    }

    /// Why the light is or is not being recorded, for the line under its chart.
    enum LightStatus: Equatable {
        case waiting
        case recorded(Date)
        case night
        case noLocation
        case lidClosed
        case unavailable
        case storageFailed
    }

    struct Environment {
        var presence: () -> Presence
        var readLight: () async -> SensorAnswer
        /// The place saved for Apple Weather: it says when the sun is up.
        var location: () -> WeatherKitLocation?
        var store: () -> HistoryStore?
        var now: () -> Date
    }

    @Published private(set) var lightStatus: LightStatus = .waiting
    /// Grows at every write, so a chart showing stays or light reloads.
    @Published private(set) var revision = 0

    private let environment: Environment
    private let logger = Logger(subsystem: "local.max.Termometri", category: "RoomLog")
    private var isRunning = false
    private var timer: Timer?
    private var observers: [NSObjectProtocol] = []
    /// The stay written as open in the history, and the last sighting written for it.
    private var openStay: (start: Date, lastSeen: Date)?
    private var lightQuarter: Date?
    private var isReadingLight = false

    init(environment: Environment) {
        self.environment = environment
    }

    /// Ends the stays a crash left open, then looks every minute; the stay in progress ends when the app quits.
    func start() {
        guard !isRunning else { return }
        isRunning = true
        do {
            try environment.store()?.closeOpenPresence()
        } catch {
            logger.error("Chiusura delle permanenze rimaste aperte non riuscita: \(String(describing: error), privacy: .public)")
        }
        let timer = Timer(timeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        observers = [
            NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willPowerOffNotification, object: nil,
                                                              queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.stop() }
            },
            NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil,
                                                   queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.stop() }
            }
        ]
    }

    /// The presence check changed: an arrival opens a stay, an absence closes it.
    func presenceChanged() {
        syncPresence()
    }

    func tick() async {
        syncPresence()
        await readLightIfDue()
    }

    /// Brings the history in line with the presence check. Whatever fails is tried again at the next look.
    func syncPresence() {
        let presence = environment.presence()
        guard let store = environment.store() else { return }
        do {
            if let stay = openStay, !(presence.isPresent && presence.since == stay.start) {
                // Absent: the stay ended at the last sighting. Already in a later stay: at the last one written.
                let end = presence.isPresent ? stay.lastSeen : max(presence.lastNear ?? stay.lastSeen, stay.lastSeen)
                try store.closePresence(startedAt: stay.start, at: end)
                openStay = nil
                revision += 1
            }
            if presence.isPresent, openStay == nil, let since = presence.since {
                try store.openPresence(at: since)
                openStay = (since, since)
                revision += 1
            }
            if presence.isPresent, let stay = openStay, let lastNear = presence.lastNear, lastNear > stay.lastSeen {
                try store.touchPresence(startedAt: stay.start, lastSeen: lastNear)
                openStay = (stay.start, lastNear)
            }
        } catch {
            logger.error("Registrazione della presenza non riuscita: \(String(describing: error), privacy: .public)")
        }
    }

    /// The stay in progress ends at the last sighting: the app is quitting or the Mac shutting down.
    func stop() {
        guard let stay = openStay else { return }
        let end = max(environment.presence().lastNear ?? stay.lastSeen, stay.lastSeen)
        do {
            try environment.store()?.closePresence(startedAt: stay.start, at: end)
            openStay = nil
        } catch {
            logger.error("Chiusura della permanenza non riuscita: \(String(describing: error), privacy: .public)")
        }
    }

    /// Once per quarter hour, between sunrise and sunset at the saved place. A failed read waits for the next quarter.
    func readLightIfDue() async {
        let now = environment.now()
        let quarter = Date(timeIntervalSince1970: (now.timeIntervalSince1970 / 900).rounded(.down) * 900)
        guard quarter != lightQuarter, !isReadingLight else { return }
        lightQuarter = quarter
        guard let location = environment.location() else {
            lightStatus = .noLocation
            return
        }
        guard SunPosition.isUp(at: now, latitude: location.latitude, longitude: location.longitude) else {
            lightStatus = .night
            return
        }
        guard let store = environment.store() else {
            lightStatus = .storageFailed
            return
        }
        isReadingLight = true
        defer { isReadingLight = false }
        switch await environment.readLight() {
        case .lux(let lux):
            do {
                try store.recordLight(lux, at: now)
                lightStatus = .recorded(now)
                revision += 1
            } catch {
                lightStatus = .storageFailed
                logger.error("Salvataggio della luce non riuscito: \(String(describing: error), privacy: .public)")
            }
        case .lidClosed:
            lightStatus = .lidClosed
        case .unavailable:
            lightStatus = .unavailable
        }
    }
}
