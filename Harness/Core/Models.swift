import Foundation

public enum JSONValue: Codable, Hashable, Sendable {
    case string(String), number(Double), bool(Bool), object([String: JSONValue]), array([JSONValue]), null
    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let v = try? c.decode(Bool.self) { self = .bool(v) }
        else if let v = try? c.decode(Double.self) { self = .number(v) }
        else if let v = try? c.decode(String.self) { self = .string(v) }
        else if let v = try? c.decode([String: JSONValue].self) { self = .object(v) }
        else { self = .array(try c.decode([JSONValue].self)) }
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .string(let v): try c.encode(v)
        case .number(let v): try c.encode(v)
        case .bool(let v): try c.encode(v)
        case .object(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .null: try c.encodeNil()
        }
    }
    public var stringValue: String? { if case .string(let v) = self { return v }; return nil }
    public var objectValue: [String: JSONValue]? { if case .object(let v) = self { return v }; return nil }
    public var foundation: Any {
        switch self {
        case .string(let v): return v
        case .number(let v): return v
        case .bool(let v): return v
        case .object(let v): return v.mapValues(\.foundation)
        case .array(let v): return v.map(\.foundation)
        case .null: return NSNull()
        }
    }
}

public enum HTTPUserAgentPreset: String, Codable, CaseIterable, Identifiable, Sendable {
    case deepSeekHarness = "deepseek_harness"
    case openCode = "opencode"
    case codexCLI = "codex_cli"
    case claudeCode = "claude_code"
    case custom

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .deepSeekHarness: return "DeepSeek Harness"
        case .openCode: return "OpenCode"
        case .codexCLI: return "Codex CLI"
        case .claudeCode: return "Claude Code"
        case .custom: return "Custom…"
        }
    }

    public var headerValue: String? {
        switch self {
        case .deepSeekHarness: return "DeepSeek-Harness"
        case .openCode: return "opencode"
        case .codexCLI: return "codex-cli"
        case .claudeCode: return "claude-code"
        case .custom: return nil
        }
    }

    public static func matching(_ value: String?) -> HTTPUserAgentPreset {
        guard let value = value else { return .deepSeekHarness }
        return allCases.first { $0.headerValue == value } ?? .custom
    }
}

public enum ProviderKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case openAIChat, openAIResponses, anthropic, ollama
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .openAIChat: return "Chat Completions"
        case .openAIResponses: return "Responses API"
        case .anthropic: return "Anthropic Messages"
        case .ollama: return "Ollama"
        }
    }
}
public struct ProviderConfig: Identifiable, Codable, Hashable, Sendable {
    public var id = UUID()
    public var name: String
    public var kind: ProviderKind
    public var baseURL: String
    public var model: String
    public var requiresAPIKey = true
    public var reasoningEffort = "medium"
    /// Optional User-Agent override. Nil keeps the Harness default and decodes older saved providers.
    public var userAgent: String? = nil
    /// Nil uses streaming for Responses, JSON for the other protocols; older providers decode unchanged.
    public var streamResponses: Bool? = nil
    public var contextPolicy: ContextPolicy? = nil
    public var pricing: ModelPricing? = nil
    public var usesStreaming: Bool { (kind == .openAIChat || kind == .openAIResponses) && (streamResponses ?? (kind == .openAIResponses)) }
    public var userAgentPreset: HTTPUserAgentPreset { HTTPUserAgentPreset.matching(userAgent) }
    public var effectiveUserAgent: String { userAgent ?? "DeepSeek-Harness" }
    public var hasValidUserAgent: Bool {
        let value = effectiveUserAgent.trimmingCharacters(in: .whitespacesAndNewlines)
        return !value.isEmpty && value.utf8.count <= 256 && value.rangeOfCharacter(from: .controlCharacters) == nil
    }

