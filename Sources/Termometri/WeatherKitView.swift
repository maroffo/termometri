// ABOUTME: Meteo section of the settings: WeatherKit identifiers, the .p8 key, the Mac's position, status and Apple's attribution
// ABOUTME: The key goes from the chosen file to the Keychain; the identifiers and the rounded position to the preferences
import AppKit
import SwiftUI
import ThermometerCore
import UniformTypeIdentifiers

private typealias WeatherViewState<Value> = SwiftUI.State<Value>

struct WeatherKitView: View {
    @ObservedObject var weather: AppleWeather
    @WeatherViewState private var teamID = ""
    @WeatherViewState private var serviceID = ""
    @WeatherViewState private var keyID = ""

    private var isBusy: Bool { weather.isFetching || weather.isLocating }
    private var fieldsFilled: Bool {
        WeatherKitCredentials(teamID: teamID, serviceID: serviceID, keyID: keyID).isComplete
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Mostra temperatura e umidità di Apple Meteo nei grafici delle 24 ore dei termometri esterni, con la previsione delle 12 ore successive, e le salva ogni ora nello storico insieme a nuvolosità, vento e pioggia.")
                .font(.callout).foregroundStyle(.secondary)
            Text("Serve un'iscrizione all'Apple Developer Program: un App ID con WeatherKit spuntato in App Services, un Services ID e una chiave con WeatherKit (file .p8).")
                .font(.callout).foregroundStyle(.secondary)
            TextField("Team ID", text: $teamID).textFieldStyle(.roundedBorder)
            TextField("Services ID", text: $serviceID).textFieldStyle(.roundedBorder)
            TextField("ID della chiave", text: $keyID).textFieldStyle(.roundedBorder)
            HStack {
                Label(weather.hasKey ? "Chiave privata nel Portachiavi" : "Nessuna chiave privata",
                      systemImage: weather.hasKey ? "key.fill" : "key")
                Spacer()
                Button("Scegli la chiave .p8…") { chooseKey() }
            }
            HStack {
                Label(position, systemImage: "location")
                Spacer()
                Button("Usa la posizione del Mac") { Task { await weather.locate() } }
                    .disabled(weather.isLocating)
            }
            Text("La posizione viene arrotondata a circa un chilometro prima di salvarla e di inviarla ad Apple.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("Salva e abilita") { _ = weather.saveAndEnable(teamID: teamID, serviceID: serviceID, keyID: keyID) }
                    .disabled(!fieldsFilled || isBusy)
                if weather.configuration.isEnabled {
                    Button("Disattiva") { weather.disable() }
                }
                Spacer()
                if weather.hasKey {
                    Button("Dimentica la chiave") { weather.forgetKey() }
                }
            }
            HStack {
                if isBusy { ProgressView().controlSize(.small) }
                Text(weather.message).font(.callout)
            }
            if let last = weather.configuration.lastSuccessAt {
                Text("Ultimo aggiornamento riuscito: \(last.formatted(date: .abbreviated, time: .shortened))")
                    .font(.caption).foregroundStyle(.secondary)
            }
            WeatherAttribution()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onAppear {
            teamID = weather.configuration.credentials.teamID
            serviceID = weather.configuration.credentials.serviceID
            keyID = weather.configuration.credentials.keyID
        }
    }

    private var position: String {
        guard let location = weather.configuration.location else { return "Nessuna posizione" }
        let number = FloatingPointFormatStyle<Double>.number.precision(.fractionLength(2))
        return "\(abs(location.latitude).formatted(number))° \(location.latitude < 0 ? "S" : "N"), "
            + "\(abs(location.longitude).formatted(number))° \(location.longitude < 0 ? "O" : "E")"
    }

    private func chooseKey() {
        let panel = NSOpenPanel()
        panel.title = "Chiave WeatherKit"
        panel.message = "Scegli il file .p8 scaricato dal sito Apple Developer."
        panel.allowedContentTypes = [UTType(filenameExtension: "p8") ?? .data]
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        // An unreadable file reaches importKey as empty text, which it rejects with its own message.
        weather.importKey(pem: (try? String(contentsOf: url, encoding: .utf8)) ?? "")
    }
}

/// The Apple Weather mark and the link to the other data sources, required next to Apple's data.
struct WeatherAttribution: View {
    var body: some View {
        HStack(spacing: 8) {
            Text(WeatherKit.trademark).font(.callout.weight(.semibold))
            Link("Altre fonti dei dati", destination: WeatherKit.attributionURL).font(.callout)
        }
    }
}
