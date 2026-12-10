import Foundation
import Observation
import HarnessCore

@MainActor
@Observable
final class AppStore {
    var providers: [ProviderConfig] = []
    var conversations: [Conversation] = []
    var selectedConversationID: UUID?
    var selectedProviderID: UUID?
    var mode: AgentMode = .agent {
        didSet { UserDefaults.standard.set(mode.rawValue, forKey: "harness.agentMode") }
    }
    var isRunning = false
    var status = "Ready"
    var errorMessage: String?
    var pendingApproval: ToolCall?
    var changes: [FileChange] = []
    var workspaceEntries: [WorkspaceEntry] = []
    var selectedFilePath: String?
    var fileText = ""
    var githubConnected = false
    var githubLogin = ""
    var githubRepositories: [GitHubRepository] = []
    var runtimeEndpoint = ""
    var runtimeConnected = false
    var runtimeInfo = ""
    private var runtimeToken = ""
    var draftAttachments: [MessageAttachment] = []
    var commandOutput: String?
    var requestModelPicker = false
    var isCompacting = false
    var requestedPanel: ChatPanel?
    var exportedConversationURL: URL?
    var childAgents: [SubagentCoordinator.Snapshot] { (conversation?.archivedSubagentSnapshots ?? []) + (conversation?.subagentSnapshots ?? []) }
    var workspaceSkills: [WorkspaceSkill] = []
    var workspaceCommands: [WorkspaceCommand] = []
    private var deliveredChildGenerations: [String: Int] = [:]
    private var activeRunID: UUID?
    private var activeConversationID: UUID?
    private var subagents: SubagentCoordinator?
    private var toolExecutor: ExtendedToolExecutor?
    private var lastAutoCompactionTokenCount: Int?

    var modelHistory: [ChatMessage] { history(for: conversation) }
    private func history(for item: Conversation?) -> [ChatMessage] {
        guard let item else { return [] }
        if let compacted = item.compactedHistory {
            return compacted + item.messages.dropFirst(max(0, min(item.compactedThroughCount ?? 0, item.messages.count)))
        }
        return item.messages
    }
    var contextPolicy: ContextPolicy { selectedProvider?.contextPolicy ?? ContextPolicy() }
    var contextTokenCount: Int { conversation?.contextTokens ?? ContextManager.estimateTokens(messages: [AgentRunner.systemMessage] + modelHistory, tools: availableTools) }
    var contextPercent: Int { min(999, Int(Double(contextTokenCount) / Double(contextPolicy.effectiveContextWindow) * 100)) }
    var tokenSummary: String { UsageFormatting.tokens(conversation?.totalUsage?.totalTokens ?? 0) }
    var costSummary: String {
        guard let cost = conversation?.estimatedCost else { return "Cost —" }
        return UsageFormatting.currency(cost) + (conversation?.hasUnpricedUsage == true ? "+" : "")
    }
    var stepLimit: Int { min(64, max(1, UserDefaults.standard.object(forKey: "harness.maxSteps") as? Int ?? 32)) }
    var allowsSubagents: Bool { UserDefaults.standard.object(forKey: "harness.subagents") as? Bool ?? true }
    var allowsWeb: Bool { UserDefaults.standard.object(forKey: "harness.web") as? Bool ?? true }
    var availableTools: [ToolDefinition] {
        AgentRunner.tools + ExtendedToolExecutor.definitions.filter { allowsWeb || $0.name != "web_fetch" }
            + (allowsSubagents ? SubagentCoordinator.definitions : [])
            + (githubConnected ? GitHubToolExecutor.definitions : [])
            + (runtimeConnected ? RuntimeClient.definitions + RuntimeWorkspaceBridge.definitions : [])
    }

    private let secretStore = SecretStore()
    private let persistenceURL: URL
    private let workspace: WorkspaceService
    private var runTask: Task<Void, Never>?
    private var approvalContinuation: CheckedContinuation<Bool, Never>?
    private var githubToken = ""

    var conversation: Conversation? {
        guard let id = selectedConversationID else { return nil }
        return conversations.first(where: { $0.id == id })
    }
    var selectedProvider: ProviderConfig? {
        providers.first(where: { $0.id == selectedProviderID }) ?? providers.first
    }
    var selectedUserAgentPreset: HTTPUserAgentPreset {
        selectedProvider?.userAgentPreset ?? .deepSeekHarness
    }
    func setSelectedUserAgentPreset(_ preset: HTTPUserAgentPreset) {
        guard let provider = selectedProvider,
              let index = providers.firstIndex(where: { $0.id == provider.id }) else { return }
        if let value = preset.headerValue {
            providers[index].userAgent = value
        } else if providers[index].userAgentPreset != .custom {
            providers[index].userAgent = ""
        }
        persist()
    }

