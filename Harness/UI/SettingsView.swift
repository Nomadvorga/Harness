import SwiftUI
import HarnessCore

@MainActor
struct SettingsView: View {
    @Bindable var store: AppStore
    @Environment(\.dismiss) private var dismiss
    @State private var editingProvider: ProviderConfig?
    @State private var githubToken = ""
    @State private var connecting = false
    @State private var providerToDelete: ProviderConfig?

    var body: some View {
        Form {
            Section {
                ForEach(store.providers) { provider in
                    Button { editingProvider = provider } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "server.rack")
                                .foregroundStyle(WorkspaceAppearance.accent)
                                .frame(width: 36, height: 36)
                                .background(WorkspaceAppearance.accent.opacity(0.10), in: RoundedRectangle(cornerRadius: 10))
                            VStack(alignment: .leading, spacing: 4) {
                                Text(provider.name).font(.body.weight(.medium)).foregroundStyle(.primary)
                                Text("\(provider.kind.title) · \(provider.model) · UA: \(provider.userAgentPreset.title)")
                                    .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                            }
                            Spacer()
                            if store.selectedProviderID == provider.id {
                                Image(systemName: "checkmark.circle.fill").foregroundStyle(WorkspaceAppearance.accent)
                            }
                            Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                        }.padding(.vertical, 4)
                    }
                    .contextMenu {
                        Button("Use provider", systemImage: "checkmark.circle") { store.selectedProviderID = provider.id }
                        Button("Delete provider", systemImage: "trash", role: .destructive) { providerToDelete = provider }
                    }
                    .swipeActions {
                        Button("Delete", role: .destructive) { providerToDelete = provider }
                    }
                }
                Button {
                    editingProvider = ProviderConfig(name: "", kind: .openAIChat, baseURL: "https://api.openai.com/v1", model: "")
                } label: { Label("Add provider", systemImage: "plus.circle") }
            } header: {
                Text("Model providers")
            } footer: {
                Text("Connect a compatible API or a local Ollama server. API keys are stored in the device Keychain. User-Agent presets change only this provider's HTTP header; use Custom for a server-specific string. They do not run the named apps.")
            }

            Section {
                if store.githubConnected {
                    HStack(spacing: 12) {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(WorkspaceAppearance.accent)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(store.githubLogin).font(.body.weight(.medium))
                            Text("GitHub connected").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Button("Disconnect GitHub", role: .destructive) { store.disconnectGitHub() }
                } else {
                    SecureField("GitHub personal access token", text: $githubToken)
                        .textContentType(.password)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button {
                        Task {
                            connecting = true
                            await store.connectGitHub(token: githubToken.trimmingCharacters(in: .whitespacesAndNewlines))
                            if store.githubConnected { githubToken = "" }
                            connecting = false
                        }
                    } label: {
                        HStack { Text("Connect GitHub"); Spacer(); if connecting { ProgressView() } }
                    }
                    .disabled(connecting || githubToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            } header: {
                Text("GitHub")
            } footer: {
                Text("Use a token with access to the repositories you want to browse. Publishing requires repository contents and pull request write permissions.")
            }

            Section("Workspace") {
                LabeledContent("Execution", value: "On-device workspace")
                Text("Agent mode can inspect and edit imported files. Review file changes before publishing a pull request.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .navigationTitle("Settings")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        .sheet(item: $editingProvider) { ProviderEditorView(store: store, provider: $0) }
        .confirmationDialog("Delete provider?", isPresented: Binding(get: { providerToDelete != nil }, set: { if !$0 { providerToDelete = nil } }), titleVisibility: .visible) {
            Button("Delete provider", role: .destructive) {
                if let providerToDelete { store.deleteProvider(providerToDelete.id) }
                providerToDelete = nil
            }
        } message: { Text("The saved provider configuration and API key will be removed.") }
        .tint(WorkspaceAppearance.accent)
    }
}

@MainActor
private struct ProviderEditorView: View {
    @Bindable var store: AppStore
    @Environment(\.dismiss) private var dismiss
    @State var provider: ProviderConfig
    @State private var apiKey = ""
    @State private var models: [String] = []
    @State private var loadingModels = false
    @State private var modelError: String?
    @State private var initialized = false

    private var isValid: Bool {
        guard let url = URL(string: provider.baseURL), let host = url.host, !host.isEmpty,
              url.scheme == "https" || url.scheme == "http" else { return false }
        return !provider.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !provider.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && provider.hasValidUserAgent
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Connection") {
                    TextField("Provider name", text: $provider.name)
                    Picker("Protocol", selection: $provider.kind) {
                        ForEach(ProviderKind.allCases) { Text($0.title).tag($0) }
                    }
                    TextField("Base URL", text: $provider.baseURL)
                        .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                    if provider.kind == .openAIChat || provider.kind == .openAIResponses {
                        Toggle("Streaming response", isOn: Binding(
                            get: { provider.usesStreaming },
                            set: { provider.streamResponses = $0 }
                        ))
                        Text("Enable for gateways that require streaming. The answer appears when the response finishes.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Toggle("Requires API key", isOn: $provider.requiresAPIKey)
                    if provider.requiresAPIKey {
                        SecureField("API key", text: $apiKey)
                            .textContentType(.password).textInputAutocapitalization(.never).autocorrectionDisabled()
                    }
                    Picker("HTTP User-Agent", selection: Binding(
                        get: { provider.userAgentPreset },
                        set: { preset in
                            if let value = preset.headerValue {
                                provider.userAgent = value
                            } else if provider.userAgentPreset != .custom {
                                provider.userAgent = ""
                            }
                        }
                    )) {
                        ForEach(HTTPUserAgentPreset.allCases) { preset in
                            Text(preset.title).tag(preset)
                        }
                    }
                    if provider.userAgentPreset == .custom {
                        TextField("User-Agent header value", text: Binding(
                            get: { provider.userAgent ?? "" },
                            set: { provider.userAgent = $0 }
                        ))
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        Text("Sent as the HTTP User-Agent header on provider requests.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Section {
                    TextField("Model ID", text: $provider.model)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    Button {
                        Task { await refreshModels() }
                    } label: {
                        HStack { Label("Load available models", systemImage: "arrow.clockwise"); Spacer(); if loadingModels { ProgressView() } }
                    }.disabled(loadingModels || provider.baseURL.isEmpty)
                    if !models.isEmpty {
                        Picker("Available models", selection: $provider.model) {
                            if !models.contains(provider.model) { Text(provider.model.isEmpty ? "Select a model" : provider.model).tag(provider.model) }
                            ForEach(models, id: \.self) { Text($0).tag($0) }
                        }
                    }
                    if let modelError { Text(modelError).font(.caption).foregroundStyle(.red) }
                    Picker("Reasoning effort", selection: $provider.reasoningEffort) {
                        Text("Server default").tag("")
                        Text("None").tag("none")
                        Text("Low").tag("low")
                        Text("Medium").tag("medium")
                        Text("High").tag("high")
                    }
                } header: {
                    Text("Model")
                } footer: {
                    Text("Enter a model ID directly when the server does not support model discovery. Reasoning effort applies when the provider supports it.")
                }
            }
            .navigationTitle(store.providers.contains(where: { $0.id == provider.id }) ? "Edit provider" : "Add provider")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        provider.name = provider.name.trimmingCharacters(in: .whitespacesAndNewlines)
                        provider.baseURL = provider.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
                        provider.model = provider.model.trimmingCharacters(in: .whitespacesAndNewlines)
                        store.saveProvider(provider, apiKey: apiKey)
                        dismiss()
                    }.disabled(!isValid)
                }
            }
            .onAppear {
                guard !initialized else { return }
                initialized = true
                apiKey = store.providerAPIKey(provider.id)
            }
            .onChange(of: provider.kind) { previous, kind in
                // Preserve custom endpoints when changing protocol.
                if provider.baseURL == defaultURL(previous) { provider.baseURL = defaultURL(kind) }
                if kind == .ollama { provider.requiresAPIKey = false }
                models = []
                modelError = nil
            }
        }
    }

    private func defaultURL(_ kind: ProviderKind) -> String {
        switch kind {
        case .openAIChat, .openAIResponses: "https://api.openai.com/v1"
        case .anthropic: "https://api.anthropic.com/v1"
        case .ollama: "http://localhost:11434"
        }
    }

    private func refreshModels() async {
        loadingModels = true; modelError = nil
        defer { loadingModels = false }
        do { models = Array(Set(try await store.refreshModels(provider, apiKey: apiKey))).sorted() }
        catch { modelError = error.localizedDescription }
    }
}
