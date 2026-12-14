import Foundation

/// A saved local thread, not a ChatGPT cloud conversation.
public struct LocalChat: Equatable, Identifiable, Sendable {
    public let id: UUID
    public let title: String
    public let cwd: String
    public let updatedAt: Date
    public let canResumeOriginal: Bool

    public var desktopURL: URL {
        // Only parsed UUIDs can enter a Desktop deep link; no prompts or remote host IDs.
        URL(string: "codex://threads/\(id.uuidString.lowercased())")!
    }
}

public protocol LocalChatClient: Sendable {
    func listLocalChats(profileHome: URL, archived: Bool) async throws -> [LocalChat]
    func forkLocalChat(profileHome: URL, threadID: UUID) async throws -> UUID
}

public enum LocalChatError: LocalizedError, Equatable, Sendable {
    case unavailable
    case accountChanged
    case invalidPagination
    case notLocal

    public var errorDescription: String? {
        switch self {
        case .unavailable: "Local chat history is unavailable."
        case .accountChanged: "The active account changed. Reopen Shared Local Chats and try again."
        case .invalidPagination: "Codex returned an invalid local history cursor."
        case .notLocal: "This chat is not a saved thread in the local Codex home."
        }
    }
}
