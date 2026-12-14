#if os(macOS)
import Foundation
import Testing
@testable import SwitcherCore

struct CloudChatExportTests {
    let threadID = UUID(uuidString: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa")!

    private func fixture() throws -> Data {
        let nodes: [String: Any] = [
            "root": ["parent": NSNull(), "message": ["author": ["role": "system"], "content": ["parts": ["Private system instruction"]]]],
            "u1": ["parent": "root", "message": ["author": ["role": "user"], "content": ["parts": ["First question"]]]],
            "hidden": ["parent": "u1", "message": ["author": ["role": "assistant"], "channel": "analysis",
                "content": ["parts": ["Hidden reasoning"]]]],
            "branch": ["parent": "u1", "message": ["author": ["role": "assistant"], "content": ["parts": ["Abandoned branch"]]]],
            "a1": ["parent": "hidden", "message": ["author": ["role": "assistant"], "recipient": "all",
                "content": ["parts": ["First answer"]]]],
            "secret": ["parent": "a1", "message": ["author": ["role": "user"], "metadata": ["is_visually_hidden_from_conversation": true],
                "content": ["parts": ["Hidden user context"]]]],
            "u2": ["parent": "secret", "message": ["author": ["role": "user"], "content": ["parts": [
                "Follow-up", ["content_type": "image_asset_pointer", "asset_pointer": "private-attachment"],
            ]]]],
            "a2": ["parent": "u2", "message": ["author": ["role": "assistant"], "content": [
                "parts": [["content_type": "output_text", "text": "Second answer"]],
            ]]],
        ]
        return try JSONSerialization.data(withJSONObject: [
            "conversation_id": threadID.uuidString.lowercased(),
            "current_node": "a2",
            "mapping": nodes,
        ])
    }

    private func source() -> CachedCloudChat {
        CachedCloudChat(threadID: threadID, hostID: "chatgpt:source-account:source-user", ownerAccountID: UUID(),
            ownerDisplayName: "Source", title: "Review modification plan", projectID: "g-p-kicad",
            projectName: "kicad", updatedAt: Date())
    }

    private func credential(host: String = "chatgpt:source-account:source-user") -> CloudChatExportCredential {
        CloudChatExportCredential(accessToken: "synthetic-test-token", accountID: "source-account",
            hostID: host, profileHome: URL(fileURLWithPath: "/fixture-source"))
    }

    @Test func downloadsExactlyTheSelectedConversationWithItsOriginalOwnerAndPreservesVisibleTurns() async throws {
        let bytes = try fixture()
        let id = threadID
        let client = CloudChatExportClient { request in
            #expect(request.httpMethod == "GET")
            #expect(request.url?.scheme == "https")
            #expect(request.url?.host == "chatgpt.com")
            #expect(request.url?.path == "/backend-api/conversation/\(id.uuidString.lowercased())")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic-test-token")
            #expect(request.value(forHTTPHeaderField: "ChatGPT-Account-Id") == "source-account")
            #expect(request.httpBody == nil)
            return (bytes, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!)
        }
        let imported = try await client.fetch(source: source(), credential: credential())
        #expect(imported.threadID == id)
        #expect(imported.messages == [
            .init(role: .user, text: "First question"),
            .init(role: .assistant, text: "First answer"),
            .init(role: .user, text: "Follow-up"),
            .init(role: .assistant, text: "Second answer"),
        ])
        #expect(!imported.textPreview.contains("Hidden"))
        #expect(!imported.textPreview.contains("Abandoned"))
        #expect(!imported.textPreview.contains("private-attachment"))
    }

    @Test func neverSendsACredentialForAnotherOwner() async throws {
        let client = CloudChatExportClient { _ in
            Issue.record("A mismatched owner must not make a network request")
            throw CloudChatExportError.unavailable
        }
        await #expect(throws: CloudChatExportError.accessDenied) {
            try await client.fetch(source: source(), credential: credential(host: "chatgpt:other-account:other-user"))
        }
    }

    @Test(arguments: [401, 403, 404, 500])
    func deniedResponsesFailWithoutImportingAnything(status: Int) async throws {
        let client = CloudChatExportClient { request in
            (Data(), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
        let expected: CloudChatExportError = status == 401 ? .authenticationRequired
            : (status == 403 || status == 404 ? .accessDenied : .unavailable)
        await #expect(throws: expected) {
            try await client.fetch(source: source(), credential: credential())
        }
    }

    @Test func malformedHistoryDoesNotImportAnotherConversationOrCycle() throws {
        let other = UUID()
        #expect(throws: CloudChatExportError.invalidResponse) {
            try CloudChatExportClient.parse(fixture(), threadID: other)
        }
        let cycle = try JSONSerialization.data(withJSONObject: [
            "current_node": "cycle", "mapping": ["cycle": ["parent": "cycle", "message": NSNull()]],
        ])
        #expect(throws: CloudChatExportError.invalidResponse) {
            try CloudChatExportClient.parse(cycle, threadID: threadID)
        }
        let incomplete = try JSONSerialization.data(withJSONObject: [
            "current_node": "u", "mapping": [
                "u": ["parent": NSNull(), "message": ["author": ["role": "user"], "content": ["parts": ["Only a prompt"]]]],
            ],
        ])
        #expect(throws: CloudChatExportError.noVisibleHistory) {
            try CloudChatExportClient.parse(incomplete, threadID: threadID)
        }
    }

    @Test func cloudBlockPagesAreNotTreatedAsAccountDenialsOrConversationHistory() async throws {
        for (status, type, expected) in [
            (403, "text/html; charset=UTF-8", CloudChatExportError.networkBlocked),
            (403, "application/json", .accessDenied),
            (404, "text/html", .accessDenied),
            (200, "text/html", .networkBlocked),
            (200, "text/plain", .invalidResponse),
        ] {
            let client = CloudChatExportClient { request in
                (Data(), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil,
                    headerFields: ["Content-Type": type])!)
            }
            await #expect(throws: expected) {
                try await client.fetch(source: source(), credential: credential())
            }
        }
    }
}
#endif
