import SwiftUI
import HarnessCore

/// Destinations shared by the composer menu and local slash commands.
enum ChatPanel: String, Identifiable, CaseIterable {
    case tools, skills, agents, usage, commands, context, output
    var id: String { rawValue }
    var title: String { rawValue == "output" ? "Command output" : rawValue.capitalized }
}

@MainActor
struct ChatPanelView: View {
    @Bindable var store: AppStore
    let panel: ChatPanel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.workspaceAppearance) private var appearance

    var body: some View {
        NavigationStack {
            content
                .navigationTitle(panel.title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                }
                .scrollContentBackground(.hidden)
                .background(appearance.canvas)
                .tint(appearance.accent)
        }
        .task {
            if panel == .skills || panel == .commands { await store.refreshCatalogs() }
        }
    }

    @ViewBuilder private var content: some View {
        switch panel {
        case .tools: toolsPanel
        case .skills: skillsPanel
        case .agents: agentsPanel
        case .usage: usagePanel
        case .commands: commandsPanel
        case .context: contextPanel
        case .output: outputPanel
        }
    }

    private var toolsPanel: some View {
        List {
            Section {
                ForEach(store.availableTools, id: \.name) { tool in
                    DisclosureGroup {
                        Text(tool.description).font(.subheadline).textSelection(.enabled)
                        Text(Self.schema(tool.parameters))
                            .font(.caption.monospaced()).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 6)
                    } label: {
                        Label(tool.name, systemImage: "wrench.and.screwdriver")
                            .font(.subheadline.monospaced())
                    }
                    .listRowBackground(appearance.surface)
                }
            } header: {
                Text("\(store.availableTools.count) available tools")
            } footer: {
                Text("The agent chooses tools while working. Tool availability follows the capabilities enabled in Settings.")
            }
        }
    }

    private var skillsPanel: some View {
        List {
            Section {
                ForEach(store.workspaceSkills) { skill in
                    NavigationLink {
                        WorkspaceSkillDetailView(store: store, skill: skill)
                    } label: {
                        VStack(alignment: .leading, spacing: 5) {
                            Label(skill.displayName, systemImage: "sparkles").font(.headline)
                            Text(BuiltInSkills.contains(skill) ? "Built-in · Harness adaptation" : "Workspace skill")
                                .font(.caption).foregroundStyle(appearance.accent)
                            Text(skill.description).font(.subheadline).foregroundStyle(.secondary)
                        }.padding(.vertical, 4)
                    }
                    .listRowBackground(appearance.surface)
                }
            } footer: {
                Text("Six built-in Harness adaptations include reference material and dependency notes. Workspace skills can override their IDs.")
            }
        }
        .refreshable { await store.refreshCatalogs() }
        .overlay {
            if store.workspaceSkills.isEmpty {
                ContentUnavailableView("No workspace skills", systemImage: "sparkles", description: Text("Add a skill document to your workspace, then pull to refresh."))
            }
        }
    }

    private var agentsPanel: some View {
        List {
            Section {
                ForEach(store.childAgents) { child in
                    NavigationLink {
                        ChildAgentDetailView(store: store, agentID: child.id)
                    } label: {
                        HStack(alignment: .top, spacing: 12) {
                            Image(systemName: "person.crop.circle.badge.gearshape")
                                .foregroundStyle(appearance.accent)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(child.id).font(.headline)
                                Text("\(child.agentType.capitalized) · \(child.status.rawValue.capitalized)")
                                    .font(.caption).foregroundStyle(.secondary)
                                if let text = child.result ?? child.error {
                                    Text(text).font(.caption).lineLimit(2).foregroundStyle(.secondary)
                                }
                            }
                            Spacer(minLength: 0)
                            if child.status == .running { ProgressView().controlSize(.small) }
                        }.padding(.vertical, 4)
                    }
                    .listRowBackground(appearance.surface)
                }
            } footer: {
                Text("Workers keep separate conversations and can research the shared workspace. Their results return to the parent agent.")
            }
        }
        .overlay {
            if store.childAgents.isEmpty {
                ContentUnavailableView("No subagents yet", systemImage: "person.2", description: Text("Ask the agent to delegate research or review. Workers will appear here with their own history."))
            }
        }
    }

    private var usagePanel: some View {
        List {
            Section("Conversation usage") {
                if let usage = store.conversation?.totalUsage {
                    statistic("Input tokens", value: UsageFormatting.tokens(usage.inputTokens))
                    statistic("Output tokens", value: UsageFormatting.tokens(usage.outputTokens))
                    statistic("Cached input", value: UsageFormatting.tokens(usage.cachedInputTokens))
                    statistic("Reasoning", value: UsageFormatting.tokens(usage.reasoningTokens))
                    statistic("Total tokens", value: store.tokenSummary)
                } else {
                    Text("The provider has not reported token usage for this conversation.")
                        .foregroundStyle(.secondary)
                }
            }
            .listRowBackground(appearance.surface)
            Section {
                statistic("Estimated cost", value: store.costSummary)
                if store.conversation?.hasUnpricedUsage == true {
                    Label("Some requests have no configured price.", systemImage: "info.circle")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            } header: {
                Text("Cost")
            } footer: {
                Text("Cost uses the rates configured for each request. Cached input is included in input tokens; reasoning is included in output tokens. Subagent and compaction requests contribute to the conversation total.")
            }
            .listRowBackground(appearance.surface)
            Section {
                NavigationLink("Context and compaction") { ContextPolicySettingsView(store: store) }
            }
            .listRowBackground(appearance.surface)
        }
    }

    private var commandsPanel: some View {
        List {
            Section("Built-in commands") {
                ForEach(ChatCommandCatalog.all) { command in
                    commandRow(command)
                        .listRowBackground(appearance.surface)
                }
            }
            Section {
                ForEach(store.workspaceCommands) { command in
                    DisclosureGroup {
                        if let path = command.path {
                            Text(path).font(.caption.monospaced()).foregroundStyle(.secondary)
                        }
                        Text(command.template).font(.caption.monospaced()).textSelection(.enabled)
                    } label: {
                        commandRow(command.suggestion)
                    }
                    .listRowBackground(appearance.surface)
                }
                if store.workspaceCommands.isEmpty {
                    Text("No workspace commands found.").foregroundStyle(.secondary)
                        .listRowBackground(appearance.surface)
                }
            } header: {
                Text("Workspace commands")
            } footer: {
                Text("Type a slash command in the message field. Workspace templates are discovered from .harness/commands and .opencode/commands.")
            }
        }
        .refreshable { await store.refreshCatalogs() }
    }

    private var contextPanel: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text("\(store.contextPercent)%").font(.title.bold()).monospacedDigit()
                        Spacer()
                        Text("Estimated context").font(.caption).foregroundStyle(.secondary)
                    }
                    ProgressView(value: min(1, max(0, Double(store.contextPercent) / 100)))
                    Text("\(UsageFormatting.tokens(store.contextTokenCount)) of \(UsageFormatting.tokens(store.contextPolicy.effectiveContextWindow)) tokens")
                        .font(.subheadline.monospacedDigit())
                }.padding(.vertical, 8)
                statistic("Model", value: store.selectedProvider?.model ?? "None")
                statistic("Messages in context", value: String(store.modelHistory.count))
                statistic("Compactions", value: String(store.conversation?.compactionCount ?? 0))
            }
            .listRowBackground(appearance.surface)
            Section {
                statistic("Automatic compaction", value: store.contextPolicy.autoCompact ? "On" : "Off")
                statistic("Trigger threshold", value: "\(store.contextPolicy.effectiveThresholdPercent)%")
                statistic("Recent messages kept", value: String(store.contextPolicy.effectiveKeepRecentMessages))
                NavigationLink("Configure context") { ContextPolicySettingsView(store: store) }
                Button { store.compactNow() } label: {
                    Label(store.isCompacting ? "Compacting…" : "Compact now", systemImage: "arrow.down.right.and.arrow.up.left")
                }
                .disabled(store.isRunning || store.modelHistory.isEmpty || store.selectedProvider == nil)
            } footer: {
                Text("Context is an estimate, not provider billing. Compaction summarizes older complete turns while preserving the visible transcript and recent messages. The summary request may incur usage charges.")
            }
            .listRowBackground(appearance.surface)
        }
    }

    private var outputPanel: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if let url = store.exportedConversationURL {
                    ShareLink(item: url) { Label("Share exported conversation", systemImage: "square.and.arrow.up") }
                        .buttonStyle(.borderedProminent)
                }
                if let text = store.commandOutput, !text.isEmpty {
                    Text(text).font(.body.monospaced()).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    ContentUnavailableView("No command output", systemImage: "text.alignleft", description: Text("Command results and conversation exports appear here."))
                }
            }.padding(20)
        }
    }

    private func statistic(_ label: String, value: String) -> some View {
        LabeledContent(label) { Text(value).monospacedDigit().textSelection(.enabled).multilineTextAlignment(.trailing) }
    }

    private func commandRow(_ command: ChatCommandSuggestion) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(command.usage).font(.subheadline.monospaced()).foregroundStyle(appearance.accent)
            Text(command.description).font(.caption).foregroundStyle(.secondary)
        }.padding(.vertical, 3)
    }

    private static func schema(_ parameters: [String: JSONValue]) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(parameters), let text = String(data: data, encoding: .utf8) else { return "Schema unavailable" }
        return text
    }
}

