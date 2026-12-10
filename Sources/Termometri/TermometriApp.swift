// ABOUTME: Menu bar app entry: the panel, the thermometer detail windows and the single Settings window
// ABOUTME: Also the panel's heater line and status text, and a minute clock that keeps the menu bar label current
import AppKit
import SwiftUI
import ThermometerCore

@main
struct TermometriApp: App {
    @StateObject private var monitor = ThermometerMonitor()
    @StateObject private var detailWindows = DetailWindows()
    @StateObject private var settingsWindow = SettingsWindow()
    @StateObject private var clock = MinuteClock()

    var body: some Scene {
        MenuBarExtra {
            ThermometersView(monitor: monitor, heater: monitor.heater, openSensor: { id in
                detailWindows.show(sensorID: id, monitor: monitor) { section in
                    settingsWindow.show(section, monitor: monitor)
                }
            }, openSettings: {
                settingsWindow.show(monitor: monitor)
            })
        } label: {
            MenuBarLabel(sensors: monitor.sensors, errors: monitor.errors, now: clock.now)
        }
        .menuBarExtraStyle(.window)
    }
}

/// Ticks every minute and on wake, so the menu bar label notices readings that grow old with no new events.
@MainActor
final class MinuteClock: ObservableObject {
    @Published private(set) var now = Date()
    private var timer: Timer?
    private var wakeObserver: NSObjectProtocol?

    init() {
        let timer = Timer(timeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.now = Date() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.now = Date() }
        }
    }
}

struct ThermometersView: View {
    @ObservedObject var monitor: ThermometerMonitor
    @ObservedObject var heater: HeaterAutomation
    let openSensor: (UUID) -> Void
    let openSettings: () -> Void

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            ThermometersPanel(
                glances: monitor.sensors.map { sensor in
                    SensorGlance(
                        sensor: sensor,
                        today: try? monitor.dailyTemperatures(for: sensor.id, days: 1, now: context.date).first,
                        isReading: monitor.activeSensorID == sensor.id,
                        isPending: monitor.isAwaitingReading(sensor.id),
                        error: monitor.errors[sensor.id],
                        now: context.date
                    )
                },
                isScanning: monitor.isScanning,
                isBusy: monitor.isScanning || monitor.activeSensorID != nil,
                status: statusMessage,
                storageError: monitor.storageError,
                heater: heaterLine,
                canRefresh: monitor.canRefresh,
                refresh: monitor.refresh,
                open: openSensor,
                openSettings: openSettings
            )
        }
    }

    /// Only when there is something to know: the rule keeps the heater on, or cannot do its job.
    private var heaterLine: (text: String, isProblem: Bool)? {
        var running: String?
        if let session = heater.state.session {
            running = "Termoventilatore acceso dalle \(session.startedAt.formatted(date: .omitted, time: .shortened))"
        } else if let since = heater.state.manualSince {
            running = "Termoventilatore acceso a mano dalle \(since.formatted(date: .omitted, time: .shortened))"
        }
        if let running {
            return heater.problem.map { ("\(running). \($0)", true) } ?? (running, false)
        }
        if heater.configuration.isEnabled, let problem = heater.problem { return (problem, true) }
        return nil
    }

    private var statusMessage: String {
        if monitor.isScanning {
            return "Ricerca di 60 secondi · \(monitor.seenThisScan.count) trovati"
        }
        if monitor.activeSensorID != nil { return "Lettura in corso…" }
        if monitor.bluetoothState == .ready, let next = monitor.nextRefreshAt {
            return "Prossimo controllo alle \(next.formatted(date: .omitted, time: .shortened))"
        }
        return monitor.bluetoothState.message
    }
}
