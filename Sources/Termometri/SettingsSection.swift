// ABOUTME: The sections of the settings window, with their titles and symbols, in sidebar order
// ABOUTME: Also decides which section a thermometer window's "Impostazioni…" button opens
import Foundation

enum SettingsSection: String, CaseIterable, Identifiable {
    case pwsweather, windy, weather, dirigera, presence, heater

    var id: Self { self }

    var title: String {
        switch self {
        case .pwsweather: return "PWSweather"
        case .windy: return "Windy.com"
        case .weather: return "Meteo"
        case .dirigera: return "DIRIGERA"
        case .presence: return "Presenza"
        case .heater: return "Termoventilatore"
        }
    }

    var symbol: String {
        switch self {
        case .pwsweather: return "icloud.and.arrow.up"
        case .windy: return "wind"
        case .weather: return "cloud.sun"
        case .dirigera: return "house"
        case .presence: return "iphone.radiowaves.left.and.right"
        case .heater: return "heater.vertical"
        }
    }

    /// The section of what the thermometer window shows: the heater rule it leads, the service it is shared on (Windy
    /// only if it is shared there alone), otherwise where a thermometer in its place can be used.
    static func forThermometer(isOutdoor: Bool, sharedOn: [WeatherService], leads: Bool) -> SettingsSection {
        if leads { return .heater }
        if sharedOn == [.windy] { return .windy }
        if !sharedOn.isEmpty || isOutdoor { return .pwsweather }
        return .heater
    }
}
