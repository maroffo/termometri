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

        init(isPresent: Bool, since: Date?, lastNear: Date?) {
            self.isPresent = isPresent
            self.since = since
            self.lastNear = lastNear
        }

        init(_ state: PresenceState, lastNear: Date?) {
            self.init(isPresent: state.isPresent, since: state.since, lastNear: lastNear)
        }
    }

    /// What the Mac's light sensor answered.
    enum SensorAnswer: Equatable {
        case lux(Double)
        case lidClosed
        case unavailable
    }

    /// Why the light is or is not being recorded, for the status line of its chart.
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

    /// The log looks every minute, and at every change of the presence check.
    static let lookInterval: TimeInterval = 60
    /// Longer than this between two looks, five missed minutes, the Mac slept or the app stalled: whoever was near before
    /// may have left.
    static let longestGap: TimeInterval = 5 * lookInterval

    @Published private(set) var lightStatus: LightStatus = .waiting
    /// Grows at every write, so a chart showing stays or light reloads.
    @Published private(set) var revision = 0

    private let environment: Environment
    private let logger = Logger(subsystem: "local.max.Termometri", category: "RoomLog")
    private var isRunning = false
    private(set) var timer: Timer?
    private var observers: [NSObjectProtocol] = []
    /// The stay written as open in the history: its start, the presence check's start it belongs to (they differ after a
    /// gap) and the last sighting written for it.
    private var openStay: (start: Date, since: Date, lastSeen: Date)?
    private var lastLook: Date?
    /// The last gap between two looks, or since the last sighting of a stay the history no longer had open: a stay the
    /// presence check carried across it starts again at its end.
    private var gap: (from: Date, to: Date)?
    /// The last sighting of the stay a gap ended: a new one needs a sighting more than a minute after it.
    private var carriedEnd: Date?
    /// When the Mac last said it was going to sleep or shutting down: the presence check may still hear a device for a
    /// moment after it, before the gap.
    private var lastNotice: Date?
    private var lightQuarter: Date?
    private var isReadingLight = false
    /// Whether the stays a crash left open are ended: until then no stay opens, so none of this log's is ended with them.
    private var leftoversClosed = false

    init(environment: Environment) {
        self.environment = environment
    }

    /// Ends the stays a crash left open, then looks every minute. The stay in progress ends when the app quits; a sleep,
    /// logout or shutdown notice, which can still be cancelled, only writes its last sighting.
    func start() {
        guard !isRunning else { return }
        isRunning = true
        closeLeftovers()
        let timer = Timer(timeInterval: Self.lookInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        let workspace = NSWorkspace.shared.notificationCenter
        observers = [
            workspace.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.saveLastSighting() }
            },
            workspace.addObserver(forName: NSWorkspace.willPowerOffNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.saveLastSighting() }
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
        let now = environment.now()
        let previousLook = lastLook
        if let lastLook, now.timeIntervalSince(lastLook) > Self.longestGap { gap = (lastLook, now) }
        lastLook = now
        let presence = environment.presence()
        guard let store = environment.store(), closeLeftovers() else { return }
        do {
            if let stay = openStay {
                let same = presence.isPresent && presence.since == stay.since
                // Carried only if it began before the gap and nothing after the gap was written for it yet.
                let carried = same && (gap.map { stay.since <= $0.from && $0.to > stay.lastSeen } ?? false)
                if carried || !same {
                    // Absent: the stay ended at the last sighting. Carried across a gap or already in a later stay: at the
                    // last one written. Never before it, even if the clock went back.
                    let end = presence.isPresent ? stay.lastSeen : max(presence.lastNear ?? stay.lastSeen, stay.lastSeen)
                    if try !store.closePresence(startedAt: stay.start, at: end) { reportDrift() }
                    openStay = nil
                    if carried { carriedEnd = stay.lastSeen }
                    revision += 1
                }
            }
            if presence.isPresent, openStay == nil, let since = presence.since,
               let start = stayStart(since, presence, previousLook) {
                if try !store.openPresence(at: start) { reportDrift() }
                openStay = (start, since, start)
                carriedEnd = nil
                revision += 1
            }
            if presence.isPresent, let stay = openStay, let lastNear = presence.lastNear, lastNear > stay.lastSeen {
                if try store.touchPresence(startedAt: stay.start, lastSeen: lastNear) {
                    openStay = (stay.start, stay.since, lastNear)
                } else {
                    // The history no longer has it open: let it go as a gap would, so a later sighting starts a new one.
                    reportDrift()
                    openStay = nil
                    gap = (stay.lastSeen, now)
                }
            }
        } catch {
            logger.error("Registrazione della presenza non riuscita: \(String(describing: error), privacy: .public)")
        }
    }

    /// Ends the stays a crash left open; one that failed is tried again at the next look.
    @discardableResult
    private func closeLeftovers() -> Bool {
        guard !leftoversClosed, let store = environment.store() else { return leftoversClosed }
        do {
            try store.closeOpenPresence()
            leftoversClosed = true
        } catch {
            logger.error("Chiusura delle permanenze rimaste aperte non riuscita: \(String(describing: error), privacy: .public)")
        }
        return leftoversClosed
    }

    /// Where a stay the presence check reports begins. One that began inside the gap was seen by the check, awake. One
    /// carried across the gap begins again only once a device is heard after the wake, from the look before. Waiting a
    /// minute past the latest of the gap's start, the sleep notice and the ended stay's last sighting leaves out what the
    /// check heard just before sleeping.
    private func stayStart(_ since: Date, _ presence: Presence, _ previousLook: Date?) -> Date? {
        guard let gap, since <= gap.from else { return since }
        let quietUntil = max(gap.from, lastNotice ?? gap.from, carriedEnd ?? gap.from) + Self.lookInterval
        guard let lastNear = presence.lastNear, lastNear > quietUntil else { return nil }
        return max(gap.to, previousLook ?? gap.to)
    }

    /// A write that changed nothing: the history no longer has the stay this log follows, as when another copy of the app
    /// closed it.
    private func reportDrift() {
        logger.fault("Una scrittura della presenza non ha cambiato nulla: lo storico non ha la permanenza che il registro segue")
    }

    /// The Mac is going to sleep, or a logout or shutdown was asked for and may still be cancelled: the stay stays open with
    /// its last sighting. The quit that follows a shutdown ends it; if the app is killed instead, the next launch ends it at
    /// that sighting.
    func saveLastSighting() {
        lastNotice = environment.now()
        guard let stay = openStay, let lastNear = environment.presence().lastNear, lastNear > stay.lastSeen else { return }
        do {
            if try environment.store()?.touchPresence(startedAt: stay.start, lastSeen: lastNear) == false { reportDrift() }
            openStay = (stay.start, stay.since, lastNear)
        } catch {
            logger.error("Registrazione della presenza non riuscita: \(String(describing: error), privacy: .public)")
        }
    }

    /// The stay in progress ends at the last sighting: the app is quitting.
    func stop() {
        guard let stay = openStay else { return }
        let end = max(environment.presence().lastNear ?? stay.lastSeen, stay.lastSeen)
        do {
            if try environment.store()?.closePresence(startedAt: stay.start, at: end) == false { reportDrift() }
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
        // Without a place the quarter is not used up: a place set a minute later reads at once.
        guard let location = environment.location() else {
            lightStatus = .noLocation
            return
        }
        lightQuarter = quarter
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
