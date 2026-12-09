// ABOUTME: "Termoventilatore" section of an indoor sensor's detail: DIRIGERA pairing, outlet choice, presence and rule
// ABOUTME: Shows the outlet state and power as the hub reported them at the last refresh; switching is left to HeaterAutomation
import SwiftUI
import ThermometerCore

private typealias HeaterViewState<Value> = SwiftUI.State<Value>

struct HeaterAutomationView: View {
    @ObservedObject var connection: DirigeraConnection
    let presence: PresenceMonitor
    @ObservedObject var heater: HeaterAutomation
    let sensorID: UUID
    @HeaterViewState private var host = ""

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                Text("Collega Termometri all’hub IKEA DIRIGERA per accendere e spegnere la presa del termoventilatore secondo la regola qui sotto. Il collegamento resta nella rete di casa, senza cloud. Hub e presa sono gli stessi per tutti i termometri interni.")
                    .font(.callout).foregroundStyle(.secondary)
                if connection.isPaired {
                    pairedContent
                } else {
                    pairingContent
                }
                HStack {
                    if connection.isPairing || connection.isLoading { ProgressView().controlSize(.small) }
                    Text(connection.message).font(.callout)
                }
                Divider()
                HeaterPresenceView(presence: presence)
                Divider()
                HeaterRuleView(heater: heater, sensorID: sensorID, hasOutlet: connection.configuration.outletID != nil)
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            Label("Termoventilatore · \(connection.isPaired ? "DIRIGERA abbinato" : "DIRIGERA non abbinato")",
                  systemImage: "heater.vertical")
        }
        .onAppear {
            if connection.isPaired, host.isEmpty { host = connection.configuration.host ?? "" }
            if connection.isPaired, connection.devicesFetchedAt == nil { connection.refresh() }
        }
    }

    @ViewBuilder private var pairingContent: some View {
        TextField("Indirizzo del DIRIGERA, per esempio gw2-….local o 192.168.1.19", text: $host)
            .textFieldStyle(.roundedBorder)
            .disabled(connection.isPairing)
            .accessibilityLabel("Indirizzo del DIRIGERA")
        Text("Premi Abbina, poi il pulsante sotto il DIRIGERA entro due minuti. Il token di accesso viene salvato nel Portachiavi.")
            .font(.caption).foregroundStyle(.secondary)
        if connection.isPairing {
            Button("Annulla") { connection.cancelPairing() }
        } else {
            Button("Abbina") { connection.pair(host: host) }
                .disabled(host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    @ViewBuilder private var pairedContent: some View {
        Picker("Presa del termoventilatore", selection: Binding(
            get: { connection.configuration.outletID },
            set: { connection.selectOutlet($0) }
        )) {
            Text("Nessuna").tag(String?.none)
            ForEach(connection.outlets, id: \.id) { outlet in
                Text(outlet.name).tag(Optional(outlet.id))
            }
        }
        .disabled(connection.isPairing || heaterMayBeOn)
        if heaterMayBeOn {
            Text("Con il termoventilatore acceso la presa non si cambia.")
                .font(.caption).foregroundStyle(.secondary)
        } else if heater.outletID != nil, heater.outletID != connection.configuration.outletID {
            Text("La regola segue ancora la presa scelta prima, finché non la vede spenta o non la togli dal DIRIGERA nell’app IKEA.")
                .font(.caption).foregroundStyle(.secondary)
        }
        if let outlet = connection.outlet {
            Text(status(of: outlet)).font(.callout)
        } else if connection.isOutletMissing {
            Text("La presa scelta non è più nel DIRIGERA. Scegline un’altra.")
                .font(.callout).foregroundStyle(.orange)
        }
        if let readAt = ruleReadAt {
            Text("Stato letto dalla regola alle \(readAt.formatted(date: .omitted, time: .shortened)), ogni minuto.")
                .font(.caption).foregroundStyle(.secondary)
        } else if let fetchedAt = connection.devicesFetchedAt {
            Text("Stato letto alle \(fetchedAt.formatted(date: .omitted, time: .shortened)). Premi Aggiorna per rileggerlo.")
                .font(.caption).foregroundStyle(.secondary)
        }
        if let fingerprint = connection.configuration.certificateSHA256 {
            Text("Impronta del certificato del DIRIGERA (SHA-256): \(Self.grouped(fingerprint))")
                .font(.caption.monospaced()).foregroundStyle(.secondary)
                .textSelection(.enabled)
        }
        if let changed = connection.changedCertificate {
            changedCertificateContent(changed)
        }
        TextField("Indirizzo del DIRIGERA", text: $host)
            .textFieldStyle(.roundedBorder)
            .disabled(connection.isPairing || connection.changedCertificate != nil)
            .accessibilityLabel("Indirizzo del DIRIGERA")
        Text("Se il DIRIGERA cambia indirizzo, scrivi quello nuovo e premi Abbina di nuovo: Termometri lo confronta con il certificato abbinato e tiene la presa scelta.")
            .font(.caption).foregroundStyle(.secondary)
        HStack {
            if connection.isPairing {
                Button("Annulla") { connection.cancelPairing() }
            } else {
                Button("Aggiorna") { connection.refresh() }
                    .disabled(connection.isLoading || connection.changedCertificate != nil)
                Button("Abbina di nuovo") { connection.repair(host: host) }
                    .disabled(connection.changedCertificate != nil
                              || host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            Spacer()
            Button("Dimentica il DIRIGERA") {
                connection.forget()
                if !connection.isPaired { heater.forgetHub() }
            }
        }
    }

    /// Both fingerprints side by side: accepting continues the pairing with exactly the new certificate.
    @ViewBuilder private func changedCertificateContent(_ changed: DirigeraConnection.ChangedCertificate) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Il DIRIGERA presenta un certificato diverso", systemImage: "exclamationmark.shield")
                .font(.callout.bold()).foregroundStyle(.orange)
            Text("Abbinato: \(Self.grouped(changed.paired))")
                .font(.caption.monospaced()).textSelection(.enabled)
            Text("Presentato ora: \(Self.grouped(changed.fingerprint))")
                .font(.caption.monospaced()).textSelection(.enabled)
            Text("Accetta solo se hai appena aggiornato o sostituito il DIRIGERA. Se non sai perché il certificato è cambiato, premi Non accettare: potrebbe essere un altro dispositivo della rete che si spaccia per l’hub.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("Accetta il nuovo certificato e abbina") { connection.acceptChangedCertificate() }
                Button("Non accettare") { connection.refuseChangedCertificate() }
            }
        }
    }

    private var heaterMayBeOn: Bool {
        heater.state.session != nil || heater.state.manualSince != nil || heater.outletIsOn == true
    }

    /// The rule's own reading of the chosen outlet, while it reads every minute and when it is newer than the device list.
    private var ruleReadAt: Date? {
        let isReading = heater.configuration.isEnabled || heater.state.session != nil || heater.state.manualSince != nil
        guard isReading, heater.outletID == connection.configuration.outletID, let readAt = heater.outletReadAt,
              readAt > (connection.devicesFetchedAt ?? .distantPast) else {
            return nil
        }
        return readAt
    }

    private func status(of outlet: DirigeraDevice) -> String {
        if ruleReadAt != nil {
            switch heater.outletIsOn {
            case true?: return "Accesa"
            case false?: return "Spenta"
            case nil: return "Stato della presa sconosciuto: vedi il messaggio della regola."
            }
        }
        guard outlet.isReachable else { return "La presa non risponde al DIRIGERA." }
        let state: String
        switch outlet.isOn {
        case true?: state = "Accesa"
        case false?: state = "Spenta"
        case nil: state = "Stato sconosciuto"
        }
        guard let power = connection.meter?.activePower else { return state }
        return "\(state) · \(power.formatted(.number.precision(.fractionLength(0)))) W"
    }

    /// 64 hex digits in groups of four, easier to compare by eye.
    private static func grouped(_ fingerprint: String) -> String {
        stride(from: 0, to: fingerprint.count, by: 4).map { offset in
            let start = fingerprint.index(fingerprint.startIndex, offsetBy: offset)
            let end = fingerprint.index(start, offsetBy: 4, limitedBy: fingerprint.endIndex) ?? fingerprint.endIndex
            return String(fingerprint[start..<end])
        }.joined(separator: " ")
    }
}
