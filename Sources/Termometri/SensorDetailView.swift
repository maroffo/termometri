// ABOUTME: A thermometer's window: name, indoor or outdoor placement, current reading and the history charts
// ABOUTME: Sharing and heater rule; Apple Weather on outdoor ones, stays near the Mac and light on the heater's one
import AppKit
import Charts
import Combine
import SwiftUI
import ThermometerCore

@MainActor
final class DetailWindows: NSObject, ObservableObject, NSWindowDelegate {
    private var windows: [UUID: NSWindow] = [:]

    func show(sensorID: UUID, monitor: ThermometerMonitor, openSettings: @escaping (SettingsSection) -> Void) {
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
        window.contentViewController = NSHostingController(
            rootView: SensorDetailView(monitor: monitor, weather: monitor.weather, sensorID: sensorID,
                                       openSettings: openSettings))
        window.delegate = self
        windows[sensorID] = window
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow,
              let id = windows.first(where: { $0.value === window })?.key else { return }
        // Tear the views down now, as SettingsWindow does, so nothing they hold outlives the window.
        window.contentViewController = nil
        windows[id] = nil
    }
}

// Select the property wrapper rather than the SDK's similarly named State macro.
private typealias ViewState<Value> = SwiftUI.State<Value>

private struct SensorDetailView: View {
    @ObservedObject var monitor: ThermometerMonitor
    @ObservedObject var weather: AppleWeather
    let sensorID: UUID
    let openSettings: (SettingsSection) -> Void
    @ViewState private var draftName = ""
    @ViewState private var period: HistoryPeriod = .day
    @ViewState private var points: [HistoryPoint] = []
    @ViewState private var dailyTemperatures: [DailyTemperature] = []
    @ViewState private var extremes: TemperatureExtremes?
    /// The heater's periods on in the 24-hour view, for the thermometer that led them.
    @ViewState private var heaterActivity: HeaterActivity?
    /// Apple Weather's hours of the 24-hour view and its forecast, for an outdoor thermometer.
    @ViewState private var weatherHours: [WeatherHour] = []
    /// The user's stays near the Mac and the light it measured, in the 24-hour view of the Mac's room.
    @ViewState private var stays: [DateInterval] = []
    @ViewState private var light: [LightReading] = []
    @ViewState private var chartEnd = Date()
    @ViewState private var historyError: String?

