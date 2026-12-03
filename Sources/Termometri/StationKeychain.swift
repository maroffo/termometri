import Foundation
import LocalAuthentication
import Security

protocol StationKeyStoring {
    func read(stationID: String) throws -> String?
    func save(_ key: String, stationID: String) throws
}

enum StationKeyError: Error, LocalizedError {
    case unavailable
    var errorDescription: String? { "Impossibile accedere alla chiave nel Portachiavi. Inserisci la chiave o consenti l’accesso a Termometri." }
}

struct StationKeychain: StationKeyStoring {
    let service: WeatherService

    private func query(stationID: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "local.max.Termometri.\(service.rawValue)",
         kSecAttrAccount as String: stationID]
    }

    func read(stationID: String) throws -> String? {
        var query = query(stationID: stationID)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        let context = LAContext()
        context.interactionNotAllowed = true
        query[kSecUseAuthenticationContext as String] = context
        var item: CFTypeRef?
        let result = SecItemCopyMatching(query as CFDictionary, &item)
        if result == errSecItemNotFound { return nil }
        guard result == errSecSuccess, let data = item as? Data,
              let key = String(data: data, encoding: .utf8) else { throw StationKeyError.unavailable }
        return key
    }

    func save(_ key: String, stationID: String) throws {
        let query = query(stationID: stationID)
        let values = [kSecValueData as String: Data(key.utf8)]
        let result = SecItemUpdate(query as CFDictionary, values as CFDictionary)
        if result == errSecItemNotFound {
            var item = query.merging(values) { _, new in new }
            item[kSecAttrLabel as String] = "Termometri · \(service.title) · \(stationID)"
            guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { throw StationKeyError.unavailable }
        } else if result != errSecSuccess {
            throw StationKeyError.unavailable
        }
    }
}
