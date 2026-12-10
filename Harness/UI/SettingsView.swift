import SwiftUI
import HarnessCore

@MainActor
struct SettingsView: View {
    @Bindable var store: AppStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.workspaceAppearance) private var appearance
    @AppStorage("harness.maxSteps") private var maximumSteps = 32
    @AppStorage("harness.subagents") private var subagentsEnabled = true
    @AppStorage("harness.web") private var webEnabled = true
    @State private var editingProvider: ProviderConfig?
    @State private var githubToken = ""
    @State private var connecting = false
    @State private var runtimeURL = ""
    @State private var runtimeToken = ""
    @State private var connectingRuntime = false
    @State private var providerToDelete: ProviderConfig?

    var body: some View {
        Form {
            Section {
                ForEach(store.providers) { provider in
                    Button { if !store.isRunning { editingProvider = provider } } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "server.rack")
                                .foregroundStyle(appearance.accent)
                                .frame(width: 36, height: 36)
                                .background(appearance.accent.opacity(0.10), in: RoundedRectangle(cornerRadius: 10))
                            VStack(alignment: .leading, spacing: 4) {
                                Text(provider.name).font(.body.weight(.medium)).foregroundStyle(.primary)
                                Text("\(provider.kind.title) · \(provider.model) · UA: \(provider.userAgentPreset.title)")
                                    .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                            }
                            Spacer()
                            if store.selectedProviderID == provider.id {
                                Image(systemName: "checkmark.circle.fill").foregroundStyle(appearance.accent)
                            }
                            Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                        }.padding(.vertical, 4)
                    }
                    .contextMenu {
                        Button("Use provider", systemImage: "checkmark.circle") { if !store.isRunning { store.selectedProviderID = provider.id } }
                        Button("Delete provider", systemImage: "trash", role: .destructive) { providerToDelete = provider }
                    }
                    .swipeActions {
                        Button("Delete", role: .destructive) { providerToDelete = provider }
                    }
                }
                Button {
                    guard !store.isRunning else { return }
                    editingProvider = ProviderConfig(name: "", kind: .openAIChat, baseURL: "https://api.openai.com/v1", model: "")
                } label: { Label("Add provider", systemImage: "plus.circle") }
            } header: {
                Text("Model providers")
            } footer: {
                Text("Connect a compatible API or a local Ollama server. API keys are stored in the device Keychain. User-Agent presets change only this provider's HTTP header; use Custom for a server-specific string. They do not run the named apps.")
            }
            .disabled(store.isRunning)
            .listRowBackground(appearance.surface)

            Section {
                Picker("Agent mode", selection: $store.mode) {
                    ForEach(AgentMode.allCases) { Text($0.title).tag($0) }
                }
                Stepper("Maximum steps: \(min(64, max(1, maximumSteps)))", value: Binding(
                    get: { min(64, max(1, maximumSteps)) }, set: { maximumSteps = $0 }
                ), in: 1...64)
                Toggle("Subagents", isOn: $subagentsEnabled)
                Toggle("Web fetch tool", isOn: $webEnabled)
            } header: { Text("Agent") } footer: {
                Text("Ask requests approval before file writes, command execution and GitHub changes. Agent permits these actions within your task. Subagents run focused read-only tasks with their own history.")
            }
            .disabled(store.isRunning)
            .listRowBackground(appearance.surface)

            Section {
                NavigationLink { ContextPolicySettingsView(store: store) } label: {
                    Label("Context and auto-compaction", systemImage: "arrow.triangle.2.circlepath")
                }
                if let provider = store.selectedProvider {
                    NavigationLink { ModelPricingSettingsView(store: store, provider: provider) } label: {
                        Label("Model pricing", systemImage: "dollarsign.circle")
                    }
                }
                NavigationLink { AppearanceSettingsView() } label: {
                    Label("Appearance", systemImage: "paintpalette")
                }
            }
            .listRowBackground(appearance.surface)

            Section {
                if store.githubConnected {
                    HStack(spacing: 12) {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(appearance.accent)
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
                Text("The agent can browse repositories, create branches and pull requests, and commit workspace files to a requested branch, including main. Contents write permission is required for commits; pull request write permission is required for PRs.")
            }
            .disabled(store.isRunning)
            .listRowBackground(appearance.surface)

            Section {
                if store.runtimeConnected {
                    Label("Runtime connected", systemImage: "checkmark.circle.fill")
                    Text(store.runtimeEndpoint).font(.caption).textSelection(.enabled)
                    DisclosureGroup("Host capabilities") {
                        Text(store.runtimeInfo).font(.caption.monospaced()).textSelection(.enabled)
                    }
                    Button("Disconnect runtime", role: .destructive) { store.disconnectRuntime() }
                } else {
                    TextField("Runtime URL (https://runtime.example)", text: $runtimeURL)
                        .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                    SecureField("Runtime access token", text: $runtimeToken)
                        .textContentType(.password).textInputAutocapitalization(.never).autocorrectionDisabled()
                    Button {
                        Task {
                            connectingRuntime = true
                            await store.connectRuntime(endpoint: runtimeURL, token: runtimeToken)
                            if store.runtimeConnected { runtimeToken = "" }
                            connectingRuntime = false
                        }
                    } label: {
                        HStack { Text("Connect runtime"); Spacer(); if connectingRuntime { ProgressView() } }
                    }
                    .disabled(connectingRuntime || runtimeURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || runtimeToken.isEmpty)
                }
            } header: { Text("Command runtime") } footer: {
                Text("Connect the Harness runtime running on your computer or server to enable shell, Python and Node. Commands and runtime files live on that host. Use the file transfer tools to copy text files between it and this device. Stop cancels waiting; a command may continue until its timeout. Use HTTPS outside a trusted local network. The access token stays in Keychain.")
            }
            .disabled(store.isRunning)
            .listRowBackground(appearance.surface)

            Section("Workspace") {
                LabeledContent("Files", value: "On-device workspace")
                Text("The agent can edit imported files and, when GitHub is connected, commit selected files to the branch you request. Remote files require an explicit transfer.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            .listRowBackground(appearance.surface)
            if store.isRunning {
                Section { Text("Stop the current run before changing provider or agent settings.").font(.footnote).foregroundStyle(.secondary) }
                    .listRowBackground(appearance.surface)
            }
        }
        .navigationTitle("Settings")
        .task { runtimeURL = store.runtimeEndpoint }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        .sheet(item: $editingProvider) { ProviderEditorView(store: store, provider: $0) }
        .confirmationDialog("Delete provider?", isPresented: Binding(get: { providerToDelete != nil }, set: { if !$0 { providerToDelete = nil } }), titleVisibility: .visible) {
            Button("Delete provider", role: .destructive) {
                if !store.isRunning, let providerToDelete { store.deleteProvider(providerToDelete.id) }
                providerToDelete = nil
            }
        } message: { Text("The saved provider configuration and API key will be removed.") }
        .scrollContentBackground(.hidden)
        .background(appearance.canvas)
        .tint(appearance.accent)
    }
}

@MainActor
private struct ProviderEditorView: View {
    @Bindable var store: AppStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.workspaceAppearance) private var appearance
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
                        Text("Minimal").tag("minimal")
                        Text("Low").tag("low")
                        Text("Medium").tag("medium")
                        Text("High").tag("high")
                        Text("Extra high").tag("xhigh")
                    }
                } header: {
                    Text("Model")
                } footer: {
                    Text("Enter a model ID directly when the server does not support model discovery. Reasoning effort applies when the provider supports it.")
                }
            }
            .disabled(store.isRunning)
            .scrollContentBackground(.hidden)
            .background(appearance.canvas)
            .tint(appearance.accent)
            .navigationTitle(store.providers.contains(where: { $0.id == provider.id }) ? "Edit provider" : "Add provider")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        guard !store.isRunning else { return }
                        provider.name = provider.name.trimmingCharacters(in: .whitespacesAndNewlines)
                        provider.baseURL = provider.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
                        provider.model = provider.model.trimmingCharacters(in: .whitespacesAndNewlines)
                        if let saved = store.providers.first(where: { $0.id == provider.id }),
                           saved.model != provider.model || saved.kind != provider.kind {
                            provider.pricing = nil
                        }
                        store.saveProvider(provider, apiKey: apiKey)
                        dismiss()
                    }.disabled(!isValid || store.isRunning)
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
        guard !store.isRunning else { return }
        loadingModels = true; modelError = nil
        defer { loadingModels = false }
        do { models = Array(Set(try await store.refreshModels(provider, apiKey: apiKey))).sorted() }
        catch { modelError = error.localizedDescription }
    }
}

