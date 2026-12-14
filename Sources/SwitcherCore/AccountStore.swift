import Foundation
#if canImport(Darwin)
import Darwin
#endif
#if os(macOS)
import CryptoKit
#endif
#if os(Windows)
import SwitcherPlatform
#endif

public protocol AccountStoring: Sendable {
    func loadRegistry() async throws -> AccountRegistry
    func profile(id: UUID) async throws -> AccountProfile
    func activeCredentialExists() async -> Bool
    func clearActiveCredential() async throws
    func activeCodexHome() async -> URL
    func saveCurrentCredential() async throws
    func prepareDesktopAccountHandoff() async throws
    func activateTargetCredential(id: UUID) async throws
    func restoreActiveCredential(id: UUID) async throws
    func commitActiveAccountID(_ id: UUID) async throws
}

public actor AccountStore: AccountStoring {
    public let baseURL: URL
    public let activeHomeURL: URL

    private let fileManager: FileManager
    private let legacyBaseURL: URL?
    private var registry: AccountRegistry?
    private var usageCache: UsageCache?

    public init(
        baseURL: URL? = nil,
        legacyBaseURL: URL? = nil,
        activeHomeURL: URL? = nil,
        fileManager: FileManager = .default
    ) {
        self.fileManager = fileManager
        #if os(Windows)
        let applicationSupportURL = URL(fileURLWithPath: ProcessInfo.processInfo.environment["LOCALAPPDATA"]
            ?? fileManager.homeDirectoryForCurrentUser.appendingPathComponent("AppData/Local").path)
        #else
        let applicationSupportURL = fileManager.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        )[0]
        #endif
        if let baseURL {
            self.baseURL = baseURL
            self.legacyBaseURL = legacyBaseURL
        } else {
            self.baseURL = applicationSupportURL.appending(
                path: "Codex Account Switcher",
                directoryHint: .isDirectory
            )
            self.legacyBaseURL = applicationSupportURL.appending(
                path: "Codex Account Switcher Lite",
                directoryHint: .isDirectory
            )
        }
        self.activeHomeURL = activeHomeURL
            ?? ProcessInfo.processInfo.environment["CODEX_HOME"].map { URL(fileURLWithPath: $0) }
            ?? fileManager.homeDirectoryForCurrentUser.appending(path: ".codex", directoryHint: .isDirectory)
    }

    private var accountsURL: URL { baseURL.appending(path: "accounts.json") }
    private var settingsURL: URL { baseURL.appending(path: "settings.json") }
    private var usageCacheURL: URL { baseURL.appending(path: "usage-cache.json") }
    private var profilesURL: URL { baseURL.appending(path: "accounts", directoryHint: .isDirectory) }
    public nonisolated var resetExpiryLogURL: URL { baseURL.appending(path: "reset-expiry-experiment.jsonl") }

    func loadResetExpiryLog() throws -> [ResetExpiryEvent] {
        try prepareDirectories()
        guard fileManager.fileExists(atPath: resetExpiryLogURL.path) else { return [] }
        return try readChecked(resetExpiryLogURL).split(separator: 0x0A).map {
            try Self.decoder.decode(ResetExpiryEvent.self, from: Data($0))
        }
    }

    func appendResetExpiryLog(_ events: [ResetExpiryEvent]) throws {
        try prepareDirectories()
        try checkPath(resetExpiryLogURL)
        if !fileManager.fileExists(atPath: resetExpiryLogURL.path) {
            try secureAtomicWrite(Data(), to: resetExpiryLogURL)
        }
        try restrictPermissions(resetExpiryLogURL, directory: false)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        var bytes = Data()
        for event in events {
            bytes.append(try encoder.encode(event))
            bytes.append(0x0A)
        }
        let handle = try FileHandle(forWritingTo: resetExpiryLogURL)
        do {
            try handle.seekToEnd()
            try handle.write(contentsOf: bytes)
            try handle.synchronize()
        } catch {
            try? handle.close()
            throw error
        }
        try handle.close()
    }

    public func loadRegistry() throws -> AccountRegistry {
        try prepareDirectories()
        if let registry { return registry }
        guard fileManager.fileExists(atPath: accountsURL.path) else {
            registry = .empty
            return .empty
        }
        var loaded = try Self.decoder.decode(AccountRegistry.self, from: readChecked(accountsURL))
        var changed = false
        for index in loaded.accounts.indices where loaded.accounts[index].accountID == nil {
            let profile = loaded.accounts[index]
            if let identity = try CredentialIdentity.read(from: profileHome(id: profile.id)) {
                if let expected = profile.email, let actual = identity.email,
                   expected.caseInsensitiveCompare(actual) != .orderedSame {
                    throw AccountStoreError.activeCredentialMismatch
                }
                loaded.accounts[index].accountID = identity.accountID
                changed = true
            }
        }
        if changed { try saveRegistry(loaded) }
        registry = loaded
        return loaded
    }

    public func loadSettings() throws -> AppSettings {
        try prepareDirectories()
        guard fileManager.fileExists(atPath: settingsURL.path) else { return .default }
        return try Self.decoder.decode(AppSettings.self, from: readChecked(settingsURL))
    }

    #if os(macOS)
    /// Read only Desktop's cached discovery metadata for verified saved principals.
    /// The active credential is authoritative for the currently selected profile.
    public func cachedCloudChats() throws -> [CachedCloudChat] {
        let registry = try loadRegistry()
        var owners: [CachedCloudChatCatalog.Owner] = []
        var seen = Set<String>()
        for profile in registry.accounts {
            let home = profile.id == registry.activeAccountID ? activeHomeURL : profileHome(id: profile.id)
            let url = home.appending(path: "auth.json")
            guard let data = try? readChecked(url),
                  let identity = try? CredentialIdentity.decode(data),
                  identity.matches(profile),
                  let principal = try? CredentialIdentity.rendererAccountPrincipal(data) else { continue }
            let owner = CachedCloudChatCatalog.Owner(profile: profile, principal: principal)
            if seen.insert(owner.hostID).inserted { owners.append(owner) }
        }
        return try CachedCloudChatCatalog.read(home: activeHomeURL, owners: owners)
    }

    private var sharedChatsURL: URL { baseURL.appending(path: "shared-local-chats", directoryHint: .isDirectory) }

    public func cloudExportCredential(source: CachedCloudChat) throws -> CloudChatExportCredential {
        let registry = try loadRegistry()
        guard let profile = registry.accounts.first(where: { $0.id == source.ownerAccountID }),
              try cachedCloudChats().contains(where: {
                  $0.id == source.id && $0.ownerAccountID == source.ownerAccountID
              }) else { throw CloudChatExportError.accessDenied }
        let home = profile.id == registry.activeAccountID ? activeHomeURL : profileHome(id: profile.id)
        let data = try readChecked(home.appending(path: "auth.json"))
        guard let identity = try CredentialIdentity.decode(data), identity.matches(profile) else {
            throw CloudChatExportError.accessDenied
        }
        return try CredentialIdentity.cloudExportCredential(data, hostID: source.hostID, profileHome: home)
    }

    public func existingAutomaticCopy(source: CachedCloudChat) throws -> SharedChatCopy? {
        try listSharedChatCopies().first {
            $0.sourceThreadID == source.threadID && $0.sourceAccountID == source.ownerAccountID
                && $0.structuredHistory == true
        }
    }

    public func saveImportedCloudChat(source: CachedCloudChat, conversation: ImportedCloudConversation) throws -> SharedChatCopy {
        // Recheck the original owner after the asynchronous read. The active
        // account is intentionally not required to be the source account.
        _ = try cloudExportCredential(source: source)
        guard conversation.threadID == source.threadID,
              conversation.messages.contains(where: { $0.role == .user }),
              conversation.messages.contains(where: { $0.role == .assistant }) else {
            throw CloudChatExportError.invalidResponse
        }
        if let existing = try existingAutomaticCopy(source: source) { return existing }
        return try persistSharedChatCopy(source: source, markdown: conversation.textPreview, messages: conversation.messages)
    }

    public func saveSharedChatCopy(source: CachedCloudChat, markdown: String) throws -> SharedChatCopy {
        let registry = try loadRegistry()
        guard registry.activeAccountID == source.ownerAccountID,
              try cachedCloudChats().contains(where: {
                  $0.id == source.id && $0.ownerAccountID == source.ownerAccountID
              }) else { throw SharedChatCopyError.notSelected }
        return try persistSharedChatCopy(source: source, markdown: markdown, messages: nil)
    }

    private func persistSharedChatCopy(source: CachedCloudChat, markdown: String, messages: [ImportedChatMessage]?) throws -> SharedChatCopy {
        guard !markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw SharedChatCopyError.empty }
        let bytes = Data(markdown.utf8)
        guard bytes.count <= 16 * 1024 * 1024 else { throw SharedChatCopyError.tooLarge }
        try prepareDirectories()
        let root = sharedChatsURL
        try fileManager.createDirectory(at: root, withIntermediateDirectories: true)
        guard try root.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
            throw SharedChatCopyError.invalidCopy
        }
        try restrictPermissions(root, directory: true)
        let copy = SharedChatCopy(id: UUID(), sourceThreadID: source.threadID,
            sourceAccountID: source.ownerAccountID, title: source.title,
            projectName: source.projectName, savedAt: Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970)),
            sourceProjectID: source.projectID, structuredHistory: messages != nil)
        let directory = root.appending(path: copy.id.uuidString, directoryHint: .isDirectory)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        do {
            try secureAtomicWrite(bytes, to: directory.appending(path: "conversation.md"))
            if let messages {
                try writeJSON(messages, to: directory.appending(path: "messages.json"))
            }
            // The manifest is the commit marker; an incomplete copy is never listed.
            try writeJSON(copy, to: directory.appending(path: "record.json"))
            return copy
        } catch {
            try? fileManager.removeItem(at: directory)
            throw error
        }
    }

    public func listSharedChatCopies() throws -> [SharedChatCopy] {
        let root = sharedChatsURL
        guard fileManager.fileExists(atPath: root.path) else { return [] }
        guard try root.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
            throw SharedChatCopyError.invalidCopy
        }
        let directories = try fileManager.contentsOfDirectory(at: root,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        return directories.compactMap { directory in
            guard let id = UUID(uuidString: directory.lastPathComponent),
                  let values = try? directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                  values.isDirectory == true, values.isSymbolicLink != true,
                  let copy = try? readSharedChatRecord(id: id) else { return nil }
            return copy
        }.sorted { $0.savedAt > $1.savedAt }
    }

    public func readSharedChatCopy(id: UUID) throws -> String {
        _ = try readSharedChatRecord(id: id)
        let path = sharedChatsURL.appending(path: id.uuidString).appending(path: "conversation.md")
        guard try path.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true,
              let bytes = try? readChecked(path), bytes.count <= 16 * 1024 * 1024,
              let text = String(data: bytes, encoding: .utf8) else { throw SharedChatCopyError.invalidCopy }
        return text
    }

    private func readImportedMessages(_ copy: SharedChatCopy) throws -> [ImportedChatMessage]? {
        guard copy.structuredHistory == true else { return nil }
        let path = sharedChatsURL.appending(path: copy.id.uuidString).appending(path: "messages.json")
        guard try path.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
            throw SharedChatCopyError.invalidCopy
        }
        return try Self.decoder.decode([ImportedChatMessage].self, from: readChecked(path))
    }

    /// Stage only a new generated rollout. The original cloud chat, existing
    /// histories and their account metadata are never modified.
    public func prepareNativeSharedChat(id: UUID) throws -> NativeSharedChatImport {
        let copy = try readSharedChatRecord(id: id)
        let projectKey = "switcher-local-" + SHA256.hash(data: Data(
            "\(copy.sourceAccountID.uuidString):\(copy.sourceProjectID ?? copy.projectName ?? "unfiled")".utf8
        )).map { String(format: "%02x", $0) }.joined()
        let projectRoot = baseURL.appending(path: "shared-local-projects", directoryHint: .isDirectory)
        let workspace = projectRoot.appending(path: projectKey, directoryHint: .isDirectory)
        if fileManager.fileExists(atPath: projectRoot.path) {
            guard try projectRoot.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
                throw SharedChatCopyError.invalidCopy
            }
        }
        try fileManager.createDirectory(at: workspace, withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o700])
        for path in [projectRoot, workspace] {
            guard try path.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
                throw SharedChatCopyError.invalidCopy
            }
            try restrictPermissions(path, directory: true)
        }
        let destination = SharedChatNativeRollout.location(home: activeHomeURL, copy: copy)
        if copy.nativeThreadID == nil {
            let directory = destination.deletingLastPathComponent()
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true,
                                            attributes: [.posixPermissions: 0o700])
            guard directory.resolvingSymlinksInPath().path.hasPrefix(activeHomeURL.resolvingSymlinksInPath().path + "/") else {
                throw SharedChatCopyError.invalidCopy
            }
            if fileManager.fileExists(atPath: destination.path) {
                guard try destination.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true,
                      SharedChatNativeRollout.isOurImport(try readChecked(destination), id: copy.id) else {
                    throw SharedChatCopyError.invalidCopy
                }
            } else {
                let bytes = try SharedChatNativeRollout.data(copy: copy, cwd: workspace,
                    markdown: readSharedChatCopy(id: copy.id), messages: readImportedMessages(copy))
                try secureAtomicWrite(bytes, to: destination, replaceExisting: false)
            }
        }
        return NativeSharedChatImport(threadID: copy.id, title: copy.title + " (local copy)", cwd: workspace,
            projectName: (copy.projectName ?? "Shared chats") + " (local shared)", projectKey: projectKey)
    }

    public func commitNativeSharedChat(id: UUID, projectID: String) throws -> SharedChatCopy {
        var copy = try readSharedChatRecord(id: id)
        copy.nativeThreadID = id
        copy.nativeProjectID = projectID
        try writeJSON(copy, to: sharedChatsURL.appending(path: id.uuidString).appending(path: "record.json"))
        return copy
    }

    private func readSharedChatRecord(id: UUID) throws -> SharedChatCopy {
        let root = sharedChatsURL
        let directory = root.appending(path: id.uuidString, directoryHint: .isDirectory)
        let manifest = directory.appending(path: "record.json")
        for path in [root, directory, manifest] {
            guard try path.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
                throw SharedChatCopyError.invalidCopy
            }
        }
        let copy = try Self.decoder.decode(SharedChatCopy.self, from: readChecked(manifest))
        guard copy.id == id, copy.nativeThreadID == nil || copy.nativeThreadID == id else {
            throw SharedChatCopyError.invalidCopy
        }
        return copy
    }
    #endif

    public func saveSettings(_ settings: AppSettings) throws {
        try prepareDirectories()
        try writeJSON(settings, to: settingsURL)
    }

    public func loadUsageCache() throws -> UsageCache {
        try prepareDirectories()
        if let usageCache { return usageCache }
        guard fileManager.fileExists(atPath: usageCacheURL.path) else {
            usageCache = .empty
            return .empty
        }
        let loaded = try Self.decoder.decode(UsageCache.self, from: readChecked(usageCacheURL))
        usageCache = loaded
        return loaded
    }

    public func cacheWeeklyUsage(_ usage: WeeklyUsage, profileID: UUID, fetchedAt: Date = Date()) throws {
        let registry = try loadRegistry()
        guard registry.accounts.contains(where: { $0.id == profileID }) else { return }
        var cache = try loadUsageCache()
        let entry = UsageCacheEntry(profileID: profileID, usage: usage, fetchedAt: fetchedAt)
        if let index = cache.entries.firstIndex(where: { $0.profileID == profileID }) {
            cache.entries[index] = entry
        } else {
            cache.entries.append(entry)
        }
        try saveUsageCache(cache)
    }

    public func profile(id: UUID) throws -> AccountProfile {
        let registry = try loadRegistry()
        guard let profile = registry.accounts.first(where: { $0.id == id }) else {
            throw AccountStoreError.profileNotFound
        }
        return profile
    }

    public func profileHome(id: UUID) -> URL {
        profilesURL.appending(path: id.uuidString, directoryHint: .isDirectory)
    }

    public func readSubscriptionSnapshot(profile: AccountProfile, isActive: Bool) -> SubscriptionSnapshot? {
        func read(_ path: URL) -> SubscriptionSnapshot? {
            guard let credential = try? readChecked(path) else { return nil }
            return SubscriptionSnapshotReader.read(
                credential: credential,
                expectedAccountID: profile.accountID,
                expectedEmail: profile.email
            )
        }

        let saved = read(profileHome(id: profile.id).appending(path: "auth.json"))
        guard isActive else { return saved }
        let current = read(activeHomeURL.appending(path: "auth.json"))
        guard let current else { return saved }
        guard let saved else { return current }
        return current.lastChecked >= saved.lastChecked ? current : saved
    }

    public func activeCodexHome() -> URL { activeHomeURL }

    public func activeCredentialExists() -> Bool {
        fileManager.fileExists(atPath: activeHomeURL.appending(path: "auth.json").path)
    }

    public func createProfileDirectory(id: UUID) throws -> URL {
        try prepareDirectories()
        let directory = profileHome(id: id)
        try checkPath(directory)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: false)
        try restrictPermissions(directory, directory: true)
        return directory
    }

    public func importCurrentProfile(_ profile: AccountProfile) throws {
        let source = activeHomeURL.appending(path: "auth.json")
        guard fileManager.fileExists(atPath: source.path) else {
            throw AccountStoreError.activeCredentialMissing
        }
        try importProfile(profile, credential: readChecked(source))
    }

    private func importProfile(_ profile: AccountProfile, credential: Data) throws {
        let home = try createProfileDirectory(id: profile.id)
        try secureAtomicWrite(credential, to: home.appending(path: "auth.json"))

        var current = try loadRegistry()
        current.accounts.append(profile)
        current.activeAccountID = profile.id
        try saveRegistry(current)
    }

    public func addProfile(_ profile: AccountProfile) throws {
        let authURL = profileHome(id: profile.id).appending(path: "auth.json")
        guard fileManager.fileExists(atPath: authURL.path) else {
            throw AccountStoreError.targetCredentialMissing
        }
        try restrictPermissions(authURL, directory: false)
        var current = try loadRegistry()
        let identity = AccountIdentity(accountID: profile.accountID, email: profile.email)
        guard !current.accounts.contains(where: { identity.matches($0) }) else {
            throw AccountStoreError.duplicateAccount
        }
        current.accounts.append(profile)
        try saveRegistry(current)
    }

    public func discardUnregisteredProfile(id: UUID) throws {
        guard try !loadRegistry().accounts.contains(where: { $0.id == id }) else { return }
        let directory = profileHome(id: id)
        if fileManager.fileExists(atPath: directory.path) { try removeProfileDirectory(directory) }
    }

    private func registerActiveIdentity(_ identity: AccountIdentity, credential bytes: Data) throws {
        let current = try loadRegistry()
        if let profile = current.accounts.first(where: { identity.matches($0) }) {
            let destination = profileHome(id: profile.id).appending(path: "auth.json")
            if try readChecked(destination) != bytes { try secureAtomicWrite(bytes, to: destination) }
            if current.activeAccountID != profile.id { try commitActiveAccountID(profile.id) }
        } else {
            let candidate = AccountProfile(id: UUID(), displayName: identity.suggestedDisplayName,
                email: identity.email, accountID: identity.accountID, createdAt: Date(), lastUsedAt: Date())
            try importProfile(candidate, credential: bytes)
        }
    }

    /// The live login determines the active profile. Identify and save the same credential bytes.
    public func syncActiveCredential() throws -> AccountRegistry {
        var current = try loadRegistry()
        guard activeCredentialExists() else {
            if current.activeAccountID != nil {
                current.activeAccountID = nil
                try saveRegistry(current)
            }
            return current
        }
        let bytes = try readChecked(activeHomeURL.appending(path: "auth.json"))
        guard let identity = try CredentialIdentity.decode(bytes) else {
            throw CodexClientError.identityUnavailable
        }
        try registerActiveIdentity(identity, credential: bytes)
        return try loadRegistry()
    }

    public func removeAccount(id: UUID) throws {
        var current = try loadRegistry()
        guard current.activeAccountID != id else {
            throw AccountStoreError.cannotRemoveActiveAccount
        }
        guard current.accounts.contains(where: { $0.id == id }) else {
            throw AccountStoreError.profileNotFound
        }
        var cache = try loadUsageCache()
        if cache.entries.contains(where: { $0.profileID == id }) {
            cache.entries.removeAll(where: { $0.profileID == id })
            try saveUsageCache(cache)
        }
        let original = current
        current.accounts.removeAll(where: { $0.id == id })
        try saveRegistry(current)
        do {
            try removeProfileDirectory(profileHome(id: id))
        } catch {
            let removalError = error
            do {
                try saveRegistry(original)
            } catch {
                throw NSError(domain: "CodexAccountSwitcher.AccountStore", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: "\(removalError.localizedDescription) Restoring the account list also failed: \(error.localizedDescription)",
                ])
            }
            throw removalError
        }
    }

    public func saveCurrentCredential() throws {
        let current = try loadRegistry()
        guard let activeID = current.activeAccountID else {
            throw AccountStoreError.activeProfileMissing
        }
        guard current.accounts.contains(where: { $0.id == activeID }) else {
            throw AccountStoreError.activeProfileMissing
        }
        let source = activeHomeURL.appending(path: "auth.json")
        guard fileManager.fileExists(atPath: source.path) else {
            throw AccountStoreError.activeCredentialMissing
        }
        try copyCredential(from: source, to: profileHome(id: activeID).appending(path: "auth.json"))
    }

    public func activateTargetCredential(id: UUID) throws {
        try installCredential(id: id)
    }

    /// Called only after Desktop has exited and the outgoing login has been verified.
    public func prepareDesktopAccountHandoff() throws {
        let stateURL = activeHomeURL.appending(path: ".codex-global-state.json")
        let backupURL = activeHomeURL.appending(path: ".codex-global-state.json.bak")
        let source = fileManager.fileExists(atPath: stateURL.path) ? stateURL : backupURL
        guard fileManager.fileExists(atPath: source.path) else { return }
        let credentialURL = activeHomeURL.appending(path: "auth.json")
        let credential = activeCredentialExists() ? try readChecked(credentialURL) : nil
        if let updated = try DesktopAccountState.preparingHandoff(
            state: readChecked(source), credential: credential
        ) {
            // The CLI can sign in independently. Do not label the outgoing Desktop state
            // with a different login if auth.json changed after the switch preflight.
            let current = try loadRegistry()
            guard let activeID = current.activeAccountID,
                  let profile = current.accounts.first(where: { $0.id == activeID }),
                  let credential, let identity = try CredentialIdentity.decode(credential),
                  identity.matches(profile) else {
                throw AccountStoreError.activeCredentialMismatch
            }
            try secureAtomicWrite(updated, to: stateURL)
        }
    }

    public func clearActiveCredential() throws {
        try checkPath(activeHomeURL.appending(path: "auth.json"))
        try fileManager.removeItem(at: activeHomeURL.appending(path: "auth.json"))
    }

    public func restoreActiveCredential(id: UUID) throws {
        try installCredential(id: id)
    }

    private func installCredential(id: UUID) throws {
        _ = try profile(id: id)
        let source = profileHome(id: id).appending(path: "auth.json")
        guard fileManager.fileExists(atPath: source.path) else {
            throw AccountStoreError.targetCredentialMissing
        }

        try checkPath(activeHomeURL)
        try fileManager.createDirectory(at: activeHomeURL, withIntermediateDirectories: true)
        let destination = activeHomeURL.appending(path: "auth.json")
        try copyCredential(from: source, to: destination)
    }

    public func commitActiveAccountID(_ id: UUID) throws {
        var current = try loadRegistry()
        guard let index = current.accounts.firstIndex(where: { $0.id == id }) else {
            throw AccountStoreError.profileNotFound
        }
        current.activeAccountID = id
        current.accounts[index].lastUsedAt = Date()
        try saveRegistry(current)
    }

    private func saveRegistry(_ value: AccountRegistry) throws {
        try writeJSON(value, to: accountsURL)
        registry = value
    }

    private func saveUsageCache(_ value: UsageCache) throws {
        try writeJSON(value, to: usageCacheURL)
        usageCache = value
    }

    private func prepareDirectories() throws {
        try checkPath(baseURL)
        try checkPath(profilesURL)
        if !fileManager.fileExists(atPath: baseURL.path),
           let legacyBaseURL,
           fileManager.fileExists(atPath: legacyBaseURL.path) {
            try checkPath(legacyBaseURL)
            try fileManager.moveItem(at: legacyBaseURL, to: baseURL)
        }
        try fileManager.createDirectory(at: baseURL, withIntermediateDirectories: true)
        try restrictPermissions(baseURL, directory: true)
        try fileManager.createDirectory(at: profilesURL, withIntermediateDirectories: true)
        try restrictPermissions(profilesURL, directory: true)
    }

    private func copyCredential(from source: URL, to destination: URL) throws {
        let bytes = try readChecked(source)
        try secureAtomicWrite(bytes, to: destination)
    }

    private func checkPath(_ path: URL) throws {
        #if os(Windows)
        let error = switcher_check_path(path.path)
        guard error == 0 else { throw windowsError(error) }
        #endif
    }

    private func readChecked(_ path: URL) throws -> Data {
        try checkPath(path)
        return try Data(contentsOf: path)
    }

    private func removeProfileDirectory(_ path: URL) throws {
        #if os(Windows)
        func checkTree(_ directory: URL) throws {
            try checkPath(directory)
            for child in try fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isDirectoryKey]) {
                try checkPath(child)
                if try child.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true { try checkTree(child) }
            }
        }
        try checkTree(path)
        #endif
        try fileManager.removeItem(at: path)
    }

    private func secureAtomicWrite(_ bytes: Data, to destination: URL, replaceExisting: Bool = true) throws {
        #if os(Windows)
        let error = bytes.withUnsafeBytes { buffer in
            switcher_atomic_write(destination.path, buffer.baseAddress, buffer.count)
        }
        guard error == 0 else { throw windowsError(error) }
        #else
        let temporary = destination
            .deletingLastPathComponent()
            .appending(path: "\(destination.lastPathComponent).switcher-\(UUID().uuidString).tmp")
        let descriptor = Darwin.open(
            temporary.path,
            O_WRONLY | O_CREAT | O_EXCL,
            S_IRUSR | S_IWUSR
        )
        guard descriptor >= 0 else { throw currentPOSIXError() }

        do {
            try bytes.withUnsafeBytes { rawBuffer in
                guard let baseAddress = rawBuffer.baseAddress else { return }
                var offset = 0
                while offset < rawBuffer.count {
                    let count = Darwin.write(
                        descriptor,
                        baseAddress.advanced(by: offset),
                        rawBuffer.count - offset
                    )
                    guard count > 0 else { throw currentPOSIXError() }
                    offset += count
                }
            }
            guard Darwin.fsync(descriptor) == 0 else { throw currentPOSIXError() }
            guard Darwin.close(descriptor) == 0 else { throw currentPOSIXError() }
        } catch {
            _ = Darwin.close(descriptor)
            try? fileManager.removeItem(at: temporary)
            throw error
        }

        let install = replaceExisting
            ? Darwin.rename(temporary.path, destination.path)
            : Darwin.link(temporary.path, destination.path)
        if install != 0 {
            let error = currentPOSIXError()
            try? fileManager.removeItem(at: temporary)
            throw error
        }
        if !replaceExisting { try? fileManager.removeItem(at: temporary) }
        #endif
    }

    private func restrictPermissions(_ path: URL, directory: Bool) throws {
        #if os(Windows)
        let error = switcher_restrict_path(path.path, directory ? 1 : 0)
        guard error == 0 else { throw windowsError(error) }
        #else
        try fileManager.setAttributes([.posixPermissions: directory ? 0o700 : 0o600], ofItemAtPath: path.path)
        #endif
    }

    #if os(Windows)
    private func windowsError(_ code: UInt32) -> NSError {
        NSError(domain: "CodexAccountSwitcher.Windows", code: Int(code), userInfo: [
            NSLocalizedDescriptionKey: "Windows could not access private account storage (error \(code)).",
        ])
    }
    #else
    private func currentPOSIXError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
    #endif

    private func writeJSON<T: Encodable>(_ value: T, to destination: URL) throws {
        let bytes = try Self.encoder.encode(value)
        try secureAtomicWrite(bytes, to: destination)
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
}
