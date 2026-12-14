#if os(macOS)
import Foundation

public struct ImportedChatMessage: Codable, Equatable, Sendable {
    public enum Role: String, Codable, Sendable { case user, assistant }
    public let role: Role
    public let text: String
}

public struct ImportedCloudConversation: Sendable {
    public let threadID: UUID
    public let messages: [ImportedChatMessage]

    var textPreview: String {
        messages.map { "### " + ($0.role == .user ? "User" : "Assistant") + "\n\n" + $0.text }
            .joined(separator: "\n\n")
    }
}

/// Kept in memory only, scoped to the verified owner of the selected cloud chat.
public struct CloudChatExportCredential: Sendable {
    let accessToken: String
    let accountID: String
    let hostID: String
    let profileHome: URL
}

public enum CloudChatExportError: LocalizedError, Equatable, Sendable {
    case authenticationRequired
    case accessDenied
    case networkBlocked
    case unavailable
    case invalidResponse
    case noVisibleHistory
    case tooLarge

    public var errorDescription: String? {
        switch self {
        case .authenticationRequired: "The owning account needs a fresh sign-in to read this chat."
        case .accessDenied: "The owning account was not allowed to read this cloud conversation. Its history was not copied."
        case .networkBlocked: "ChatGPT returned a web access-block or sign-in page instead of conversation history. Nothing was copied. Retry only through an authorized connection."
        case .unavailable: "Could not download the selected conversation from ChatGPT. Try again when the service is reachable."
        case .invalidResponse: "ChatGPT returned an unsupported conversation history. Nothing was imported."
        case .noVisibleHistory: "This conversation did not contain importable user or assistant messages."
        case .tooLarge: "This selected conversation is too large for the local importer."
        }
    }
}

public protocol CloudChatContentReading: Sendable {
    func fetch(source: CachedCloudChat, credential: CloudChatExportCredential) async throws -> ImportedCloudConversation
}

public protocol CloudChatCredentialRefreshing: Sendable {
    func refreshCloudChatCredential(profileHome: URL) async throws
}

