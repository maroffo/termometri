// ABOUTME: Keeps the WeatherKit private key (the text of the .p8 file) in the macOS Keychain
// ABOUTME: One item per Mac: service local.max.Termometri.weatherkit, account "private-key"; never in the preferences
import Foundation
import LocalAuthentication
import Security

protocol WeatherKeyStoring {
    func read() throws -> String?
    func save(_ pem: String) throws
    func delete() throws
}

enum WeatherKeyError: Error, LocalizedError {
    case unavailable, saveFailed, deleteFailed

    var errorDescription: String? {
        switch self {
        case .unavailable:
            return "Impossibile leggere la chiave WeatherKit dal Portachiavi. Scegli di nuovo il file .p8."
        case .saveFailed:
            return "Impossibile salvare la chiave WeatherKit nel Portachiavi. Consenti l’accesso a Termometri e riprova."
        case .deleteFailed:
            return "Impossibile cancellare la chiave WeatherKit dal Portachiavi. Riprova, oppure eliminala da Accesso Portachiavi (servizio \(WeatherKeychain.service))."
        }
    }
}

struct WeatherKeychain: WeatherKeyStoring {
    static let service = "local.max.Termometri.weatherkit"

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: Self.service,
         kSecAttrAccount as String: "private-key"]
    }

    func read() throws -> String? {
        var query = query
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        let context = LAContext()
        context.interactionNotAllowed = true
        query[kSecUseAuthenticationContext as String] = context
        var item: CFTypeRef?
        let result = SecItemCopyMatching(query as CFDictionary, &item)
        if result == errSecItemNotFound { return nil }
        guard result == errSecSuccess, let data = item as? Data, let pem = String(data: data, encoding: .utf8) else {
            throw WeatherKeyError.unavailable
        }
        return pem
    }

    func save(_ pem: String) throws {
        let values = [kSecValueData as String: Data(pem.utf8)]
        let result = SecItemUpdate(query as CFDictionary, values as CFDictionary)
        if result == errSecItemNotFound {
            var item = query.merging(values) { _, new in new }
            item[kSecAttrLabel as String] = "Termometri · WeatherKit"
            guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { throw WeatherKeyError.saveFailed }
        } else if result != errSecSuccess {
            throw WeatherKeyError.saveFailed
        }
    }

    func delete() throws {
        let result = SecItemDelete(query as CFDictionary)
        guard result == errSecSuccess || result == errSecItemNotFound else { throw WeatherKeyError.deleteFailed }
    }
}