/// Shared destination used by Settings and the chat context panel.
@MainActor
struct ContextPolicySettingsView: View {
    @Bindable var store: AppStore
    @Environment(\.workspaceAppearance) private var appearance
    @State private var contextWindowText = ""

    private var policy: ContextPolicy { store.contextPolicy }
    private var unavailable: Bool { store.isRunning || store.selectedProvider == nil }
    private var editedContextWindow: Int? {
        guard let value = Int(contextWindowText.trimmingCharacters(in: .whitespacesAndNewlines)),
              (1_024...2_000_000).contains(value) else { return nil }
        return value
    }

    var body: some View {
        Form {
            if let provider = store.selectedProvider {
                Section {
                    LabeledContent("Provider", value: provider.name)
                    LabeledContent("Model", value: provider.model)
                }
                .listRowBackground(appearance.surface)
            }
            Section {
                TextField("Context window (tokens)", text: $contextWindowText)
                    .keyboardType(.numberPad)
                    .onSubmit { applyContextWindow() }
                if editedContextWindow != policy.effectiveContextWindow {
                    Button("Apply context window") { applyContextWindow() }
                        .disabled(editedContextWindow == nil)
                    if editedContextWindow == nil {
                        Text("Enter a whole number from 1,024 to 2,000,000.").font(.caption).foregroundStyle(.red)
                    }
                }
                Toggle("Auto-compact context", isOn: Binding(get: { policy.autoCompact }, set: { value in
                    guard !unavailable else { return }
                    var updated = policy
                    updated.autoCompact = value
                    store.updateContextPolicy(updated)
                }))
                Stepper("Threshold: \(policy.effectiveThresholdPercent)%", value: integerBinding(\.thresholdPercent, range: 1...100), in: 1...100)
                LabeledContent("Compact at", value: "\(UsageFormatting.tokens(policy.compactionThresholdTokens)) tokens")
                Stepper("Keep recent messages: \(policy.effectiveKeepRecentMessages)", value: integerBinding(\.keepRecentMessages, range: 1...1_000), in: 1...1_000)
            } header: { Text("Context policy") } footer: {
                Text("Set the context window supported by your model (1,024–2,000,000 tokens). Automatic compaction summarizes older turns at the configured threshold. Complete tool calls and results stay together, and the visible conversation is preserved. Summary requests use your provider and can incur charges.")
            }
            .disabled(unavailable)
            .listRowBackground(appearance.surface)
            Section {
                Button("Restore context defaults", systemImage: "arrow.counterclockwise") {
                    guard !unavailable else { return }
                    store.updateContextPolicy(ContextPolicy())
                    contextWindowText = String(ContextPolicy().effectiveContextWindow)
                }
                .disabled(unavailable)
                if store.selectedProvider == nil {
                    Text("Add a model provider in Settings to configure context.").foregroundStyle(.secondary)
                } else if store.isRunning {
                    Text("Stop the current run to change its context policy.").foregroundStyle(.secondary)
                }
            }
            .listRowBackground(appearance.surface)
        }
        .navigationTitle("Context and compaction")
        .navigationBarTitleDisplayMode(.inline)
        .scrollContentBackground(.hidden)
        .background(appearance.canvas)
        .tint(appearance.accent)
        .onAppear { contextWindowText = String(policy.effectiveContextWindow) }
        .onChange(of: store.selectedProviderID) { _, _ in contextWindowText = String(policy.effectiveContextWindow) }
    }