    public init(id: UUID = UUID(), name: String, kind: ProviderKind, baseURL: String, model: String, requiresAPIKey: Bool = true, reasoningEffort: String = "medium", userAgent: String? = nil) {
        self.id = id; self.name = name; self.kind = kind; self.baseURL = baseURL; self.model = model; self.requiresAPIKey = requiresAPIKey; self.reasoningEffort = reasoningEffort; self.userAgent = userAgent
    }
}
public enum MessageRole: String, Codable, Sendable { case system, user, assistant, tool }
public struct ToolCall: Identifiable, Codable, Hashable, Sendable {
    public var id: String
    public var name: String
    public var arguments: String
    public init(id: String, name: String, arguments: String) { self.id = id; self.name = name; self.arguments = arguments }
}
public struct ChatMessage: Identifiable, Codable, Hashable, Sendable {
    public var id = UUID()
    public var role: MessageRole
    public var content: String
    public var toolCalls: [ToolCall] = []
    public var toolCallID: String?
    /// Opaque Responses items, including encrypted reasoning, retained for stateless continuation.
    public var responsesOutput: [JSONValue]? = nil
    public var attachments: [MessageAttachment]? = nil
    public var createdAt = Date()
    public init(role: MessageRole, content: String, toolCalls: [ToolCall] = [], toolCallID: String? = nil) {
        self.role = role; self.content = content; self.toolCalls = toolCalls; self.toolCallID = toolCallID
    }
}
public struct ToolDefinition: Sendable {
    public var name: String
    public var description: String
    public var parameters: [String: JSONValue]
    public init(name: String, description: String, parameters: [String: JSONValue]) { self.name = name; self.description = description; self.parameters = parameters }
}
public struct ModelResponse: Sendable {
    public var text: String
    public var toolCalls: [ToolCall]
    public var responsesOutput: [JSONValue]? = nil
    public var usage: TokenUsage? = nil
    public init(text: String, toolCalls: [ToolCall] = []) { self.text = text; self.toolCalls = toolCalls }
}
public enum EventKind: String, Codable, Sendable { case thinking, tool, success, error }
public struct AgentEvent: Identifiable, Codable, Hashable, Sendable {
    public var id = UUID()
    public var title: String
    public var detail: String
    public var kind: EventKind
    public var createdAt = Date()
    public init(title: String, detail: String = "", kind: EventKind) { self.title = title; self.detail = detail; self.kind = kind }
}
public struct Conversation: Identifiable, Codable, Hashable, Sendable {
    public var id = UUID()
    public var title = "New thread"
    public var messages: [ChatMessage] = []
    public var events: [AgentEvent] = []
    public var providerID: UUID?
    public var updatedAt = Date()
    public var workspaceID = UUID()
    public var totalUsage: TokenUsage? = nil
    public var estimatedCost: Double? = nil
    public var hasUnpricedUsage: Bool? = nil
    public var subagentSnapshots: [SubagentCoordinator.Snapshot]? = nil
    public var archivedSubagentSnapshots: [SubagentCoordinator.Snapshot]? = nil
    public var contextTokens: Int? = nil
    public var contextIsEstimate: Bool? = nil
    /// Full visible messages remain intact; this separate transcript is used after compaction.
    public var compactedHistory: [ChatMessage]? = nil
    public var compactedThroughCount: Int? = nil
    public var compactionCount: Int? = nil
    public var pinned: Bool? = nil
    public var modelHistory: [String]? = nil
    public init() {}
}
public enum AgentMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case ask, agent
    public var id: String { rawValue }
    public var title: String { rawValue.capitalized }
}
public struct FileChange: Identifiable, Codable, Hashable, Sendable {
    public var id = UUID()
    public var path: String
    public var before: String?
    public var after: String
    public init(path: String, before: String?, after: String) { self.path = path; self.before = before; self.after = after }
}
public struct WorkspaceEntry: Identifiable, Hashable, Sendable {
    public var path: String
    public var isDirectory: Bool
    public var id: String { path }
    public init(path: String, isDirectory: Bool) { self.path = path; self.isDirectory = isDirectory }
}
