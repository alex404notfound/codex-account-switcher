#if os(macOS)
import Foundation

/// An explicitly selected text snapshot, stored outside either profile.
/// It is not a new cloud conversation or an alias of the original.
public struct SharedChatCopy: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let sourceThreadID: UUID
    public let sourceAccountID: UUID
    public let title: String
    public let projectName: String?
    public let savedAt: Date
    public var sourceProjectID: String?
    public var nativeThreadID: UUID?
    public var nativeProjectID: String?
    public var structuredHistory: Bool?
}

public enum SharedChatCopyError: LocalizedError, Equatable, Sendable {
    case empty
    case tooLarge
    case notSelected
    case invalidCopy
    case unsafeProject
    case nativeNotVisible

    public var errorDescription: String? {
        switch self {
        case .empty: "The selected conversation has no readable text."
        case .tooLarge: "The transcript exceeds the 16 MiB local copy limit."
        case .notSelected: "The selected original could not be verified against its owning account."
        case .invalidCopy: "The local copy is missing or invalid."
        case .unsafeProject: "The target project is not local-only. The original and local snapshot were not changed."
        case .nativeNotVisible: "The snapshot is saved, but Codex could not register its native local copy. Try publishing again."
        }
    }
}

public struct NativeSharedChatImport: Sendable {
    public let threadID: UUID
    public let title: String
    public let cwd: URL
    public let projectName: String
    public let projectKey: String
}

public protocol NativeSharedChatImporting: Sendable {
    func registerNativeSharedChat(profileHome: URL, imported: NativeSharedChatImport) async throws -> String
}
#endif