    init() {
        let fm = FileManager.default
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first ?? fm.temporaryDirectory
        persistenceURL = docs.appendingPathComponent("harness-state.json")
        let root = docs.appendingPathComponent("HarnessWorkspace", isDirectory: true)
        do { try fm.createDirectory(at: root, withIntermediateDirectories: true) }
        catch { errorMessage = "Could not create workspace: \(error.localizedDescription)" }
        workspace = (try? WorkspaceService(root: root)) ?? (try! WorkspaceService(root: fm.temporaryDirectory.appendingPathComponent("HarnessWorkspace", isDirectory: true)))
        mode = AgentMode(rawValue: UserDefaults.standard.string(forKey: "harness.agentMode") ?? "") ?? .agent
        load()
        if providers.isEmpty {
            let starter = ProviderConfig(name: "OpenAI", kind: .openAIResponses, baseURL: "https://api.openai.com/v1", model: "gpt-4.1")
            providers = [starter]
            selectedProviderID = starter.id
            persist()
        }
        if selectedProviderID == nil { selectedProviderID = providers.first?.id }
        if let token = try? secretStore.get("github"), !token.isEmpty {
            githubToken = token
            Task { await loadGitHubRepositories() }
        }
        runtimeEndpoint = UserDefaults.standard.string(forKey: "harness.runtimeEndpoint") ?? ""
        if !runtimeEndpoint.isEmpty, let token = try? secretStore.get("runtime"), !token.isEmpty {
            Task { await connectRuntime(endpoint: runtimeEndpoint, token: token) }
        }
        Task { await refreshFiles(); await refreshCatalogs() }
    }

