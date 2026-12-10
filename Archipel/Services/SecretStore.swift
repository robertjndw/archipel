import Foundation
import Security

/// Where the secret values of MCP servers (environment variables and headers) are kept, as one
/// dictionary keyed by `MCPServerConfig.secretKey(for:)`.
protocol SecretStore: Sendable {
    func load() throws -> [String: String]
    func save(_ secrets: [String: String]) throws
}

enum SecretStoreFactory {
    /// The Keychain, except in the UI test build, which must never touch the login keychain.
    static func live(supportDirectory: URL) -> any SecretStore {
        #if UITESTS
        FileSecretStore(url: supportDirectory.appending(path: "mcp-secrets.json"))
        #else
        KeychainSecretStore()
        #endif
    }
}

struct SecretStoreError: LocalizedError {
    var operation: String
    var status: OSStatus

    var errorDescription: String? {
        let text = SecCopyErrorMessageString(status, nil) as String? ?? String(localized: "error \(status)")
        return String(localized: "Couldn't \(operation) the Keychain: \(text)")
    }
}

/// One generic password item holds every secret as JSON. One item means a locally built, ad hoc
/// signed app is asked for access at most once, instead of once per value.
struct KeychainSecretStore: SecretStore {
    private var service: String {
        "\(Bundle.main.bundleIdentifier ?? "Archipel").mcp-secrets"
    }

    private var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "all",
        ]
    }

    func load() throws -> [String: String] {
        var request = query
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return [:] }
        guard status == errSecSuccess else { throw SecretStoreError(operation: String(localized: "read", comment: "Fills in: Couldn't read the Keychain"), status: status) }
        guard let data = result as? Data else { return [:] }
        return (try? JSONDecoder().decode([String: String].self, from: data)) ?? [:]
    }

    func save(_ secrets: [String: String]) throws {
        if secrets.isEmpty {
            let status = SecItemDelete(query as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else {
                throw SecretStoreError(operation: String(localized: "write to", comment: "Fills in: Couldn't write to the Keychain"), status: status)
            }
            return
        }
        let data = try JSONEncoder().encode(secrets)
        let update = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if update == errSecSuccess { return }
        guard update == errSecItemNotFound else { throw SecretStoreError(operation: String(localized: "write to", comment: "Fills in: Couldn't write to the Keychain"), status: update) }
        var add = query
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let status = SecItemAdd(add as CFDictionary, nil)
        guard status == errSecSuccess else { throw SecretStoreError(operation: String(localized: "write to", comment: "Fills in: Couldn't write to the Keychain"), status: status) }
    }
}

/// For the UI test build only. 0600 so a leftover test file is no more exposed than the Keychain.
struct FileSecretStore: SecretStore {
    var url: URL

    func load() throws -> [String: String] {
        guard let data = try? Data(contentsOf: url) else { return [:] }
        return (try? JSONDecoder().decode([String: String].self, from: data)) ?? [:]
    }

    func save(_ secrets: [String: String]) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(secrets)
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}

/// For previews and tests.
final class MemorySecretStore: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var secrets: [String: String]
    /// Set to make `save` fail, to see the error path.
    private var failure: (any Error)?

    init(_ secrets: [String: String] = [:], failure: (any Error)? = nil) {
        self.secrets = secrets
        self.failure = failure
    }

    func load() throws -> [String: String] {
        lock.withLock { secrets }
    }

    func save(_ new: [String: String]) throws {
        try lock.withLock {
            if let failure { throw failure }
            secrets = new
        }
    }
}
