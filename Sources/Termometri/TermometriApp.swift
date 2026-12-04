import AppKit
import SwiftUI
import ThermometerCore

@main
struct TermometriApp: App {
    @StateObject private var monitor = ThermometerMonitor()
    @StateObject private var detailWindows = DetailWindows()
    @StateObject private var clock = MinuteClock()

    var body: some Scene {
        MenuBarExtra {
            ThermometersView(monitor: monitor) { id in
                detailWindows.show(sensorID: id, monitor: monitor)
            }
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
    let openSensor: (UUID) -> Void

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            ThermometersPanel(
                glances: monitor.sensors.map { sensor in
                    SensorGlance(
                        sensor: sensor,
                        today: try? monitor.dailyTemperatures(for: sensor.id, days: 1, now: context.date).first,
                        isReading: monitor.activeSensorID == sensor.id,
                        isPending: (monitor.isScanning || monitor.activeSensorID != nil)
                            && monitor.seenThisScan.contains(sensor.id),
                        error: monitor.errors[sensor.id],
                        now: context.date
                    )
                },
                isScanning: monitor.isScanning,
                isBusy: monitor.isScanning || monitor.activeSensorID != nil,
                status: statusMessage,
                storageError: monitor.storageError,
                canRefresh: monitor.canRefresh,
                refresh: monitor.refresh,
                open: openSensor
            )
        }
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
