import Foundation
#if os(Windows)
import SwitcherPlatform
#endif

struct RendererAccountPrincipal: Equatable, Sendable {
    let userID: String
    let accountID: String
}

// Identity metadata labels a local login; Codex still authenticates with the service.
public struct CredentialIdentity: CodexIdentityReading {
    public init() {}

    public func readIdentity(profileHome: URL) async throws -> AccountIdentity {
        try Task.checkCancellation()
        guard let identity = try Self.read(from: profileHome) else {
            throw CodexClientError.identityUnavailable
        }
        return identity
    }

    static func read(from home: URL) throws -> AccountIdentity? {
        let url = home.appending(path: "auth.json")
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        #if os(Windows)
        guard switcher_check_path(url.path) == 0 else { throw CodexClientError.identityUnavailable }
        #endif
        return try decode(Data(contentsOf: url))
    }

    static func decode(_ data: Data) throws -> AccountIdentity? {
        do {
            let credential = try JSONDecoder().decode(Credential.self, from: data)
            guard let tokens = credential.tokens else { return nil }
            let claims = try tokens.id_token.map(decodeClaims)
            guard let accountID = nonempty(tokens.account_id) ?? nonempty(claims?.auth?.chatgpt_account_id) else {
                return nil
            }
            return AccountIdentity(accountID: accountID, email: nonempty(claims?.email))
        } catch {
            // Decoder diagnostics may contain credential contents. Expose only the failure category.
            throw CodexClientError.identityUnavailable
        }
    }

    /// Desktop scopes renderer state by the authenticated user and workspace, not email.
    /// Prefer the access-token principal used by Desktop; older credentials may provide
    /// the same complete principal in their ID token. Never guess a user ID from email.
    static func rendererAccountPrincipal(_ data: Data) throws -> RendererAccountPrincipal? {
        do {
            let credential = try JSONDecoder().decode(RendererCredential.self, from: data)
            guard let tokens = credential.tokens else { return nil }
            let savedAccountID = try rendererIdentifier(tokens.account_id)
            let accessClaims = try tokens.access_token.map { try decodeToken($0, as: RendererClaims.self) }
            let access = try rendererIdentifiers(accessClaims)
            if let savedAccountID, let accountID = access.accountID, savedAccountID != accountID {
                throw CodexClientError.identityUnavailable
            }
            if let userID = access.userID, let accountID = access.accountID {
                return RendererAccountPrincipal(userID: userID, accountID: accountID)
            }

            let idClaims = try tokens.id_token.map { try decodeToken($0, as: RendererClaims.self) }
            let fallback = try rendererIdentifiers(idClaims)
            if let savedAccountID, let accountID = fallback.accountID, savedAccountID != accountID {
                throw CodexClientError.identityUnavailable
            }
            if let expected = access.accountID, let actual = fallback.accountID, expected != actual {
                throw CodexClientError.identityUnavailable
            }
            if let expected = access.userID, let actual = fallback.userID, expected != actual {
                throw CodexClientError.identityUnavailable
            }
            guard let userID = fallback.userID, let accountID = fallback.accountID else { return nil }
            return RendererAccountPrincipal(userID: userID, accountID: accountID)
        } catch {
            // JWT decoder diagnostics can include credentials. Keep failures sanitized.
            throw CodexClientError.identityUnavailable
        }
    }

    #if os(macOS)
    /// The token actually sent to the first-party export endpoint must itself
    /// identify the selected owner. Do not substitute a different login or trust
    /// an ID-token-only fallback for a bearer credential.
    static func cloudExportCredential(_ data: Data, hostID: String, profileHome: URL) throws -> CloudChatExportCredential {
        do {
            let credential = try JSONDecoder().decode(RendererCredential.self, from: data)
            guard let tokens = credential.tokens, let accessToken = tokens.access_token,
                  !accessToken.isEmpty else { throw CloudChatExportError.authenticationRequired }
            let claims = try decodeToken(accessToken, as: RendererClaims.self)
            let identifiers = try rendererIdentifiers(claims)
            guard let accountID = identifiers.accountID, let userID = identifiers.userID,
                  tokens.account_id == nil || tokens.account_id == accountID,
                  hostID == "chatgpt:\(accountID):\(userID)",
                  claims.auth?.is_fedramp != true else { throw CloudChatExportError.accessDenied }
            return CloudChatExportCredential(accessToken: accessToken, accountID: accountID,
                hostID: hostID, profileHome: profileHome)
        } catch let error as CloudChatExportError {
            throw error
        } catch {
            throw CloudChatExportError.authenticationRequired
        }
    }
    #endif

    private static func rendererIdentifier(_ value: String?) throws -> String? {
        guard let value else { return nil }
        guard !value.isEmpty, value == value.trimmingCharacters(in: .whitespacesAndNewlines) else {
            throw CodexClientError.identityUnavailable
        }
        return value
    }

    private static func rendererIdentifiers(_ claims: RendererClaims?) throws -> (userID: String?, accountID: String?) {
        // These priorities match Desktop's authenticated-principal parser.
        let accountID = try rendererIdentifier(claims?.auth?.chatgpt_account_id ?? claims?.auth?.account_id)
        let userID = try rendererIdentifier(claims?.auth?.user_id ?? claims?.auth?.chatgpt_user_id)
        return (userID, accountID)
    }

    private static func nonempty(_ value: String?) -> String? {
        guard let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return value
    }

    private static func decodeClaims(_ token: String) throws -> Claims {
        try decodeToken(token, as: Claims.self)
    }

    private static func decodeToken<T: Decodable>(_ token: String, as type: T.Type) throws -> T {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { throw CodexClientError.identityUnavailable }
        var payload = String(parts[1]).replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        payload += String(repeating: "=", count: (4 - payload.count % 4) % 4)
        guard let data = Data(base64Encoded: payload) else { throw CodexClientError.identityUnavailable }
        return try JSONDecoder().decode(type, from: data)
    }

    private struct Credential: Decodable { let tokens: Tokens? }
    private struct Tokens: Decodable {
        let account_id: String?
        let id_token: String?
    }
    private struct Claims: Decodable {
        let email: String?
        let auth: Auth?
        enum CodingKeys: String, CodingKey {
            case email
            case auth = "https://api.openai.com/auth"
        }
    }
    private struct Auth: Decodable { let chatgpt_account_id: String? }

    private struct RendererCredential: Decodable { let tokens: RendererTokens? }
    private struct RendererTokens: Decodable {
        let account_id: String?
        let access_token: String?
        let id_token: String?
    }
    private struct RendererClaims: Decodable {
        let auth: RendererAuth?
        enum CodingKeys: String, CodingKey {
            case auth = "https://api.openai.com/auth"
        }
    }
    private struct RendererAuth: Decodable {
        let chatgpt_account_id: String?
        let account_id: String?
        let user_id: String?
        let chatgpt_user_id: String?
        let is_fedramp: Bool?
    }
}
