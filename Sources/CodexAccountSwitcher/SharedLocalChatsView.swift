import AppKit
import SwiftUI
import SwitcherCore

/// A deliberate, local-only entry point. Desktop's native account-filtered sidebar
/// is untouched; its fork API retains the original thread and creates a continuation.
struct SharedLocalChatsView: View {
    @ObservedObject var model: AppModel
    let account: AccountProfile
    let onBack: () -> Void

    @State private var chats: [LocalChat] = []
    @State private var cloudChats: [CachedCloudChat] = []
    @State private var sharedCopies: [SharedChatCopy] = []
    @State private var search = ""
    @State private var archived = false
    @State private var loading = true
    @State private var error: String?
    @State private var catalogError: String?
    @State private var reload = 0
    @State private var selectedChat: LocalChat?
    @State private var selectedCloud: CachedCloudChat?
    @State private var selectedCopy: SharedChatCopy?
    @State private var createdForkID: UUID?
    @State private var opening = false

    private var activeAccountUnchanged: Bool {
        model.activeIdentityConfirmed && model.activeAccountID == account.id
    }

    var body: some View {
        VStack(spacing: 0) {
            PopoverHeader(
                title: model.text("shared_local_chats"),
                backTitle: model.text("back"),
                onBack: {
                    if selectedChat != nil || selectedCloud != nil || selectedCopy != nil {
                        selectedChat = nil
                        selectedCloud = nil
                        selectedCopy = nil
                        createdForkID = nil
                        error = nil
                        reload += 1
                    } else { onBack() }
                }
            )
            .disabled(opening || model.isMutating)
            Divider()

            if let chat = selectedChat {
                confirmation(chat)
            } else if let chat = selectedCloud {
                cloudConfirmation(chat)
            } else if let copy = selectedCopy {
                SharedChatCopyDetail(model: model, copy: copy, account: account)
            } else {
                library
            }
        }
        .task(id: LoadRequest(archived: archived, reload: reload)) {
            await load()
        }
        .onChange(of: activeAccountUnchanged) { _, unchanged in
            if !unchanged {
                chats = []
                cloudChats = []
                sharedCopies = []
                selectedChat = nil
                selectedCloud = nil
                selectedCopy = nil
                error = LocalChatError.accountChanged.localizedDescription
            }
        }
    }

    private var library: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(model.text("shared_local_chats_hint"))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Label(model.format("shared_local_active", account.displayName), systemImage: "person.crop.circle")
                .font(.caption.weight(.medium))

