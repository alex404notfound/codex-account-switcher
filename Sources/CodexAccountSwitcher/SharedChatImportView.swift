import AppKit
import SwiftUI
import SwitcherCore

struct SharedChatCopyDetail: View {
    @ObservedObject var model: AppModel
    let copy: SharedChatCopy
    let account: AccountProfile
    @State private var markdown = ""
    @State private var loading = true
    @State private var continuing = false
    @State private var error: String?
    @State private var publishedThread: UUID?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(copy.title).font(.headline).lineLimit(3)
            if let name = copy.projectName { Text(name).font(.caption).foregroundStyle(.secondary) }
            Text(model.text("shared_copy_detail_hint"))
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if loading {
                ProgressView().frame(maxWidth: .infinity)
            } else {
                ScrollView {
                    Text(verbatim: String(markdown.prefix(200_000)))
                        .font(.system(size: 11))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: 250)
                if markdown.count > 200_000 {
                    Text(model.text("shared_copy_preview_truncated")).font(.caption2).foregroundStyle(.secondary)
                }
            }
            if let error { Text(error).font(.caption).foregroundStyle(.red) }
            HStack {
                Button(model.text("shared_copy_copy_text")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(markdown, forType: .string)
                }
                .disabled(loading || markdown.isEmpty)
                Spacer()
                Button(model.text(publishedThread == nil ? "shared_copy_publish" : "shared_copy_open_native")) {
                    Task { await continueChat() }
                }
                .buttonStyle(.borderedProminent)
                .disabled(loading || markdown.isEmpty || continuing || model.isMutating || model.activeAccountID != account.id)
            }
            if continuing { ProgressView().controlSize(.small) }
        }
        .padding(12)
        .task {
            publishedThread = copy.nativeThreadID
            do { markdown = try await model.readSharedChatCopy(id: copy.id) }
            catch { self.error = error.localizedDescription }
            loading = false
        }
    }

    private func continueChat() async {
        guard !continuing else { return }
        continuing = true
        defer { continuing = false }
        error = nil
        do {
            let id: UUID
            if let publishedThread { id = publishedThread }
            else {
                let published = try await model.publishNativeSharedChat(id: copy.id, accountID: account.id)
                guard let thread = published.nativeThreadID else { throw SharedChatCopyError.nativeNotVisible }
                id = thread
                publishedThread = thread
            }
            try await model.openSharedChatInDesktop(URL(string: "codex://threads/\(id.uuidString.lowercased())")!)
        } catch {
            self.error = error.localizedDescription
        }
    }
}
