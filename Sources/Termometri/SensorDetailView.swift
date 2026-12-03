import AppKit
import Charts
import SwiftUI
import ThermometerCore

@MainActor
final class DetailWindows: NSObject, ObservableObject, NSWindowDelegate {
    private var windows: [UUID: NSWindow] = [:]

    func show(sensorID: UUID, monitor: ThermometerMonitor) {
        if let window = windows[sensorID] {
            window.makeKeyAndOrderFront(nil)
            NSApplication.shared.activate(ignoringOtherApps: true)
            return
        }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 780, height: 800),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false
        )
        window.title = "Termometri · Dettaglio"
        window.minSize = NSSize(width: 660, height: 650)
        window.isReleasedWhenClosed = false
        window.contentViewController = NSHostingController(rootView: SensorDetailView(monitor: monitor, sensorID: sensorID))
        window.delegate = self
        windows[sensorID] = window
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow,
              let id = windows.first(where: { $0.value === window })?.key else { return }
        windows[id] = nil
    }
}

// Select the property wrapper rather than the SDK's similarly named State macro.
private typealias ViewState<Value> = SwiftUI.State<Value>

private struct SensorDetailView: View {
    @ObservedObject var monitor: ThermometerMonitor
    let sensorID: UUID
    @ViewState private var draftName = ""
    @ViewState private var period: HistoryPeriod = .day
    @ViewState private var points: [HistoryPoint] = []
    @ViewState private var dailyTemperatures: [DailyTemperature] = []
    @ViewState private var chartEnd = Date()
    @ViewState private var historyError: String?

    private var sensor: SensorSnapshot? { monitor.sensors.first { $0.id == sensorID } }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if let sensor {
                    header(sensor)
                    nameEditor(sensor)
                    HStack {
                        Text("Posizione").font(.callout)
                        Picker("Posizione del termometro", selection: Binding(
                            get: { sensor.placement ?? .indoor },
                            set: { monitor.setPlacement(sensorID, to: $0) }
                        )) {
                            ForEach(SensorPlacement.allCases, id: \.self) { placement in
                                Text(placement.title).tag(placement)
                            }
                        }
                        .pickerStyle(.segmented).frame(width: 220)
                    }
                    if let reading = sensor.measurement { currentReading(reading) }
                    if let error = monitor.errors[sensorID] {
                        Label(error, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.orange)
                    }
                    if let error = monitor.storageError {
                        Text(error).font(.callout).foregroundStyle(.orange)
                    }
                    PWSSharingView(sharing: monitor.sharing, sensor: sensor)
                    if sensor.placement == .outdoor {
                        PWSSharingView(sharing: monitor.windySharing, sensor: sensor)
                    }
                    Divider()
                    HStack {
                        Text("Storico").font(.title3.bold())
                        Spacer()
                        Picker("Periodo", selection: $period) {
                            ForEach(HistoryPeriod.allCases) { period in
                                Text(period.title).tag(period)
                            }
                        }
                        .pickerStyle(.segmented).frame(width: 300)
                    }
                    if let historyError {
                        Text(historyError).foregroundStyle(.orange)
                    } else if points.isEmpty {
                        VStack(spacing: 8) {
                            Image(systemName: "chart.xyaxis.line").font(.largeTitle).foregroundStyle(.secondary)
                            Text("Nessuna lettura in questo periodo").font(.headline)
                            Text("Lo storico si riempie con le letture raccolte dal Mac ogni 15 minuti.")
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity).padding(.vertical, 40)
                    } else {
                        Text(period == .month
                             ? "\(dailyTemperatures.count) giorni con letture · Umidità e batteria: medie orarie"
                             : "\(period.summary) · \(points.reduce(0) { $0 + $1.sampleCount }) letture")
                            .font(.caption).foregroundStyle(.secondary)
                        ForEach(ChartMetric.allCases) { metric in
                            if period == .month, metric == .temperature {
                                DailyTemperatureChart(days: dailyTemperatures, end: chartEnd)
                            } else {
                                HistoryChart(points: points, period: period, metric: metric, end: chartEnd)
                            }
                        }
                        if let first = points.first, let last = points.last {
                            Text("Dati dal \(first.timestamp.formatted(date: .abbreviated, time: .shortened)) al \(last.timestamp.formatted(date: .abbreviated, time: .shortened)).")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Text("Le misure si raccolgono mentre il Mac è acceso e l’app è aperta. I vuoti nei grafici indicano intervalli senza letture. La tensione della batteria non è una percentuale di carica.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(24)
        }
        .frame(minWidth: 620, minHeight: 600)
        .onAppear {
            draftName = sensor?.customName ?? ""
            reloadHistory()
        }
        .onChange(of: period) { _ in reloadHistory() }
        .onChange(of: sensor?.measurement?.timestamp) { _ in reloadHistory() }
    }

    private func header(_ sensor: SensorSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(sensor.displayName).font(.largeTitle.bold()).textSelection(.enabled)
            Text("\(sensor.name) · \(sensor.shortID)").font(.callout).foregroundStyle(.secondary)
        }
    }

    private func nameEditor(_ sensor: SensorSnapshot) -> some View {
        HStack {
            TextField("Nome, per esempio Soggiorno", text: $draftName)
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel("Nome del termometro")
                .onSubmit { monitor.renameSensor(sensorID, to: draftName) }
            Button("Salva nome") { monitor.renameSensor(sensorID, to: draftName) }
                .disabled(draftName.trimmingCharacters(in: .whitespacesAndNewlines) == (sensor.customName ?? ""))
        }
    }

    private func currentReading(_ reading: SensorReading) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 14) {
                stat("Temperatura", value: "\(reading.temperature.formatted(.number.precision(.fractionLength(1...2)))) °C")
                stat("Umidità", value: "\(reading.humidity)%")
                stat("Batteria", value: "\(reading.batteryVoltage.formatted(.number.precision(.fractionLength(3)))) V")
            }
            Text("Ultima lettura: \(reading.timestamp.formatted(date: .abbreviated, time: .shortened)). Aggiornamento ogni 15 minuti.")
                .font(.caption).foregroundStyle(.secondary)
            if reading.isStale() {
                Label("Misura non aggiornata", systemImage: "clock").font(.caption).foregroundStyle(.orange)
            }
        }
    }

    private func stat(_ title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.title2.weight(.semibold)).monospacedDigit()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 12))
    }

    private func reloadHistory() {
        chartEnd = Date()
        do {
            points = try monitor.history(for: sensorID, period: period, now: chartEnd)
            dailyTemperatures = period == .month
                ? try monitor.dailyTemperatures(for: sensorID, days: 30, now: chartEnd) : []
            historyError = nil
        } catch {
            points = []
            dailyTemperatures = []
            historyError = "Impossibile leggere lo storico. Le letture correnti restano disponibili."
        }
    }
}

