import SwiftUI
import PhotosUI
import UniformTypeIdentifiers
import UIKit
import HarnessCore

@MainActor
struct RootView: View {
    @Bindable var store: AppStore
    @State private var columnVisibility: NavigationSplitViewVisibility = .automatic
    @State private var preferredCompactColumn: NavigationSplitViewColumn = .sidebar
    @State private var showSettings = false
    @State private var showWorkspace = false
    @State private var showChanges = false
    @State private var showModelPicker = false
    @State private var draft = ""
    @State private var showPhotoPicker = false
    @State private var showCamera = false
    @State private var showFileImporter = false
    @State private var selectedPhotos: [PhotosPickerItem] = []
    @State private var importingAttachments = false
    @State private var threadSearch = ""
    @State private var attachmentConversationID: UUID?
    @Environment(\.workspaceAppearance) private var appearance
    @FocusState private var composerFocused: Bool

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility, preferredCompactColumn: $preferredCompactColumn) {
            sidebar
        } detail: {
            transcript
                .navigationTitle(store.conversation?.title ?? "New thread")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItemGroup(placement: .topBarTrailing) {
                        Button { showWorkspace = true } label: { Image(systemName: "folder") }
                            .accessibilityLabel("Open workspace files")
                        Menu {
                            Button("New thread", systemImage: "square.and.pencil") { store.newConversation() }
                            Button("Review changes", systemImage: "doc.text.magnifyingglass") { showChanges = true }
                            Button("Settings", systemImage: "gearshape") { showSettings = true }
                        } label: { Image(systemName: "ellipsis.circle") }
                        .accessibilityLabel("Thread actions")
                    }
                }
        }
        .tint(appearance.accent)
        .sheet(isPresented: $showSettings) { NavigationStack { SettingsView(store: store) } }
        .sheet(isPresented: $showWorkspace) { NavigationStack { WorkspaceView(store: store) } }
        .sheet(isPresented: $showChanges) { ChangeReviewView(changes: store.changes) }
        .sheet(isPresented: $showModelPicker) { ModelSelectionView(store: store) }
        .sheet(item: $store.requestedPanel) { panel in ChatPanelView(store: store, panel: panel) }
        .photosPicker(isPresented: $showPhotoPicker, selection: $selectedPhotos, maxSelectionCount: max(1, MessageAttachment.maximumCount - store.draftAttachments.count), matching: .images)
        .fileImporter(isPresented: $showFileImporter, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls):
                importingAttachments = true
                Task {
                    defer { importingAttachments = false }
                    for url in urls {
                        guard attachmentConversationID == store.selectedConversationID else { break }
                        do { store.addAttachment(try DraftAttachmentImporter.load(from: url)) }
                        catch { store.errorMessage = error.localizedDescription }
                    }
                }
            case .failure(let error): store.errorMessage = error.localizedDescription
            }
        }
        .fullScreenCover(isPresented: $showCamera) {
            CameraCaptureView(onCapture: { data in
                showCamera = false
                guard attachmentConversationID == store.selectedConversationID else { return }
                do { store.addAttachment(try MessageAttachment(name: "Camera-\(UUID().uuidString.prefix(8)).jpg", mediaType: "image/jpeg", data: data)) }
                catch { store.errorMessage = error.localizedDescription }
            }, onCancel: { showCamera = false })
        }
        .onChange(of: selectedPhotos) { _, items in
            guard !items.isEmpty else { return }
            importingAttachments = true
            let targetConversationID = attachmentConversationID
            Task {
                defer { selectedPhotos = []; importingAttachments = false }
                for item in items {
                    do {
                        guard let data = try await item.loadTransferable(type: Data.self) else { continue }
                        guard targetConversationID == store.selectedConversationID else { break }
                        let jpeg = try ImageAttachmentPreparation.prepare(data)
                        store.addAttachment(try MessageAttachment(name: "Photo-\(UUID().uuidString.prefix(8)).jpg", mediaType: "image/jpeg", data: jpeg))
                    } catch { store.errorMessage = error.localizedDescription }
                }
            }
        }
        .onChange(of: store.requestModelPicker) { _, requested in
            if requested { store.requestModelPicker = false; showModelPicker = true }
        }
        .task { await store.refreshCatalogs() }
        .alert("Something went wrong", isPresented: Binding(get: { store.errorMessage != nil }, set: { if !$0 { store.errorMessage = nil } })) {
            Button("OK", role: .cancel) { store.errorMessage = nil }
        } message: { Text(store.errorMessage ?? "") }
        .confirmationDialog("Allow workspace action?", isPresented: Binding(get: { store.pendingApproval != nil }, set: { if !$0 && store.pendingApproval != nil { store.approveTool(false) } }), titleVisibility: .visible) {
            Button("Allow action") { store.approveTool(true) }
            Button("Deny", role: .cancel) { store.approveTool(false) }
        } message: {
            if let tool = store.pendingApproval { Text("\(tool.name)\n\(tool.arguments)") }
        }
    }

    private var sidebar: some View {
        List {
            Section {
                Button {
                    store.newConversation()
                    preferredCompactColumn = .detail
                } label: {
                    Label("New thread", systemImage: "square.and.pencil")
                        .font(.body.weight(.medium))
                }
                NavigationLink {
                    WorkspaceView(store: store)
                } label: {
                    Label("Workspace", systemImage: "folder")
                }
                .accessibilityIdentifier("sidebar-workspace")
            }
            Section("Threads") {
                ForEach(store.conversations.filter { threadSearch.isEmpty || $0.title.localizedCaseInsensitiveContains(threadSearch) }.sorted { $0.updatedAt > $1.updatedAt }) { conversation in
                    Button {
                        store.selectConversation(conversation.id)
                        preferredCompactColumn = .detail
                    } label: {
                        HStack(alignment: .top, spacing: 12) {
                            Image(systemName: "bubble.left").padding(.top, 3).foregroundStyle(.secondary)
                            VStack(alignment: .leading, spacing: 5) {
                                Text(conversation.title).font(.subheadline.weight(.medium)).lineLimit(1)
                                Text(conversation.messages.last?.content ?? "Start a conversation")
                                    .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                                Text(conversation.updatedAt, style: .relative)
                                    .font(.caption2).foregroundStyle(.tertiary)
                            }
                            Spacer(minLength: 0)
                            if store.selectedConversationID == conversation.id {
                                Circle().fill(appearance.accent).frame(width: 6, height: 6).padding(.top, 7)
                            }
                        }
                        .padding(.vertical, 5)
                        .foregroundStyle(.primary)
                    }
                    .listRowBackground(store.selectedConversationID == conversation.id ? appearance.accent.opacity(0.09) : Color.clear)
                    .contextMenu {
                        Button("Delete thread", systemImage: "trash", role: .destructive) { store.deleteConversation(conversation.id) }
                    }
                    .swipeActions {
                        Button("Delete", role: .destructive) { store.deleteConversation(conversation.id) }
                    }
                }
            }
            Section {
                Button { showSettings = true } label: {
                    Label("Settings", systemImage: "gearshape")
                }
                if store.githubConnected {
                    Label(store.githubLogin, systemImage: "checkmark.circle.fill")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .listStyle(.sidebar)
        .navigationTitle("Harness")
        .searchable(text: $threadSearch, prompt: "Search threads")
    }

    private var transcript: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 24) {
                    if store.conversation?.messages.isEmpty != false {
                        emptyThread
                    } else {
                        ForEach(store.conversation?.messages ?? []) { message in
                            TranscriptMessageView(message: message)
                                .id(message.id)
                        }
                    }
                    if !(store.conversation?.events.isEmpty ?? true) {
                        AgentActivityView(events: store.conversation?.events ?? [], isRunning: store.isRunning)
                    }
                    if !store.changes.isEmpty {
                        Button { showChanges = true } label: {
                            HStack {
                                Image(systemName: "doc.text.magnifyingglass")
                                Text("\(store.changes.count) file changes").font(.subheadline.weight(.medium))
                                Spacer()
                                Image(systemName: "chevron.right").font(.caption)
                            }
                            .padding(16)
                            .background(appearance.surface, in: RoundedRectangle(cornerRadius: 16))
                        }
                        .buttonStyle(.plain)
                    }
                    Color.clear.frame(height: 1).id("transcript-bottom")
                }
                .frame(maxWidth: 800)
                .padding(.horizontal, 20)
                .padding(.vertical, 28)
                .frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
            .defaultScrollAnchor(.bottom, for: .sizeChanges)
            .onChange(of: store.conversation?.messages.count) { _, _ in
                withAnimation { proxy.scrollTo("transcript-bottom", anchor: .bottom) }
            }
            .onChange(of: store.selectedConversationID) { _, _ in
                draft = ""
                store.draftAttachments = []
                proxy.scrollTo("transcript-bottom", anchor: .bottom)
            }
            .safeAreaInset(edge: .bottom, spacing: 0) { composer }
        }
        .background(appearance.canvas)
    }

    private var emptyThread: some View {
        VStack(alignment: .leading, spacing: 22) {
            Image(systemName: "asterisk").font(.system(size: 38, weight: .medium)).foregroundStyle(appearance.accent)
            VStack(alignment: .leading, spacing: 9) {
                Text("What are we building?").font(.largeTitle.bold())
                Text("Ask a question, explore a repository, or work on files with your agent.")
                    .font(.body).foregroundStyle(.secondary)
            }
            VStack(spacing: 10) {
                suggestion("Explore this workspace", symbol: "folder", prompt: "Explore the files in this workspace and explain how the project is organized.")
                suggestion("Plan a change", symbol: "list.bullet.rectangle", prompt: "Help me plan a change to this project. Start by asking what I want to build.")
                suggestion("Review my code", symbol: "chevron.left.forwardslash.chevron.right", prompt: "Review the code in this workspace for correctness and suggest improvements.")
            }
            if store.providers.isEmpty {
                Button("Connect a provider", systemImage: "plus.circle") { showSettings = true }
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(.vertical, 28)
    }

    private func suggestion(_ title: String, symbol: String, prompt: String) -> some View {
        Button { draft = prompt; composerFocused = true } label: {
            HStack(spacing: 14) {
                Image(systemName: symbol).foregroundStyle(.secondary).frame(width: 22)
                Text(title).font(.subheadline.weight(.medium))
                Spacer()
                Image(systemName: "arrow.up.left").font(.caption).foregroundStyle(.tertiary)
            }
            .padding(16)
            .background(appearance.surface, in: RoundedRectangle(cornerRadius: 16))
        }.buttonStyle(.plain)
    }

    private var composer: some View {
        VStack(spacing: 9) {
            statusStrip
            if !store.draftAttachments.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 10) {
                        ForEach(store.draftAttachments) { attachment in
                            AttachmentPreviewView(attachment: attachment, onRemove: { store.removeAttachment(attachment.id) })
                        }
                    }.padding(.horizontal, 4)
                }
            }
            if draft.hasPrefix("/") { commandSuggestions }
            HStack(alignment: .bottom, spacing: 10) {
                attachmentMenu
                TextField("Message or /command…", text: $draft, axis: .vertical)
                    .lineLimit(1...7)
                    .focused($composerFocused)
                    .font(.body)
                    .padding(.vertical, 9)
                    .accessibilityLabel("Message")
                Button {
                    if store.isRunning { store.stop() }
                    else { sendDraft() }
                } label: {
                    Image(systemName: store.isRunning ? "stop.fill" : "arrow.up")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(width: 40, height: 40)
                        .background(store.isRunning ? Color.secondary : appearance.accent, in: Circle())
                }
                .disabled(!store.isRunning && (importingAttachments || (draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && store.draftAttachments.isEmpty)))
                .accessibilityLabel(store.isRunning ? "Stop agent" : "Send message")
            }
            .padding(10)
            .workspaceGlass()
            HStack(spacing: 8) {
                Menu {
                    Picker("Provider", selection: $store.selectedProviderID) {
                        ForEach(store.providers) { Text($0.name).tag(Optional($0.id)) }
                    }
                    Button("Manage providers", systemImage: "gearshape") { showSettings = true }
                } label: {
                    Text(store.selectedProvider?.name ?? "Connect provider").lineLimit(1)
                }.disabled(store.isRunning)
                Text("·").foregroundStyle(.tertiary)
                Button { showModelPicker = true } label: {
                    HStack(spacing: 4) {
                        Text(store.selectedProvider?.model ?? "Model").lineLimit(1)
                        Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold))
                    }
                }.disabled(store.selectedProvider == nil || store.isRunning)
                Spacer(minLength: 0)
                if importingAttachments { ProgressView().controlSize(.mini) }
                Button { store.requestedPanel = .commands } label: { Image(systemName: "command") }
                    .accessibilityLabel("Chat commands")
                Button { showSettings = true } label: { Image(systemName: "gearshape") }
                    .accessibilityLabel("Settings")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .buttonStyle(.plain)
            .padding(.horizontal, 8)
        }
        .frame(maxWidth: 800)
        .padding(.horizontal, 12)
        .padding(.top, 8)
        .padding(.bottom, 6)
        .frame(maxWidth: .infinity)
        .background(.ultraThinMaterial)
    }

    private var statusStrip: some View {
        HStack(spacing: 8) {
            if store.isRunning { ProgressView().controlSize(.mini) }
            Text(store.status).lineLimit(1).truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
            if store.canRetryMessage {
                Button { store.retryLastMessage() } label: { Image(systemName: "arrow.clockwise") }
                    .accessibilityLabel("Retry unanswered message")
            }
            Button { store.requestedPanel = .usage } label: {
                Text(store.costSummary).lineLimit(1).minimumScaleFactor(0.8)
            }.accessibilityLabel("Usage and cost: \(store.costSummary), \(store.tokenSummary) tokens")
            Button { store.requestedPanel = .context } label: {
                HStack(spacing: 4) {
                    Image(systemName: "chart.pie")
                    Text("~\(UsageFormatting.tokens(store.contextTokenCount)) · \(store.contextPercent)%").lineLimit(1)
                }
            }.accessibilityLabel("Estimated context: \(store.contextTokenCount) tokens, \(store.contextPercent) percent")
        }
        .font(.caption2.monospacedDigit())
        .foregroundStyle(.secondary)
        .buttonStyle(.plain)
        .padding(.horizontal, 6)
    }

    private var attachmentMenu: some View {
        Menu {
            Section("Attach") {
                Button("Photos", systemImage: "photo.on.rectangle") { attachmentConversationID = store.selectedConversationID; showPhotoPicker = true }
                Button("Camera", systemImage: "camera") { attachmentConversationID = store.selectedConversationID; showCamera = true }
                Button("Files", systemImage: "doc.badge.plus") { attachmentConversationID = store.selectedConversationID; showFileImporter = true }
            }
            .disabled(store.isRunning || importingAttachments || store.draftAttachments.count >= MessageAttachment.maximumCount)
            Section("Workspace") {
                Button("Tools", systemImage: "wrench.and.screwdriver") { store.requestedPanel = .tools }
                Button("Skills", systemImage: "sparkles") { store.requestedPanel = .skills }
                Button("Subagents", systemImage: "person.2") { store.requestedPanel = .agents }
                Button("Commands", systemImage: "command") { store.requestedPanel = .commands }
                Button("Files and GitHub", systemImage: "folder") { showWorkspace = true }
                Button("Review changes", systemImage: "doc.text.magnifyingglass") { showChanges = true }
            }
            Section("Session") {
                Button("Usage and cost", systemImage: "dollarsign.circle") { store.requestedPanel = .usage }
                Button("Context and compaction", systemImage: "chart.pie") { store.requestedPanel = .context }
                Button("Appearance", systemImage: "paintpalette") { showSettings = true }
            }
        } label: {
            Image(systemName: "plus").font(.title3.weight(.medium)).frame(width: 40, height: 40)
                .background(appearance.surface, in: Circle())
        }
        .accessibilityLabel("Attachments, tools, skills and subagents")
        .accessibilityIdentifier("composer-plus")
    }

    private var commandSuggestions: some View {
        VStack(spacing: 0) {
            ForEach(Array(ChatCommandCatalog.completions(for: draft).prefix(5))) { command in
                Button {
                    draft = command.name + (command.argumentHint.isEmpty ? "" : " ")
                    composerFocused = true
                } label: {
                    HStack(spacing: 12) {
                        Text(command.name).font(.caption.monospaced().weight(.semibold))
                        Text(command.description).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        Spacer(minLength: 0)
                        Image(systemName: "arrow.up.left").font(.caption2)
                    }.padding(.horizontal, 12).padding(.vertical, 9)
                }.buttonStyle(.plain)
            }
            ForEach(store.workspaceCommands.filter { ("/" + $0.name).hasPrefix(draft.lowercased()) }.prefix(3)) { command in
                Button { draft = "/" + command.name + " "; composerFocused = true } label: {
                    HStack {
                        Text("/" + command.name).font(.caption.monospaced())
                        Text(command.description).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        Spacer()
                    }.padding(10)
                }.buttonStyle(.plain)
            }
        }
        .background(appearance.surface, in: RoundedRectangle(cornerRadius: 14))
    }

    private func sendDraft() {
        guard !importingAttachments else { return }
        if store.send(draft) {
            draft = ""
            composerFocused = false
        }
    }
}

