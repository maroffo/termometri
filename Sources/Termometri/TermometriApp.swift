import AppKit
import SwiftUI
import ThermometerCore

@main
struct TermometriApp: App {
    @StateObject private var monitor = ThermometerMonitor()
    @StateObject private var detailWindows = DetailWindows()

    var body: some Scene {
        MenuBarExtra("Termometri", systemImage: "thermometer.medium") {
            ThermometersView(monitor: monitor) { id in
                detailWindows.show(sensorID: id, monitor: monitor)
            }
        }
        .menuBarExtraStyle(.window)
    }
}

struct ThermometersView: View {
    @ObservedObject var monitor: ThermometerMonitor
    let openSensor: (UUID) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Termometri").font(.title3.bold())
                Spacer()
                if monitor.isScanning || monitor.activeSensorID != nil {
                    ProgressView().controlSize(.small)
                        .accessibilityLabel("Aggiornamento dei termometri")
                }
            }
            Text(statusMessage)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let storageError = monitor.storageError {
                Text(storageError).font(.caption).foregroundStyle(.orange)
            }

            if monitor.sensors.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "thermometer.medium")
                        .font(.system(size: 30)).foregroundStyle(.secondary)
                    Text(monitor.isScanning ? "Cerco i termometri nelle vicinanze" : "Nessun termometro trovato")
                        .font(.callout.weight(.medium))
                    Text("La ricerca dura 60 secondi. Tieni i sensori vicino al Mac e chiudi l’app Xiaomi.")
                        .font(.caption).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 22)
            } else {
                ScrollView {
                    VStack(spacing: 10) {
                        ForEach(monitor.sensors) { sensor in
                            Button { openSensor(sensor.id) } label: {
                                SensorCard(
                                    sensor: sensor,
                                    isReading: monitor.activeSensorID == sensor.id,
                                    error: monitor.errors[sensor.id],
                                    today: { date in
                                        try? monitor.dailyTemperatures(for: sensor.id, days: 1, now: date).first
                                    }
                                )
                            }
                            .buttonStyle(.plain)
                            .help("Apri nome, grafici e batteria")
                        }
                    }
                }
                .frame(height: min(CGFloat(monitor.sensors.count) * 148 - 10, 460))
            }

            Divider()
            HStack {
                Button(action: monitor.refresh) {
                    Label("Aggiorna", systemImage: "arrow.clockwise")
                }
                .disabled(!monitor.canRefresh)
                Spacer()
                Button("Esci") { NSApplication.shared.terminate(nil) }
                    .keyboardShortcut("q")
            }
            .controlSize(.small)
        }
        .padding(18)
        .frame(width: 360)
    }

    private var statusMessage: String {
        if monitor.isScanning {
            return "Ricerca di 60 secondi · \(monitor.seenThisScan.count) trovati"
        }
        if monitor.activeSensorID != nil { return "Lettura delle misure in corso…" }
        if monitor.bluetoothState == .ready, let next = monitor.nextRefreshAt {
            return "Ogni 15 minuti · prossimo alle \(next.formatted(date: .omitted, time: .shortened))"
        }
        return monitor.bluetoothState.message
    }
}

private struct SensorCard: View {
    let sensor: SensorSnapshot
    let isReading: Bool
    let error: String?
    let today: (Date) -> DailyTemperature?

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    if sensor.placement == .outdoor {
                        Image(systemName: "sun.max").font(.caption).foregroundStyle(.secondary)
                    }
                    Text(sensor.displayName).font(.callout.weight(.semibold)).lineLimit(1)
                    Spacer()
                    Text(sensor.shortID).font(.caption.monospaced()).foregroundStyle(.secondary)
                    Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
                }
                if let measurement = sensor.measurement {
                    HStack(alignment: .firstTextBaseline, spacing: 18) {
                        Text(measurement.temperature, format: .number.precision(.fractionLength(1...2)))
                            .font(.system(size: 28, weight: .semibold, design: .rounded))
                            .overlay(alignment: .trailing) {
                                Text("°C").font(.caption).offset(x: 19)
                            }
                            .padding(.trailing, 20)
                        Label("\(measurement.humidity)%", systemImage: "humidity")
                            .font(.title3).foregroundStyle(.blue)
                    }
                    .monospacedDigit()
                    if let range = today(context.date) {
                        Text("Oggi  Min \(range.minimum.formatted(.number.precision(.fractionLength(1...2)))) °C   Max \(range.maximum.formatted(.number.precision(.fractionLength(1...2)))) °C")
                            .font(.caption).monospacedDigit()
                    } else {
                        Text("Minima e massima di oggi non disponibili")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    HStack {
                        Text("Letto \(measurement.timestamp.formatted(date: .numeric, time: .shortened))")
                            .lineLimit(1).minimumScaleFactor(0.8)
                        Spacer()
                        Label("\(measurement.batteryVoltage.formatted(.number.precision(.fractionLength(2)))) V", systemImage: "battery.100")
                    }
                    .font(.caption).foregroundStyle(.secondary)
                    if measurement.isStale(at: context.date), error == nil, !isReading {
                        Label("Misura non aggiornata", systemImage: "clock")
                            .font(.caption).foregroundStyle(.orange)
                    }
                } else {
                    Text("In attesa della prima misura")
                        .font(.callout).foregroundStyle(.secondary)
                        .padding(.vertical, 10)
                }
                if isReading {
                    Text("Lettura in corso…").font(.caption).foregroundStyle(.secondary)
                } else if let error {
                    Text(error).font(.caption).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, minHeight: 138, alignment: .leading)
            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 12))
        }
    }
}