    func newConversation() {
        var item = Conversation()
        item.providerID = selectedProvider?.id
        conversations.insert(item, at: 0)
        selectedConversationID = item.id
        persist()
    }
    func selectConversation(_ id: UUID) {
        selectedConversationID = id
        if let item = conversations.first(where: { $0.id == id }), let providerID = item.providerID {
            selectedProviderID = providerID
        }
        persist()
    }
    func deleteConversation(_ id: UUID) {
        guard id != activeConversationID else { errorMessage = "Stop the active run before deleting its thread."; return }
        conversations.removeAll { $0.id == id }
        if selectedConversationID == id { selectedConversationID = conversations.first?.id }
        persist()
    }
    @discardableResult
    func send(_ text: String, interpretCommands: Bool = true) -> Bool {
        let prompt = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if interpretCommands {
            if let error = ChatCommandCatalog.validationError(for: prompt) { errorMessage = error; return false }
            if let command = ChatCommand.parse(prompt) {
                if case .unknown(let name) = command {
                    guard !isRunning else { return false }
                    guard let custom = workspaceCommands.first(where: { $0.name.lowercased() == name }) else {
                        errorMessage = "Unknown command /\(name). Use /help for available commands."
                        Task { await refreshCatalogs() }
                        return false
                    }
                    let arguments = prompt.split(maxSplits: 1, whereSeparator: { $0.isWhitespace }).dropFirst().first.map(String.init) ?? ""
                    return send(custom.expand(arguments: arguments), interpretCommands: false)
                }
                return handleCommand(command)
            }
        }
        guard (!prompt.isEmpty || !draftAttachments.isEmpty), !isRunning else { return false }
        if conversation == nil { newConversation() }
        guard let provider = selectedProvider, let id = selectedConversationID else {
            errorMessage = "Add an AI provider in Settings first."; return false
        }
        let key = providerAPIKey(provider.id)
        if provider.requiresAPIKey && key.isEmpty { errorMessage = "Add an API key for \(provider.name) in Settings."; return false }
        adoptProvider(provider, conversationID: id)
        var message = ChatMessage(role: .user, content: prompt.isEmpty ? "Please inspect the attached files." : prompt)
        message.attachments = draftAttachments.isEmpty ? nil : draftAttachments
        updateConversation(id) { item in
            item.providerID = provider.id
            if item.messages.isEmpty { item.title = String((prompt.isEmpty ? draftAttachments.first?.name ?? "Attachments" : prompt).prefix(48)) }
            item.messages.append(message)
            item.contextTokens = nil
            item.contextIsEstimate = true
        }
        draftAttachments = []
        startRun(provider: provider, key: key, conversationID: id)
        return true
    }
    var canRetryMessage: Bool {
        !isRunning && conversation?.messages.contains(where: { $0.role == .user }) == true && conversation?.events.last?.kind == .error
    }
    func retryLastMessage() {
        guard canRetryMessage, let id = selectedConversationID, let provider = selectedProvider else { return }
        let key = providerAPIKey(provider.id)
        guard !provider.requiresAPIKey || !key.isEmpty else {
            errorMessage = "Add an API key for \(provider.name) in Settings."; return
        }
        adoptProvider(provider, conversationID: id)
        startRun(provider: provider, key: key, conversationID: id)
    }
    private func startRun(provider: ProviderConfig, key: String, conversationID id: UUID) {
        let runID = UUID()
        activeRunID = runID
        activeConversationID = id
        isRunning = true
        errorMessage = nil
        status = "Working…"
        updateConversation(id) { item in
            let archiveID = String(runID.uuidString.prefix(8)).lowercased()
            let previous = (item.subagentSnapshots ?? []).map { snapshot in
                var archived = snapshot
                archived.id = "previous-\(archiveID)-\(snapshot.id)"
                return archived
            }
            item.archivedSubagentSnapshots = (item.archivedSubagentSnapshots ?? []) + previous
            item.subagentSnapshots = []
        }
        deliveredChildGenerations = [:]
        lastAutoCompactionTokenCount = nil
        let history = history(for: conversations.first { $0.id == id })
        let mode = self.mode
        let maxSteps = stepLimit
        let executor = ExtendedToolExecutor(workspace: workspace, onChange: { change in
            await self.appendChange(change)
        })
        let coordinator = SubagentCoordinator(provider: provider, apiKey: key, workspace: workspace,
            onEvent: { event in await self.receiveEvent(event, conversationID: id, runID: runID) },
            onUsage: { usage in await self.receiveUsage(usage, provider: provider, conversationID: id, runID: runID) },
            onSnapshot: { snapshot in await self.receiveChild(snapshot, conversationID: id, runID: runID) })
        let githubExecutor = githubConnected ? GitHubToolExecutor(token: githubToken, workspace: workspace) : nil
        let runtimeClient = runtimeConnected ? RuntimeClient(configuration: RuntimeConfiguration(endpoint: runtimeEndpoint), token: runtimeToken) : nil
        let runtimeBridge = runtimeClient.map { client in
            RuntimeWorkspaceBridge(workspace: workspace, runtime: client, onChange: { change in await self.appendChange(change) })
        }
        toolExecutor = executor
        subagents = coordinator
        let extraTools = availableTools.filter { definition in !AgentRunner.tools.contains { $0.name == definition.name } }
        runTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await AgentRunner().run(provider: provider, apiKey: key, messages: history, workspace: self.workspace,
                    mode: mode, maxSteps: maxSteps, extraTools: extraTools,
                    executeExtra: { name, arguments in
                        if SubagentCoordinator.definitions.contains(where: { $0.name == name }) {
                            return try await coordinator.execute(name: name, arguments: arguments)
                        }
                        if let githubExecutor, GitHubToolExecutor.definitions.contains(where: { $0.name == name }) {
                            return try await githubExecutor.execute(name: name, arguments: arguments)
                        }
                        if let runtimeBridge, RuntimeWorkspaceBridge.definitions.contains(where: { $0.name == name }) {
                            return try await runtimeBridge.execute(name: name, arguments: arguments)
                        }
                        if let runtimeClient, RuntimeClient.definitions.contains(where: { $0.name == name }) {
                            return try await runtimeClient.execute(name: name, arguments: arguments)
                        }
                        return try await executor.execute(name: name, arguments: arguments)
                    },
                    prepareHistory: { messages in
                        try await self.prepareRunHistory(messages, provider: provider, key: key, conversationID: id, runID: runID, tools: AgentRunner.tools + extraTools)
                    },
                    beforeFinish: { try await self.collectChildren(coordinator, runID: runID) },
                    approve: { call in await self.requestApproval(call, runID: runID) },
                    onEvent: { event in await self.receiveEvent(event, conversationID: id, runID: runID) },
                    onMessage: { message in await self.receiveMessage(message, conversationID: id, runID: runID) },
                    onChange: { change in await self.appendChange(change) },
                    onUsage: { usage in await self.receiveUsage(usage, provider: provider, conversationID: id, runID: runID) })
                await coordinator.finishAll()
                self.finishRun(message: "Done", runID: runID)
            } catch {
                await coordinator.cancelAll()
                await coordinator.finishAll()
                let cancelled = error is CancellationError || Task.isCancelled
                self.finishRun(message: cancelled ? "Stopped" : error.localizedDescription, isError: !cancelled, runID: runID)
            }
            await self.refreshFiles()
        }
    }
    func stop() {
        guard isRunning else { return }
        status = "Stopping…"
        runTask?.cancel()
        approvalContinuation?.resume(returning: false)
        approvalContinuation = nil
        pendingApproval = nil
        if let subagents { Task { await subagents.cancelAll() } }
    }
    func approveTool(_ allow: Bool) {
        pendingApproval = nil
        approvalContinuation?.resume(returning: allow)
        approvalContinuation = nil
    }
    func saveProvider(_ provider: ProviderConfig, apiKey: String) {
        guard !isRunning else { return }
        if let previous = providers.first(where: { $0.id == provider.id }),
           previous.model != provider.model || previous.kind != provider.kind || previous.baseURL != provider.baseURL || providerAPIKey(provider.id) != apiKey {
            for index in conversations.indices where conversations[index].providerID == provider.id {
                clearOpaqueResponses(in: &conversations[index])
            }
        }
        if let index = providers.firstIndex(where: { $0.id == provider.id }) { providers[index] = provider }
        else { providers.append(provider) }
        selectedProviderID = provider.id
        do {
            if apiKey.isEmpty { try secretStore.remove(provider.id.uuidString) }
            else { try secretStore.set(apiKey, for: provider.id.uuidString) }
            persist()
            status = "Provider saved"
        } catch { errorMessage = "Could not save key: \(error.localizedDescription)" }
    }
    func deleteProvider(_ id: UUID) {
        guard !isRunning else { return }
        providers.removeAll { $0.id == id }
        try? secretStore.remove(id.uuidString)
        if selectedProviderID == id { selectedProviderID = providers.first?.id }
        persist()
    }
    func refreshModels(_ provider: ProviderConfig, apiKey: String) async throws -> [String] {
        try await ProviderClient().models(provider: provider, apiKey: apiKey)
    }
    func providerAPIKey(_ id: UUID) -> String { (try? secretStore.get(id.uuidString)) ?? "" }

    private func clearOpaqueResponses(in item: inout Conversation) {
        for index in item.messages.indices { item.messages[index].responsesOutput = nil }
        if var compacted = item.compactedHistory {
            for index in compacted.indices { compacted[index].responsesOutput = nil }
            item.compactedHistory = compacted
        }
        item.contextTokens = nil
    }
    private func adoptProvider(_ provider: ProviderConfig, conversationID id: UUID) {
        updateConversation(id) { item in
            if item.providerID != provider.id { clearOpaqueResponses(in: &item) }
            item.providerID = provider.id
        }
    }
    func setModel(_ model: String) {
        guard !isRunning, var provider = selectedProvider else { return }
        let value = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.count <= 256, value.rangeOfCharacter(from: .controlCharacters) == nil else { return }
        if provider.model != value { provider.pricing = nil }
        provider.model = value
        saveProvider(provider, apiKey: providerAPIKey(provider.id))
    }
    func updateContextPolicy(_ policy: ContextPolicy) {
        guard !isRunning, var provider = selectedProvider else { return }
        provider.contextPolicy = policy
        saveProvider(provider, apiKey: providerAPIKey(provider.id))
    }
    func addAttachment(_ attachment: MessageAttachment) {
        guard !isRunning else { return }
        guard draftAttachments.count < MessageAttachment.maximumCount else { errorMessage = AttachmentError.tooManyAttachments.localizedDescription; return }
        draftAttachments.append(attachment)
    }
    func removeAttachment(_ id: UUID) { draftAttachments.removeAll { $0.id == id } }
    func refreshCatalogs() async {
        do {
            workspaceSkills = try await ExtendedToolExecutor(workspace: workspace).listSkills()
            workspaceCommands = try await WorkspaceCommand.loadAll(workspace: workspace)
        } catch { errorMessage = error.localizedDescription }
    }
    struct SkillDocumentPage: Decodable {
        let content: String
        let next_offset: Int?
    }
    func loadSkill(_ name: String, offset: Int = 0) async -> SkillDocumentPage? {
        do {
            let json = try await ExtendedToolExecutor(workspace: workspace).execute(name: "skill", arguments: ["name": .string(name), "offset": .number(Double(offset))])
            return try JSONDecoder().decode(SkillDocumentPage.self, from: Data(json.utf8))
        } catch { errorMessage = error.localizedDescription; return nil }
    }
    func loadSkillResource(_ name: String, path: String, offset: Int = 0) async -> SkillDocumentPage? {
        do {
            let json = try await ExtendedToolExecutor(workspace: workspace).execute(name: "skill_resource", arguments: ["name": .string(name), "path": .string(path), "offset": .number(Double(offset))])
            return try JSONDecoder().decode(SkillDocumentPage.self, from: Data(json.utf8))
        } catch { errorMessage = error.localizedDescription; return nil }
    }
    func cancelChild(_ id: String) async {
        guard selectedConversationID == activeConversationID, let subagents else { return }
        do { _ = try await subagents.cancel(id: id) }
        catch { errorMessage = error.localizedDescription }
    }
    func compactNow() {
        guard !isRunning, let id = selectedConversationID, let provider = selectedProvider else { return }
        let key = providerAPIKey(provider.id)
        guard !provider.requiresAPIKey || !key.isEmpty else { errorMessage = "Add the provider API key in Settings first."; return }
        adoptProvider(provider, conversationID: id)
        let messages = modelHistory
        let policy = contextPolicy
        let tools = availableTools
        let runID = UUID()
        activeRunID = runID
        activeConversationID = id
        isRunning = true; isCompacting = true; status = "Compacting context…"
        runTask = Task {
            do {
                let result = try await ContextManager.compact(messages: messages, provider: provider, apiKey: key, client: ProviderClient(), keepRecent: policy.effectiveKeepRecentMessages, onUsage: { usage in
                    await self.receiveUsage(usage, provider: provider, conversationID: id, runID: runID)
                })
                try Task.checkCancellation()
                guard activeRunID == runID else { return }
                if !result.summary.isEmpty { saveCompaction(result, conversationID: id, tools: tools) }
                finishRun(message: result.summary.isEmpty ? "No older complete turns to compact" : "Context compacted", runID: runID)
            } catch {
                let cancelled = error is CancellationError || Task.isCancelled
                finishRun(message: cancelled ? "Stopped" : error.localizedDescription, isError: !cancelled, runID: runID)
            }
        }
    }
    private func showOutput(_ text: String) {
        exportedConversationURL = nil
        commandOutput = text
        requestedPanel = .output
    }
    @discardableResult
    private func handleCommand(_ command: ChatCommand) -> Bool {
        if command == .stop { stop(); return true }
        if case .unknown(let name) = command {
            guard !isRunning else { return false }
            // Resolve custom Markdown templates after refreshing the sandboxed catalog.
            Task {
                await refreshCatalogs()
                if let custom = workspaceCommands.first(where: { $0.name.lowercased() == name }) {
                    showOutput("Use /\(custom.name) followed by its arguments.\n\n\(custom.description)")
                } else { showOutput("Unknown command /\(name). Use /help for available commands.") }
            }
            return true
        }
        switch command {
        case .help: requestedPanel = .commands
        case .status, .context: requestedPanel = .context
        case .cost: requestedPanel = .usage
        case .tools: requestedPanel = .tools
        case .skills: requestedPanel = .skills; Task { await refreshCatalogs() }
        case .agents: requestedPanel = .agents
        case .models(let model):
            guard !isRunning else { return false }
            if model.isEmpty { requestModelPicker = true } else { setModel(model) }
        case .effort(let value):
            guard !isRunning, var provider = selectedProvider else { return false }
            if value.isEmpty { showOutput("Reasoning effort: \(provider.reasoningEffort.isEmpty ? "server default" : provider.reasoningEffort)\nUse /effort default|none|minimal|low|medium|high|xhigh. Availability depends on the configured model.") }
            else {
                provider.reasoningEffort = value == "default" ? "" : value.lowercased()
                saveProvider(provider, apiKey: providerAPIKey(provider.id))
            }
        case .compact: compactNow()
        case .autoCompact(let value):
            guard !isRunning else { return false }
            var policy = contextPolicy
            if value.isEmpty { requestedPanel = .context }
            else {
                switch value.lowercased() {
                case "on": policy.autoCompact = true
                case "off": policy.autoCompact = false
                default:
                    if let threshold = ChatCommandCatalog.autoCompactThreshold(for: value) {
                        policy.thresholdPercent = Int((threshold * 100).rounded()); policy.autoCompact = true
                    }
                }
                updateContextPolicy(policy)
            }
        case .newThread:
            guard !isRunning else { return false }; newConversation()
        case .clear:
            guard !isRunning, let id = selectedConversationID else { return false }
            updateConversation(id) { item in
                item.messages = []; item.events = []; item.compactedHistory = nil; item.compactedThroughCount = nil
                item.contextTokens = nil; item.subagentSnapshots = []; item.archivedSubagentSnapshots = []
            }
            status = "Context cleared; usage totals retained"
        case .retry: retryLastMessage()
        case .rename(let title):
            guard let id = selectedConversationID else { return false }
            updateConversation(id) { $0.title = String(title.prefix(120)) }
        case .export(let format): exportConversation(format: format)
        case .theme(let value):
            if value.isEmpty { showOutput("Theme: \(UserDefaults.standard.string(forKey: WorkspaceAppearance.themeKey) ?? "system")\nUse /theme system|light|dark. Backgrounds and accent colors are in Settings → Appearance.") }
            else { UserDefaults.standard.set(value.lowercased(), forKey: WorkspaceAppearance.themeKey) }
        case .stop, .unknown: break
        }
        return true
    }
    private func exportConversation(format: String) {
        guard let item = conversation else { showOutput("Start a thread before exporting."); return }
        do {
            let isJSON = format.lowercased() == "json"
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("Harness-\(item.id.uuidString).\(isJSON ? "json" : "md")")
            let data: Data
            if isJSON {
                let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]; encoder.dateEncodingStrategy = .iso8601
                data = try encoder.encode(item)
            } else {
                let transcript = item.messages.map { message in
                    let files = (message.attachments ?? []).map { "Attachment: \($0.name) (\($0.mediaType))" }.joined(separator: "\n")
                    let calls = message.toolCalls.map { "Tool: \($0.name)\n\($0.arguments)" }.joined(separator: "\n\n")
                    return "## \(message.role.rawValue.capitalized)\n\n\(message.content)\n\n\(files)\n\n\(calls)"
                }.joined(separator: "\n\n---\n\n")
                data = Data(("# \(item.title)\n\n" + transcript).utf8)
            }
            try data.write(to: url, options: .atomic)
            showOutput("Thread export is ready to share. JSON includes original attachments and child histories. Markdown includes message text and attachment references.")
            exportedConversationURL = url
        } catch { errorMessage = "Could not export thread: \(error.localizedDescription)" }
    }

    func refreshFiles() async {
        do {
            var flattened: [WorkspaceEntry] = []
            var pending = [""]
            var visited = Set<String>()
            while let directory = pending.popLast() {
                guard visited.insert(directory).inserted else { continue }
                let entries = try await workspace.list(path: directory)
                flattened.append(contentsOf: entries)
                for entry in entries where entry.isDirectory {
                    if visited.count + pending.count < 1000 { pending.append(entry.path) }
                }
            }
            workspaceEntries = flattened.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
        } catch { errorMessage = "Could not list workspace: \(error.localizedDescription)" }
    }
    func openFile(_ path: String) async {
        do { fileText = try await workspace.read(path: path); selectedFilePath = path }
        catch { errorMessage = "Could not open file: \(error.localizedDescription)" }
    }
    func saveFile(_ path: String, text: String) async {
        do {
            let change = try await workspace.write(path: path, content: text)
            fileText = text; selectedFilePath = path
            appendChange(change)
            await refreshFiles()
            status = "Saved \(path)"
        } catch { errorMessage = "Could not save file: \(error.localizedDescription)" }
    }
    func importFiles(_ urls: [URL]) async {
        for url in urls {
            do { _ = try await workspace.importFile(from: url) }
            catch { errorMessage = "Import failed: \(error.localizedDescription)" }
        }
        await refreshFiles()
    }
    func exportFile(_ path: String) async -> URL? {
        do { return try await workspace.exportURL(path: path) }
        catch { errorMessage = "Export failed: \(error.localizedDescription)"; return nil }
    }

    func connectRuntime(endpoint: String, token: String) async {
        guard !isRunning else { return }
        let endpoint = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        let token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            let client = RuntimeClient(configuration: RuntimeConfiguration(endpoint: endpoint), token: token)
            let info = try await client.execute(name: "runtime_info", arguments: [:])
            try secretStore.set(token, for: "runtime")
            UserDefaults.standard.set(endpoint, forKey: "harness.runtimeEndpoint")
            runtimeEndpoint = endpoint
            runtimeToken = token
            runtimeInfo = info
            runtimeConnected = true
            status = "Runtime connected"
        } catch {
            runtimeConnected = false
            errorMessage = "Runtime connection failed: \(error.localizedDescription)"
        }
    }
    func disconnectRuntime() {
        guard !isRunning else { return }
        try? secretStore.remove("runtime")
        UserDefaults.standard.removeObject(forKey: "harness.runtimeEndpoint")
        runtimeToken = ""; runtimeEndpoint = ""; runtimeInfo = ""; runtimeConnected = false
    }

    func connectGitHub(token: String) async {
        do {
            let client = GitHubClient(token: token)
            let user = try await client.currentUser()
            try secretStore.set(token, for: "github")
            githubToken = token
            githubLogin = user.login
            githubConnected = true
            githubRepositories = try await client.repositories()
            status = "Connected to GitHub as @\(user.login)"
        } catch { githubConnected = false; errorMessage = "GitHub connection failed: \(error.localizedDescription)" }
    }
    func disconnectGitHub() {
        try? secretStore.remove("github")
        githubToken = ""; githubLogin = ""; githubRepositories = []; githubConnected = false
    }
    func loadGitHubRepositories() async {
        guard !githubToken.isEmpty else { return }
        do {
            let client = GitHubClient(token: githubToken)
            let user = try await client.currentUser()
            githubLogin = user.login
            githubRepositories = try await client.repositories()
            githubConnected = true
        } catch { githubConnected = false; errorMessage = "GitHub error: \(error.localizedDescription)" }
    }
    func githubClient() throws -> GitHubClient {
        guard !githubToken.isEmpty else { throw AppError.githubNotConnected }
        return GitHubClient(token: githubToken)
    }
    func importGitHubFile(repo: GitHubRepository, path: String, ref: String) async {
        do {
            let text = try await githubClient().readFile(owner: repo.ownerLogin, repo: repo.name, path: path, ref: ref)
            _ = try await workspace.write(path: path, content: text)
            await refreshFiles()
            status = "Imported \(path)"
        } catch { errorMessage = "Could not import from GitHub: \(error.localizedDescription)" }
    }
    func publishGitHub(repo: GitHubRepository, base: String, branch: String, title: String) async -> URL? {
        guard !changes.isEmpty else { errorMessage = "There are no pending file changes."; return nil }
        do {
            let publishingChanges = changes
            let url = try await githubClient().publishChanges(owner: repo.ownerLogin, repo: repo.name, base: base, branch: branch, changes: publishingChanges, title: title, body: "Created with Harness on iOS.")
            changes = changes.compactMap { current in
                guard let published = publishingChanges.first(where: { $0.path == current.path }) else { return current }
                guard current.after != published.after else { return nil }
                return FileChange(path: current.path, before: published.after, after: current.after)
            }
            persist()
            status = "Pull request created"
            return url
        } catch { errorMessage = "Could not publish changes: \(error.localizedDescription)"; return nil }
    }

    private func requestApproval(_ call: ToolCall, runID: UUID) async -> Bool {
        guard !Task.isCancelled, isRunning, activeRunID == runID, approvalContinuation == nil else { return false }
        return await withCheckedContinuation { continuation in
            self.pendingApproval = call
            self.approvalContinuation = continuation
        }
    }
    private func appendEvent(_ event: AgentEvent, to id: UUID) {
        updateConversation(id) { $0.events.append(event) }
    }
    private func appendMessage(_ message: ChatMessage, to id: UUID) {
        updateConversation(id) { $0.messages.append(message) }
    }
    private func appendChange(_ change: FileChange) {
        if let index = changes.firstIndex(where: { $0.path == change.path }) {
            changes[index] = FileChange(path: change.path, before: changes[index].before, after: change.after)
        } else { changes.append(change) }
        persist()
    }
    private func receiveEvent(_ event: AgentEvent, conversationID id: UUID, runID: UUID) {
        guard activeRunID == runID else { return }
        if event.kind == .thinking || event.kind == .tool { status = event.title }
        appendEvent(event, to: id)
    }
    private func receiveMessage(_ message: ChatMessage, conversationID id: UUID, runID: UUID) {
        guard activeRunID == runID else { return }
        updateConversation(id) { item in
            item.messages.append(message)
            item.contextTokens = nil
            item.contextIsEstimate = true
        }
    }
    private func receiveUsage(_ usage: TokenUsage, provider: ProviderConfig, conversationID id: UUID, runID: UUID? = nil) {
        if let runID, activeRunID != runID { return }
        updateConversation(id) { item in
            item.totalUsage = (item.totalUsage ?? TokenUsage()).adding(usage)
            if let pricing = provider.pricing {
                let total = (item.estimatedCost ?? 0) + pricing.cost(for: usage)
                item.estimatedCost = total.isFinite ? total : Double.greatestFiniteMagnitude
            } else { item.hasUnpricedUsage = true }
        }
    }
    private func receiveChild(_ snapshot: SubagentCoordinator.Snapshot, conversationID id: UUID, runID: UUID) {
        guard activeRunID == runID else { return }
        updateConversation(id) { item in
            if let index = item.subagentSnapshots?.firstIndex(where: { $0.id == snapshot.id }) { item.subagentSnapshots?[index] = snapshot }
            else { item.subagentSnapshots = (item.subagentSnapshots ?? []) + [snapshot] }
        }
    }
    private func collectChildren(_ coordinator: SubagentCoordinator, runID: UUID) async throws -> String? {
        await coordinator.finishAll()
        try Task.checkCancellation()
        guard activeRunID == runID else { throw CancellationError() }
        let snapshots = await coordinator.snapshots()
        let pending = snapshots.filter { deliveredChildGenerations[$0.id] != $0.generation }
        guard !pending.isEmpty else { return nil }
        for child in pending { deliveredChildGenerations[child.id] = child.generation }
        return pending.map { "\($0.id) [\($0.status.rawValue)]:\n\($0.result ?? $0.error ?? "No text result.")" }.joined(separator: "\n\n")
    }
    private func prepareRunHistory(_ messages: [ChatMessage], provider: ProviderConfig, key: String, conversationID id: UUID, runID: UUID, tools: [ToolDefinition]) async throws -> [ChatMessage] {
        try Task.checkCancellation()
        guard activeRunID == runID else { throw CancellationError() }
        let tokens = ContextManager.estimateTokens(messages: [AgentRunner.systemMessage] + messages, tools: tools)
        updateConversation(id) { $0.contextTokens = tokens; $0.contextIsEstimate = true }
        let policy = provider.contextPolicy ?? ContextPolicy()
        guard ContextManager.shouldCompact(estimatedTokens: tokens, policy: policy) else { return messages }
        if let previous = lastAutoCompactionTokenCount, tokens <= min(Int.max - max(1_024, previous / 10), previous) + max(1_024, previous / 10) { return messages }
        lastAutoCompactionTokenCount = tokens
        isCompacting = true
        status = "Compacting context…"
        defer { isCompacting = false }
        let result = try await ContextManager.compact(messages: messages, provider: provider, apiKey: key, client: ProviderClient(), keepRecent: policy.effectiveKeepRecentMessages, onUsage: { usage in
                    await self.receiveUsage(usage, provider: provider, conversationID: id, runID: runID)
                })
        try Task.checkCancellation()
        guard activeRunID == runID else { throw CancellationError() }
        if !result.summary.isEmpty { saveCompaction(result, conversationID: id, tools: tools) }
        return result.messages
    }
    private func saveCompaction(_ result: CompactionResult, conversationID id: UUID, tools: [ToolDefinition]) {
        updateConversation(id) { item in
            item.compactedHistory = result.messages
            item.compactedThroughCount = item.messages.count
            item.compactionCount = (item.compactionCount ?? 0) + 1
            item.contextTokens = ContextManager.estimateTokens(messages: [AgentRunner.systemMessage] + result.messages, tools: tools)
            item.contextIsEstimate = true
            item.events.append(AgentEvent(title: "Context compacted", detail: "Original messages remain in the transcript.", kind: .success))
        }
    }
    private func finishRun(message: String, isError: Bool = false, runID: UUID) {
        guard activeRunID == runID else { return }
        isRunning = false; isCompacting = false; runTask = nil; pendingApproval = nil; status = message
        activeRunID = nil
        activeConversationID = nil
        subagents = nil
        if isError { errorMessage = message }
        persist()
    }
    private func updateConversation(_ id: UUID, _ change: (inout Conversation) -> Void) {
        guard let index = conversations.firstIndex(where: { $0.id == id }) else { return }
        change(&conversations[index])
        conversations[index].updatedAt = Date()
        persist()
    }
    private func load() {
        guard let data = try? Data(contentsOf: persistenceURL),
              let saved = try? JSONDecoder().decode(SavedState.self, from: data) else { return }
        providers = saved.providers
        conversations = saved.conversations.sorted { $0.updatedAt > $1.updatedAt }
        selectedConversationID = saved.selectedConversationID
        selectedProviderID = saved.selectedProviderID
        changes = saved.changes ?? []
    }
    private func persist() {
        let state = SavedState(providers: providers, conversations: conversations, selectedConversationID: selectedConversationID, selectedProviderID: selectedProviderID, changes: changes)
        guard let data = try? JSONEncoder().encode(state) else { return }
        try? data.write(to: persistenceURL, options: .atomic)
    }
}

private struct SavedState: Codable {
    var providers: [ProviderConfig]
    var conversations: [Conversation]
    var selectedConversationID: UUID?
    var selectedProviderID: UUID?
    var changes: [FileChange]? = []
}
private enum AppError: LocalizedError {
    case githubNotConnected
    var errorDescription: String? { "Connect a GitHub personal access token in Settings first." }
}
