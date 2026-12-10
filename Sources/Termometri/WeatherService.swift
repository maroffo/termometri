// ABOUTME: The weather services an outdoor thermometer can be shared with, and their names, credential and setup link
// ABOUTME: Kept apart from the sharing code so plain values like the settings sections can use it without the Keychain
import Foundation

enum WeatherService: String {
    case pwsweather, windy

    var title: String { self == .windy ? "Windy.com" : "PWSweather" }
    var credential: String { self == .windy ? "Password della stazione" : "Chiave API della stazione" }
    var setupURL: URL {
        URL(string: self == .windy ? "https://stations.windy.com/" : "https://www.pwsweather.com/")!
    }
}