private struct TranscriptMessageView: View {
    let message: ChatMessage
    @Environment(\.workspaceAppearance) private var appearance

    var body: some View {
        if message.role == .tool {
            DisclosureGroup {
                Text(message.content).font(.caption.monospaced()).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 8)
            } label: {
                Label("Tool result", systemImage: "terminal").font(.caption).foregroundStyle(.secondary)
            }
        } else {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 7) {
                    Image(systemName: message.role == .user ? "person.crop.circle" : "asterisk")
                        .foregroundStyle(message.role == .user ? Color.secondary : appearance.accent)
                    Text(message.role == .user ? "You" : message.role == .system ? "System" : "Harness")
                        .font(.caption.weight(.semibold))
                    Spacer()
                    Text(message.createdAt, style: .time).font(.caption2).foregroundStyle(.tertiary)
                }
                if !message.content.isEmpty {
                    Text(.init(message.content))
                        .font(.body).lineSpacing(5).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if let attachments = message.attachments, !attachments.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 10) {
                            ForEach(attachments) { attachment in
                                AttachmentPreviewView(attachment: attachment)
                            }
                        }
                    }
                }
                ForEach(message.toolCalls) { tool in
                    DisclosureGroup {
                        Text(tool.arguments).font(.caption.monospaced()).textSelection(.enabled).padding(.top, 6)
                    } label: {
                        Label(tool.name, systemImage: "wrench.and.screwdriver").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .padding(message.role == .user ? 16 : 0)
            .background(message.role == .user ? appearance.surface : Color.clear, in: RoundedRectangle(cornerRadius: 18))
        }
    }
}

