// ABOUTME: Presence part of the "Termoventilatore" section: choice of iPhone and Apple Watch, signal threshold, absence delay
// ABOUTME: Lists nearby named Apple devices with their live signal and says whether the user counts as near the Mac now
import SwiftUI
import ThermometerCore

struct HeaterPresenceView: View {
    @ObservedObject var presence: PresenceMonitor

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Presenza").font(.headline)
            Text("Scegli il tuo iPhone o Apple Watch: Termometri ne ascolta il segnale Bluetooth, senza collegarsi, per capire se sei vicino al Mac. Compaiono i dispositivi Apple vicini che macOS conosce per nome, di solito quelli del tuo account. Con un dispositivo scelto l’ascolto continua anche a finestra chiusa. Un Apple Watch in carica vicino al Mac conta come presenza.")
                .font(.caption).foregroundStyle(.secondary)
            if let message = presence.bluetoothMessage {
                Text(message).font(.callout).foregroundStyle(.orange)
            } else if presence.nearby.isEmpty {
                Text("Ancora nessun dispositivo Apple con nome: tieni l’iPhone o l’Apple Watch acceso e vicino al Mac, compare entro pochi secondi.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            ForEach(presence.nearby) { device in
                HStack {
                    Toggle(device.name, isOn: Binding(get: { device.isChosen }, set: { _ in presence.toggle(device) }))
                        .toggleStyle(.checkbox)
                    Spacer()
                    Text(device.signal.map { "\($0) dBm" } ?? "non sentito")
                        .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            ForEach(presence.configuration.devices, id: \.id) { device in
                if let replacement = presence.replacement(for: device) {
                    HStack {
                        Text("\(device.name) non si sente da più di un minuto, ma c’è un dispositivo con lo stesso nome\(replacement.signal.map { " (\($0) dBm)" } ?? ""). Se è lo stesso (dopo un aggiornamento di macOS l’identificativo può cambiare), premi Riseleziona per usare quello nuovo.")
                            .font(.callout)
                        Button("Riseleziona") { presence.reselect(device, with: replacement) }
                    }
                }
            }
            Stepper(value: Binding(get: { presence.configuration.threshold }, set: { presence.setThreshold($0) }),
                    in: PresenceConfiguration.thresholdRange) {
                Text("Vicino se il segnale medio dell’ultimo minuto è almeno \(presence.configuration.threshold) dBm")
            }
            Text("I valori più vicini a 0 indicano un segnale più forte: con + devi stare più vicino al Mac, con − basta stare più lontano. Per sceglierla, lascia l’iPhone o l’Apple Watch sulla scrivania per un minuto e annota il segnale; poi lascialo un minuto nella stanza accanto, torna al Mac e leggi il valore. Scegli un numero a metà fra i due.")
                .font(.caption).foregroundStyle(.secondary)
            Stepper(value: Binding(get: { delayMinutes }, set: { presence.setAbsenceDelay(minutes: $0) }),
                    in: PresenceMonitor.delayMinutes) {
                Text("Assente dopo \(delayMinutes == 1 ? "1 minuto" : "\(delayMinutes) minuti") senza nessun dispositivo scelto vicino")
            }
            Text(status).font(.callout)
        }
        .onAppear { presence.setListing(true) }
        .onDisappear { presence.setListing(false) }
    }

    private var delayMinutes: Int { Int(presence.configuration.absenceDelay / 60) }

    private var status: String {
        guard !presence.configuration.devices.isEmpty else { return "Nessun dispositivo scelto." }
        switch (presence.state.isPresent, presence.state.since) {
        case (true, let since?):
            return "Sei vicino al Mac da \(Self.moment(since))."
        case (false, let since?):
            return "Non sei vicino al Mac da \(Self.moment(since))."
        default:
            return "Non ancora rilevato vicino al Mac."
        }
    }

    /// The time alone today, with the day otherwise.
    private static func moment(_ date: Date) -> String {
        Calendar.current.isDateInToday(date)
            ? "oggi alle \(date.formatted(date: .omitted, time: .shortened))"
            : date.formatted(date: .abbreviated, time: .shortened)
    }
}