private struct DailyTemperatureChart: View {
    let days: [DailyTemperature]
    let end: Date
    @ViewState private var hoveredDate: Date?

    private var selectedDay: DailyTemperature? {
        guard let hoveredDate else { return days.last }
        return days.first { Calendar.current.isDate($0.day, inSameDayAs: hoveredDate) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Temperatura giornaliera · °C").font(.headline)
            HStack(spacing: 12) {
                if let day = selectedDay {
                    Text(day.day, format: .dateTime.day().month(.abbreviated))
                    Label("Min \(day.minimum.formatted(.number.precision(.fractionLength(1...2)))) °C", systemImage: "square.fill")
                        .foregroundStyle(.blue)
                    Label("Max \(day.maximum.formatted(.number.precision(.fractionLength(1...2)))) °C", systemImage: "circle.fill")
                        .foregroundStyle(.orange)
                } else {
                    Text("Nessuna lettura per questo giorno").foregroundStyle(.secondary)
                }
            }
            .font(.caption)
            Chart(days) { day in
                RuleMark(x: .value("Giorno", day.day),
                         yStart: .value("Minima", day.minimum), yEnd: .value("Massima", day.maximum))
                    .foregroundStyle(Color.gray.opacity(0.55))
                PointMark(x: .value("Giorno", day.day), y: .value("Minima", day.minimum))
                    .foregroundStyle(.blue)
                    .symbol(.square)
                PointMark(x: .value("Giorno", day.day), y: .value("Massima", day.maximum))
                    .foregroundStyle(.orange)
                    .symbolSize(day.minimum == day.maximum ? 14 : 28)
            }
            .chartXScale(domain: HistoryPeriod.month.startDate(relativeTo: end)...end)
            .chartYScale(domain: (days.map(\.minimum).min() ?? 0) - 0.5...(days.map(\.maximum).max() ?? 0) + 0.5)
            .chartXAxis {
                AxisMarks(values: .automatic(desiredCount: 5)) { value in
                    AxisGridLine()
                    AxisValueLabel(anchor: .topLeading) {
                        if let date = value.as(Date.self) {
                            Text(date, format: .dateTime.day().month(.abbreviated))
                        }
                    }
                }
            }
            .chartOverlay { proxy in
                GeometryReader { geometry in
                    Rectangle().fill(.clear).contentShape(Rectangle())
                        .onContinuousHover { phase in
                            switch phase {
                            case .active(let location):
                                let plot = geometry[proxy.plotAreaFrame]
                                guard plot.contains(location) else { hoveredDate = nil; return }
                                // Each marker sits at midnight. Snap to the closest day on the axis.
                                let x = location.x - plot.minX
                                let calendar = Calendar.current
                                let date = proxy.value(atX: x, as: Date.self)
                                hoveredDate = date.flatMap { date in
                                    guard let day = calendar.dateInterval(of: .day, for: date) else { return nil }
                                    let nearest = date.timeIntervalSince(day.start) <= day.duration / 2 ? day.start : day.end
                                    return min(nearest, calendar.startOfDay(for: end))
                                }
                            case .ended:
                                hoveredDate = nil
                            }
                        }
                        .accessibilityHidden(true)
                }
            }
            .frame(height: 130)
        }
        .padding(16)
        .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 12))
    }
}

