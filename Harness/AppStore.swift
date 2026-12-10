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
    var mode: AgentMode = .ask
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
        Task { await refreshFiles() }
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
        conversations.removeAll { $0.id == id }
        if selectedConversationID == id { selectedConversationID = conversations.first?.id }
        persist()
    }
    func send(_ text: String) {
        let prompt = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty, !isRunning else { return }
        if conversation == nil { newConversation() }
        guard let provider = selectedProvider, let id = selectedConversationID else {
            errorMessage = "Add an AI provider in Settings first."; return
        }
        let key = providerAPIKey(provider.id)
        if provider.requiresAPIKey && key.isEmpty { errorMessage = "Add an API key for \(provider.name) in Settings."; return }
        updateConversation(id) { item in
            item.providerID = provider.id
            if item.messages.isEmpty { item.title = String(prompt.prefix(48)) }
            item.messages.append(ChatMessage(role: .user, content: prompt))
        }
        startRun(provider: provider, key: key, conversationID: id)
    }
    var canRetryMessage: Bool {
        !isRunning && conversation?.messages.last?.role == .user && conversation?.events.last?.kind == .error
    }
    func retryLastMessage() {
        guard canRetryMessage, let id = selectedConversationID, let provider = selectedProvider else { return }
        let key = providerAPIKey(provider.id)
        guard !provider.requiresAPIKey || !key.isEmpty else {
            errorMessage = "Add an API key for \(provider.name) in Settings."; return
        }
        updateConversation(id) { $0.providerID = provider.id }
        startRun(provider: provider, key: key, conversationID: id)
    }
    private func startRun(provider: ProviderConfig, key: String, conversationID id: UUID) {
        isRunning = true
        errorMessage = nil
        status = "Working…"
        let history = conversation?.messages ?? []
        runTask = Task { [weak self] in
            guard let self else { return }
            do {
                let runner = AgentRunner()
                try await runner.run(provider: provider, apiKey: key, messages: history, workspace: self.workspace, mode: self.mode, maxSteps: 16,
                    approve: { call in await self.requestApproval(call) },
                    onEvent: { event in await self.appendEvent(event, to: id) },
                    onMessage: { message in await self.appendMessage(message, to: id) },
                    onChange: { change in await self.appendChange(change) })
                await self.finishRun(message: "Done")
            } catch is CancellationError {
                await self.finishRun(message: "Stopped")
            } catch {
                await self.finishRun(message: error.localizedDescription, isError: true)
            }
        }
    }
    func stop() {
        runTask?.cancel()
        approvalContinuation?.resume(returning: false)
        approvalContinuation = nil
        pendingApproval = nil
        isRunning = false
        status = "Stopped"
    }
    func approveTool(_ allow: Bool) {
        pendingApproval = nil
        approvalContinuation?.resume(returning: allow)
        approvalContinuation = nil
    }
    func saveProvider(_ provider: ProviderConfig, apiKey: String) {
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
        providers.removeAll { $0.id == id }
        try? secretStore.remove(id.uuidString)
        if selectedProviderID == id { selectedProviderID = providers.first?.id }
        persist()
    }
    func refreshModels(_ provider: ProviderConfig, apiKey: String) async throws -> [String] {
        try await ProviderClient().models(provider: provider, apiKey: apiKey)
    }
    func providerAPIKey(_ id: UUID) -> String { (try? secretStore.get(id.uuidString)) ?? "" }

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
            let url = try await githubClient().publishChanges(owner: repo.ownerLogin, repo: repo.name, base: base, branch: branch, changes: changes, title: title, body: "Created with Harness on iOS.")
            changes.removeAll()
            status = "Pull request created"
            return url
        } catch { errorMessage = "Could not publish changes: \(error.localizedDescription)"; return nil }
    }

    private func requestApproval(_ call: ToolCall) async -> Bool {
        await withCheckedContinuation { continuation in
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
    }
    private func finishRun(message: String, isError: Bool = false) {
        isRunning = false; runTask = nil; pendingApproval = nil; status = message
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
