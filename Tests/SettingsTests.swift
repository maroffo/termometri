// ABOUTME: Tests for the settings sections: which one a thermometer window's "Impostazioni…" button opens
// ABOUTME: Pure values only, no window, no preferences, no network
import Foundation

private struct SettingsTestFailure: Error, CustomStringConvertible {
    let description: String
}

private func check(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw SettingsTestFailure(description: message) }
}

@main
struct SettingsTests {
    static func main() {
        do {
            try thermometerSection()
            try sidebar()
            print("2 test impostazioni superati, nessuna finestra e nessuna preferenza.")
        } catch {
            fputs("Test impostazioni fallito: \(error)\n", stderr)
            exit(1)
        }
    }

    /// The weather sits with the other online services, before the house's devices.
    static func sidebar() throws {
        try check(SettingsSection.allCases == [.pwsweather, .windy, .weather, .dirigera, .presence, .heater],
                  "Ordine della barra laterale")
        try check(SettingsSection.weather.title == "Meteo", "Titolo della sezione Meteo")
    }

    /// The button opens the section of what the window's labels show, and otherwise where the thermometer could be used.
    static func thermometerSection() throws {
        typealias Section = SettingsSection
        try check(Section.forThermometer(isOutdoor: true, sharedOn: [], leads: false) == .pwsweather,
                  "Esterno non condiviso: PWSweather")
        try check(Section.forThermometer(isOutdoor: false, sharedOn: [], leads: false) == .heater,
                  "Interno: Termoventilatore")
        try check(Section.forThermometer(isOutdoor: true, sharedOn: [.windy], leads: false) == .windy,
                  "Condiviso solo su Windy: Windy")
        try check(Section.forThermometer(isOutdoor: true, sharedOn: [.pwsweather], leads: false) == .pwsweather,
                  "Condiviso su PWSweather: PWSweather")
        try check(Section.forThermometer(isOutdoor: true, sharedOn: [.pwsweather, .windy], leads: false) == .pwsweather,
                  "Condiviso su entrambi: PWSweather")
        try check(Section.forThermometer(isOutdoor: true, sharedOn: [.windy, .pwsweather], leads: false) == .pwsweather,
                  "Condiviso su entrambi, in un altro ordine: PWSweather")
        try check(Section.forThermometer(isOutdoor: false, sharedOn: [.pwsweather], leads: false) == .pwsweather,
                  "Condiviso ma non più esterno: la sezione del servizio")
        try check(Section.forThermometer(isOutdoor: false, sharedOn: [.windy], leads: false) == .windy,
                  "Condiviso solo su Windy ma non più esterno: Windy")
        try check(Section.forThermometer(isOutdoor: true, sharedOn: [.windy], leads: true) == .heater,
                  "Esterno che comanda il termoventilatore: Termoventilatore")
        try check(Section.forThermometer(isOutdoor: true, sharedOn: [], leads: true) == .heater,
                  "Esterno non condiviso che comanda il termoventilatore: Termoventilatore")
        try check(Section.forThermometer(isOutdoor: false, sharedOn: [.pwsweather], leads: true) == .heater,
                  "Interno ancora condiviso che comanda il termoventilatore: Termoventilatore")
        try check(Section.forThermometer(isOutdoor: true, sharedOn: [.pwsweather, .windy], leads: true) == .heater,
                  "Condiviso su entrambi e alla guida del termoventilatore: Termoventilatore")
    }
}
