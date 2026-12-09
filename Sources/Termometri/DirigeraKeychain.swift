// ABOUTME: Keeps the DIRIGERA access token in the macOS Keychain, never in the preferences
// ABOUTME: One item per Mac: service local.max.Termometri.dirigera, account "token"
import Foundation
import LocalAuthentication
import Security

protocol DirigeraTokenStoring {
    func read() throws -> String?
    func save(_ token: String) throws
    func delete() throws
}

enum DirigeraTokenError: Error, LocalizedError {
    case unavailable
    case missing
    case deleteFailed

    var errorDescription: String? {
        switch self {
        case .unavailable:
            return "Impossibile accedere al token del DIRIGERA nel Portachiavi. Consenti l’accesso a Termometri o premi Abbina di nuovo."
        case .missing:
            return "Il token del DIRIGERA non è più nel Portachiavi. Premi Abbina di nuovo."
        case .deleteFailed:
            return "Impossibile cancellare il token del DIRIGERA dal Portachiavi. Riprova, oppure eliminalo da Accesso Portachiavi (servizio local.max.Termometri.dirigera)."
        }
    }
}

struct DirigeraKeychain: DirigeraTokenStoring {
    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "local.max.Termometri.dirigera",
         kSecAttrAccount as String: "token"]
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
        guard result == errSecSuccess, let data = item as? Data,
              let token = String(data: data, encoding: .utf8) else { throw DirigeraTokenError.unavailable }
        return token
    }

    func save(_ token: String) throws {
        let values = [kSecValueData as String: Data(token.utf8)]
        let result = SecItemUpdate(query as CFDictionary, values as CFDictionary)
        if result == errSecItemNotFound {
            var item = query.merging(values) { _, new in new }
            item[kSecAttrLabel as String] = "Termometri · DIRIGERA"
            guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { throw DirigeraTokenError.unavailable }
        } else if result != errSecSuccess {
            throw DirigeraTokenError.unavailable
        }
    }

    func delete() throws {
        let result = SecItemDelete(query as CFDictionary)
        guard result == errSecSuccess || result == errSecItemNotFound else { throw DirigeraTokenError.deleteFailed }
    }
}
