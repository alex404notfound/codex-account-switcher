#if os(macOS)
import Foundation
import SQLite3
import Testing
@testable import SwitcherCore

struct CachedCloudChatTests {
    @Test func selectedCopyIsPrivateAndReadableAfterChangingAccounts() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "shared-copy-tests-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let home = root.appending(path: "active")
        let base = root.appending(path: "store")
        try FileManager.default.createDirectory(at: home.appending(path: "sqlite"), withIntermediateDirectories: true)
        let store = AccountStore(baseURL: base, activeHomeURL: home)
        let firstCredential = try credential(account: "workspace-a", user: "user-a", email: "a@example.test")
        try firstCredential.write(to: home.appending(path: "auth.json"))
        let registry = try await store.syncActiveCredential()
        let first = try #require(registry.accounts.first)
        let second = AccountProfile(id: UUID(), displayName: "Second", email: "b@example.test", accountID: "workspace-b", createdAt: Date())
        let secondHome = try await store.createProfileDirectory(id: second.id)
        let secondCredential = try credential(account: "workspace-b", user: "user-b", email: "b@example.test")
        try secondCredential.write(to: secondHome.appending(path: "auth.json"))
        try await store.addProfile(second)
        let catalog = home.appending(path: "sqlite/codex.db")
        try createDatabase(catalog, statements: """
            CREATE TABLE local_thread_catalog(host_id TEXT, thread_id TEXT, display_title TEXT, project_id TEXT,
                source_updated_at REAL, source_kind TEXT, missing_candidate INTEGER);
            INSERT INTO local_thread_catalog VALUES ('chatgpt:workspace-a:user-a','aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa','Selected chat',NULL,100,'chatgpt',0);
            INSERT INTO local_thread_catalog VALUES ('chatgpt:workspace-b:user-b','bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb','Unselected chat',NULL,200,'chatgpt',0);
            """)
        let cached = try await store.cachedCloudChats()
        let selected = try #require(cached.first(where: { $0.ownerAccountID == first.id }))
        let other = try #require(cached.first(where: { $0.ownerAccountID == second.id }))
        let contents = "# Selected chat\n\nUser: question\n\nAssistant: answer"
        await #expect(throws: SharedChatCopyError.notSelected) {
            try await store.saveSharedChatCopy(source: other, markdown: contents)
        }
        await #expect(throws: SharedChatCopyError.empty) {
            try await store.saveSharedChatCopy(source: selected, markdown: " ")
        }
        let before = try Data(contentsOf: catalog)
        let copy = try await store.saveSharedChatCopy(source: selected, markdown: contents)
        #expect(try await store.listSharedChatCopies() == [copy])
        #expect(try await store.readSharedChatCopy(id: copy.id) == contents)
        let directory = base.appending(path: "shared-local-chats/\(copy.id.uuidString)")
        for name in ["record.json", "conversation.md"] {
            let attributes = try FileManager.default.attributesOfItem(atPath: directory.appending(path: name).path)
            #expect(attributes[.posixPermissions] as? Int == 0o600)
        }
        #expect(try Data(contentsOf: catalog) == before)
        #expect(try Data(contentsOf: home.appending(path: "auth.json")) == firstCredential)
        let imported = try await store.prepareNativeSharedChat(id: copy.id)
        #expect(imported.threadID == copy.id)
        #expect(imported.threadID != selected.threadID)
        #expect(imported.projectName == "Shared chats (local shared)")
        #expect(imported.cwd.path.hasPrefix(base.appending(path: "shared-local-projects").path))
        let rollout = SharedChatNativeRollout.location(home: home, copy: copy)
        let rolloutBytes = try Data(contentsOf: rollout)
        #expect(SharedChatNativeRollout.isOurImport(rolloutBytes, id: copy.id))
        let lines = rolloutBytes.split(separator: 0x0A)
        let header = try #require(try JSONSerialization.jsonObject(with: Data(lines[0])) as? [String: Any])
        let payload = try #require(header["payload"] as? [String: Any])
        #expect(payload["account_scoped"] as? Bool == false)
        #expect(payload["creator_user_id"] == nil)
        #expect(payload["creator_account_id"] == nil)
        let event = try #require(try JSONSerialization.jsonObject(with: Data(lines[1])) as? [String: Any])
        let message = try #require((event["payload"] as? [String: Any])?["message"] as? String)
        #expect(message.hasSuffix(contents))
        let permissions = try FileManager.default.attributesOfItem(atPath: rollout.path)
        #expect(permissions[.posixPermissions] as? Int == 0o600)
        try await store.activateTargetCredential(id: second.id)
        try await store.commitActiveAccountID(second.id)
        // Retry under the other account must reuse the same file and thread ID.
        let retried = try await store.prepareNativeSharedChat(id: copy.id)
        #expect(retried.threadID == imported.threadID)
        #expect(retried.projectKey == imported.projectKey)
        #expect(try Data(contentsOf: rollout) == rolloutBytes)
        #expect(try await store.listSharedChatCopies() == [copy])
        #expect(try await store.readSharedChatCopy(id: copy.id) == contents)
        #expect(try Data(contentsOf: home.appending(path: "auth.json")) == secondCredential)
        let committed = try await store.commitNativeSharedChat(id: copy.id, projectID: "local-project-fixture")
        #expect(committed.nativeThreadID == copy.id)
        #expect(committed.nativeProjectID == "local-project-fixture")
        #expect(try await store.listSharedChatCopies() == [committed])
        #expect(try Data(contentsOf: catalog) == before)

        // The automatic flow reads the inactive owner's saved login and leaves B active.
        let ownerHome = await store.profileHome(id: first.id)
        let nativeClient = AutomaticImportClient()
        let exporter = AutomaticImportFixture(share: selected.threadID, expectedHome: ownerHome)
        let model = await AccountController(store: store, codex: nativeClient, switchService: NoSwitch())
        await model.start()
        let automatic = try await model.continueCloudChat(source: selected, accountID: second.id, exporter: exporter)
        #expect(automatic.structuredHistory == true)
        #expect(automatic.nativeThreadID == automatic.id)
        #expect(automatic.id != copy.id)
        #expect(await model.activeAccountID == second.id)
        #expect(try Data(contentsOf: home.appending(path: "auth.json")) == secondCredential)
        #expect(await nativeClient.refreshHomes == [ownerHome])
        let again = try await model.continueCloudChat(source: selected, accountID: second.id, exporter: exporter)
        #expect(again == automatic)
        #expect(await exporter.calls == 2) // one expired token, one successful read
        #expect(await nativeClient.registeredIDs == [automatic.id])
        let generated = try Data(contentsOf: SharedChatNativeRollout.location(home: home, copy: automatic))
        let records = try generated.split(separator: 0x0A).map {
            try JSONSerialization.jsonObject(with: Data($0)) as! [String: Any]
        }
        let responseRoles = records.filter { $0["type"] as? String == "response_item" }
            .compactMap { ($0["payload"] as? [String: Any])?["role"] as? String }
        #expect(responseRoles == ["user", "assistant", "user", "assistant"])
        let originalText = try await store.readSharedChatCopy(id: automatic.id)
        #expect(originalText.contains("First answer"))
        #expect(originalText.contains("Second answer"))
        await model.waitForWeeklyUsageRefresh()
    }

    @Test func includesCachedTitleWithItsOwningProfileAndProjectOnly() throws {
        let home = FileManager.default.temporaryDirectory.appending(path: "cache-chat-tests-\(UUID())")
        defer { try? FileManager.default.removeItem(at: home) }
        try FileManager.default.createDirectory(at: home.appending(path: "sqlite"), withIntermediateDirectories: true)
        let catalog = home.appending(path: "sqlite/codex.db")
        let projects = home.appending(path: "state_5.sqlite")
        try createDatabase(catalog, statements: """
            CREATE TABLE local_thread_catalog(host_id TEXT, thread_id TEXT, display_title TEXT, project_id TEXT,
                source_updated_at REAL, source_kind TEXT, missing_candidate INTEGER);
            INSERT INTO local_thread_catalog VALUES ('chatgpt:workspace-a:user-a','aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa','Review modification plan','g-p-kicad',100,'chatgpt',0);
            INSERT INTO local_thread_catalog VALUES ('chatgpt:workspace-b:user-b','bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb','Other chat',NULL,200,'chatgpt',0);
            INSERT INTO local_thread_catalog VALUES ('chatgpt:workspace-c:user-c','cccccccc-cccc-4ccc-8ccc-cccccccccccc','Removed profile',NULL,300,'chatgpt',0);
            INSERT INTO local_thread_catalog VALUES ('chatgpt:workspace-a:user-a','dddddddd-dddd-4ddd-8ddd-dddddddddddd','Missing candidate',NULL,400,'chatgpt',1);
            INSERT INTO local_thread_catalog VALUES ('chatgpt:workspace-a:user-a','eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee','Not cloud',NULL,500,'vscode',0);
            """)
        let backing = #"{"accountId":"workspace-a","userId":"user-a","projectId":"g-p-kicad"}"#
        let bytes = try JSONSerialization.data(withJSONObject: ["codex.chatGptBacking": backing])
        let metadata = String(decoding: bytes, as: UTF8.self)
        try createDatabase(projects, statements: """
            CREATE TABLE projects(name TEXT, metadata TEXT);
            INSERT INTO projects VALUES ('KiCad','\(metadata)');
            """)
        let first = AccountProfile(id: UUID(), displayName: "First", email: nil, accountID: "workspace-a", createdAt: Date())
        let second = AccountProfile(id: UUID(), displayName: "Second", email: nil, accountID: "workspace-b", createdAt: Date())
        let owners = [
            CachedCloudChatCatalog.Owner(profile: first, principal: .init(userID: "user-a", accountID: "workspace-a")),
            CachedCloudChatCatalog.Owner(profile: second, principal: .init(userID: "user-b", accountID: "workspace-b"))
        ]
        let catalogBefore = try Data(contentsOf: catalog)
        let projectsBefore = try Data(contentsOf: projects)
        let chats = try CachedCloudChatCatalog.read(home: home, owners: owners)
        #expect(chats.map(\.title) == ["Other chat", "Review modification plan"])
        let target = try #require(chats.last)
        #expect(target.projectName == "KiCad")
        #expect(target.projectID == "g-p-kicad")
        #expect(target.ownerAccountID == first.id)
        #expect(target.ownerDisplayName == "First")
        let url = try #require(URLComponents(url: target.desktopURL, resolvingAgainstBaseURL: false))
        #expect(url.scheme == "codex")
        #expect(url.path == "/aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa")
        #expect(url.queryItems == [.init(name: "hostId", value: "chatgpt:workspace-a:user-a")])
        #expect(try Data(contentsOf: catalog) == catalogBefore)
        #expect(try Data(contentsOf: projects) == projectsBefore)
    }

    private func createDatabase(_ url: URL, statements: String) throws {
        var db: OpaquePointer?
        guard sqlite3_open(url.path, &db) == SQLITE_OK, let db else {
            throw CachedCatalogError.unavailable
        }
        defer { sqlite3_close(db) }
        guard sqlite3_exec(db, statements, nil, nil, nil) == SQLITE_OK else {
            throw CachedCatalogError.unavailable
        }
    }

    private func credential(account: String, user: String, email: String) throws -> Data {
        let claims = try JSONSerialization.data(withJSONObject: [
            "email": email,
            "https://api.openai.com/auth": ["chatgpt_account_id": account, "user_id": user],
        ])
        let token = "header.\(claims.base64EncodedString()).signature"
        return try JSONSerialization.data(withJSONObject: [
            "tokens": ["account_id": account, "access_token": token, "id_token": token]
        ])
    }
}