private struct AgentActivityView: View {
    let events: [AgentEvent]
    let isRunning: Bool

    var body: some View {
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 14) {
                ForEach(events) { event in
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: symbol(event.kind))
                            .foregroundStyle(event.kind == .error ? Color.red : Color.secondary)
                            .frame(width: 16)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(event.title).font(.caption.weight(.medium))
                            if !event.detail.isEmpty {
                                Text(event.detail).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                }
            }.padding(.top, 12)
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "waveform.path")
                Text(isRunning ? "Agent working" : "Activity")
                Text("\(events.count)").foregroundStyle(.tertiary)
            }.font(.caption.weight(.medium)).foregroundStyle(.secondary)
        }
    }

    private func symbol(_ kind: EventKind) -> String {
        switch kind {
        case .thinking: "ellipsis.bubble"
        case .tool: "wrench.and.screwdriver"
        case .success: "checkmark.circle"
        case .error: "exclamationmark.circle"
        }
    }
}

@MainActor
private struct ModelSelectionView: View {
    @Bindable var store: AppStore
    @Environment(\.dismiss) private var dismiss
    @State private var models: [String] = []
    @State private var customModel = ""
    @State private var loading = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("Model ID") {
                    TextField("Enter a model ID", text: $customModel)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    Button("Use model") { select(customModel) }
                        .disabled(customModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                Section {
                    Button { Task { await refresh() } } label: {
                        HStack { Label("Load available models", systemImage: "arrow.clockwise"); Spacer(); if loading { ProgressView() } }
                    }.disabled(loading)
                    ForEach(models, id: \.self) { model in
                        Button { select(model) } label: {
                            HStack { Text(model); Spacer(); if store.selectedProvider?.model == model { Image(systemName: "checkmark") } }
                        }
                    }
                    if let error { Text(error).font(.caption).foregroundStyle(.red) }
                } header: { Text(store.selectedProvider?.name ?? "Provider") }
            }
            .navigationTitle("Choose model")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } } }
            .onAppear { customModel = store.selectedProvider?.model ?? "" }
        }
    }

    private func select(_ model: String) {
        guard !store.isRunning else { return }
        store.setModel(model)
        dismiss()
    }

    private func refresh() async {
        guard let provider = store.selectedProvider else { return }
        loading = true; error = nil
        defer { loading = false }
        do { models = Array(Set(try await store.refreshModels(provider, apiKey: store.providerAPIKey(provider.id)))).sorted() }
        catch { self.error = error.localizedDescription }
    }
}