            HStack {
                Picker("", selection: $archived) {
                    Text(model.text("shared_local_recent")).tag(false)
                    Text(model.text("shared_local_archived")).tag(true)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                Button {
                    reload += 1
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .help(model.text("shared_local_refresh"))
                .accessibilityLabel(model.text("shared_local_refresh"))
                .disabled(loading)
            }
            .disabled(!activeAccountUnchanged || opening || model.isMutating)

            TextField(model.text("shared_local_search"), text: $search)
                .textFieldStyle(.roundedBorder)

            Group {
                if loading {
                    ProgressView(model.text("shared_local_loading"))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let error, filteredChats.isEmpty && filteredCloudChats.isEmpty && filteredCopies.isEmpty {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if filteredChats.isEmpty && filteredCloudChats.isEmpty && filteredCopies.isEmpty && catalogError == nil {
                    Text(model.text("shared_local_empty"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 2) {
                            if let error {
                                Text(error).font(.caption).foregroundStyle(.secondary)
                            }
                            if !filteredCopies.isEmpty {
                                sectionLabel("shared_copy_header")
                                ForEach(filteredCopies) { copy in
                                    copyRow(copy)
                                }
                            }
                            if !filteredChats.isEmpty {
                                sectionLabel("shared_saved_local_header")
                            }
                            ForEach(filteredChats) { chat in
                                chatRow(chat)
                            }
                            if !filteredCloudChats.isEmpty {
                                sectionLabel("shared_cached_cloud_header")
                                ForEach(filteredCloudChats) { chat in
                                    cloudRow(chat)
                                }
                            }
                            if let catalogError {
                                Text(catalogError).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            .frame(height: 300)
        }
        .padding(12)
    }

    private var filteredChats: [LocalChat] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let published = archived ? Set<UUID>() : Set(sharedCopies.compactMap(\.nativeThreadID))
        let distinct = chats.filter { !published.contains($0.id) }
        guard !query.isEmpty else { return distinct }
        return distinct.filter {
            $0.title.localizedCaseInsensitiveContains(query) || $0.cwd.localizedCaseInsensitiveContains(query)
                || $0.id.uuidString.localizedCaseInsensitiveContains(query)
        }
    }

    private var filteredCloudChats: [CachedCloudChat] {
        guard !archived else { return [] }
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return cloudChats }
        return cloudChats.filter {
            $0.title.localizedCaseInsensitiveContains(query)
                || ($0.projectName?.localizedCaseInsensitiveContains(query) ?? false)
                || $0.ownerDisplayName.localizedCaseInsensitiveContains(query)
        }
    }

    private var filteredCopies: [SharedChatCopy] {
        guard !archived else { return [] }
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return query.isEmpty ? sharedCopies : sharedCopies.filter {
            $0.title.localizedCaseInsensitiveContains(query)
                || ($0.projectName?.localizedCaseInsensitiveContains(query) ?? false)
        }
    }

    private func copyRow(_ copy: SharedChatCopy) -> some View {
        Button {
            if let id = copy.nativeThreadID {
                Task { await open(URL(string: "codex://threads/\(id.uuidString.lowercased())")!) }
            } else {
                selectedCopy = copy
                error = nil
            }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "doc.on.doc")
                    .frame(width: 16).foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 3) {
                    Text(copy.title).font(.system(size: 12, weight: .medium)).lineLimit(2)
                    Text([copy.projectName, model.text(copy.nativeThreadID == nil ? "shared_copy_badge" : "shared_copy_native_badge")].compactMap { $0 }.joined(separator: " · "))
                        .font(.caption2).foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.secondary)
            }
            .padding(.vertical, 7).padding(.horizontal, 4).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(opening || model.isMutating || !activeAccountUnchanged)
    }

    private func sectionLabel(_ key: String) -> some View {
        Text(model.text(key))
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 8)
    }

    private func cloudRow(_ chat: CachedCloudChat) -> some View {
        Button {
            selectedCloud = chat
            error = nil
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "cloud")
                    .frame(width: 16)
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 3) {
                    Text(chat.title.isEmpty ? model.text("shared_local_untitled") : chat.title)
                        .font(.system(size: 12, weight: .medium))
                        .lineLimit(2)
                    Text([chat.projectName, chat.ownerDisplayName, model.text("shared_cached_cloud_badge")]
                        .compactMap { $0 }.joined(separator: " · "))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                Image(systemName: "chevron.right")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 7)
            .padding(.horizontal, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(opening || model.isMutating || !activeAccountUnchanged)
    }

    private func cloudConfirmation(_ chat: CachedCloudChat) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(chat.title).font(.headline).lineLimit(3)
            if let projectName = chat.projectName {
                Text(projectName).font(.caption).foregroundStyle(.secondary)
            }
            Text(model.format("shared_cached_cloud_hint", chat.ownerDisplayName))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text(model.text("shared_copy_select_hint"))
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let error { Text(error).font(.caption).foregroundStyle(.red) }
            if opening {
                ProgressView(model.text("shared_cloud_importing")).controlSize(.small)
            }
            HStack {
                Button(model.text("cancel")) { selectedCloud = nil; error = nil }
                Spacer()
                Button(model.text(chat.ownerAccountID == account.id ? "shared_local_open_original" : "shared_cached_cloud_switch")) {
                    Task { await switchAndOpen(chat) }
                }
                Button(model.text("shared_copy_make")) {
                    Task { await continueCloudChat(chat) }
                }
                .buttonStyle(.borderedProminent)
            }
            .disabled(opening || model.isMutating || !activeAccountUnchanged)
        }
        .padding(12)
    }

