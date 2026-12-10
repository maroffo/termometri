// ABOUTME: PWSweather or Windy section of the settings: which outdoor thermometer to share, station and credentials
// ABOUTME: Saving with a thermometer moves the sharing there; the credentials go to the Keychain, never to the preferences
import SwiftUI
import ThermometerCore

private typealias SharingViewState<Value> = SwiftUI.State<Value>

struct PWSSharingView: View {
    @ObservedObject var sharing: PWSSharing
    let sensors: [SensorSnapshot]
    @SharingViewState private var sensorID: UUID?
    @SharingViewState private var stationID = ""
    @SharingViewState private var apiKey = ""
    /// The message of the last failed save, shown in orange while it is still the sharing's message.
    @SharingViewState private var failure: String?

    private var outdoor: [SensorSnapshot] { sensors.filter { $0.placement == .outdoor } }
    private var selection: UUID? { sharing.proposedSensor(among: sensors, preferring: sensorID) }
    private var chosen: SensorSnapshot? { outdoor.first { $0.id == selection } }
    private var shared: SensorSnapshot? {
        guard sharing.configuration.isEnabled else { return nil }
        return sensors.first { $0.id == sharing.configuration.sensorID }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Pubblica temperatura, umidità e ora della lettura di un termometro esterno su \(sharing.service.title) ogni 15 minuti. La posizione della stazione è visibile sul sito.")
                .font(.callout).foregroundStyle(.secondary)
            if outdoor.isEmpty {
                Text("Nessun termometro esterno: apri un termometro dal pannello e nel suo dettaglio imposta Posizione su Esterno.")
                    .font(.callout)
            } else {
                Picker("Termometro", selection: Binding(get: { selection }, set: { sensorID = $0 })) {
                    ForEach(outdoor, id: \.id) { sensor in
                        Text(sensor.displayName).tag(Optional(sensor.id))
                    }
                }
                .frame(maxWidth: 320)
                if let shared, shared.id != selection {
                    Text("Ora la condivisione usa \(shared.displayName). Salva e abilita per usare questo al suo posto.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                TextField("Identificativo stazione \(sharing.service.title)", text: $stationID)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("Identificativo stazione \(sharing.service.title)")
                SecureField(sharing.service.credential, text: $apiKey)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("\(sharing.service.credential) \(sharing.service.title)")
                Text("Le credenziali vengono salvate nel Portachiavi. Lascia il campo vuoto per mantenere quelle già salvate per questa stazione.")
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    Button("Salva e abilita") {
                        guard let chosen else { return }
                        if sharing.saveAndEnable(sensor: chosen, stationID: stationID, apiKey: apiKey) {
                            apiKey = ""
                            failure = nil
                        } else {
                            failure = sharing.message
                        }
                    }
                    .disabled(chosen == nil || stationID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    if sharing.configuration.isEnabled {
                        Button("Disattiva condivisione") { sharing.disable() }
                    }
                    Spacer()
                    Link("Apri \(sharing.service.title)", destination: sharing.service.setupURL)
                }
            }
            HStack {
                if sharing.isSending { ProgressView().controlSize(.small) }
                Text(sharing.message).font(.callout)
                    .foregroundStyle(sharing.message == failure ? Color.orange : Color.primary)
            }
            if let last = sharing.configuration.lastSuccessAt {
                Text("Ultimo invio riuscito: \(last.formatted(date: .abbreviated, time: .shortened))")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onAppear { stationID = sharing.configuration.stationID }
    }
}