private enum ChartMetric: String, CaseIterable, Identifiable {
    case temperature, humidity, battery
    var id: String { rawValue }
    var title: String {
        switch self {
        case .temperature: return "Temperatura · °C"
        case .humidity: return "Umidità · %"
        case .battery: return "Tensione batteria · V"
        }
    }
    var color: Color {
        switch self {
        case .temperature: return .orange
        case .humidity: return .blue
        case .battery: return .green
        }
    }
    func value(_ point: HistoryPoint) -> Double {
        switch self {
        case .temperature: return point.temperature
        case .humidity: return point.humidity
        case .battery: return point.batteryVoltage
        }
    }
}

private struct HistoryChart: View {
    let points: [HistoryPoint]
    let period: HistoryPeriod
    let metric: ChartMetric
    let end: Date

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(metric.title).font(.headline)
                Spacer()
                if metric == .battery, let first = points.first, let last = points.last, points.count > 1 {
                    let difference = last.batteryVoltage - first.batteryVoltage
                    Text("Variazione: \(difference > 0 ? "+" : "")\(difference.formatted(.number.precision(.fractionLength(3)))) V")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Chart(points) { point in
                LineMark(
                    x: .value("Data", point.timestamp),
                    y: .value(metric.title, metric.value(point)),
                    series: .value("Intervallo", point.segment)
                )
                .foregroundStyle(metric.color)
                PointMark(x: .value("Data", point.timestamp), y: .value(metric.title, metric.value(point)))
                    .foregroundStyle(metric.color).symbolSize(points.count < 150 ? 16 : 4)
            }
            .chartXScale(domain: period.startDate(relativeTo: end)...end)
            .chartYScale(domain: yDomain)
            .chartXAxis {
                AxisMarks(values: .automatic(desiredCount: 5)) { _ in
                    AxisGridLine()
                    AxisValueLabel(format: dateFormat)
                }
            }
            .frame(height: 130)
        }
        .padding(16)
        .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 12))
    }

    private var yDomain: ClosedRange<Double> {
        let values = points.map(metric.value)
        let minimum = values.min() ?? 0
        let maximum = values.max() ?? 1
        let minimumPadding: Double = metric == .battery ? 0.02 : (metric == .humidity ? 2 : 0.5)
        let padding = max((maximum - minimum) * 0.15, minimumPadding)
        let lower = metric == .temperature ? minimum - padding : max(0, minimum - padding)
        let upper = metric == .humidity ? min(100, maximum + padding) : maximum + padding
        return lower...upper
    }

    private var dateFormat: Date.FormatStyle {
        switch period {
        case .day: return .dateTime.hour().minute()
        case .month: return .dateTime.day().month(.abbreviated)
        case .year: return .dateTime.month(.abbreviated)
        }
    }
}
