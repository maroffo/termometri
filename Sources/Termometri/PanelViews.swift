// ABOUTME: Menu bar panel: the outdoor sensor in large type, the others as compact rows, today's range bars
// ABOUTME: Views take plain values, so they can be drawn without the Bluetooth monitor

import AppKit
import SwiftUI
import ThermometerCore

// Select the property wrapper rather than the SDK's similarly named State macro.
private typealias ViewState<Value> = SwiftUI.State<Value>

struct SensorGlance: Identifiable {
    let sensor: SensorSnapshot
    let today: DailyTemperature?
    let isReading: Bool
    /// Found by the check in progress and waiting for its reading: an older error no longer describes it.
    let isPending: Bool
    let error: String?
    let now: Date

    var id: UUID { sensor.id }
    var needsBattery: Bool { sensor.needsBatteryReplacement(lastCheckFailed: error != nil, at: now) }
}

enum PanelFormat {
    static func degrees(_ value: Double) -> String {
        "\(value.formatted(.number.precision(.fractionLength(1))))°"
    }

    static func moment(_ date: Date, relativeTo now: Date) -> String {
        let time = date.formatted(date: .omitted, time: .shortened)
        if Calendar.current.isDate(date, inSameDayAs: now) { return "alle \(time)" }
        return "il \(date.formatted(.dateTime.day().month(.abbreviated))) alle \(time)"
    }
}

struct ThermometersPanel: View {
    let glances: [SensorGlance]
    let isScanning: Bool
    let isBusy: Bool
    let status: String
    let storageError: String?
    let heater: (text: String, isProblem: Bool)?
    let canRefresh: Bool
    let refresh: () -> Void
    let open: (UUID) -> Void
    let openSettings: () -> Void

    private var featured: SensorGlance? {
        glances.map(\.sensor).featuredOutdoor.flatMap { sensor in glances.first { $0.id == sensor.id } }
    }
    private var others: [SensorGlance] { glances.filter { $0.id != featured?.id } }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let storageError {
                Text(storageError).font(.caption).foregroundStyle(.orange).padding(.horizontal, 8)
            }
            if glances.isEmpty {
                emptyState
            } else {
                if let featured {
                    Button { open(featured.id) } label: { OutdoorGlanceView(glance: featured) }
                        .buttonStyle(PanelRowStyle())
                        .help("Apri nome, grafici e batteria")
                    if !others.isEmpty { Divider().padding(.horizontal, 8) }
                }
                VStack(spacing: 2) {
                    ForEach(others) { glance in
                        Button { open(glance.id) } label: { SensorRowView(glance: glance) }
                            .buttonStyle(PanelRowStyle())
                            .help("Apri nome, grafici e batteria")
                    }
                }
            }
            if let heater {
                Label(heater.text, systemImage: "heater.vertical")
                    .font(.caption).foregroundStyle(heater.isProblem ? .orange : .primary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 8)
            }
            Divider().padding(.horizontal, 8)
            HStack(spacing: 8) {
                if isBusy {
                    ProgressView().controlSize(.mini).accessibilityLabel("Aggiornamento dei termometri")
                }
                Text(status).font(.caption).foregroundStyle(.secondary)
                    .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                Button(action: refresh) { Label("Aggiorna", systemImage: "arrow.clockwise") }
                    .disabled(!canRefresh)
                Button(action: openSettings) { Label("Impostazioni", systemImage: "gearshape") }
                    .labelStyle(.iconOnly)
                    .keyboardShortcut(",")
                    .help("Impostazioni")
                Button("Esci") { NSApplication.shared.terminate(nil) }
                    .keyboardShortcut("q")
            }
            .controlSize(.small)
            .padding(.horizontal, 8)
        }
        .padding(10)
        .frame(width: 340)
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "thermometer.medium")
                .font(.system(size: 30)).foregroundStyle(.secondary)
            Text(isScanning ? "Cerco i termometri nelle vicinanze" : "Nessun termometro trovato")
                .font(.callout.weight(.medium))
            Text("La ricerca dura 60 secondi. Tieni i sensori vicino al Mac e chiudi l’app Xiaomi.")
                .font(.caption).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 22)
    }
}

private struct OutdoorGlanceView: View {
    let glance: SensorGlance

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 5) {
                Image(systemName: "sun.max").foregroundStyle(.secondary)
                Text(glance.sensor.displayName).font(.callout.weight(.semibold)).lineLimit(1)
                Spacer()
                if glance.isReading { ProgressView().controlSize(.mini) }
            }
            if let measurement = glance.sensor.measurement {
                HStack(alignment: .firstTextBaseline) {
                    Text(PanelFormat.degrees(measurement.temperature))
                        .font(.system(size: 46, weight: .medium, design: .rounded))
                    Spacer()
                    Label("\(measurement.humidity)%", systemImage: "humidity")
                        .font(.title3).foregroundStyle(.secondary)
                }
                .monospacedDigit()
                TodayRangeView(today: glance.today, current: measurement.temperature, barHeight: 8)
            } else {
                Text("In attesa della prima misura").font(.callout).foregroundStyle(.secondary)
            }
            SensorNotice(glance: glance)
        }
    }
}

