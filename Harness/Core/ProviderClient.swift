import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Adapters for the four supported wire protocols, including buffered OpenAI SSE responses.
public struct ProviderClient: Sendable {
    let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func complete(provider: ProviderConfig, apiKey: String, messages: [ChatMessage], tools: [ToolDefinition]) async throws -> ModelResponse {
        let request = try completionRequest(provider: provider, apiKey: apiKey, messages: messages, tools: tools)
        do {
            let data = try await perform(request, apiKey: apiKey)
            // Some compatible servers ignore stream=true and still return JSON.
            return try decodeCompletion(data, kind: provider.kind)
        } catch let error as ProviderClientError {
            if case .http(let status, let message, let requestID) = error {
                let context = "Request: \(provider.kind.title), model \(provider.model), stream=\(provider.usesStreaming)."
                let hint = status == 400 ? "\nCheck that the protocol, model ID and Streaming response setting match this gateway." : ""
                throw ProviderClientError.http(statusCode: status, message: message + "\n" + context + hint, requestID: requestID).redacting(apiKey)
            }
            throw error.redacting(apiKey)
        }
    }

    public func models(provider: ProviderConfig, apiKey: String) async throws -> [String] {
        var identifiers: [String] = []
        var after: String?
        var cursors = Set<String>()
        // Anthropic paginates; OpenAI's models and Ollama's tags return a complete list.
        for _ in 0..<100 {
            var url = try endpoint(provider: provider, listingModels: true)
            if provider.kind == .anthropic {
                guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
                    throw ProviderClientError.invalidConfiguration("Invalid model listing URL.")
                }
                var query = components.queryItems ?? []
                query.append(URLQueryItem(name: "limit", value: "100"))
                if let after = after { query.append(URLQueryItem(name: "after_id", value: after)) }
                components.queryItems = query
                guard let paginatedURL = components.url else {
                    throw ProviderClientError.invalidConfiguration("Invalid model listing URL.")
                }
                url = paginatedURL
            }
            let request = try makeRequest(url: url, provider: provider, apiKey: apiKey, body: nil)
            let data = try await perform(request, apiKey: apiKey)
            let root = try object(data)
            let key = provider.kind == .ollama ? "models" : "data"
            guard let entries = root[key] as? [[String: Any]] else {
                throw ProviderClientError.invalidResponse("The model list is missing its \(key) array.")
            }
            for entry in entries {
                let identifier = provider.kind == .ollama ? (entry["name"] as? String ?? entry["model"] as? String) : entry["id"] as? String
                if let identifier = identifier, !identifier.isEmpty { identifiers.append(identifier) }
            }
            if provider.kind != .anthropic || root["has_more"] as? Bool != true {
                return Array(Set(identifiers)).sorted()
            }
            guard let cursor = root["last_id"] as? String, !cursor.isEmpty, cursors.insert(cursor).inserted else {
                throw ProviderClientError.invalidResponse("The model list returned an invalid pagination cursor.")
            }
            after = cursor
        }
        throw ProviderClientError.invalidResponse("The model list exceeded the pagination limit.")
    }

    // Internal helpers also make request construction and decoding testable without live credentials.
    func completionRequest(provider: ProviderConfig, apiKey: String, messages: [ChatMessage], tools: [ToolDefinition]) throws -> URLRequest {
        guard !provider.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ProviderClientError.invalidConfiguration("Choose a model before sending a message.")
        }
        try validateAttachments(messages)
        let effort = try openAIReasoningEffort(provider)
        var body: [String: Any] = ["model": provider.model.trimmingCharacters(in: .whitespacesAndNewlines), "stream": provider.usesStreaming]
        switch provider.kind {
        case .openAIChat:
            if provider.usesStreaming { body["stream_options"] = ["include_usage": true] }
            body["messages"] = try messages.map { message -> [String: Any] in
                var item: [String: Any] = ["role": message.role.rawValue, "content": message.content]
                if let attachments = message.attachments, !attachments.isEmpty {
                    item["content"] = AttachmentContent.chatContent(text: message.content, attachments: attachments)
                }
                if message.role == .tool { item["tool_call_id"] = try requiredToolID(message) }
                if message.role == .assistant, !message.toolCalls.isEmpty {
                    if message.content.isEmpty { item["content"] = NSNull() }
                    item["tool_calls"] = message.toolCalls.map { call in
                        ["id": call.id, "type": "function", "function": ["name": call.name, "arguments": call.arguments]] as [String: Any]
                    }
                }
                return item
            }
            if !tools.isEmpty {
                body["tools"] = tools.map { ["type": "function", "function": functionDefinition($0)] as [String: Any] }
            }
            if let effort = effort { body["reasoning_effort"] = effort }
        case .openAIResponses:
            // Keep instructions outside input for gateways backed by the Codex Responses endpoint.
            body["instructions"] = messages.filter { $0.role == .system }.map(\.content).joined(separator: "\n\n")
            body["include"] = ["reasoning.encrypted_content"]
            var input: [[String: Any]] = []
            for message in messages where message.role != .system {
                if message.role == .assistant, let output = message.responsesOutput {
                    // With store=false, reasoning items must travel with their function calls.
                    input += output.compactMap { $0.foundation as? [String: Any] }
                } else if message.role == .tool {
                    input.append(["type": "function_call_output", "call_id": try requiredToolID(message), "output": message.content])
                } else {
                    if !message.content.isEmpty || message.toolCalls.isEmpty {
                        let type = message.role == .assistant ? "output_text" : "input_text"
                        let content: [[String: Any]]
                        if let attachments = message.attachments, !attachments.isEmpty {
                            content = AttachmentContent.responsesContent(text: message.content, attachments: attachments)
                        } else { content = [["type": type, "text": message.content]] }
                        input.append(["type": "message", "role": message.role.rawValue, "content": content])
                    }
                    for call in message.toolCalls {
                        input.append(["type": "function_call", "call_id": call.id, "name": call.name, "arguments": call.arguments])
                    }
                }
            }
            body["input"] = input
            body["store"] = false
            if !tools.isEmpty {
                body["tools"] = tools.map { tool -> [String: Any] in
                    var definition = functionDefinition(tool)
                    definition["type"] = "function"
                    // Our workspace schemas intentionally allow optional properties.
                    definition["strict"] = false
                    return definition
                }
            }
            if let effort = effort { body["reasoning"] = ["effort": effort] }
        case .anthropic:
            let system = messages.filter { $0.role == .system }.map(\.content).joined(separator: "\n\n")
            if !system.isEmpty { body["system"] = system }
            body["max_tokens"] = 4096
            var turns: [[String: Any]] = []
            for message in messages where message.role != .system {
                let role = message.role == .assistant ? "assistant" : "user"
                var content: [[String: Any]] = []
                if message.role == .tool {
                    content.append(["type": "tool_result", "tool_use_id": try requiredToolID(message), "content": message.content])
                } else {
                    if let attachments = message.attachments, !attachments.isEmpty {
                        content += try AttachmentContent.anthropicContent(text: message.content, attachments: attachments)
                    } else if !message.content.isEmpty { content.append(["type": "text", "text": message.content]) }
                    for call in message.toolCalls {
                        content.append(["type": "tool_use", "id": call.id, "name": call.name, "input": try argumentsObject(call.arguments, name: call.name)])
                    }
                }
                // Empty text blocks are invalid, and adjacent tool results must share one user turn.
                guard !content.isEmpty else { continue }
                if let last = turns.last, last["role"] as? String == role {
                    let previous = last["content"] as? [[String: Any]] ?? []
                    turns[turns.count - 1]["content"] = previous + content
                } else {
                    turns.append(["role": role, "content": content])
                }
            }
            body["messages"] = turns
            if !tools.isEmpty {
                body["tools"] = tools.map { ["name": $0.name, "description": $0.description, "input_schema": $0.parameters.mapValues(\.foundation)] as [String: Any] }
            }
        case .ollama:
            var names: [String: String] = [:]
            body["messages"] = try messages.map { message -> [String: Any] in
                var item: [String: Any] = ["role": message.role.rawValue, "content": message.content]
                if let attachments = message.attachments, !attachments.isEmpty {
                    let images = AttachmentContent.ollamaImages(attachments: attachments)
                    if !images.isEmpty { item["images"] = images }
                    // Reuse the same quoted filename and untrusted-data framing as other protocols.
                    let textBlocks = AttachmentContent.chatContent(text: message.content, attachments: attachments)
                        .compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }
                    item["content"] = textBlocks.joined(separator: "\n\n")
                }
                if message.role == .tool {
                    let id = try requiredToolID(message)
                    if let name = names[id] { item["tool_name"] = name }
                }
                if !message.toolCalls.isEmpty {
                    item["tool_calls"] = try message.toolCalls.map { call -> [String: Any] in
                        names[call.id] = call.name
                        return ["function": ["name": call.name, "arguments": try argumentsObject(call.arguments, name: call.name)]]
                    }
                }
                return item
            }
            if !tools.isEmpty {
                body["tools"] = tools.map { ["type": "function", "function": functionDefinition($0)] as [String: Any] }
            }
        }
        return try makeRequest(url: endpoint(provider: provider, listingModels: false), provider: provider, apiKey: apiKey, body: body)
    }

    func decodeResponse(_ data: Data, kind: ProviderKind) throws -> ModelResponse {
        let root = try object(data)
        if let error = errorMessage(root) { throw ProviderClientError.invalidResponse(error) }
        var text: [String] = []
        var calls: [ToolCall] = []
        switch kind {
        case .openAIChat:
            guard let choices = root["choices"] as? [[String: Any]], let first = choices.first,
                  let message = first["message"] as? [String: Any] else {
                throw ProviderClientError.invalidResponse("The chat response is missing its assistant message.")
            }
            // Compatible gateways may omit the reason. When present it must confirm a complete turn.
            if let reason = first["finish_reason"] as? String,
               !["stop", "tool_calls", "function_call"].contains(reason) {
                throw ProviderClientError.invalidResponse("The chat response did not complete: \(reason). No partial tools were executed.")
            }
            if let content = message["content"] as? String { text.append(content) }
            if let blocks = message["content"] as? [[String: Any]] {
                text += blocks.compactMap { $0["text"] as? String }
            }
            if let refusal = message["refusal"] as? String, text.allSatisfy({ $0.isEmpty }) { text.append(refusal) }
            if let rawCalls = message["tool_calls"] as? [[String: Any]] {
                for item in rawCalls { calls.append(try functionCall(item, kind: kind)) }
            }
        case .openAIResponses:
            if let status = root["status"] as? String, ["failed", "cancelled", "incomplete", "queued", "in_progress"].contains(status) {
                let detail = (root["incomplete_details"] as? [String: Any])?["reason"] as? String ?? status
                throw ProviderClientError.invalidResponse("The Responses request did not complete: \(detail).")
            }
            guard let output = root["output"] as? [[String: Any]] else {
                throw ProviderClientError.invalidResponse("The Responses result is missing its output array.")
            }
            for item in output {
                switch item["type"] as? String {
                case "message":
                    for block in item["content"] as? [[String: Any]] ?? [] {
                        if let value = block["text"] as? String { text.append(value) }
                        else if let refusal = block["refusal"] as? String { text.append(refusal) }
                    }
                case "function_call": calls.append(try functionCall(item, kind: kind))
                default: break // Reasoning summaries are not assistant output.
                }
            }
        case .anthropic:
            if let reason = root["stop_reason"] as? String {
                // Refusal is an explicit failure, so it cannot become a compaction summary
                // or execute tool blocks accompanying a refused/incomplete response.
                if reason == "refusal" {
                    throw ProviderClientError.invalidResponse("The Messages request was refused by the provider.")
                }
                guard ["end_turn", "stop_sequence", "tool_use"].contains(reason) else {
                    throw ProviderClientError.invalidResponse("The Messages response did not complete: \(reason). No partial tools were executed.")
                }
            }
            guard let content = root["content"] as? [[String: Any]] else {
                throw ProviderClientError.invalidResponse("The Messages response is missing its content array.")
            }
            for block in content {
                if block["type"] as? String == "text", let value = block["text"] as? String { text.append(value) }
                if block["type"] as? String == "tool_use" { calls.append(try functionCall(block, kind: kind)) }
            }
        case .ollama:
            guard let message = root["message"] as? [String: Any] else {
                throw ProviderClientError.invalidResponse("The Ollama response is missing its assistant message.")
            }
            if let content = message["content"] as? String { text.append(content) }
            for item in message["tool_calls"] as? [[String: Any]] ?? [] {
                calls.append(try functionCall(item, kind: kind))
            }
        }
        let combined = text.joined(separator: "\n")
        guard !combined.isEmpty || !calls.isEmpty else {
            throw ProviderClientError.invalidResponse("The provider returned neither text nor tool calls.")
        }
        var result = ModelResponse(text: combined, toolCalls: calls)
        result.usage = TokenUsage.decode(root, kind: kind)
        if kind == .openAIResponses, let output = root["output"] as? [[String: Any]] {
            result.responsesOutput = try JSONDecoder().decode([JSONValue].self, from: JSONSerialization.data(withJSONObject: output))
        }
        return result
    }

    /// SSE is buffered by URLSession; never execute partial tool arguments from an interrupted stream.
    func decodeCompletion(_ data: Data, kind: ProviderKind) throws -> ModelResponse {
        if (try? JSONSerialization.jsonObject(with: data)) != nil {
            return try decodeResponse(data, kind: kind)
        }
        guard kind == .openAIChat || kind == .openAIResponses,
              let source = String(data: data, encoding: .utf8) else {
            return try decodeResponse(data, kind: kind)
        }
        let frames = try serverEvents(source)
        if kind == .openAIResponses {
            for frame in frames {
                if let error = errorMessage(frame) { throw ProviderClientError.invalidResponse(error) }
                let type = frame["type"] as? String ?? ""
                if ["response.failed", "response.incomplete", "response.cancelled"].contains(type) {
                    let response = frame["response"] as? [String: Any] ?? [:]
                    let detail = errorMessage(response) ?? (response["incomplete_details"] as? [String: Any])?["reason"] as? String ?? type
                    throw ProviderClientError.invalidResponse("The Responses stream did not complete: \(detail).")
                }
                if type == "response.completed", let response = frame["response"] as? [String: Any] {
                    return try decodeResponse(JSONSerialization.data(withJSONObject: response), kind: kind)
                }
            }
            throw ProviderClientError.invalidResponse("The Responses stream ended before response.completed. No partial tools were executed.")
        }

        var text = ""
        var refusal = ""
        var calls: [Int: [String: Any]] = [:]
        var finished = false
        var usageFields: [String: Any] = [:]
        for frame in frames {
            if let fields = frame["usage"] as? [String: Any] {
                usageFields = mergingUsage(usageFields, fields)
            }
            if let error = errorMessage(frame) { throw ProviderClientError.invalidResponse(error) }
            guard let choices = frame["choices"] as? [[String: Any]],
                  let choice = choices.first(where: { ($0["index"] as? Int ?? 0) == 0 }) else { continue }
            if let reason = choice["finish_reason"] as? String {
                guard ["stop", "tool_calls", "function_call"].contains(reason) else {
                    throw ProviderClientError.invalidResponse("The chat stream did not complete: \(reason).")
                }
                finished = true
            }
            let delta = choice["delta"] as? [String: Any] ?? [:]
            text += delta["content"] as? String ?? ""
            refusal += delta["refusal"] as? String ?? ""
            for item in delta["tool_calls"] as? [[String: Any]] ?? [] {
                guard let index = item["index"] as? Int, (0..<32).contains(index) else {
                    throw ProviderClientError.invalidResponse("The stream returned an invalid tool call index.")
                }
                var call = calls[index] ?? [:]
                if let id = item["id"] as? String { call["id"] = id }
                var function = call["function"] as? [String: Any] ?? [:]
                if let part = item["function"] as? [String: Any] {
                    for key in ["name", "arguments"] {
                        if let value = part[key] as? String { function[key] = (function[key] as? String ?? "") + value }
                    }
                }
                call["function"] = function
                call["type"] = "function"
                calls[index] = call
            }
        }
        guard finished, frames.last?["harness_stream_done"] as? Bool == true else {
            throw ProviderClientError.invalidResponse("The chat stream ended before its completion marker. No partial tools were executed.")
        }
        let message: [String: Any] = ["content": text.isEmpty ? refusal : text, "tool_calls": calls.keys.sorted().compactMap { calls[$0] }]
        var result = try decodeResponse(JSONSerialization.data(withJSONObject: ["choices": [["message": message]]]), kind: kind)
        result.usage = TokenUsage.decode(["usage": usageFields], kind: kind)
        return result
    }

    private func serverEvents(_ source: String) throws -> [[String: Any]] {
        var events: [[String: Any]] = []
        var lines: [String] = []
        var eventName = ""
        func appendEvent() throws {
            defer { lines = []; eventName = "" }
            guard !lines.isEmpty else { return }
            let payload = lines.joined(separator: "\n")
            if payload == "[DONE]" {
                events.append(["harness_stream_done": true])
                return
            }
            var event = try object(Data(payload.utf8))
            if event["type"] == nil, !eventName.isEmpty { event["type"] = eventName }
            events.append(event)
        }
        let normalized = source.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        for line in normalized.components(separatedBy: "\n") {
            if line.isEmpty { try appendEvent() }
            else if line.hasPrefix("data:") {
                var value = String(line.dropFirst(5))
                if value.hasPrefix(" ") { value.removeFirst() }
                lines.append(value)
            } else if line.hasPrefix("event:") {
                eventName = String(line.dropFirst(6)).trimmingCharacters(in: .whitespaces)
            }
        }
        try appendEvent()
        guard !events.isEmpty else { throw ProviderClientError.invalidResponse("The provider returned neither JSON nor a valid event stream.") }
        return events
    }

    private func functionCall(_ item: [String: Any], kind: ProviderKind) throws -> ToolCall {
        let function = (kind == .openAIChat || kind == .ollama) ? item["function"] as? [String: Any] : item
        guard let function = function, let name = function["name"] as? String, !name.isEmpty else {
            throw ProviderClientError.invalidResponse("The provider returned a tool call without a function name.")
        }
        let id: String
        if kind == .ollama { id = item["id"] as? String ?? "call_\(UUID().uuidString)" }
        else {
            let field = kind == .openAIResponses ? "call_id" : "id"
            guard let value = item[field] as? String, !value.isEmpty else {
                throw ProviderClientError.invalidResponse("The provider returned a tool call without its \(field).")
            }
            id = value
        }
        let raw = function[kind == .anthropic ? "input" : "arguments"]
        let arguments: String
        if let value = raw as? String {
            _ = try argumentsObject(value, name: name)
            arguments = value
        } else if let value = raw as? [String: Any] {
            let data = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
            arguments = String(decoding: data, as: UTF8.self)
        } else {
            throw ProviderClientError.invalidToolArguments(name)
        }
        return ToolCall(id: id, name: name, arguments: arguments)
    }

    private func functionDefinition(_ tool: ToolDefinition) -> [String: Any] {
        ["name": tool.name, "description": tool.description, "parameters": tool.parameters.mapValues(\.foundation)]
    }

    private func argumentsObject(_ value: String, name: String) throws -> [String: Any] {
        guard let object = try? JSONSerialization.jsonObject(with: Data(value.utf8)), let result = object as? [String: Any] else {
            throw ProviderClientError.invalidToolArguments(name)
        }
        return result
    }

    private func requiredToolID(_ message: ChatMessage) throws -> String {
        guard let id = message.toolCallID, !id.isEmpty else {
            throw ProviderClientError.invalidConfiguration("A tool result is missing its call ID.")
        }
        return id
    }

    private func validateAttachments(_ messages: [ChatMessage]) throws {
        for message in messages {
            let attachments = message.attachments ?? []
            guard attachments.count <= MessageAttachment.maximumCount else { throw AttachmentError.tooManyAttachments }
            guard attachments.isEmpty || message.role == .user else {
                throw ProviderClientError.invalidConfiguration("Attachments are supported on user messages only.")
            }
        }
    }

    /// Usage chunks report cumulative counters, not increments. Preserve omitted fields without
    /// adding counts or erasing earlier cache/reasoning details when the final chunk is sparse.
    private func mergingUsage(_ previous: [String: Any], _ next: [String: Any]) -> [String: Any] {
        var result = previous
        for (key, value) in next {
            if value is NSNull { continue }
            if let nested = value as? [String: Any] {
                result[key] = mergingUsage(previous[key] as? [String: Any] ?? [:], nested)
            } else { result[key] = value }
        }
        return result
    }

    private func openAIReasoningEffort(_ provider: ProviderConfig) throws -> String? {
        guard provider.kind == .openAIChat || provider.kind == .openAIResponses else { return nil }
        let model = provider.model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let name = model.split(separator: "/").last.map(String.init) ?? model
        func family(_ prefix: String) -> Bool { name == prefix || name.hasPrefix(prefix + "-") || name.hasPrefix(prefix + ".") }
        // Preview/mini o1 endpoints and chat-latest variants do not accept configurable effort.
        guard name != "o1-preview", !name.hasPrefix("o1-preview-"),
              name != "o1-mini", !name.hasPrefix("o1-mini-"), !name.contains("chat-latest"),
              family("o1") || family("o3") || family("o4") || family("gpt-5") || family("gpt-6") else { return nil }
        let effort = provider.reasoningEffort.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !effort.isEmpty else { return nil }
        let allowed: Set<String> = family("o1") || family("o3") || family("o4")
            ? ["low", "medium", "high"] : ["none", "minimal", "low", "medium", "high", "xhigh"]
        guard allowed.contains(effort) else {
            throw ProviderClientError.invalidConfiguration("Reasoning effort '\(effort)' is not supported for \(provider.model). Choose \(allowed.sorted().joined(separator: ", ")), or leave it empty for the provider default.")
        }
        // GPT gateway aliases vary by release; the server validates the selected level for its model.
        return effort
    }

    private func endpoint(provider: ProviderConfig, listingModels: Bool) throws -> URL {
        let base = provider.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var components = URLComponents(string: base), let scheme = components.scheme?.lowercased(),
              ["https", "http"].contains(scheme), let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil, components.fragment == nil else {
            throw ProviderClientError.invalidConfiguration("The provider base URL must be an absolute HTTP or HTTPS URL without embedded credentials or a fragment.")
        }
        var path = components.path
        while path.hasSuffix("/") { path.removeLast() }
        // Accept either an API base URL or a pasted completion endpoint.
        let suffixes = provider.kind == .ollama ? ["/api/chat", "/api/tags"] : ["/chat/completions", "/responses", "/messages", "/models"]
        for suffix in suffixes where path.hasSuffix(suffix) {
            path.removeLast(suffix.count)
            break
        }
        if provider.kind == .ollama {
            if !path.hasSuffix("/api") { path += "/api" }
            path += listingModels ? "/tags" : "/chat"
        } else {
            if path.isEmpty { path = "/v1" }
            if listingModels { path += "/models" }
            else {
                switch provider.kind {
                case .openAIChat: path += "/chat/completions"
                case .openAIResponses: path += "/responses"
                case .anthropic: path += "/messages"
                case .ollama: break
                }
            }
        }
        components.path = path
        guard let url = components.url else { throw ProviderClientError.invalidConfiguration("Invalid provider URL.") }
        return url
    }

    private func makeRequest(url: URL, provider: ProviderConfig, apiKey: String, body: [String: Any]?) throws -> URLRequest {
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !provider.requiresAPIKey || !key.isEmpty else {
            throw ProviderClientError.invalidConfiguration("An API key is required for \(provider.name).")
        }
        guard !key.contains("\r"), !key.contains("\n") else {
            throw ProviderClientError.invalidConfiguration("The API key contains an invalid newline.")
        }
        let userAgent = provider.effectiveUserAgent.trimmingCharacters(in: .whitespacesAndNewlines)
        guard provider.hasValidUserAgent else {
            throw ProviderClientError.invalidConfiguration("User-Agent must be 1–256 characters and must not contain control characters.")
        }
        var request = URLRequest(url: url)
        request.httpMethod = body == nil ? "GET" : "POST"
        request.timeoutInterval = 120
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        if let body = body, body["stream"] as? Bool == true {
            request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        } else {
            request.setValue("application/json", forHTTPHeaderField: "Accept")
        }
        if provider.kind == .anthropic {
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            if !key.isEmpty { request.setValue(key, forHTTPHeaderField: "x-api-key") }
        } else if !key.isEmpty {
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
        if let body = body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            guard JSONSerialization.isValidJSONObject(body) else {
                throw ProviderClientError.invalidConfiguration("The request contains an invalid JSON value.")
            }
            request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        }
        return request
    }

    private func perform(_ request: URLRequest, apiKey: String) async throws -> Data {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw ProviderClientError.invalidResponse("The provider returned a non-HTTP response.")
        }
        guard (200..<300).contains(http.statusCode) else {
            let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            var message = root.flatMap { errorMessage($0) } ?? String(data: data, encoding: .utf8) ?? ""
            let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
            if !key.isEmpty { message = message.replacingOccurrences(of: key, with: "[redacted]") }
            message = String(message.trimmingCharacters(in: .whitespacesAndNewlines).prefix(2000))
            if message.isEmpty { message = HTTPURLResponse.localizedString(forStatusCode: http.statusCode) }
            let requestID = http.value(forHTTPHeaderField: "x-request-id") ?? http.value(forHTTPHeaderField: "request-id")
            throw ProviderClientError.http(statusCode: http.statusCode, message: message, requestID: requestID).redacting(apiKey)
        }
        return data
    }

    private func object(_ data: Data) throws -> [String: Any] {
        do {
            guard let result = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw ProviderClientError.invalidResponse("The provider response is not a JSON object.")
            }
            return result
        } catch let error as ProviderClientError { throw error }
        catch { throw ProviderClientError.invalidResponse("The provider returned malformed JSON: \(error.localizedDescription)") }
    }

    private func errorMessage(_ root: [String: Any]) -> String? {
        if let error = root["error"] as? String { return error }
        if let error = root["error"] as? [String: Any] {
            var details = [error["message"] as? String ?? error["type"] as? String ?? "The provider returned an error."]
            for key in ["code", "param"] {
                if let value = error[key] as? String, !value.isEmpty { details.append("\(key): \(value)") }
            }
            for key in ["details", "innererror", "error"] {
                let detail = error[key] as? String ?? (error[key] as? [String: Any])?["message"] as? String
                if let detail = detail, !detail.isEmpty, !details.contains(detail) { details.append(detail) }
            }
            return details.joined(separator: " · ")
        }
        if root["type"] as? String == "error" { return root["message"] as? String ?? "The provider returned an error." }
        // Some compatible servers use a top-level message on HTTP failures.
        if root["message"] is String, root["choices"] == nil, root["output"] == nil, root["content"] == nil {
            return root["message"] as? String
        }
        return nil
    }
}

