// ABOUTME: Termoventilatore section of the settings: which thermometer leads the rule, thresholds, maximum duration
// ABOUTME: Shows whether the rule keeps the heater on, its last action with the reason, and what stops it from acting
import SwiftUI
import ThermometerCore

struct HeaterRuleView: View {
    @ObservedObject var heater: HeaterAutomation
    @ObservedObject var connection: DirigeraConnection
    let sensors: [SensorSnapshot]

    private var configuration: HeaterRuleConfiguration { heater.configuration }
    private var hasOutlet: Bool { connection.configuration.outletID != nil }
    /// The indoor thermometers, and the leading one even if it was set as outdoor since, so the menu shows the choice.
    private var choices: [SensorSnapshot] {
        sensors.filter { $0.placement != .outdoor || $0.id == heater.leadingSensorID }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("Termometro che comanda il termoventilatore",
                   selection: Binding(get: { heater.leadingSensorID }, set: { heater.setLeadingSensor($0) })) {
                Text("Nessuno, regola spenta").tag(UUID?.none)
                ForEach(choices, id: \.id) { sensor in
                    Text(sensor.displayName).tag(Optional(sensor.id))
                }
            }
            .frame(maxWidth: 480)
            .disabled(!hasOutlet && heater.leadingSensorID == nil)
            if !hasOutlet {
                Text("Abbina il DIRIGERA e scegli la presa nella sezione DIRIGERA per attivare la regola.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Stepper(value: Binding(get: { configuration.onBelow }, set: { heater.setOnBelow($0) }),
                    in: HeaterRuleConfiguration.onBelowRange, step: 0.5) {
                Text("Accende sotto \(HeaterAutomation.celsius(configuration.onBelow))")
            }
            Stepper(value: Binding(get: { configuration.hysteresis }, set: { heater.setHysteresis($0) }),
                    in: HeaterRuleConfiguration.hysteresisRange, step: 0.5) {
                Text("Spegne a \(HeaterAutomation.celsius(configuration.onBelow + configuration.hysteresis))")
            }
            Stepper(value: Binding(get: { Int(configuration.maxOnDuration / 60) }, set: { heater.setMaxOnMinutes($0) }),
                    in: Int(HeaterRuleConfiguration.maxOnRange.lowerBound / 60)...Int(HeaterRuleConfiguration.maxOnRange.upperBound / 60),
                    step: 5) {
                Text("Resta acceso al massimo \(Int(configuration.maxOnDuration / 60)) minuti di fila")
            }
            Text(explanation).font(.caption).foregroundStyle(.secondary)
            if let session = heater.state.session {
                Label("Acceso dalla regola dalle \(session.startedAt.formatted(date: .omitted, time: .shortened)).",
                      systemImage: "flame").font(.callout)
            } else if let since = heater.state.manualSince {
                Label("Acceso a mano dalle \(since.formatted(date: .omitted, time: .shortened)).", systemImage: "flame")
                    .font(.callout)
            }
            if heater.state.session == nil, let pausedUntil = heater.state.pausedUntil, pausedUntil > Date() {
                Text("Regola in pausa fino alle \(pausedUntil.formatted(date: .omitted, time: .shortened)) dopo un intervento a mano.")
                    .font(.callout)
            }
            if let lastAction = heater.lastAction {
                Text(lastAction).font(.callout)
            }
            if let problem = heater.problem, configuration.isEnabled || heater.state.session != nil {
                Text(problem).font(.callout).foregroundStyle(.orange)
            }
        }
    }

    private var explanation: String {
        let window = configuration.window
        let start = Self.time(window.startMinute)
        let end = Self.time(window.endMinute)
        let scene = Int((configuration.maxOnDuration + HeaterRuleConfiguration.sceneExtra) / 60)
        let pause = Int(configuration.manualPause / 3600)
        return "Accende tutti i giorni tra le \(start) e le \(end), solo con te vicino al Mac e con una misura degli ultimi 20 minuti; dopo uno spegnimento passano almeno 10 minuti prima di riaccendere. Durante un’accensione il termometro viene letto ogni 5 minuti. Con la regola attiva, il DIRIGERA spegne da solo il termoventilatore \(scene) minuti dopo ogni accensione, anche fatta a mano, e alle \(end), anche con il Mac spento o in stop. Se lo accendi o lo spegni a mano, la regola si ferma per \(pause) ore, al massimo fino alle \(end)."
    }

    private static func time(_ minute: Int) -> String {
        String(format: "%d:%02d", minute / 60 % 24, minute % 60)
    }
}
