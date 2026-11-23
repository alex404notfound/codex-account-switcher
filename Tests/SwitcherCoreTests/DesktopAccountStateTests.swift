import Foundation
import Testing
#if canImport(Darwin)
import Darwin
#endif
@testable import SwitcherCore

struct DesktopAccountStateTests {
    @Test func legacyProjectStateIsAssignedToOutgoingPrincipalWithoutChangingProjects() throws {
        let before = Data(#"{"local-projects":[{"id":"A-project","roots":["/a"]}],"project-order":["A-project"],"electron-persisted-atom-state":{"theme":"dark","sidebar":"A"},"unknown":{"n":9007199254740993,"null":null}}"#.utf8)
        let migrated = try #require(try DesktopAccountState.preparingHandoff(state: before, credential: credential()))
        var after = try object(migrated)
        let owner = try #require(after.removeValue(forKey: DesktopAccountState.ownerKey) as? [String: Any])
        // Independent SHA-256 fixture for UTF-8 ["user-A","account-A"].
        #expect(owner["owner"] as? String == "a1a75d22bf8e626a22c4d2c68c5a3b7f0e46d8f3a14e8d092ad1f9f8373fb4fd")
        #expect((owner["inactive"] as? [String: Any])?.isEmpty == true)
        #expect(NSDictionary(dictionary: after).isEqual(to: try object(before)))
    }

    @Test func existingNativeArchivesAreAuthoritativeAndNeverRewritten() throws {
        let state = Data(#"{ "electron-account-renderer-state-v1":{"owner":null,"inactive":{"A":{"atoms":{"sidebar":"A"},"globals":{"local-projects":["A"]}},"B":{"atoms":{},"globals":{"local-projects":["B"]}}}},"local-projects":["unowned"],"future":true }"#.utf8)
        #expect(try DesktopAccountState.preparingHandoff(state: state, credential: nil) == nil)
    }

    @Test(arguments: ["garbage", "[]", #"{"electron-account-renderer-state-v1":null}"#,
                      #"{"electron-account-renderer-state-v1":{"owner":"A","inactive":{"B":{}}}}"#])
    func malformedStateFailsWithoutGuessing(state: String) throws {
        #expect(throws: AccountStoreError.desktopProjectStateInvalid) {
            try DesktopAccountState.preparingHandoff(state: Data(state.utf8), credential: credential())
        }
    }

    @Test func legacyProjectsRequireAnOutgoingPrincipal() throws {
        for auth in [nil, Data(#"{"tokens":{"account_id":"account-A"}}"#.utf8)] {
            #expect(throws: AccountStoreError.desktopProjectOwnerUnavailable) {
                try DesktopAccountState.preparingHandoff(state: Data(#"{"local-projects":["A"]}"#.utf8), credential: auth)
            }
        }
        #expect(try DesktopAccountState.preparingHandoff(state: Data("{}".utf8), credential: nil) == nil)
    }

    @Test func sameUserInDifferentWorkspacesGetsDifferentNativeOwners() throws {
        let state = Data(#"{"local-projects":[]}"#.utf8)
        let migrated = try #require(try DesktopAccountState.preparingHandoff(state: state, credential: credential(account: "account-B")))
        let archive = try #require(object(migrated)[DesktopAccountState.ownerKey] as? [String: Any])
        #expect(archive["owner"] as? String == "b273ccb75f8a449d0542ae4295ca71db4b18c0c89c9f0d988762c130d06627f6")
    }

    @Test func ownerEncodingMatchesCompactJavaScriptJSON() throws {
        let state = Data(#"{"local-projects":[]}"#.utf8)
        let migrated = try #require(try DesktopAccountState.preparingHandoff(
            state: state, credential: credential(user: "user/a\"é")
        ))
        let archive = try #require(object(migrated)[DesktopAccountState.ownerKey] as? [String: Any])
        #expect(archive["owner"] as? String == "d0bf7506477fab07fe38aa4ca825466ee90c7725db3babc69fe917e40440d878")
    }

    @Test func handoffInitializesStateAfterDesktopFlushBeforeReplacingCredentials() async throws {
        let fixture = try ProjectHandoffFixture()
        defer { fixture.remove() }
        try await fixture.prepare()
        let service = SwitchService(desktop: ProjectFlushDesktop(state: fixture.state), store: fixture.store, codex: CredentialIdentity())
        try await service.switchAccount(to: fixture.target.id)
        let state = try object(Data(contentsOf: fixture.state))
        #expect(state["local-projects"] as? [String] == ["flushed-A"])
        let archive = try #require(state[DesktopAccountState.ownerKey] as? [String: Any])
        #expect(archive["owner"] as? String == "a1a75d22bf8e626a22c4d2c68c5a3b7f0e46d8f3a14e8d092ad1f9f8373fb4fd")
        #expect(try CredentialIdentity.read(from: fixture.active)?.accountID == "account-B")
        #expect(try await fixture.store.loadRegistry().activeAccountID == fixture.target.id)
    }

    @Test func invalidStateStopsBeforeCredentialsChange() async throws {
        let fixture = try ProjectHandoffFixture()
        defer { fixture.remove() }
        try await fixture.prepare()
        let corrupt = Data("invalid project state".utf8)
        try corrupt.write(to: fixture.state)
        do {
            try await fixture.service.switchAccount(to: fixture.target.id)
            Issue.record("An unsafe project handoff must stop the account switch")
        } catch let error as OperationError {
            #expect(error.stage == .saveCurrentCredential)
        }
        #expect(try Data(contentsOf: fixture.state) == corrupt)
        #expect(try CredentialIdentity.read(from: fixture.active)?.accountID == "account-A")
        #expect(try await fixture.store.loadRegistry().activeAccountID == fixture.original.id)
    }

    @Test func changedLoginCannotRelabelOutgoingProjects() async throws {
        let fixture = try ProjectHandoffFixture()
        defer { fixture.remove() }
        try await fixture.prepare()
        let originalState = try Data(contentsOf: fixture.state)
        try credential(account: "account-B").write(to: fixture.active.appending(path: "auth.json"))
        await #expect(throws: AccountStoreError.activeCredentialMismatch) {
            try await fixture.store.prepareDesktopAccountHandoff()
        }
        #expect(try Data(contentsOf: fixture.state) == originalState)
    }

    @Test func verificationFailureKeepsProjectOwnershipWithRestoredAccount() async throws {
        let fixture = try ProjectHandoffFixture()
        defer { fixture.remove() }
        try await fixture.prepare()
        let targetHome = await fixture.store.profileHome(id: fixture.target.id)
        try credential(account: "wrong").write(to: targetHome.appending(path: "auth.json"))
        await #expect(throws: OperationError.self) { try await fixture.service.switchAccount(to: fixture.target.id) }
        #expect(try CredentialIdentity.read(from: fixture.active)?.accountID == "account-A")
        let state = try object(Data(contentsOf: fixture.state))
        #expect(state["local-projects"] as? [String] == ["A"])
        let archive = try #require(state[DesktopAccountState.ownerKey] as? [String: Any])
        #expect(archive["owner"] as? String == "a1a75d22bf8e626a22c4d2c68c5a3b7f0e46d8f3a14e8d092ad1f9f8373fb4fd")
    }

    @Test func missingPrimaryUsesDesktopBackupWithoutAlteringBackup() async throws {
        let fixture = try ProjectHandoffFixture()
        defer { fixture.remove() }
        try await fixture.prepare()
        let backup = fixture.active.appending(path: ".codex-global-state.json.bak")
        let bytes = try Data(contentsOf: fixture.state)
        try FileManager.default.moveItem(at: fixture.state, to: backup)
        try await fixture.service.switchAccount(to: fixture.target.id)
        #expect(try Data(contentsOf: backup) == bytes)
        #expect(try object(Data(contentsOf: fixture.state))[DesktopAccountState.ownerKey] != nil)
    }

    @Test func firstActivationCannotAssignUnownedLegacyProjectsToTarget() async throws {
        let fixture = try ProjectHandoffFixture()
        defer { fixture.remove() }
        let home = try await fixture.store.createProfileDirectory(id: fixture.target.id)
        try credential(account: "account-B").write(to: home.appending(path: "auth.json"))
        try await fixture.store.addProfile(fixture.target)
        let bytes = Data(#"{"local-projects":["unknown-owner"]}"#.utf8)
        try bytes.write(to: fixture.state)
        await #expect(throws: OperationError.self) { try await fixture.service.switchAccount(to: fixture.target.id) }
        #expect(!FileManager.default.fileExists(atPath: fixture.active.appending(path: "auth.json").path))
        #expect(try Data(contentsOf: fixture.state) == bytes)
        #expect(try await fixture.store.loadRegistry().activeAccountID == nil)
    }

    #if canImport(Darwin)
    @Test func failedProjectStateWriteStopsBeforeCredentialReplacement() async throws {
        let fixture = try ProjectHandoffFixture()
        defer { fixture.remove() }
        try await fixture.prepare()
        let bytes = try Data(contentsOf: fixture.state)
        guard chflags(fixture.state.path, UInt32(UF_IMMUTABLE)) == 0 else { throw POSIXError(.EIO) }
        defer { _ = chflags(fixture.state.path, 0) }
        do {
            try await fixture.service.switchAccount(to: fixture.target.id)
            Issue.record("An unwritable project state must stop the handoff")
        } catch let error as OperationError {
            #expect(error.stage == .saveCurrentCredential)
        }
        #expect(try Data(contentsOf: fixture.state) == bytes)
        #expect(try CredentialIdentity.read(from: fixture.active)?.accountID == "account-A")
        #expect(try await fixture.store.loadRegistry().activeAccountID == fixture.original.id)
    }

    @Test func commitFailureRestoresCredentialWithOutgoingProjectOwnerIntact() async throws {
        let fixture = try ProjectHandoffFixture()
        defer { fixture.remove() }
        try await fixture.prepare()
        let registry = fixture.root.appending(path: "support/accounts.json")
        guard chflags(registry.path, UInt32(UF_IMMUTABLE)) == 0 else { throw POSIXError(.EIO) }
        defer { _ = chflags(registry.path, 0) }
        do {
            try await fixture.service.switchAccount(to: fixture.target.id)
            Issue.record("Expected the registry commit to fail")
        } catch let error as OperationError {
            #expect(error.stage == .commitActiveAccountID)
        }
        #expect(try CredentialIdentity.read(from: fixture.active)?.accountID == "account-A")
        #expect(try await fixture.store.loadRegistry().activeAccountID == fixture.original.id)
        let archive = try #require(object(Data(contentsOf: fixture.state))[DesktopAccountState.ownerKey] as? [String: Any])
        #expect(archive["owner"] as? String == "a1a75d22bf8e626a22c4d2c68c5a3b7f0e46d8f3a14e8d092ad1f9f8373fb4fd")
    }
    #endif
}

private func credential(account: String = "account-A", user: String = "user-A") throws -> Data {
    let claims = try JSONSerialization.data(withJSONObject: ["https://api.openai.com/auth": ["user_id": user, "chatgpt_account_id": account]])
    let payload = claims.base64EncodedString().replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    return try JSONSerialization.data(withJSONObject: ["tokens": ["account_id": account, "access_token": "header.\(payload).signature"]])
}

private func object(_ data: Data) throws -> [String: Any] {
    try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
}

private struct ProjectHandoffFixture {
    let root: URL
    let active: URL
    let store: AccountStore
    let original = AccountProfile(id: UUID(), displayName: "A", email: "same@example.test", accountID: "account-A", createdAt: Date())
    let target = AccountProfile(id: UUID(), displayName: "B", email: "same@example.test", accountID: "account-B", createdAt: Date())
    var state: URL { active.appending(path: ".codex-global-state.json") }
    var service: SwitchService { SwitchService(desktop: ProjectNoopDesktop(), store: store, codex: CredentialIdentity()) }
    init() throws {
        root = FileManager.default.temporaryDirectory.appending(path: "project-handoff-\(UUID())")
        active = root.appending(path: "active")
        store = AccountStore(baseURL: root.appending(path: "support"), activeHomeURL: active)
        try FileManager.default.createDirectory(at: active, withIntermediateDirectories: true)
    }
    func prepare() async throws {
        try credential().write(to: active.appending(path: "auth.json"))
        try await store.importCurrentProfile(original)
        let home = try await store.createProfileDirectory(id: target.id)
        try credential(account: "account-B").write(to: home.appending(path: "auth.json"))
        try await store.addProfile(target)
        try Data(#"{"local-projects":["A"]}"#.utf8).write(to: state)
    }
    func remove() { try? FileManager.default.removeItem(at: root) }
}

private struct ProjectNoopDesktop: DesktopControlling {
    func closeDesktop() {}
    func reopenDesktop() {}
}

private struct ProjectFlushDesktop: DesktopControlling {
    let state: URL
    func closeDesktop() throws { try Data(#"{"local-projects":["flushed-A"]}"#.utf8).write(to: state) }
    func reopenDesktop() {}
}