@MainActor
private struct WorkspaceSkillDetailView: View {
    @Bindable var store: AppStore
    let skill: WorkspaceSkill
    @State private var document: String?
    @State private var loading = true
    @State private var nextOffset: Int?
    @Environment(\.workspaceAppearance) private var appearance

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text(skill.description).font(.subheadline).foregroundStyle(.secondary)
                Text(skill.path).font(.caption.monospaced()).foregroundStyle(.secondary)
                if let document {
                    Text(document).font(.body.monospaced()).textSelection(.enabled)
                }
                if BuiltInSkills.contains(skill), let resources = try? BuiltInSkills.resources(name: skill.name) {
                    ForEach(resources.filter { $0 != "SKILL.md" }, id: \.self) { path in
                        NavigationLink(path) { SkillResourceView(store: store, name: skill.name, path: path) }
                    }
                }
                if loading {
                    ProgressView("Loading skill…")
                } else if document == nil {
                    ContentUnavailableView("Could not load skill", systemImage: "doc.questionmark")
                    Button("Try again") { Task { await load() } }
                } else if nextOffset != nil {
                    Button("Load more") { Task { await load(append: true) } }
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(20)
        }
        .background(appearance.canvas)
        .navigationTitle(skill.displayName)
        .navigationBarTitleDisplayMode(.inline)
        .task(id: skill.name) { await load() }
    }

    private func load(append: Bool = false) async {
        loading = true
        defer { loading = false }
        if let page = await store.loadSkill(skill.name, offset: append ? nextOffset ?? 0 : 0) {
            document = (append ? document ?? "" : "") + page.content
            nextOffset = page.next_offset
        }
    }
}