    private var sensor: SensorSnapshot? { monitor.sensors.first { $0.id == sensorID } }
    /// What the charts draw of Apple Weather, from WeatherKit.layers. The period and placement are checked here as well as
    /// at reload: the hours are reloaded only after the view has drawn once with a new period or placement.
    private var weatherLayers: WeatherLayers {
        WeatherKit.layers(period: period, end: chartEnd, isOutdoor: sensor?.placement == .outdoor,
                          isEnabled: weather.configuration.isEnabled, hours: weatherHours)
    }
    private var showsWeather: Bool { weatherLayers.line }
    /// The thermometer chosen for the heater sits in the Mac's room, even with the rule off: the stays and the light are
    /// that room's.
    private var isMacRoom: Bool { monitor.heater.configuration.sensorID == sensorID }
    private var showsForecast: Bool { weatherLayers.forecast }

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
                    if let error = monitor.errors[sensorID], !monitor.isAwaitingReading(sensorID) {
                        Label(error, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.orange)
                    }
                    if let error = monitor.storageError {
                        Text(error).font(.callout).foregroundStyle(.orange)
                    }
                    SensorUsesView(sensor: sensor, sharing: monitor.sharing, windySharing: monitor.windySharing,
                                   heater: monitor.heater, openSettings: openSettings)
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
                        Text(period == .year
                             ? "\(dailyTemperatures.count) giorni con letture · Umidità e batteria: medie giornaliere"
                             : "\(period.summary) · \(points.reduce(0) { $0 + $1.sampleCount }) letture")
                            .font(.caption).foregroundStyle(.secondary)
                        ForEach(ChartMetric.allCases) { metric in
                            if period == .year, metric == .temperature {
                                DailyTemperatureChart(days: dailyTemperatures, end: chartEnd)
                            } else {
                                HistoryChart(points: points, period: period, metric: metric, end: chartEnd,
                                             extremes: metric == .temperature ? extremes : nil,
                                             heaterPeriods: metric == .battery ? [] : heaterActivity?.periods ?? [],
                                             heaterSummary: metric == .temperature ? heaterHeadline : nil,
                                             presencePeriods: metric == .battery ? [] : stays,
                                             forecast: showsForecast,
                                             weather: showsWeather && metric != .battery ? WeatherKit.line(weatherHours) : [])
                            }
                            if metric == .temperature, period == .day, isMacRoom {
                                LightChart(readings: light, end: chartEnd, forecast: showsForecast, roomLog: monitor.roomLog)
                            }
                        }
                        if showsWeather {
                            WeatherAttribution()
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
        .onChange(of: sensor?.placement) { _ in reloadHistory() }
        // New hours of Apple Weather in the history; turning the weather on or off redraws through the observed object.
        .onReceive(weather.$revision.dropFirst()) { _ in
            if period == .day { reloadHistory() }
        }
        // A stay or a light reading written to the history, for the Mac's room.
        .onReceive(monitor.roomLog.$revision.dropFirst()) { _ in
            if period == .day, isMacRoom { reloadHistory() }
        }
        // A session written to the history moves the bands even with no new reading.
        .onReceive(monitor.heater.$sessionsRevision.dropFirst()) { _ in
            if period == .day { reloadHistory() }
        }
        // So is the headline, when the rule moves to or away from this thermometer, and the Mac's room with the choice.
        // @Published announces the change before storing it: the reload runs once it is stored.
        .onReceive(monitor.heater.$configuration.map { [$0.isEnabled ? $0.sensorID : nil, $0.sensorID] }.removeDuplicates()
            .dropFirst().receive(on: DispatchQueue.main)) { _ in
            if period == .day { reloadHistory() }
        }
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

    /// The header line of the 24-hour temperature chart.
    private var heaterHeadline: String? {
        heaterActivity?.headline(leadsRule: monitor.heater.leadingSensorID == sensorID)
    }

    private func reloadHistory() {
        chartEnd = Date()
        // Apart from the readings: if only the sessions cannot be read, the charts stay, without bands.
        heaterActivity = period == .day
            ? try? monitor.heaterActivity(for: sensorID, window: DateInterval(start: period.startDate(relativeTo: chartEnd),
                                                                             end: chartEnd), now: chartEnd)
            : nil
        // Like the sessions, each on its own: if the stays or the light cannot be read, the charts stay without them.
        let window = DateInterval(start: period.startDate(relativeTo: chartEnd), end: chartEnd)
        let showsRoom = period == .day && isMacRoom
        let roomStays = showsRoom ? try? monitor.presenceIntervals(overlapping: window) : nil
        stays = roomStays?.compactMap { stay in
            // A stay still open lasts until now.
            let end = min(stay.end ?? chartEnd, chartEnd)
            let start = max(stay.start, window.start)
            return start < end ? DateInterval(start: start, end: end) : nil
        } ?? []
        light = (showsRoom ? try? monitor.lightReadings(in: window) : nil) ?? []
        // Loaded whether or not the weather is on, so turning it on shows them at once; drawn only when it is.
        weatherHours = WeatherKit.weatherWindow(period: period, end: chartEnd, isOutdoor: sensor?.placement == .outdoor)
            .flatMap { try? monitor.weatherHours(startingIn: $0) } ?? []
        do {
            points = try monitor.history(for: sensorID, period: period, now: chartEnd)
            dailyTemperatures = period == .year
                ? try monitor.dailyTemperatures(for: sensorID, days: period.calendarDays(relativeTo: chartEnd), now: chartEnd) : []
            extremes = period == .month ? try monitor.temperatureExtremes(for: sensorID, period: period, now: chartEnd) : nil
            historyError = nil
        } catch {
            points = []
            dailyTemperatures = []
            extremes = nil
            historyError = "Impossibile leggere lo storico. Le letture correnti restano disponibili."
        }
    }
}

/// What the app does with this thermometer, set in the settings: shared online, or leading the heater rule.
private struct SensorUsesView: View {
    let sensor: SensorSnapshot
    @ObservedObject var sharing: PWSSharing
    @ObservedObject var windySharing: PWSSharing
    @ObservedObject var heater: HeaterAutomation
    let openSettings: (SettingsSection) -> Void