    private func applyContextWindow() {
        guard !unavailable, let value = editedContextWindow else { return }
        var updated = policy
        updated.contextWindow = value
        store.updateContextPolicy(updated)
        contextWindowText = String(value)
    }

    private func integerBinding(_ keyPath: WritableKeyPath<ContextPolicy, Int>, range: ClosedRange<Int>) -> Binding<Int> {
        Binding(get: { min(range.upperBound, max(range.lowerBound, policy[keyPath: keyPath])) }, set: { value in
            guard !unavailable else { return }
            var updated = policy
            updated[keyPath: keyPath] = min(range.upperBound, max(range.lowerBound, value))
            store.updateContextPolicy(updated)
        })
    }
}

@MainActor
private struct ModelPricingSettingsView: View {
    @Bindable var store: AppStore
    let provider: ProviderConfig
    @Environment(\.dismiss) private var dismiss
    @Environment(\.workspaceAppearance) private var appearance
    @State private var enabled = false
    @State private var inputRate = "0"
    @State private var outputRate = "0"
    @State private var cacheRate = "0"
    @State private var initialized = false

    private var currentProvider: ProviderConfig? {
        store.providers.first { $0.id == provider.id && $0.model == provider.model && $0.kind == provider.kind }
    }
    private var pricing: ModelPricing? {
        guard let input = rate(inputRate), let output = rate(outputRate), let cache = rate(cacheRate) else { return nil }
        return ModelPricing(inputPerMillion: input, outputPerMillion: output, cachedInputPerMillion: cache)
    }
    private var canSave: Bool { !store.isRunning && currentProvider != nil && (!enabled || pricing != nil) }

