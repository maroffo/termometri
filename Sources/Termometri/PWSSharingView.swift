import SwiftUI
import ThermometerCore

private typealias SharingViewState<Value> = SwiftUI.State<Value>

struct PWSSharingView: View {
    @ObservedObject var sharing: PWSSharing
    let sensor: SensorSnapshot
    @SharingViewState private var stationID = ""
    @SharingViewState private var apiKey = ""
    @SharingViewState private var feedback: String?

    private var isSelected: Bool { sharing.configuration.sensorID == sensor.id }
    private var isActive: Bool { isSelected && sharing.configuration.isEnabled }

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                if sensor.placement != .outdoor {
                    Text("La condivisione è disponibile per i termometri impostati come Esterno.")
                        .font(.callout).foregroundStyle(.secondary)
                } else {
                    Text("Pubblica temperatura, umidità e ora della lettura su \(sharing.service.title) ogni 15 minuti. La posizione della stazione è visibile sul sito.")
                        .font(.callout).foregroundStyle(.secondary)
                    if sharing.configuration.isEnabled && !isSelected {
                        Text("La condivisione è assegnata a un altro termometro. Salva e abilita per usare questo al suo posto.")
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
                            if sharing.saveAndEnable(sensor: sensor, stationID: stationID, apiKey: apiKey) {
                                apiKey = ""
                                feedback = nil
                            } else {
                                feedback = sharing.message
                            }
                        }
                        .disabled(stationID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        if isActive {
                            Button("Disattiva condivisione") { sharing.disable() }
                        }
                        Spacer()
                        Link("Apri \(sharing.service.title)", destination: sharing.service.setupURL)
                    }
                    if let feedback, !isSelected, sharing.configuration.sensorID != nil {
                        Text(feedback).font(.callout).foregroundStyle(.orange)
                    }
                    if isSelected || sharing.configuration.sensorID == nil {
                        HStack {
                            if sharing.isSending { ProgressView().controlSize(.small) }
                            Text(sharing.message).font(.callout)
                        }
                        if let last = sharing.configuration.lastSuccessAt {
                            Text("Ultimo invio riuscito: \(last.formatted(date: .abbreviated, time: .shortened))")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            Label("\(sharing.service.title) · \(isActive ? "attiva" : "disattivata")", systemImage: "icloud.and.arrow.up")
        }
        .onAppear {
            if isSelected { stationID = sharing.configuration.stationID }
        }
    }
}
