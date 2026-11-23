import Foundation
import Testing
@testable import SwitcherCore

struct RendererAccountIdentityTests {
    @Test func accessTokenUsesDesktopsClaimPrecedence() throws {
        let credential = try credential(access: [
            "chatgpt_account_id": "workspace", "account_id": "default-account",
            "user_id": "authenticated-user", "chatgpt_user_id": "legacy-user",
        ], id: ["chatgpt_account_id": "default-account", "chatgpt_user_id": "legacy-user"],
            savedAccountID: "workspace")

        #expect(try CredentialIdentity.rendererAccountPrincipal(credential) ==
            RendererAccountPrincipal(userID: "authenticated-user", accountID: "workspace"))
    }

    @Test func acceptsAlternateNativeAccessClaims() throws {
        let credential = try credential(access: ["account_id": "workspace", "chatgpt_user_id": "user"])
        #expect(try CredentialIdentity.rendererAccountPrincipal(credential) ==
            RendererAccountPrincipal(userID: "user", accountID: "workspace"))
    }

    @Test func fallsBackToACompleteConsistentIDTokenPrincipal() throws {
        let credential = try credential(access: ["chatgpt_account_id": "workspace"],
            id: ["chatgpt_account_id": "workspace", "chatgpt_user_id": "user"], savedAccountID: "workspace")
        #expect(try CredentialIdentity.rendererAccountPrincipal(credential) ==
            RendererAccountPrincipal(userID: "user", accountID: "workspace"))
        let legacy = try self.credential(id: ["chatgpt_account_id": "workspace", "chatgpt_user_id": "user"],
            savedAccountID: "workspace")
        #expect(try CredentialIdentity.rendererAccountPrincipal(legacy) ==
            RendererAccountPrincipal(userID: "user", accountID: "workspace"))
    }

    @Test(arguments: ["saved-account", "access-account", "access-user"])
    func conflictingFallbackPrincipalsFail(source: String) throws {
        let access: [String: Any]? = switch source {
        case "access-account": ["chatgpt_account_id": "other-workspace"]
        case "access-user": ["user_id": "other-user"]
        default: nil
        }
        let credential = try credential(access: access,
            id: ["chatgpt_account_id": "workspace", "user_id": "user"],
            savedAccountID: source == "saved-account" ? "other-workspace" : nil)
        #expect(throws: CodexClientError.identityUnavailable) {
            try CredentialIdentity.rendererAccountPrincipal(credential)
        }
    }

    @Test func accessPrincipalMustMatchTheSavedWorkspace() throws {
        let credential = try credential(access: ["chatgpt_account_id": "other-workspace", "user_id": "user"],
            savedAccountID: "workspace")
        #expect(throws: CodexClientError.identityUnavailable) {
            try CredentialIdentity.rendererAccountPrincipal(credential)
        }
    }

    @Test(arguments: ["", " ", "\n", " user", "user "])
    func malformedIdentifiersAreRejected(value: String) throws {
        for claim in ["user_id", "chatgpt_account_id"] {
            var claims: [String: Any] = ["user_id": "user", "chatgpt_account_id": "workspace"]
            claims[claim] = value
            let credential = try credential(access: claims)
            #expect(throws: CodexClientError.identityUnavailable) {
                try CredentialIdentity.rendererAccountPrincipal(credential)
            }
        }
    }

    @Test(arguments: ["secret-malformed-token", "header.%%%.signature", "", "header.e30.signature.extra"])
    func malformedAccessTokenCannotUseAnIDTokenFallback(token: String) throws {
        let goodID = try jwt(["chatgpt_account_id": "workspace", "user_id": "user"])
        let bytes = try JSONSerialization.data(withJSONObject: ["tokens": ["access_token": token, "id_token": goodID]])
        #expect(throws: CodexClientError.identityUnavailable) {
            try CredentialIdentity.rendererAccountPrincipal(bytes)
        }
    }

    @Test func malformedJSONAndClaimTypesAreSanitized() throws {
        let malformed = try credential(access: ["chatgpt_account_id": "workspace", "user_id": ["private-claim": true]])
        for bytes in [malformed, Data("private-credential-malformed".utf8)] {
            do {
                _ = try CredentialIdentity.rendererAccountPrincipal(bytes)
                Issue.record("Malformed credentials must fail.")
            } catch {
                #expect(error as? CodexClientError == .identityUnavailable)
                #expect(!String(describing: error).contains("private-"))
            }
        }
    }

    @Test func legacyCredentialsWithoutAUserPrincipalReturnNil() throws {
        for bytes in [Data(#"{"tokens":{"account_id":"workspace"}}"#.utf8),
                      try credential(id: ["chatgpt_account_id": "workspace"], savedAccountID: "workspace"),
                      Data(#"{"OPENAI_API_KEY":"test-only"}"#.utf8)] {
            #expect(try CredentialIdentity.rendererAccountPrincipal(bytes) == nil)
        }
    }

    @Test func sameEmailStillIdentifiesEachWorkspaceAndUserSeparately() throws {
        var principals: [RendererAccountPrincipal] = []
        for (user, workspace) in [("user-a", "personal"), ("user-a", "work"), ("user-b", "personal")] {
            let bytes = try credential(access: ["user_id": user, "chatgpt_account_id": workspace], email: "same@example.test")
            principals.append(try #require(try CredentialIdentity.rendererAccountPrincipal(bytes)))
        }
        #expect(principals[0] != principals[1])
        #expect(principals[0] != principals[2])
    }

    private func credential(access: [String: Any]? = nil, id: [String: Any]? = nil,
                            savedAccountID: String? = nil, email: String = "same@example.test") throws -> Data {
        var tokens: [String: String] = [:]
        if let access { tokens["access_token"] = try jwt(access, email: email) }
        if let id { tokens["id_token"] = try jwt(id, email: email) }
        if let savedAccountID { tokens["account_id"] = savedAccountID }
        return try JSONSerialization.data(withJSONObject: ["tokens": tokens])
    }

    private func jwt(_ claims: [String: Any], email: String = "same@example.test") throws -> String {
        let bytes = try JSONSerialization.data(withJSONObject: ["email": email, "https://api.openai.com/auth": claims])
        let payload = bytes.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        return "header.\(payload).signature"
    }
}
