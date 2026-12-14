@testable import SwitcherCore
import Foundation
import Testing
@testable import CodexAccountSwitcher

struct CodexClientTests {
    @Test func registersOneSharedNativeThreadInASeparateLocalProject() async throws {
        let fixture = try ScriptFixture(body: #"""
        while IFS= read -r line; do
          printf '%s\n' "$line" >> "$CODEX_HOME/requests.jsonl"
          case "$line" in
            *initialized*) ;;
            *initialize*) printf '%s\n' '{"id":0,"result":{}}' ;;
            *thread*name*set*) printf '%s\n' '{"id":2,"result":{}}' ;;
            *project*create*) printf '{"id":3,"result":{"project":{"id":"bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb","metadata":{},"roots":[{"path":"%s"}]}}}\n' "$CODEX_HOME" ;;
            *thread*metadata*update*) printf '%s\n' '{"id":4,"result":{}}' ;;
            *thread*list*) printf '%s\n' '{"id":5,"result":{"data":[{"id":"aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"}]}}' ;;
            *thread*read*) printf '{"id":1,"result":{"thread":{"id":"aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa","path":"%s/sessions/shared.jsonl","updatedAt":100}}}\n' "$CODEX_HOME" ;;
          esac
        done
        """#)
        defer { fixture.remove() }
        try FileManager.default.createDirectory(at: fixture.root.appending(path: "sessions"), withIntermediateDirectories: true)
        let client = CodexClient(locator: .init(explicitURL: fixture.executable), requestTimeout: .seconds(2))
        let imported = NativeSharedChatImport(threadID: UUID(uuidString: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa")!,
            title: "Review modification plan (local copy)", cwd: fixture.root,
            projectName: "KiCad (local shared)", projectKey: "switcher-local-test")
        #expect(try await client.registerNativeSharedChat(profileHome: fixture.root, imported: imported)
            == "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb")
        let lines = try String(contentsOf: fixture.root.appending(path: "requests.jsonl"), encoding: .utf8)
            .split(separator: "\n")
        let requests = try lines.map { try JSONSerialization.jsonObject(with: Data($0.utf8)) as! [String: Any] }
        #expect(requests.compactMap { $0["method"] as? String } == [
            "initialize", "initialized", "thread/read", "thread/name/set", "project/create", "thread/metadata/update", "thread/list"
        ])
        let params = try #require(requests.last?["params"] as? [String: Any])
        #expect(params["currentAccountOnly"] as? Bool == true)
        #expect(params["includedThreadIds"] as? [String] == ["aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"])
    }

    @Test func registrationRejectsAProjectWithCloudBackingBeforeAssigning() async throws {
        let fixture = try ScriptFixture(body: #"""
        while IFS= read -r line; do
          case "$line" in
            *initialized*) ;;
            *initialize*) printf '%s\n' '{"id":0,"result":{}}' ;;
            *thread*name*set*) printf '%s\n' '{"id":2,"result":{}}' ;;
            *project*create*) printf '%s\n' '{"id":3,"result":{"project":{"id":"bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb","metadata":{"codex.chatGptBacking":"cloud"}}}}' ;;
            *thread*metadata*update*) touch "$CODEX_HOME/unexpected-assignment" ;;
            *thread*read*) printf '{"id":1,"result":{"thread":{"id":"aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa","path":"%s/sessions/shared.jsonl","updatedAt":100}}}\n' "$CODEX_HOME" ;;
          esac
        done
        """#)
        defer { fixture.remove() }
        try FileManager.default.createDirectory(at: fixture.root.appending(path: "sessions"), withIntermediateDirectories: true)
        let client = CodexClient(locator: .init(explicitURL: fixture.executable), requestTimeout: .seconds(2))
        let imported = NativeSharedChatImport(threadID: UUID(uuidString: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa")!,
            title: "Selected chat", cwd: fixture.root, projectName: "Local project", projectKey: "local-test")
        await #expect(throws: SharedChatCopyError.unsafeProject) {
            try await client.registerNativeSharedChat(profileHome: fixture.root, imported: imported)
        }
        #expect(!FileManager.default.fileExists(atPath: fixture.root.appending(path: "unexpected-assignment").path))
    }

    @Test func localChatLibraryCombinesAccountsAndPaginatesWithoutCloudRequests() async throws {
        let fixture = try ScriptFixture(body: #"""
        while IFS= read -r line; do
          printf '%s\n' "$line" >> "$CODEX_HOME/requests.jsonl"
          case "$line" in
            *initialized*) ;;
            *initialize*) printf '%s\n' '{"id":0,"result":{}}' ;;
            *thread*list*)
              case "$line" in
                *'"currentAccountOnly":true'*)
                  printf '{"id":1,"result":{"data":[{"id":"aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa","path":"%s/sessions/a.jsonl","name":"Account A chat","preview":"ignored","cwd":"/project/a","updatedAt":100}],"nextCursor":null}}\n' "$CODEX_HOME" ;;
                *'"cursor":"next"'*)
                  printf '{"id":3,"result":{"data":[{"id":"bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb","path":"%s/sessions/b.jsonl","preview":"Account B chat","cwd":"/project/b","updatedAt":200}],"nextCursor":null}}\n' "$CODEX_HOME" ;;
                *'"currentAccountOnly":false'*)
                  printf '{"id":2,"result":{"data":[{"id":"aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa","path":"%s/sessions/a.jsonl","name":"Account A chat","preview":"ignored","cwd":"/project/a","updatedAt":100},{"id":"cccccccc-cccc-4ccc-8ccc-cccccccccccc","path":"/outside/home/remote.jsonl","updatedAt":300},{"id":"dddddddd-dddd-4ddd-8ddd-dddddddddddd","path":"%s/sessions/child.jsonl","updatedAt":300,"parentThreadId":"aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"}],"nextCursor":"next"}}\n' "$CODEX_HOME" "$CODEX_HOME" ;;
              esac ;;
          esac
        done
        """#)
        defer { fixture.remove() }
        try FileManager.default.createDirectory(at: fixture.root.appending(path: "sessions"), withIntermediateDirectories: true)
        let client = CodexClient(locator: .init(explicitURL: fixture.executable), requestTimeout: .seconds(2))
        let chats = try await client.listLocalChats(profileHome: fixture.root, archived: false)
        #expect(chats.map(\.title) == ["Account B chat", "Account A chat"])
        #expect(chats.map(\.canResumeOriginal) == [false, true])
        #expect(chats[0].desktopURL.absoluteString == "codex://threads/bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb")
        let lines = try String(contentsOf: fixture.root.appending(path: "requests.jsonl"), encoding: .utf8)
            .split(separator: "\n")
        let requests = try lines.map { try JSONSerialization.jsonObject(with: Data($0.utf8)) as! [String: Any] }
        #expect(requests.compactMap { $0["method"] as? String } == ["initialize", "initialized", "thread/list", "thread/list", "thread/list"])
        let lists = requests.filter { $0["method"] as? String == "thread/list" }
        #expect(lists.allSatisfy { ($0["params"] as? [String: Any])?["archived"] as? Bool == false })
    }

    @Test func localChatForkCreatesNewThreadWithoutMutatingOriginalOrStartingATurn() async throws {
        let fixture = try ScriptFixture(body: #"""
        while IFS= read -r line; do
          printf '%s\n' "$line" >> "$CODEX_HOME/requests.jsonl"
          case "$line" in
            *initialized*) ;;
            *initialize*) printf '%s\n' '{"id":0,"result":{}}' ;;
            *thread*fork*)
              printf '{"id":2,"result":{"thread":{"id":"bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb","path":"%s/sessions/fork.jsonl","updatedAt":200}}}\n' "$CODEX_HOME" ;;
            *thread*read*)
              printf '{"id":1,"result":{"thread":{"id":"aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa","path":"%s/sessions/original.jsonl","updatedAt":100}}}\n' "$CODEX_HOME" ;;
          esac
        done
        """#)
        defer { fixture.remove() }
        let sessions = fixture.root.appending(path: "sessions")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        let original = sessions.appending(path: "original.jsonl")
        let content = Data("original owner and history".utf8)
        try content.write(to: original)
        let client = CodexClient(locator: .init(explicitURL: fixture.executable), requestTimeout: .seconds(2))
        let originalID = UUID(uuidString: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa")!
        let forkID = try await client.forkLocalChat(profileHome: fixture.root, threadID: originalID)
        #expect(forkID == UUID(uuidString: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb"))
        #expect(try Data(contentsOf: original) == content)
        let lines = try String(contentsOf: fixture.root.appending(path: "requests.jsonl"), encoding: .utf8)
            .split(separator: "\n")
        let requests = try lines.map { try JSONSerialization.jsonObject(with: Data($0.utf8)) as! [String: Any] }
        #expect(requests.compactMap { $0["method"] as? String } == ["initialize", "initialized", "thread/read", "thread/fork"])
        #expect((requests.last?["params"] as? [String: Any])?["excludeTurns"] as? Bool == true)
    }

    @Test func localChatForkRefusesAThreadOutsideTheActiveHome() async throws {
        let fixture = try ScriptFixture(body: #"""
        while IFS= read -r line; do
          case "$line" in
            *initialized*) ;;
            *initialize*) printf '%s\n' '{"id":0,"result":{}}' ;;
            *thread*fork*) touch "$CODEX_HOME/unexpected-fork" ;;
            *thread*read*) printf '%s\n' '{"id":1,"result":{"thread":{"id":"aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa","path":"/remote/folder/thread.jsonl","updatedAt":100}}}' ;;
          esac
        done
        """#)
        defer { fixture.remove() }
        let client = CodexClient(locator: .init(explicitURL: fixture.executable), requestTimeout: .seconds(2))
        await #expect(throws: LocalChatError.notLocal) {
            try await client.forkLocalChat(profileHome: fixture.root, threadID: UUID(uuidString: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa")!)
        }
        #expect(!FileManager.default.fileExists(atPath: fixture.root.appending(path: "unexpected-fork").path))
    }

    @Test func fillsMissingWorkspaceIDFromTheSameProfileCredential() async throws {
        let fixture = try ScriptFixture(body: #"""
        while IFS= read -r line; do
          case "$line" in
            *initialized*) ;;
            *initialize*) printf '%s\n' '{"id":0,"result":{}}' ;;
            *account*read*) printf '%s\n' '{"id":1,"result":{"account":{"email":"same@example.test"}}}' ;;
          esac
        done
        """#)
        defer { fixture.remove() }
        try Data(#"{"tokens":{"account_id":"workspace"}}"#.utf8)
            .write(to: fixture.root.appending(path: "auth.json"))
        let client = CodexClient(locator: .init(explicitURL: fixture.executable), requestTimeout: .seconds(2))
        let identity = try await client.readIdentity(profileHome: fixture.root)
        #expect(identity.accountID == "workspace")
        #expect(identity.email == "same@example.test")
    }

    @Test func usageReadCanBeCancelledBeforeItsRequestTimeout() async throws {
        let fixture = try ScriptFixture(body: #"""
        while IFS= read -r line; do
          case "$line" in
            *initialized*) ;;
            *initialize*) printf '%s\n' '{"id":0,"result":{}}' ;;
            *rateLimits*) touch "$CODEX_HOME/reading" ;;
          esac
        done
        """#)
        defer { fixture.remove() }
        let client = CodexClient(locator: .init(explicitURL: fixture.executable), requestTimeout: .seconds(20))
        let read = Task { try await client.readWeeklyUsage(profileHome: fixture.root) }
        for _ in 0..<100 {
            if FileManager.default.fileExists(atPath: fixture.root.appending(path: "reading").path) { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(FileManager.default.fileExists(atPath: fixture.root.appending(path: "reading").path))
        let started = ContinuousClock.now
        read.cancel()
        await #expect(throws: CancellationError.self) { try await read.value }
        #expect(ContinuousClock.now - started < .seconds(2))
    }

    @Test func keepsCodexQuotaSeparateFromOtherMeteredBuckets() async throws {
        let fixture = try ScriptFixture(body: #"""
        while IFS= read -r line; do
          case "$line" in
            *initialized*) ;;
            *initialize*) printf '%s\n' '{"id":0,"result":{}}' ;;
            *rateLimits*) printf '%s\n' '{"id":1,"result":{"rateLimitResetCredits":{"availableCount":2},"rateLimits":{"secondary":{"usedPercent":50,"windowDurationMins":10080,"resetsAt":100}},"rateLimitsByLimitId":{"codex":{"primary":{"usedPercent":10,"windowDurationMins":300,"resetsAt":100},"secondary":{"usedPercent":20,"windowDurationMins":10080,"resetsAt":100}},"other-product":{"primary":{"usedPercent":99,"windowDurationMins":300,"resetsAt":100},"secondary":{"usedPercent":95,"windowDurationMins":11520,"resetsAt":100}}}}}' ;;
          esac
        done
        """#)
        defer { fixture.remove() }
        let client = CodexClient(locator: .init(explicitURL: fixture.executable), requestTimeout: .seconds(2))
        let usage = try await client.readWeeklyUsage(profileHome: fixture.root)
        #expect(usage.remainingPercent == 80)
        #expect(usage.fiveHourRemainingPercent == 90)
        #expect(usage.resetCreditsRemaining == 2)
    }

    @Test func preservesFinalResponseWithoutNewline() async throws {
        let fixture = try ScriptFixture(body: #"""
        while IFS= read -r line; do
          case "$line" in
            *initialized*) ;;
            *initialize*) printf '%s\n' '{"id":0,"result":{}}' ;;
            *account*read*) printf '%s' '{"id":1,"result":{"account":{"accountId":"last-response"}}}'; exit 0 ;;
          esac
        done
        """#)
        defer { fixture.remove() }
        let client = CodexClient(locator: .init(explicitURL: fixture.executable), requestTimeout: .seconds(2))
        #expect(try await client.readIdentity(profileHome: fixture.root).accountID == "last-response")
    }

    @Test func missingResetCountRemainsUnknown() async throws {
        let fixture = try ScriptFixture(body: #"""
        while IFS= read -r line; do
          case "$line" in
            *initialized*) ;;
            *initialize*) printf '%s\n' '{"id":0,"result":{}}' ;;
            *rateLimits*) printf '%s\n' '{"id":1,"result":{"rateLimits":{"secondary":{"usedPercent":20,"windowDurationMins":10080,"resetsAt":100}}}}' ;;
          esac
        done
        """#)
        defer { fixture.remove() }
        let client = CodexClient(locator: .init(explicitURL: fixture.executable), requestTimeout: .seconds(2))
        let usage = try await client.readWeeklyUsage(profileHome: fixture.root)
        #expect(usage.remainingPercent == 80)
        #expect(usage.resetCreditsRemaining == nil)
    }

    @Test func waitsForStderrThatArrivesAfterStdoutEOF() async throws {
        let fixture = try ScriptFixture(body: #"""
        read -r line
        exec 1>&-
        sleep 0.05
        printf '%s\n' 'Delayed stderr: unsupported protocol' >&2
        exit 42
        """#)
        defer { fixture.remove() }
        let client = CodexClient(locator: .init(explicitURL: fixture.executable), requestTimeout: .seconds(2))
        do {
            _ = try await client.readIdentity(profileHome: fixture.root)
            Issue.record("Expected runtime failure")
        } catch {
            #expect(error.localizedDescription.contains("Delayed stderr: unsupported protocol"))
        }
    }

    @Test func stderrCompletionStillHonorsRequestTimeout() async throws {
        let fixture = try ScriptFixture(body: #"""
        read -r line
        exec 1>&-
        sleep 2
        """#)
        defer { fixture.remove() }
        let client = CodexClient(locator: .init(explicitURL: fixture.executable), requestTimeout: .milliseconds(50))
        await #expect(throws: CodexClientError.timeout) { try await client.readIdentity(profileHome: fixture.root) }
    }

    @Test func includesSubprocessFailureReason() async throws {
        let fixture = try ScriptFixture(body: #"""
        read -r line
        printf '%s\n' 'Test runtime: unsupported protocol' >&2
        exit 42
        """#)
        defer { fixture.remove() }
        let client = CodexClient(locator: .init(explicitURL: fixture.executable), requestTimeout: .seconds(2))
        do {
            _ = try await client.readIdentity(profileHome: fixture.root)
            Issue.record("Expected runtime failure")
        } catch {
            #expect(error.localizedDescription.contains("unsupported protocol"))
        }
    }

    @Test func ignoresErrorsForOtherRequestIDs() async throws {
        let fixture = try ScriptFixture(body: #"""
        while IFS= read -r line; do
          case "$line" in
            *initialized*) ;;
            *initialize*) printf '%s\n' '{"id":0,"result":{}}' ;;
            *account*read*)
              printf '%s\n' '{"id":99,"error":{"code":-1,"message":"other request"}}'
              printf '%s\n' '{"id":1,"result":{"account":{"accountId":"expected"}}}' ;;
          esac
        done
        """#)
        defer { fixture.remove() }
        let client = CodexClient(locator: .init(explicitURL: fixture.executable), requestTimeout: .seconds(2))
        #expect(try await client.readIdentity(profileHome: fixture.root).accountID == "expected")
    }

    @Test func numericWindowRejectsOverflowAndFractionInsteadOfCrashingOrTruncating() throws {
        for number in ["1e100", "300.5"] {
            let value = try JSONDecoder().decode(JSONValue.self, from: Data(number.utf8))
            #expect(value.intValue == nil)
        }
    }

    @Test func usesDesktopRuntimeOverrideBeforeBundledCLI() throws {
        let fixture = try ScriptFixture(body: "exit 0")
        defer { fixture.remove() }
        let located = try CodexExecutableLocator().locate(environment: [
            "CODEX_CLI_PATH": fixture.executable.path,
        ])
        #expect(located == fixture.executable)
    }

    @Test func resolvesSystemCommandFromPATHWithoutSwitcherSpecificOverride() throws {
        let fixture = try ScriptFixture(body: "exit 0")
        defer { fixture.remove() }
        #expect(try CodexExecutableLocator().locate(environment: [
            "CODEX_CLI_PATH": fixture.executable.lastPathComponent,
            "PATH": fixture.executable.deletingLastPathComponent().path,
            "CODEX_SWITCHER_CODEX_PATH": "/bin/sh",
        ]) == fixture.executable)
        #expect(throws: CodexClientError.self) {
            try CodexExecutableLocator(desktopApplicationURLs: []).locate(environment: ["PATH": "/nonexistent"])
        }
    }

    @Test func invalidDesktopOverrideDoesNotSilentlyUseAnotherRuntime() throws {
        #expect(throws: CodexClientError.self) {
            try CodexExecutableLocator().locate(environment: [
                "CODEX_CLI_PATH": "/nonexistent/codex-switcher-test",
            ])
        }
    }

    @Test func performsHandshakeBeforeReadingFiveHourAndWeeklyUsage() async throws {
        let fixture = try ScriptFixture(body: """
        state=0
        while IFS= read -r line; do
          case "$line" in
            *initialized*)
              test "$state" -eq 1 || exit 11
              state=2
              ;;
            *initialize*)
              state=1
              printf '%s\n' '{"id":0,"result":{}}'
              ;;
            *rateLimits*)
              test "$state" -eq 2 || exit 12
              printf '%s\n' '{"id":1,"result":{"rateLimitResetCredits":{"availableCount":0},"rateLimits":{"primary":{"usedPercent":80,"windowDurationMins":300,"resetsAt":100},"secondary":{"usedPercent":58,"windowDurationMins":10080,"resetsAt":1750000000}}}}'
              ;;
          esac
        done
        """)
        defer { fixture.remove() }
        let client = CodexClient(
            locator: CodexExecutableLocator(explicitURL: fixture.executable),
            requestTimeout: .seconds(2)
        )

        let usage = try await client.readWeeklyUsage(profileHome: fixture.root)
        #expect(usage.remainingPercent == 42)
        #expect(usage.resetsAt == Date(timeIntervalSince1970: 1_750_000_000))
        #expect(usage.fiveHourRemainingPercent == 20)
        #expect(usage.fiveHourResetsAt == Date(timeIntervalSince1970: 100))
        #expect(usage.resetCreditsRemaining == 0)
    }

    @Test func readsResetCreditDetailsUsingOnlyReadRequests() async throws {
        let fixture = try ScriptFixture(body: """
        while IFS= read -r line; do
          printf '%s\\n' "$line" >> "$CODEX_HOME/requests.jsonl"
          case "$line" in
            *initialized*) ;;
            *initialize*) printf '%s\\n' '{"id":0,"result":{}}' ;;
            *rateLimits*) printf '%s\\n' '{"id":1,"result":{"rateLimitResetCredits":{"availableCount":2,"credits":[{"id":"first","status":"available","resetType":"codexRateLimits","expiresAt":1793300849},{"id":"second","status":"available","resetType":"codexRateLimits","expiresAt":null}]},"rateLimits":{"primary":{"usedPercent":63,"windowDurationMins":10080,"resetsAt":1793293778}}}}' ;;
            *) exit 99 ;;
          esac
        done
        """)
        defer { fixture.remove() }
        let client = CodexClient(locator: CodexExecutableLocator(explicitURL: fixture.executable), requestTimeout: .seconds(2))
        let usage = try await client.readWeeklyUsage(profileHome: fixture.root)
        #expect(usage.resetCreditsRemaining == 2)
        #expect(usage.resetCredits?.first?.expiresAt == Date(timeIntervalSince1970: 1_793_300_849))
        #expect(usage.resetCredits?.last?.expiresAt == nil)
        let lines = try String(contentsOf: fixture.root.appending(path: "requests.jsonl"), encoding: .utf8).split(separator: "\n")
        let methods = try lines.map { line in
            let object = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
            return object?["method"] as? String
        }
        #expect(methods == ["initialize", "initialized", "account/rateLimits/read"])
    }

    @Test(arguments: ["reset", "nothingToReset", "noCredit", "alreadyRedeemed"])
    func consumesTheSpecifiedResetCreditAndDecodesOutcome(outcome: String) async throws {
        let fixture = try ScriptFixture(body: """
        while IFS= read -r line; do
          printf '%s\\n' "$line" >> "$CODEX_HOME/requests.jsonl"
          case "$line" in
            *initialized*) ;;
            *initialize*) printf '%s\\n' '{"id":0,"result":{}}' ;;
            *rateLimitResetCredit*) printf '%s\\n' '{"id":1,"result":{"outcome":"\(outcome)"}}' ;;
            *) exit 99 ;;
          esac
        done
        """)
        defer { fixture.remove() }
        let client = CodexClient(locator: CodexExecutableLocator(explicitURL: fixture.executable), requestTimeout: .seconds(2))
        #expect(try await client.consumeResetCredit(profileHome: fixture.root, creditID: "expiring-credit", idempotencyKey: "attempt-uuid").rawValue == outcome)
        let lines = try String(contentsOf: fixture.root.appending(path: "requests.jsonl"), encoding: .utf8).split(separator: "\n")
        #expect(lines.count == 3)
        let request = try #require(JSONSerialization.jsonObject(with: Data(lines[2].utf8)) as? [String: Any])
        #expect(request["method"] as? String == "account/rateLimitResetCredit/consume")
        let params = try #require(request["params"] as? [String: String])
        #expect(params == ["creditId": "expiring-credit", "idempotencyKey": "attempt-uuid"])
    }

    @Test func resetConsumePreservesRemoteErrorWithoutRetry() async throws {
        let fixture = try ScriptFixture(body: """
        while IFS= read -r line; do
          printf '%s\\n' "$line" >> "$CODEX_HOME/requests.jsonl"
          case "$line" in
            *initialized*) ;;
            *initialize*) printf '%s\\n' '{"id":0,"result":{}}' ;;
            *rateLimitResetCredit*) printf '%s\\n' '{"id":1,"error":{"code":503,"message":"reset service unavailable"}}' ;;
          esac
        done
        """)
        defer { fixture.remove() }
        let client = CodexClient(locator: CodexExecutableLocator(explicitURL: fixture.executable), requestTimeout: .seconds(2))
        await #expect(throws: CodexClientError.remoteError(code: 503, message: "reset service unavailable")) {
            try await client.consumeResetCredit(profileHome: fixture.root, creditID: "expiring-credit", idempotencyKey: "attempt-uuid")
        }
        let lines = try String(contentsOf: fixture.root.appending(path: "requests.jsonl"), encoding: .utf8).split(separator: "\n")
        #expect(lines.count == 3)
    }

    @Test func decodesAccountIdentity() async throws {
        let fixture = try ScriptFixture(body: """
        while IFS= read -r line; do
          case "$line" in
            *initialized*) ;;
            *initialize*) printf '%s\n' '{"id":0,"result":{}}' ;;
            *account*read*) printf '%s\n' '{"id":1,"result":{"account":{"type":"chatgpt","email":"user@example.com","accountId":"acct-123"},"requiresOpenaiAuth":true}}' ;;
          esac
        done
        """)
        defer { fixture.remove() }
        let client = CodexClient(
            locator: CodexExecutableLocator(explicitURL: fixture.executable),
            requestTimeout: .seconds(2)
        )

        let identity = try await client.readIdentity(profileHome: fixture.root)
        #expect(identity == AccountIdentity(accountID: "acct-123", email: "user@example.com"))
    }

    @Test func surfacesMalformedJSON() async {
        let fixture = try! ScriptFixture(body: """
        while IFS= read -r line; do
          printf '%s\n' 'malformed'
        done
        """)
        defer { fixture.remove() }
        let client = CodexClient(
            locator: CodexExecutableLocator(explicitURL: fixture.executable),
            requestTimeout: .seconds(2)
        )

        do {
            _ = try await client.readIdentity(profileHome: fixture.root)
            Issue.record("Malformed JSON should fail")
        } catch let error as CodexClientError {
            #expect(error == .malformedResponse)
        } catch {
            Issue.record("Expected CodexClientError, got \(error)")
        }
    }

    @Test func timesOutWithoutRetrying() async throws {
        let fixture = try ScriptFixture(body: """
        while IFS= read -r line; do
          case "$line" in
            *initialized*) ;;
            *initialize*) printf '%s\n' '{"id":0,"result":{}}' ;;
            *account*read*) sleep 5 ;;
          esac
        done
        """)
        defer { fixture.remove() }
        let client = CodexClient(
            locator: CodexExecutableLocator(explicitURL: fixture.executable),
            requestTimeout: .milliseconds(50)
        )

        do {
            _ = try await client.readIdentity(profileHome: fixture.root)
            Issue.record("The request should time out")
        } catch let error as CodexClientError {
            #expect(error == .timeout)
        } catch {
            Issue.record("Expected CodexClientError, got \(error)")
        }
    }
}

private struct ScriptFixture {
    let root: URL
    let executable: URL

    init(body: String) throws {
        root = FileManager.default.temporaryDirectory
            .appending(path: "codex-client-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        executable = root.appending(path: "fake-codex")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("#!/bin/sh\n\(body)\n".utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}
