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
                    Text("Pubblica temperatura, umidità e ora della lettura su PWSweather ogni 15 minuti. La posizione della stazione configurata sul sito è pubblica.")
                        .font(.callout).foregroundStyle(.secondary)
                    if sharing.configuration.isEnabled && !isSelected {
                        Text("La condivisione è assegnata a un altro termometro. Salva e abilita per usare questo al suo posto.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    TextField("Identificativo stazione PWSweather", text: $stationID)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel("Identificativo stazione PWSweather")
                    SecureField("Chiave API della stazione", text: $apiKey)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel("Chiave API PWSweather")
                    Text("La chiave viene salvata nel Portachiavi. Lascia il campo vuoto per mantenere quella già salvata per questa stazione.")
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
                        Link("Apri PWSweather", destination: URL(string: "https://www.pwsweather.com/")!)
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
            Label("PWSweather · \(isActive ? "attiva" : "disattivata")", systemImage: "icloud.and.arrow.up")
        }
        .onAppear {
            if isSelected { stationID = sharing.configuration.stationID }
        }
    }
}
