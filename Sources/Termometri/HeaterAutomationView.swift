// ABOUTME: "Termoventilatore" section of an indoor sensor's detail: pairing with the DIRIGERA hub and choice of the outlet
// ABOUTME: Shows the outlet state and power as the hub reports them; it never switches the outlet
import SwiftUI
import ThermometerCore

private typealias HeaterViewState<Value> = SwiftUI.State<Value>

struct HeaterAutomationView: View {
    @ObservedObject var connection: DirigeraConnection
    @HeaterViewState private var host = ""

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                Text("Collega Termometri al hub IKEA DIRIGERA per controllare la presa del termoventilatore. Il collegamento resta nella rete di casa, senza cloud.")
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
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            Label("Termoventilatore · \(connection.isPaired ? "DIRIGERA abbinato" : "non collegato")",
                  systemImage: "heater.vertical")
        }
        .onAppear {
            if connection.isPaired, connection.devices.isEmpty { connection.refresh() }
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
        if let outlet = connection.outlet {
            Text(status(of: outlet)).font(.callout)
        } else if connection.configuration.outletID != nil, !connection.devices.isEmpty {
            Text("La presa scelta non è più nel DIRIGERA. Scegline un’altra.")
                .font(.callout).foregroundStyle(.orange)
        }
        HStack {
            Button("Aggiorna") { connection.refresh() }
                .disabled(connection.isLoading)
            Spacer()
            Button("Dimentica il DIRIGERA") { connection.forget() }
        }
    }

    private func status(of outlet: DirigeraDevice) -> String {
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
}