@MainActor
private struct SkillResourceView: View {
    @Bindable var store: AppStore
    let name: String
    let path: String
    @State private var content = ""
    @State private var nextOffset: Int?
    @State private var loading = false
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text(content).font(.body.monospaced()).textSelection(.enabled)
                if loading { ProgressView() }
                if nextOffset != nil { Button("Load more") { Task { await load() } }.disabled(loading) }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(20)
        }
        .navigationTitle((path as NSString).lastPathComponent)
        .task { if content.isEmpty { await load() } }
    }
    private func load() async {
        loading = true
        defer { loading = false }
        if let page = await store.loadSkillResource(name, path: path, offset: nextOffset ?? 0) {
            content += page.content
            nextOffset = page.next_offset
        }
    }
}

@MainActor
private struct ChildAgentDetailView: View {
    @Bindable var store: AppStore
    let agentID: String
    @Environment(\.workspaceAppearance) private var appearance
    private var agent: SubagentCoordinator.Snapshot? { store.childAgents.first { $0.id == agentID } }

    var body: some View {
        List {
            if let agent {
                summary(agent)
                if let result = agent.result, !result.isEmpty {
                    Section("Result") { Text(result).textSelection(.enabled).listRowBackground(appearance.surface) }
                }
                if let error = agent.error {
                    Section("Error") { Text(error).foregroundStyle(.red).textSelection(.enabled).listRowBackground(appearance.surface) }
                }
                Section("Independent history") {
                    ForEach(agent.history) { message in
                        DisclosureGroup {
                            if !message.content.isEmpty { Text(message.content).font(.subheadline).textSelection(.enabled) }
                            ForEach(message.toolCalls) { call in
                                Text("\(call.name)\n\(call.arguments)").font(.caption.monospaced()).textSelection(.enabled)
                            }
                            if let callID = message.toolCallID {
                                Text("Tool result · \(callID)").font(.caption).foregroundStyle(.secondary)
                            }
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(message.role.rawValue.capitalized).font(.subheadline.weight(.semibold))
                                Text(message.content.isEmpty ? "\(message.toolCalls.count) tool calls" : message.content)
                                    .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                            }
                        }
                        .listRowBackground(appearance.surface)
                    }
                }
                Section("Activity") {
                    ForEach(agent.events) { event in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(event.title).font(.subheadline)
                            if !event.detail.isEmpty { Text(event.detail).font(.caption).foregroundStyle(.secondary) }
                        }
                        .listRowBackground(appearance.surface)
                    }
                }
            } else {
                ContentUnavailableView("Agent unavailable", systemImage: "person.crop.circle.badge.questionmark")
            }
        }
        .scrollContentBackground(.hidden)
        .background(appearance.canvas)
        .navigationTitle(agentID)
        .navigationBarTitleDisplayMode(.inline)
    }

    private func summary(_ agent: SubagentCoordinator.Snapshot) -> some View {
        Section("Worker") {
            LabeledContent("Status", value: agent.status.rawValue.capitalized)
            LabeledContent("Specialization", value: agent.agentType.capitalized)
            LabeledContent("Follow-up", value: String(agent.generation))
            if let usage = agent.usage { LabeledContent("Tokens", value: UsageFormatting.tokens(usage.totalTokens)) }
            if agent.status == .running {
                Button("Stop this agent", systemImage: "stop.circle", role: .destructive) {
                    Task { await store.cancelChild(agentID) }
                }
            }
        }
        .listRowBackground(appearance.surface)
    }
}