    private var sharedOn: [PWSSharing] { [sharing, windySharing].filter { $0.shares(sensor.id) } }
    private var leads: Bool { heater.leadingSensorID == sensor.id }

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(sharedOn, id: \.service) { sharing in
                    Label("Condiviso su \(sharing.service.title)", systemImage: "icloud.and.arrow.up")
                }
                if leads {
                    Label("Comanda il termoventilatore", systemImage: "heater.vertical")
                }
                if sharedOn.isEmpty, !leads {
                    Text(sensor.placement == .outdoor ? "Non condiviso online." : "Non comanda il termoventilatore.")
                        .foregroundStyle(.secondary)
                }
            }
            .font(.callout)
            Spacer()
            Button("Impostazioni…") {
                openSettings(.forThermometer(isOutdoor: sensor.placement == .outdoor,
                                             sharedOn: sharedOn.map(\.service), leads: leads))
            }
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
            Text("Temperatura · minime e massime giornaliere · °C").font(.headline)
            HStack(spacing: 12) {
                if let day = selectedDay {
                    Text(day.day, format: .dateTime.day().month(.abbreviated).year())
                    Label("Min \(day.minimum.formatted(.number.precision(.fractionLength(1...2)))) °C", systemImage: "square.fill")
                        .foregroundStyle(.blue)
                    Label("Max \(day.maximum.formatted(.number.precision(.fractionLength(1...2)))) °C", systemImage: "circle.fill")
                        .foregroundStyle(.orange)
                } else {
                    Text("Nessuna lettura per questo giorno").foregroundStyle(.secondary)
                }
            }
            .font(.caption)
            Chart {
                ForEach(days) { day in
                    AreaMark(x: .value("Giorno", day.day),
                             yStart: .value("Minima", day.minimum), yEnd: .value("Massima", day.maximum),
                             series: .value("Intervallo", "banda \(day.segment)"))
                        .foregroundStyle(Color.orange.opacity(0.2))
                    LineMark(x: .value("Giorno", day.day), y: .value("Massima", day.maximum),
                             series: .value("Intervallo", "massime \(day.segment)"))
                        .foregroundStyle(.orange)
                    LineMark(x: .value("Giorno", day.day), y: .value("Minima", day.minimum),
                             series: .value("Intervallo", "minime \(day.segment)"))
                        .foregroundStyle(.blue)
                }
                // A band needs two neighbouring days: a day between two gaps is drawn as a bar.
                ForEach(days.isolatedDays) { day in
                    RuleMark(x: .value("Giorno", day.day),
                             yStart: .value("Minima", day.minimum), yEnd: .value("Massima", day.maximum))
                        .foregroundStyle(Color.orange.opacity(0.55))
                }
                if hoveredDate != nil, let day = selectedDay {
                    RuleMark(x: .value("Giorno", day.day))
                        .foregroundStyle(Color.secondary.opacity(0.5))
                    PointMark(x: .value("Giorno", day.day), y: .value("Minima", day.minimum))
                        .foregroundStyle(.blue).symbol(.square).symbolSize(28)
                    PointMark(x: .value("Giorno", day.day), y: .value("Massima", day.maximum))
                        .foregroundStyle(.orange).symbolSize(28)
                }
            }
            .chartXScale(domain: HistoryPeriod.year.startDate(relativeTo: end)...end)
            .chartYScale(domain: (days.map(\.minimum).min() ?? 0) - 0.5...(days.map(\.maximum).max() ?? 0) + 0.5)
            .chartXAxis {
                AxisMarks(values: .automatic(desiredCount: 5)) { _ in
                    AxisGridLine()
                    AxisValueLabel(format: .dateTime.month(.abbreviated))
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
    /// Apple Weather has no battery.
    func value(_ hour: WeatherHour) -> Double? {
        switch self {
        case .temperature: return hour.temperature
        case .humidity: return hour.humidity
        case .battery: return nil
        }
    }
}

private struct HistoryChart: View {
    let points: [HistoryPoint]
    let period: HistoryPeriod
    let metric: ChartMetric
    let end: Date
    var extremes: TemperatureExtremes?
    var heaterPeriods: [DateInterval] = []
    var heaterSummary: String?
    /// Drawn as a strip along the bottom, so they never hide the heater's bands.
    var presencePeriods: [DateInterval] = []
    /// The axis runs 12 hours past now, the same on every chart of the view so they stay aligned.
    var forecast = false
    var weather: [WeatherLinePoint] = []

    private var domain: ClosedRange<Date> { WeatherKit.chartDomain(period: period, end: end, forecast: forecast) }

    /// Light enough that the lines and points stay readable on top of it.
    static let heaterTint = Color.orange.opacity(0.14)
    /// A hue no line uses: the humidity line is blue.
    static let presenceTint = Color.purple.opacity(0.45)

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
            // The legend: the summary on the temperature chart, the bands' meaning on the others that show them.
            if let legend = heaterSummary ?? (heaterPeriods.isEmpty ? nil : "Termoventilatore acceso") {
                HStack(spacing: 6) {
                    if !heaterPeriods.isEmpty {
                        RoundedRectangle(cornerRadius: 2).fill(Self.heaterTint).frame(width: 14, height: 10)
                            .overlay(RoundedRectangle(cornerRadius: 2).stroke(Color.orange.opacity(0.4), lineWidth: 0.5))
                    }
                    Text(legend)
                }
                .font(.caption).foregroundStyle(.secondary)
            }
            if !presencePeriods.isEmpty {
                HStack(spacing: 6) {
                    RoundedRectangle(cornerRadius: 1).fill(Self.presenceTint).frame(width: 14, height: 4)
                    Text("Eri vicino al Mac")
                }
                .font(.caption).foregroundStyle(.secondary)
            }
            if !weather.isEmpty {
                HStack(spacing: 6) {
                    LineSwatch(color: metric.color, dashed: false)
                    Text("Termometro")
                    LineSwatch(color: .gray, dashed: true).padding(.leading, 6)
                    Text(forecast ? "\(WeatherKit.trademark) · dopo la riga verticale è una previsione" : WeatherKit.trademark)
                }
                .font(.caption).foregroundStyle(.secondary)
            }
            if let extremes {
                HStack(spacing: 12) {
                    Label("Min \(describe(extremes.minimum))", systemImage: "arrow.down").foregroundStyle(.blue)
                    Label("Max \(describe(extremes.maximum))", systemImage: "arrow.up").foregroundStyle(.red)
                }
                .font(.caption)
            }
            Chart {
                ForEach(heaterPeriods, id: \.start) { period in
                    RectangleMark(xStart: .value("Acceso dalle", period.start), xEnd: .value("Acceso fino alle", period.end))
                        .foregroundStyle(Self.heaterTint)
                }
                ForEach(presencePeriods, id: \.start) { period in
                    RectangleMark(xStart: .value("Vicino dalle", period.start), xEnd: .value("Vicino fino alle", period.end),
                                  yStart: .value(metric.title, yDomain.lowerBound),
                                  yEnd: .value(metric.title, yDomain.lowerBound + (yDomain.upperBound - yDomain.lowerBound) * 0.06))
                        .foregroundStyle(Self.presenceTint)
                }
                ForEach(weather) { point in
                    if let value = metric.value(point.hour) {
                        LineMark(
                            x: .value("Data", point.hour.start),
                            y: .value(metric.title, value),
                            series: .value("Intervallo", "meteo \(point.segment)")
                        )
                        .foregroundStyle(Color.gray)
                        .lineStyle(StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
                    }
                }
                // Only where the legend explains it: the battery chart keeps the axis but not the rule.
                if forecast, !weather.isEmpty {
                    RuleMark(x: .value("Adesso", end))
                        .foregroundStyle(Color.secondary.opacity(0.6))
                        .lineStyle(StrokeStyle(lineWidth: 1, dash: [2, 2]))
                }
                ForEach(points) { point in
                    LineMark(
                        x: .value("Data", point.timestamp),
                        y: .value(metric.title, metric.value(point)),
                        series: .value("Intervallo", "misura \(point.segment)")
                    )
                    .foregroundStyle(metric.color)
                    PointMark(x: .value("Data", point.timestamp), y: .value(metric.title, metric.value(point)))
                        .foregroundStyle(metric.color).symbolSize(points.count < 150 ? 16 : 4)
                }
                if let extremes {
                    PointMark(x: .value("Data", extremes.minimum.timestamp), y: .value(metric.title, extremes.minimum.temperature))
                        .foregroundStyle(.blue).symbolSize(70)
                        .annotation(position: labelPosition(at: extremes.minimum.timestamp, above: false), spacing: 2) {
                            Text(degrees(extremes.minimum.temperature)).font(.caption2.bold()).foregroundStyle(.blue)
                        }
                    PointMark(x: .value("Data", extremes.maximum.timestamp), y: .value(metric.title, extremes.maximum.temperature))
                        .foregroundStyle(.red).symbolSize(70)
                        .annotation(position: labelPosition(at: extremes.maximum.timestamp, above: true), spacing: 2) {
                            Text(degrees(extremes.maximum.temperature)).font(.caption2.bold()).foregroundStyle(.red)
                        }
                }
            }
            .chartXScale(domain: domain)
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

    // Near the edges, labels turn inward so they do not cover the axis values.
    private func labelPosition(at date: Date, above: Bool) -> AnnotationPosition {
        let fraction = date.timeIntervalSince(domain.lowerBound)
            / max(domain.upperBound.timeIntervalSince(domain.lowerBound), 1)
        if fraction > 0.9 { return above ? .topLeading : .bottomLeading }
        if fraction < 0.1 { return above ? .topTrailing : .bottomTrailing }
        return above ? .top : .bottom
    }

    private func degrees(_ value: Double) -> String {
        "\(value.formatted(.number.precision(.fractionLength(1...2)))) °C"
    }

    private func describe(_ reading: TemperatureExtremes.Reading) -> String {
        "\(degrees(reading.temperature)) il \(reading.timestamp.formatted(.dateTime.day().month(.abbreviated))) alle \(reading.timestamp.formatted(date: .omitted, time: .shortened))"
    }

    private var yDomain: ClosedRange<Double> {
        // The marked extremes are single readings and can sit outside the hourly averages.
        let values = points.map(metric.value) + weather.compactMap { metric.value($0.hour) }
            + [extremes?.minimum.temperature, extremes?.maximum.temperature].compactMap { $0 }
        let minimum = values.min() ?? 0
        let maximum = values.max() ?? 1
        let minimumPadding: Double = metric == .battery ? 0.02 : (metric == .humidity ? 2 : 0.5)
        // Leave room for the labels of the marked extremes inside the plot.
        let padding = max((maximum - minimum) * (extremes == nil ? 0.15 : 0.3), minimumPadding)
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

/// The light measured by the Mac in its room, under the temperature of that room, on the same time axis.
private struct LightChart: View {
    let readings: [LightReading]
    let end: Date
    let forecast: Bool
    @ObservedObject var roomLog: RoomLog

    private var domain: ClosedRange<Date> { WeatherKit.chartDomain(period: .day, end: end, forecast: forecast) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Luce nella stanza · lux").font(.headline)
            Text(status).font(.caption).foregroundStyle(.secondary)
            if !readings.isEmpty {
                Chart {
                    // One line per run of readings: nights and missed quarters stay empty, a lone reading is a dot.
                    ForEach(Array(LightReading.runs(readings).enumerated()), id: \.offset) { index, run in
                        if run.count == 1, let reading = run.first {
                            PointMark(x: .value("Data", reading.timestamp), y: .value("Lux", reading.lux))
                                .foregroundStyle(Color.yellow).symbolSize(16)
                        } else {
                            ForEach(run, id: \.timestamp) { reading in
                                AreaMark(x: .value("Data", reading.timestamp), y: .value("Lux", reading.lux),
                                         series: .value("Tratto", "luce \(index)"))
                                    .foregroundStyle(Color.yellow.opacity(0.25))
                                LineMark(x: .value("Data", reading.timestamp), y: .value("Lux", reading.lux),
                                         series: .value("Tratto", "luce \(index)"))
                                    .foregroundStyle(Color.yellow)
                            }
                        }
                    }
                }
                .chartXScale(domain: domain)
                .chartYScale(domain: 0...max(readings.map(\.lux).max() ?? 0, 100) * 1.1)
                .chartXAxis {
                    AxisMarks(values: .automatic(desiredCount: 5)) { _ in
                        AxisGridLine()
                        AxisValueLabel(format: .dateTime.hour().minute())
                    }
                }
                .frame(height: 90)
            }
        }
        // Without readings only the status shows: the card still spans the window like the charts above it.
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 12))
    }

    private var status: String {
        switch roomLog.lightStatus {
        case .waiting:
            return "Il sensore del Mac si legge ogni 15 minuti, dall’alba al tramonto."
        case .recorded(let date):
            return "Sensore del Mac, ogni 15 minuti dall’alba al tramonto. Ultima lettura alle \(date.formatted(date: .omitted, time: .shortened))."
        case .night:
            return "Di notte la luce non si misura: riprende all’alba."
        case .noLocation:
            return "Per sapere quando è giorno serve una posizione: in Impostazioni › Meteo premi Usa la posizione del Mac (non serve la chiave)."
        case .lidClosed:
            return "Coperchio del Mac chiuso: il sensore è coperto, nessuna lettura."
        case .unavailable:
            return "Sensore di luce non disponibile su questo Mac o con questa versione di macOS."
        case .storageFailed:
            return "Storico non disponibile: la luce non si può salvare."
        }
    }
}

/// A short sample of a chart line for the legend: solid for the thermometer, dashed for Apple Weather.
private struct LineSwatch: View {
    let color: Color
    let dashed: Bool

    var body: some View {
        Path { path in
            path.move(to: CGPoint(x: 0, y: 5))
            path.addLine(to: CGPoint(x: 16, y: 5))
        }
        .stroke(color, style: StrokeStyle(lineWidth: 2, dash: dashed ? [4, 3] : []))
        .frame(width: 16, height: 10)
    }
}