    private func chatRow(_ chat: LocalChat) -> some View {
        Button {
            if chat.canResumeOriginal {
                Task { await open(chat.desktopURL) }
            } else {
                selectedChat = chat
                error = nil
            }
        } label: {
            HStack(alignment: .center, spacing: 8) {
                Image(systemName: chat.canResumeOriginal ? "bubble.left" : "arrow.triangle.branch")
                    .frame(width: 16)
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 3) {
                    Text(chat.title.isEmpty ? model.text("shared_local_untitled") : chat.title)
                        .font(.system(size: 12, weight: .medium))
                        .lineLimit(2)
                    HStack(spacing: 5) {
                        Text(chat.canResumeOriginal ? model.text("shared_local_open") : model.text("shared_local_fork"))
                            .foregroundStyle(.secondary)
                        if !chat.cwd.isEmpty {
                            Text(URL(fileURLWithPath: chat.cwd).lastPathComponent)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    .font(.caption2)
                }
                Spacer(minLength: 4)
                Text(chat.updatedAt, style: .relative)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Image(systemName: "chevron.right")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 7)
            .padding(.horizontal, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(opening || model.isMutating || !activeAccountUnchanged)
    }

    private func confirmation(_ chat: LocalChat) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(chat.title.isEmpty ? model.text("shared_local_untitled") : chat.title)
                .font(.headline)
                .lineLimit(3)
            Text(model.format("shared_local_fork_hint", account.displayName))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let error {
                Text(error).font(.caption).foregroundStyle(.red)
            }
            if opening {
                ProgressView(model.text("shared_local_loading")).controlSize(.small)
            }
            HStack {
                Button(model.text("shared_local_open_original")) {
                    Task { await open(chat.desktopURL) }
                }
                Spacer()
                Button(model.text(createdForkID == nil ? "shared_local_fork" : "shared_local_open")) {
                    Task {
                        if let id = createdForkID {
                            await open(URL(string: "codex://threads/\(id.uuidString.lowercased())")!)
                        } else {
                            await fork(chat)
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
            }
            .disabled(opening || model.isMutating || !activeAccountUnchanged)
        }
        .padding(12)
    }

    private func load() async {
        loading = true
        error = nil
        catalogError = nil
        chats = []
        cloudChats = []
        sharedCopies = []
        if !archived {
            do {
                sharedCopies = try await model.listSharedChatCopies()
            } catch {
                catalogError = error.localizedDescription
            }
            do {
                cloudChats = try await model.listCachedCloudChats(accountID: account.id)
            } catch is CancellationError {
                return
            } catch {
                catalogError = error.localizedDescription
            }
        }
        do {
            let result = try await model.listSharedLocalChats(archived: archived, accountID: account.id)
            try Task.checkCancellation()
            chats = result
            loading = false
        } catch is CancellationError {
            return
        } catch {
            self.error = error.localizedDescription
            loading = false
        }
    }

    private func continueCloudChat(_ chat: CachedCloudChat) async {
        guard !opening, activeAccountUnchanged, !model.isMutating else { return }
        opening = true
        error = nil
        defer { opening = false }
        do {
            let copy = try await model.continueCloudChat(source: chat, accountID: account.id)
            guard let id = copy.nativeThreadID else { throw SharedChatCopyError.nativeNotVisible }
            try await openDesktop(URL(string: "codex://threads/\(id.uuidString.lowercased())")!)
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func switchAndOpen(_ chat: CachedCloudChat) async {
        guard !opening, activeAccountUnchanged, !model.isMutating else { return }
        opening = true
        error = nil
        defer { opening = false }
        if chat.ownerAccountID != account.id {
            await model.switchAccount(to: chat.ownerAccountID)
        }
        guard model.activeIdentityConfirmed, model.activeAccountID == chat.ownerAccountID else {
            error = model.visibleError?.message ?? LocalChatError.accountChanged.localizedDescription
            return
        }
        do {
            try await openDesktop(chat.desktopURL)
        } catch {
            model.visibleError = OperationError(stage: nil, titleKey: "operation_failed", messageKey: nil,
                message: error.localizedDescription, underlyingDescription: nil)
        }
    }

    private func open(_ url: URL) async {
        guard !opening, activeAccountUnchanged, !model.isMutating else { return }
        opening = true
        defer { opening = false }
        do {
            try await openDesktop(url)
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func fork(_ chat: LocalChat) async {
        guard !opening, activeAccountUnchanged, !model.isMutating else { return }
        opening = true
        error = nil
        defer { opening = false }
        do {
            let id = try await model.forkSharedLocalChat(chat.id, accountID: account.id)
            let url = URL(string: "codex://threads/\(id.uuidString.lowercased())")!
            createdForkID = id
            do {
                try await openDesktop(url)
            } catch {
                // A successful fork is already saved; never prompt the user to create it twice.
                self.error = model.text("shared_local_fork_open_failed") + " " + id.uuidString.lowercased()
            }
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func openDesktop(_ url: URL) async throws {
        try await model.openSharedChatInDesktop(url)
    }

    private struct LoadRequest: Equatable {
        let archived: Bool
        let reload: Int
    }
}
