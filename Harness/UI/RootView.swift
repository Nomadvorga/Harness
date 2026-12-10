import SwiftUI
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
        .tint(WorkspaceAppearance.accent)
        .sheet(isPresented: $showSettings) { NavigationStack { SettingsView(store: store) } }
        .sheet(isPresented: $showWorkspace) { NavigationStack { WorkspaceView(store: store) } }
        .sheet(isPresented: $showChanges) { ChangeReviewView(changes: store.changes) }
        .sheet(isPresented: $showModelPicker) { ModelSelectionView(store: store) }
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
                ForEach(store.conversations.sorted { $0.updatedAt > $1.updatedAt }) { conversation in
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
                                Circle().fill(WorkspaceAppearance.accent).frame(width: 6, height: 6).padding(.top, 7)
                            }
                        }
                        .padding(.vertical, 5)
                        .foregroundStyle(.primary)
                    }
                    .listRowBackground(store.selectedConversationID == conversation.id ? WorkspaceAppearance.accent.opacity(0.09) : Color.clear)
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
                            .background(WorkspaceAppearance.surface, in: RoundedRectangle(cornerRadius: 16))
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
                proxy.scrollTo("transcript-bottom", anchor: .bottom)
            }
            .safeAreaInset(edge: .bottom, spacing: 0) { composer }
        }
        .background(WorkspaceAppearance.canvas)
    }

    private var emptyThread: some View {
        VStack(alignment: .leading, spacing: 22) {
            Image(systemName: "asterisk").font(.system(size: 38, weight: .medium)).foregroundStyle(WorkspaceAppearance.accent)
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
            .background(WorkspaceAppearance.surface, in: RoundedRectangle(cornerRadius: 16))
        }.buttonStyle(.plain)
    }

    private var composer: some View {
        VStack(spacing: 9) {
            if store.isRunning || !store.status.isEmpty {
                HStack(spacing: 7) {
                    if store.isRunning { ProgressView().controlSize(.mini) }
                    Text(store.status).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    Spacer()
                    if store.canRetryMessage {
                        Button("Retry", systemImage: "arrow.clockwise") { store.retryLastMessage() }
                            .font(.caption)
                            .accessibilityLabel("Retry unanswered message")
                    }
                }.padding(.horizontal, 6)
            }
            VStack(alignment: .leading, spacing: 12) {
                TextField(store.mode == .agent ? "Ask the agent to build something…" : "Ask anything…", text: $draft, axis: .vertical)
                    .lineLimit(1...7)
                    .focused($composerFocused)
                    .font(.body)
                    .padding(.horizontal, 3)
                    .accessibilityLabel("Message")
                HStack(spacing: 6) {
                    Menu {
                        Picker("HTTP User-Agent", selection: Binding(
                            get: { store.selectedUserAgentPreset },
                            set: { store.setSelectedUserAgentPreset($0) }
                        )) {
                            ForEach(HTTPUserAgentPreset.allCases) { preset in
                                Text(preset.title).tag(preset)
                            }
                        }
                        Button("Edit header in Settings", systemImage: "gearshape") { showSettings = true }
                    } label: {
                        Text("UA · \(store.selectedUserAgentPreset.title)").lineLimit(1)
                    }
                    .disabled(store.selectedProvider == nil || store.isRunning)
                    Menu {
                        Picker("Provider", selection: $store.selectedProviderID) {
                            Text("Choose provider").tag(nil as UUID?)
                            ForEach(store.providers) { Text($0.name).tag(Optional($0.id)) }
                        }
                        Button("Manage providers", systemImage: "gearshape") { showSettings = true }
                    } label: {
                        Label(store.selectedProvider?.name ?? "Provider", systemImage: "server.rack")
                            .lineLimit(1)
                    }
                    .disabled(store.isRunning)
                    Button { showModelPicker = true } label: {
                        HStack(spacing: 4) {
                            Text(store.selectedProvider?.model ?? "Model").lineLimit(1)
                            Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold))
                        }
                    }.disabled(store.selectedProvider == nil || store.isRunning)
                    Spacer(minLength: 0)
                    Menu {
                        Picker("Mode", selection: $store.mode) {
                            ForEach(AgentMode.allCases) { Text($0.title).tag($0) }
                        }
                    } label: {
                        Label(store.mode.title, systemImage: store.mode == .agent ? "sparkles" : "bubble.left")
                            .labelStyle(.titleOnly)
                    }.disabled(store.isRunning)
                    Button {
                        if store.isRunning { store.stop() }
                        else { sendDraft() }
                    } label: {
                        Image(systemName: store.isRunning ? "stop.fill" : "arrow.up")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(.white)
                            .frame(width: 38, height: 38)
                            .background(store.isRunning ? Color.primary : WorkspaceAppearance.accent, in: Circle())
                    }
                    .disabled(!store.isRunning && (draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || store.selectedProvider == nil))
                    .accessibilityLabel(store.isRunning ? "Stop agent" : "Send message")
                }
                .font(.caption.weight(.medium))
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
            }
            .padding(16)
            .workspaceGlass()
            Text(store.mode == .agent ? "Agent can read and edit workspace files." : "Ask mode explores your question without editing files.")
                .font(.caption2).foregroundStyle(.tertiary)
        }
        .frame(maxWidth: 800)
        .padding(.horizontal, 12)
        .padding(.top, 8)
        .padding(.bottom, 6)
        .frame(maxWidth: .infinity)
    }

    private func sendDraft() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, store.selectedProvider != nil, !store.isRunning else { return }
        draft = ""
        composerFocused = false
        store.send(text)
    }
}

private struct TranscriptMessageView: View {
    let message: ChatMessage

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
                        .foregroundStyle(message.role == .user ? Color.secondary : WorkspaceAppearance.accent)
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
                ForEach(message.toolCalls) { tool in
                    DisclosureGroup {
                        Text(tool.arguments).font(.caption.monospaced()).textSelection(.enabled).padding(.top, 6)
                    } label: {
                        Label(tool.name, systemImage: "wrench.and.screwdriver").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .padding(message.role == .user ? 16 : 0)
            .background(message.role == .user ? WorkspaceAppearance.surface : Color.clear, in: RoundedRectangle(cornerRadius: 18))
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
        guard var provider = store.selectedProvider else { return }
        provider.model = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !provider.model.isEmpty else { return }
        store.saveProvider(provider, apiKey: store.providerAPIKey(provider.id))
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
