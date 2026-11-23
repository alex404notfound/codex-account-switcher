import Foundation
#if os(Windows)
import SwitcherPlatform
#else
import CryptoKit
#endif

/// Bootstrap Desktop's native account archives instead of swapping project lists ourselves.
/// Desktop 26.1103 initializes this marker only during its own in-app account switch;
/// replacing auth.json alone otherwise leaves legacy project globals shared by all logins.
enum DesktopAccountState {
    static let ownerKey = "electron-account-renderer-state-v1"

    /// Nil means no change is needed. Never rewrite existing native archives.
    static func preparingHandoff(state: Data, credential: Data?) throws -> Data? {
        guard var document = try? JSONSerialization.jsonObject(with: state) as? [String: Any] else {
            throw AccountStoreError.desktopProjectStateInvalid
        }
        if let existing = document[ownerKey] {
            guard let archive = existing as? [String: Any],
                  archive["owner"] is String || archive["owner"] is NSNull,
                  let inactive = archive["inactive"] as? [String: Any],
                  inactive.values.allSatisfy({ value in
                      guard let entry = value as? [String: Any] else { return false }
                      return entry["atoms"] is [String: Any] && entry["globals"] is [String: Any]
                  }) else {
                throw AccountStoreError.desktopProjectStateInvalid
            }
            return nil
        }
        // An empty state has no projects to transfer. Do not invent an owner for signed-out
        // or legacy credentials; associating existing state with the incoming login loses it.
        guard !document.isEmpty else { return nil }
        guard let credential,
              let principal = try CredentialIdentity.rendererAccountPrincipal(credential) else {
            throw AccountStoreError.desktopProjectOwnerUnavailable
        }
        let principalJSON = try JSONSerialization.data(
            withJSONObject: [principal.userID, principal.accountID], options: [.withoutEscapingSlashes]
        )
        document[ownerKey] = ["owner": try ownerHash(principalJSON), "inactive": [:]] as [String: Any]
        return try JSONSerialization.data(withJSONObject: document, options: [.sortedKeys, .withoutEscapingSlashes])
    }

    private static func ownerHash(_ bytes: Data) throws -> String {
        #if os(Windows)
        var digest = [UInt8](repeating: 0, count: 32)
        let error = bytes.withUnsafeBytes { buffer in
            switcher_sha256(buffer.baseAddress, buffer.count, &digest)
        }
        guard error == 0 else { throw AccountStoreError.desktopProjectOwnerUnavailable }
        #else
        let digest = SHA256.hash(data: bytes)
        #endif
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}