    var body: some View {
        Form {
            Section {
                LabeledContent("Provider", value: provider.name)
                LabeledContent("Model", value: provider.model)
                Toggle("Configure pricing", isOn: $enabled)
            }
            .listRowBackground(appearance.surface)
            if enabled {
                Section {
                    rateField("Input", text: $inputRate)
                    rateField("Output (includes reasoning)", text: $outputRate)
                    rateField("Cached input", text: $cacheRate)
                    if pricing == nil {
                        Text("Enter a finite, nonnegative number for each rate.").font(.caption).foregroundStyle(.red)
                    }
                } header: { Text("USD per million tokens") } footer: {
                    Text("Enter rates for this model from your provider. Cached input replaces regular input charges; reasoning is already included in output. Cache creation uses the regular input rate. Estimates exclude taxes, tool charges, and separate cache-write surcharges.")
                }
                .listRowBackground(appearance.surface)
            } else {
                Section {
                    Text("Without configured pricing, token usage is tracked and cost remains unknown. A zero rate explicitly marks those tokens as free.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                .listRowBackground(appearance.surface)
            }
            if currentProvider == nil {
                Section { Text("This provider or its model changed. Reopen pricing settings for the current model.").foregroundStyle(.secondary) }
                    .listRowBackground(appearance.surface)
            }
        }
        .disabled(store.isRunning)
        .navigationTitle("Model pricing")
        .navigationBarTitleDisplayMode(.inline)
        .scrollContentBackground(.hidden)
        .background(appearance.canvas)
        .tint(appearance.accent)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") {
                    guard canSave, var updated = currentProvider else { return }
                    updated.pricing = enabled ? pricing : nil
                    store.saveProvider(updated, apiKey: store.providerAPIKey(updated.id))
                    dismiss()
                }
                .disabled(!canSave)
            }
        }
        .onAppear {
            guard !initialized else { return }
            initialized = true
            enabled = provider.pricing != nil
            if let pricing = provider.pricing {
                inputRate = String(pricing.inputPerMillion)
                outputRate = String(pricing.outputPerMillion)
                cacheRate = String(pricing.cachedInputPerMillion)
            }
        }
    }

    private func rateField(_ title: String, text: Binding<String>) -> some View {
        LabeledContent(title) {
            TextField("0", text: text)
                .keyboardType(.decimalPad)
                .multilineTextAlignment(.trailing)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .accessibilityLabel(title + " rate in USD per million tokens")
        }
    }

    private func rate(_ text: String) -> Double? {
        let normalized = text.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: ",", with: ".")
        guard let value = Double(normalized), value.isFinite, value >= 0 else { return nil }
        return value
    }
}