private struct SensorRowView: View {
    let glance: SensorGlance

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                if glance.sensor.placement == .outdoor {
                    Image(systemName: "sun.max").font(.caption).foregroundStyle(.secondary)
                }
                Text(glance.sensor.displayName).font(.callout.weight(.medium)).lineLimit(1)
                if glance.isReading { ProgressView().controlSize(.mini) }
                Spacer()
                if let measurement = glance.sensor.measurement {
                    Text(PanelFormat.degrees(measurement.temperature))
                        .font(.system(.title3, design: .rounded).weight(.semibold))
                    Text("\(measurement.humidity)%")
                        .font(.callout).foregroundStyle(.secondary)
                        .frame(minWidth: 34, alignment: .trailing)
                }
            }
            .monospacedDigit()
            if let measurement = glance.sensor.measurement {
                TodayRangeView(today: glance.today, current: measurement.temperature, barHeight: 5)
            } else {
                Text("In attesa della prima misura").font(.caption).foregroundStyle(.secondary)
            }
            SensorNotice(glance: glance)
        }
    }
}

/// Today's minimum and maximum, with the bar coloured by the real temperatures and a marker for now.
private struct TodayRangeView: View {
    let today: DailyTemperature?
    let current: Double
    let barHeight: CGFloat

    var body: some View {
        if let today {
            HStack(spacing: 8) {
                Text(PanelFormat.degrees(today.minimum))
                GeometryReader { geometry in
                    let marker = barHeight + 6
                    let position = TodayRange.position(of: current, minimum: today.minimum, maximum: today.maximum)
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(LinearGradient(colors: [color(today.minimum), color(today.maximum)],
                                                 startPoint: .leading, endPoint: .trailing))
                            .frame(height: barHeight)
                        Circle()
                            .fill(color(current))
                            .overlay(Circle().stroke(.background, lineWidth: 2))
                            .frame(width: marker, height: marker)
                            .offset(x: geometry.size.width * position - marker / 2)
                    }
                    .frame(maxHeight: .infinity)
                }
                .frame(height: barHeight + 6)
                Text(PanelFormat.degrees(today.maximum))
            }
            .font(.caption).foregroundStyle(.secondary).monospacedDigit()
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Oggi minima \(PanelFormat.degrees(today.minimum)), massima \(PanelFormat.degrees(today.maximum))")
        } else {
            Text("Minima e massima di oggi non disponibili").font(.caption).foregroundStyle(.secondary)
        }
    }

    private func color(_ temperature: Double) -> Color {
        let rgb = ThermalScale.rgb(at: temperature)
        return Color(red: rgb.red, green: rgb.green, blue: rgb.blue)
    }
}

/// Reading time, battery and errors appear only when something needs attention.
private struct SensorNotice: View {
    let glance: SensorGlance

    var body: some View {
        Group {
            if let measurement = glance.sensor.measurement, glance.needsBattery {
                Label("Batteria probabilmente scarica: sostituisci la CR2032. Ultima lettura \(PanelFormat.moment(measurement.timestamp, relativeTo: glance.now)), \(measurement.batteryVoltage.formatted(.number.precision(.fractionLength(2)))) V.",
                      systemImage: "battery.0percent")
            } else if glance.isReading || glance.isPending {
                EmptyView()
            } else if let error = glance.error {
                Label(lastReading.map { "\(error) Ultima lettura \($0)." } ?? error, systemImage: "exclamationmark.triangle")
            } else if let measurement = glance.sensor.measurement, measurement.isStale(at: glance.now), let lastReading {
                Label("Misura non aggiornata: ultima lettura \(lastReading).", systemImage: "clock")
                    .accessibilityLabel("Misura non aggiornata, \(measurement.timestamp.formatted())")
            }
        }
        .font(.caption).foregroundStyle(.orange)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var lastReading: String? {
        glance.sensor.measurement.map { PanelFormat.moment($0.timestamp, relativeTo: glance.now) }
    }
}

/// Plain rows with a light highlight under the pointer, since each one opens the sensor's details.
private struct PanelRowStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        Row(configuration: configuration)
    }

    private struct Row: View {
        let configuration: ButtonStyleConfiguration
        @ViewState private var isHovered = false

        var body: some View {
            configuration.label
                .padding(.horizontal, 8).padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .background(.quaternary.opacity(configuration.isPressed ? 0.9 : (isHovered ? 0.5 : 0)),
                            in: RoundedRectangle(cornerRadius: 8))
                .onHover { isHovered = $0 }
        }
    }
}

/// The menu bar shows the outdoor temperature, and a warning icon while a battery needs replacing.
struct MenuBarLabel: View {
    let sensors: [SensorSnapshot]
    let errors: [UUID: String]
    let now: Date

    var body: some View {
        let alarm = sensors.contains { $0.needsBatteryReplacement(lastCheckFailed: errors[$0.id] != nil, at: now) }
        let icon = Image(systemName: alarm ? "exclamationmark.triangle" : "thermometer.medium")
        Group {
            if let reading = sensors.menuBarReading(at: now) {
                Text("\(icon) \(PanelFormat.degrees(reading.temperature))")
            } else {
                icon
            }
        }
        .accessibilityLabel(alarm ? "Termometri, batteria da sostituire" : "Termometri")
    }
}
