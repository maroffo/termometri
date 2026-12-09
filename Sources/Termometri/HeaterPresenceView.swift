// ABOUTME: Presence part of the "Termoventilatore" section: choice of iPhone and Apple Watch, signal threshold, absence delay
// ABOUTME: Lists nearby named Apple devices with their live signal and says whether the user counts as near the Mac now
import SwiftUI
import ThermometerCore

struct HeaterPresenceView: View {
    @ObservedObject var presence: PresenceMonitor

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Presenza").font(.headline)
            Text("Scegli il tuo iPhone o Apple Watch: Termometri ne ascolta il segnale Bluetooth, senza collegarsi, per capire se sei vicino al Mac. Compaiono solo i dispositivi del tuo account Apple.")
                .font(.caption).foregroundStyle(.secondary)
            if let message = presence.bluetoothMessage {
                Text(message).font(.callout).foregroundStyle(.orange)
            }
            if presence.nearby.isEmpty {
                Text("Nessun iPhone o Apple Watch del tuo account nelle vicinanze.")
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
                        Text("\(device.name) non si sente più, ma ne sento uno con lo stesso nome: dopo un aggiornamento di macOS l’identificativo può cambiare.")
                            .font(.callout)
                        Button("Riseleziona") { presence.reselect(device, with: replacement) }
                    }
                }
            }
            Stepper(value: Binding(get: { presence.configuration.threshold }, set: { presence.setThreshold($0) }),
                    in: PresenceMonitor.thresholdRange) {
                Text("Vicino se il segnale medio dell’ultimo minuto è almeno \(presence.configuration.threshold) dBm")
            }
            Stepper(value: Binding(get: { Int(presence.configuration.absenceDelay / 60) },
                                   set: { presence.setAbsenceDelay(minutes: $0) }),
                    in: PresenceMonitor.delayMinutes) {
                Text("Assente dopo \(Int(presence.configuration.absenceDelay / 60)) minuti senza dispositivi vicini")
            }
            Text("Per scegliere la soglia, guarda il segnale qui sopra mentre sei alla scrivania e poi dalla stanza accanto, e scegli un valore a metà.")
                .font(.caption).foregroundStyle(.secondary)
            Text(status).font(.callout)
        }
        .onAppear { presence.setListing(true) }
        .onDisappear { presence.setListing(false) }
    }

    private var status: String {
        guard !presence.configuration.devices.isEmpty else { return "Nessun dispositivo scelto." }
        switch (presence.state.isPresent, presence.state.since) {
        case (true, let since?):
            return "Sei vicino al Mac dalle \(since.formatted(date: .omitted, time: .shortened))."
        case (false, let since?):
            return "Non sei vicino al Mac dalle \(since.formatted(date: .omitted, time: .shortened))."
        default:
            return "Non ancora rilevato vicino al Mac."
        }
    }
}