enum ProviderClientError: Error, LocalizedError, Sendable {
    case invalidConfiguration(String)
    case invalidResponse(String)
    case invalidToolArguments(String)
    case http(statusCode: Int, message: String, requestID: String?)

    func redacting(_ apiKey: String) -> ProviderClientError {
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        func clean(_ value: String) -> String {
            let redacted = key.isEmpty ? value : value.replacingOccurrences(of: key, with: "[redacted]")
            return String(redacted.prefix(2400))
        }
        switch self {
        case .invalidConfiguration(let message): return .invalidConfiguration(clean(message))
        case .invalidResponse(let message): return .invalidResponse(clean(message))
        case .invalidToolArguments(let name): return .invalidToolArguments(clean(name))
        case .http(let code, let message, let requestID):
            return .http(statusCode: code, message: clean(message), requestID: requestID.map(clean))
        }
    }

    var errorDescription: String? {
        switch self {
        case .invalidConfiguration(let message), .invalidResponse(let message): return message
        case .invalidToolArguments(let name): return "The tool call for \(name) contains invalid JSON arguments; expected an object."
        case .http(let statusCode, let message, let requestID):
            let reference = requestID.map { " (request \($0))" } ?? ""
            return "Provider HTTP \(statusCode)\(reference): \(message)"
        }
    }
}