private actor AutomaticImportFixture: CloudChatContentReading {
    let share: UUID
    let expectedHome: URL
    private(set) var calls = 0

    init(share: UUID, expectedHome: URL) {
        self.share = share
        self.expectedHome = expectedHome
    }

    func fetch(source: CachedCloudChat, credential: CloudChatExportCredential) async throws -> ImportedCloudConversation {
        calls += 1
        #expect(source.threadID == share)
        #expect(credential.profileHome == expectedHome)
        #expect(credential.accountID == "workspace-a")
        if calls == 1 { throw CloudChatExportError.authenticationRequired }
        return ImportedCloudConversation(threadID: share, messages: [
            .init(role: .user, text: "First question"),
            .init(role: .assistant, text: "First answer"),
            .init(role: .user, text: "Second question"),
            .init(role: .assistant, text: "Second answer"),
        ])
    }
}

private actor AutomaticImportClient: AccountClient, NativeSharedChatImporting, CloudChatCredentialRefreshing {
    private(set) var refreshHomes: [URL] = []
    private(set) var registeredIDs: [UUID] = []

    func refreshCloudChatCredential(profileHome: URL) async throws { refreshHomes.append(profileHome) }
    func registerNativeSharedChat(profileHome: URL, imported: NativeSharedChatImport) async throws -> String {
        registeredIDs.append(imported.threadID)
        return "fixture-native-project"
    }
    func readIdentity(profileHome: URL) async throws -> AccountIdentity { throw CodexClientError.identityUnavailable }
    func readWeeklyUsage(profileHome: URL) async throws -> WeeklyUsage {
        WeeklyUsage(remainingPercent: 50, resetsAt: Date().addingTimeInterval(3_600))
    }
    func login(profileHome: URL) async throws -> AccountIdentity { throw CodexClientError.identityUnavailable }
    func consumeResetCredit(profileHome: URL, creditID: String, idempotencyKey: String) async throws -> ResetCreditOutcome {
        throw CodexClientError.identityUnavailable
    }
}

private struct NoSwitch: SwitchServicing {
    func switchAccount(to targetID: UUID) async throws {
        Issue.record("Automatic local import must not switch the active account")
        throw LocalChatError.accountChanged
    }
}
#endif