/// The installed Desktop client reads individual ChatGPT conversations at this
/// fixed first-party HTTPS origin. Never accept a URL from a cached conversation,
/// settings file, or redirect. There are no write requests or token logging.
public struct CloudChatExportClient: CloudChatContentReading {
    typealias ReadTransport = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)
    private let transport: ReadTransport
    static let maximumResponseBytes = 32 * 1024 * 1024
    static let maximumHistoryBytes = 16 * 1024 * 1024

    public init() {
        self.transport = Self.readFromChatGPT
    }

    init(transport: @escaping ReadTransport) {
        self.transport = transport
    }

    public func fetch(source: CachedCloudChat, credential: CloudChatExportCredential) async throws -> ImportedCloudConversation {
        guard source.hostID == credential.hostID else { throw CloudChatExportError.accessDenied }
        let url = URL(string: "https://chatgpt.com/backend-api/conversation/\(source.threadID.uuidString.lowercased())")!
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 35)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(credential.accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue(credential.accountID, forHTTPHeaderField: "ChatGPT-Account-Id")
        request.setValue("Codex Account Switcher", forHTTPHeaderField: "originator")
        let data: Data
        let response: HTTPURLResponse
        do { (data, response) = try await transport(request) }
        catch is CancellationError { throw CancellationError() }
        catch let error as CloudChatExportError { throw error }
        catch { throw CloudChatExportError.unavailable }
        guard response.url == url else { throw CloudChatExportError.accessDenied }
        let contentType = response.value(forHTTPHeaderField: "Content-Type")?
            .components(separatedBy: ";").first?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch response.statusCode {
        case 200:
            if let contentType, contentType != "application/json", !contentType.hasSuffix("+json") {
                throw contentType == "text/html" ? CloudChatExportError.networkBlocked : CloudChatExportError.invalidResponse
            }
        case 401: throw CloudChatExportError.authenticationRequired
        case 403:
            throw contentType == "text/html" ? CloudChatExportError.networkBlocked : CloudChatExportError.accessDenied
        case 404: throw CloudChatExportError.accessDenied
        default: throw CloudChatExportError.unavailable
        }
        guard data.count <= Self.maximumResponseBytes else { throw CloudChatExportError.tooLarge }
        return try Self.parse(data, threadID: source.threadID)
    }

    /// Follow only the selected current branch, parent-to-child. Never inject
    /// system/developer messages, internal tool calls, or executable attachments.
    static func parse(_ bytes: Data, threadID: UUID) throws -> ImportedCloudConversation {
        guard let document = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any],
              let mapping = document["mapping"] as? [String: Any],
              let current = document["current_node"] as? String, mapping[current] != nil else {
            throw CloudChatExportError.invalidResponse
        }
        for key in ["id", "conversation_id"] {
            if let raw = document[key] as? String, UUID(uuidString: raw) != threadID {
                throw CloudChatExportError.invalidResponse
            }
        }
        var visited = Set<String>()
        var reversed: [ImportedChatMessage] = []
        var currentID: String? = current
        var totalBytes = 0
        while let id = currentID {
            guard visited.insert(id).inserted, visited.count <= 100_000,
                  let node = mapping[id] as? [String: Any] else { throw CloudChatExportError.invalidResponse }
            if let message = node["message"] as? [String: Any],
               let author = message["author"] as? [String: Any],
               let rawRole = author["role"] as? String,
               let role = ImportedChatMessage.Role(rawValue: rawRole),
               let content = message["content"] as? [String: Any] {
                let metadata = message["metadata"] as? [String: Any] ?? [:]
                let recipient = message["recipient"] as? String
                let channel = message["channel"] as? String
                let hidden = metadata["is_visually_hidden_from_conversation"] as? Bool == true
                let visibleAssistant = role != .assistant ||
                    ((recipient == nil || recipient == "all") && channel != "analysis")
                if !hidden && visibleAssistant {
                    let parts = (content["parts"] as? [Any] ?? []).compactMap { part -> String? in
                        if let text = part as? String { return text }
                        if let object = part as? [String: Any],
                           let kind = object["content_type"] as? String,
                           ["text", "input_text", "output_text"].contains(kind) {
                            return object["text"] as? String
                        }
                        return nil
                    }
                    let text = parts.isEmpty ? (content["text"] as? String ?? "") : parts.joined(separator: "\n")
                    if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        totalBytes += text.utf8.count
                        guard totalBytes <= maximumHistoryBytes else { throw CloudChatExportError.tooLarge }
                        reversed.append(.init(role: role, text: text))
                    }
                }
            }
            switch node["parent"] {
            case nil, is NSNull: currentID = nil
            case let parent as String: currentID = parent
            default: throw CloudChatExportError.invalidResponse
            }
        }
        let messages = Array(reversed.reversed())
        // An existing Work conversation can have a title and user placeholders
        // while its assistant history is unavailable. Do not register that as a
        // successful continuation of the original conversation.
        guard messages.contains(where: { $0.role == .user }),
              messages.contains(where: { $0.role == .assistant }) else {
            throw CloudChatExportError.noVisibleHistory
        }
        return ImportedCloudConversation(threadID: threadID, messages: messages)
    }

    private static func readFromChatGPT(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.timeoutIntervalForResource = 60
        let session = URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (stream, result) = try await session.bytes(for: request)
        guard let response = result as? HTTPURLResponse else { throw CloudChatExportError.invalidResponse }
        guard response.statusCode == 200 else { return (Data(), response) }
        guard response.expectedContentLength <= Int64(maximumResponseBytes) else { throw CloudChatExportError.tooLarge }
        var data = Data()
        for try await byte in stream {
            guard data.count < maximumResponseBytes else { throw CloudChatExportError.tooLarge }
            data.append(byte)
        }
        return (data, response)
    }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
}
#endif
