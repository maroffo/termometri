import AppKit
import SwiftUI
import ThermometerCore

@main
struct TermometriApp: App {
    @StateObject private var monitor = ThermometerMonitor()
    @StateObject private var detailWindows = DetailWindows()

    var body: some Scene {
        MenuBarExtra {
            ThermometersView(monitor: monitor) { id in
                detailWindows.show(sensorID: id, monitor: monitor)
            }
        } label: {
            MenuBarLabel(sensors: monitor.sensors, errors: monitor.errors, now: Date())
        }
        .menuBarExtraStyle(.window)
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
            return "Prossima lettura alle \(next.formatted(date: .omitted, time: .shortened))"
        }
        return monitor.bluetoothState.message
    }
}
