// ABOUTME: Keeps the DIRIGERA token in the macOS Keychain together with the host and certificate it belongs to
// ABOUTME: One item per Mac: service local.max.Termometri.dirigera, account "token"; the preferences hold only a copy for display
import Foundation
import LocalAuthentication
import Security

/// The token and the hub it was issued by. Stored as one Keychain item, so editing the preferences cannot
/// send the token to another address or certificate.
struct DirigeraSecret: Codable, Equatable {
    let token: String
    let host: String
    let certificateSHA256: String
}

protocol DirigeraTokenStoring {
    func read() throws -> DirigeraSecret?
    func save(_ secret: DirigeraSecret) throws
    func delete() throws
}

enum DirigeraTokenError: Error, LocalizedError {
    case unavailable
    case saveFailed
    case missing
    case deleteFailed

    var errorDescription: String? {
        switch self {
        case .unavailable:
            return "Impossibile leggere il token del DIRIGERA dal Portachiavi. Consenti l’accesso a Termometri o premi Abbina di nuovo."
        case .saveFailed:
            return "Impossibile salvare il token del DIRIGERA nel Portachiavi. Consenti l’accesso a Termometri e ripeti l’abbinamento."
        case .missing:
            return "Il token del DIRIGERA non è più nel Portachiavi. Premi Abbina di nuovo."
        case .deleteFailed:
            return "Impossibile cancellare il token del DIRIGERA dal Portachiavi. Riprova, oppure eliminalo da Accesso Portachiavi (servizio \(DirigeraKeychain.service))."
        }
    }
}

struct DirigeraKeychain: DirigeraTokenStoring {
    static let service = "local.max.Termometri.dirigera"

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: Self.service,
         kSecAttrAccount as String: "token"]
    }

    func read() throws -> DirigeraSecret? {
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
              let secret = try? JSONDecoder().decode(DirigeraSecret.self, from: data) else {
            throw DirigeraTokenError.unavailable
        }
        return secret
    }

    func save(_ secret: DirigeraSecret) throws {
        guard let data = try? JSONEncoder().encode(secret) else { throw DirigeraTokenError.saveFailed }
        let values = [kSecValueData as String: data]
        let result = SecItemUpdate(query as CFDictionary, values as CFDictionary)
        if result == errSecItemNotFound {
            var item = query.merging(values) { _, new in new }
            item[kSecAttrLabel as String] = "Termometri · DIRIGERA"
            guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { throw DirigeraTokenError.saveFailed }
        } else if result != errSecSuccess {
            throw DirigeraTokenError.saveFailed
        }
    }

    func delete() throws {
        let result = SecItemDelete(query as CFDictionary)
        guard result == errSecSuccess || result == errSecItemNotFound else { throw DirigeraTokenError.deleteFailed }
    }
}
