import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import HarnessCore

final class ProviderClientTests: XCTestCase {
    private let tool = ToolDefinition(name: "read_file", description: "Read a file", parameters: [
        "type": .string("object"),
        "properties": .object(["path": .object(["type": .string("string")])]),
        "required": .array([.string("path")])
    ])

    private func provider(_ kind: ProviderKind, base: String = "https://example.invalid/v1", model: String = "gpt-4.1") -> ProviderConfig {
        ProviderConfig(name: "Test", kind: kind, baseURL: base, model: model)
    }

    private func body(_ request: URLRequest) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
    }

    private func data(_ json: String) -> Data { Data(json.utf8) }

    func testChatPayloadPreservesToolCallAndResult() throws {
        let messages = [
            ChatMessage(role: .system, content: "Be helpful"),
            ChatMessage(role: .assistant, content: "", toolCalls: [ToolCall(id: "call_1", name: "read_file", arguments: "{\"path\":\"a.txt\"}")]),
            ChatMessage(role: .tool, content: "hello", toolCallID: "call_1")
        ]
        let request = try ProviderClient().completionRequest(provider: provider(.openAIChat), apiKey: "test", messages: messages, tools: [tool])
        XCTAssertEqual(request.url?.path, "/v1/chat/completions")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test")
        let payload = try body(request)
        XCTAssertEqual(payload["stream"] as? Bool, false)
        XCTAssertNil(payload["reasoning_effort"], "The default effort must not break non-reasoning models")
        let turns = try XCTUnwrap(payload["messages"] as? [[String: Any]])
        XCTAssertTrue(turns[1]["content"] is NSNull)
        let calls = try XCTUnwrap(turns[1]["tool_calls"] as? [[String: Any]])
        XCTAssertEqual(calls.first?["id"] as? String, "call_1")
        XCTAssertEqual(turns[2]["tool_call_id"] as? String, "call_1")
        XCTAssertNotNil(payload["tools"])
    }

    func testResponsesPayloadUsesCallIDAndFlatTools() throws {
        let messages = [
            ChatMessage(role: .assistant, content: "", toolCalls: [ToolCall(id: "call_2", name: "read_file", arguments: "{}")]),
            ChatMessage(role: .tool, content: "contents", toolCallID: "call_2")
        ]
        let request = try ProviderClient().completionRequest(provider: provider(.openAIResponses, model: "gpt-5"), apiKey: "test", messages: messages, tools: [tool])
        let payload = try body(request)
        let input = try XCTUnwrap(payload["input"] as? [[String: Any]])
        XCTAssertEqual(input.count, 2)
        XCTAssertEqual(input[0]["type"] as? String, "function_call")
        XCTAssertEqual(input[1]["type"] as? String, "function_call_output")
        XCTAssertEqual(input[1]["call_id"] as? String, "call_2")
        XCTAssertEqual(payload["store"] as? Bool, false)
        XCTAssertEqual((payload["reasoning"] as? [String: Any])?["effort"] as? String, "medium")
        let definitions = try XCTUnwrap(payload["tools"] as? [[String: Any]])
        XCTAssertEqual(definitions[0]["name"] as? String, "read_file")
        XCTAssertEqual(definitions[0]["strict"] as? Bool, false)
    }

    func testAnthropicMovesSystemAndGroupsParallelToolResults() throws {
        let messages = [
            ChatMessage(role: .system, content: "First"), ChatMessage(role: .system, content: "Second"),
            ChatMessage(role: .assistant, content: "", toolCalls: [
                ToolCall(id: "a", name: "read_file", arguments: "{}"), ToolCall(id: "b", name: "read_file", arguments: "{}")
            ]),
            ChatMessage(role: .tool, content: "one", toolCallID: "a"),
            ChatMessage(role: .tool, content: "two", toolCallID: "b")
        ]
        let request = try ProviderClient().completionRequest(provider: provider(.anthropic, base: "https://example.invalid"), apiKey: "test", messages: messages, tools: [tool])
        XCTAssertEqual(request.url?.path, "/v1/messages")
        XCTAssertEqual(request.value(forHTTPHeaderField: "x-api-key"), "test")
        XCTAssertEqual(request.value(forHTTPHeaderField: "anthropic-version"), "2023-06-01")
        let payload = try body(request)
        XCTAssertEqual(payload["system"] as? String, "First\n\nSecond")
        let turns = try XCTUnwrap(payload["messages"] as? [[String: Any]])
        XCTAssertEqual(turns.count, 2)
        XCTAssertEqual(turns[1]["role"] as? String, "user")
        let results = try XCTUnwrap(turns[1]["content"] as? [[String: Any]])
        XCTAssertEqual(results.count, 2)
        XCTAssertEqual(results[1]["tool_use_id"] as? String, "b")
    }

    func testOllamaPayloadUsesNativeArgumentsAndToolName() throws {
        var config = provider(.ollama, base: "http://localhost:11434/api", model: "qwen3")
        config.requiresAPIKey = false
        let messages = [
            ChatMessage(role: .assistant, content: "", toolCalls: [ToolCall(id: "a", name: "read_file", arguments: "{\"path\":\"a.txt\"}")]),
            ChatMessage(role: .tool, content: "file", toolCallID: "a")
        ]
        let request = try ProviderClient().completionRequest(provider: config, apiKey: "", messages: messages, tools: [tool])
        XCTAssertEqual(request.url?.path, "/api/chat")
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        let turns = try XCTUnwrap(try body(request)["messages"] as? [[String: Any]])
        XCTAssertEqual(turns[1]["tool_name"] as? String, "read_file")
        let calls = try XCTUnwrap(turns[0]["tool_calls"] as? [[String: Any]])
        let function = try XCTUnwrap(calls[0]["function"] as? [String: Any])
        XCTAssertEqual((function["arguments"] as? [String: Any])?["path"] as? String, "a.txt")
    }

    func testCompletionEndpointDoesNotDuplicatePath() throws {
        let request = try ProviderClient().completionRequest(provider: provider(.openAIChat, base: "https://example.invalid/proxy/v1/chat/completions/"), apiKey: "test", messages: [], tools: [])
        XCTAssertEqual(request.url?.path, "/proxy/v1/chat/completions")
    }

    func testRequestsUseSelectedUserAgentPresetsAndCustomValue() throws {
        for preset in HTTPUserAgentPreset.allCases where preset != .custom {
            var config = provider(.openAIChat)
            config.userAgent = preset.headerValue
            let request = try ProviderClient().completionRequest(provider: config, apiKey: "test", messages: [], tools: [])
            XCTAssertEqual(request.value(forHTTPHeaderField: "User-Agent"), preset.headerValue)
        }
        var custom = provider(.anthropic)
        custom.userAgent = "MyClient/2.1 (iOS)"
        let request = try ProviderClient().completionRequest(provider: custom, apiKey: "test", messages: [], tools: [])
        XCTAssertEqual(request.value(forHTTPHeaderField: "User-Agent"), "MyClient/2.1 (iOS)")
    }

    func testRequestsRejectInvalidUserAgentValues() {
        let client = ProviderClient()
        var config = provider(.openAIChat)
        config.userAgent = "bad\r\nInjected: yes"
        XCTAssertThrowsError(try client.completionRequest(provider: config, apiKey: "test", messages: [], tools: []))
        config.userAgent = String(repeating: "x", count: 257)
        XCTAssertThrowsError(try client.completionRequest(provider: config, apiKey: "test", messages: [], tools: []))
    }

    func testConfigurationValidation() {
        let client = ProviderClient()
        XCTAssertThrowsError(try client.completionRequest(provider: provider(.openAIChat, base: "file:///tmp/key"), apiKey: "test", messages: [], tools: []))
        XCTAssertThrowsError(try client.completionRequest(provider: provider(.openAIChat), apiKey: "", messages: [], tools: []))
        XCTAssertThrowsError(try client.completionRequest(provider: provider(.openAIChat), apiKey: "test", messages: [ChatMessage(role: .tool, content: "missing ID")], tools: []))
    }

    func testDecodesChatTextAndToolCall() throws {
        let response = try ProviderClient().decodeResponse(data(#"{"choices":[{"message":{"content":"Checking","tool_calls":[{"id":"c1","type":"function","function":{"name":"read_file","arguments":"{\"path\":\"a.txt\"}"}}]}}]}"#), kind: .openAIChat)
        XCTAssertEqual(response.text, "Checking")
        XCTAssertEqual(response.toolCalls, [ToolCall(id: "c1", name: "read_file", arguments: "{\"path\":\"a.txt\"}")])
    }

    func testResponsesDecodingUsesCallIDRatherThanItemID() throws {
        let response = try ProviderClient().decodeResponse(data(#"{"status":"completed","output":[{"type":"reasoning","summary":[]},{"type":"message","content":[{"type":"output_text","text":"Ready"}]},{"type":"function_call","id":"fc_item","call_id":"call_real","name":"read_file","arguments":"{}"}]}"#), kind: .openAIResponses)
        XCTAssertEqual(response.text, "Ready")
        XCTAssertEqual(response.toolCalls.first?.id, "call_real")
    }

    func testDecodesAnthropicBlocks() throws {
        let response = try ProviderClient().decodeResponse(data(#"{"content":[{"type":"thinking","thinking":"private"},{"type":"text","text":"Reading"},{"type":"tool_use","id":"toolu_1","name":"read_file","input":{"path":"a.txt"}}]}"#), kind: .anthropic)
        XCTAssertEqual(response.text, "Reading")
        XCTAssertEqual(response.toolCalls.first?.id, "toolu_1")
        let arguments = try XCTUnwrap(response.toolCalls.first?.arguments)
        XCTAssertEqual(try JSONDecoder().decode(JSONValue.self, from: data(arguments)), .object(["path": .string("a.txt")]))
    }

    func testDecodesOllamaWithoutServerToolID() throws {
        let response = try ProviderClient().decodeResponse(data(#"{"message":{"role":"assistant","content":"","tool_calls":[{"function":{"name":"read_file","arguments":{"path":"a.txt"}}}]},"done":true}"#), kind: .ollama)
        XCTAssertFalse(try XCTUnwrap(response.toolCalls.first?.id).isEmpty)
        XCTAssertEqual(response.toolCalls.first?.name, "read_file")
    }

    func testRejectsMalformedIncompleteAndEmptyResponses() {
        let client = ProviderClient()
        XCTAssertThrowsError(try client.decodeResponse(data("not JSON"), kind: .openAIChat))
        XCTAssertThrowsError(try client.decodeResponse(data(#"{"status":"incomplete","incomplete_details":{"reason":"max_output_tokens"},"output":[]}"#), kind: .openAIResponses))
        XCTAssertThrowsError(try client.decodeResponse(data(#"{"choices":[{"message":{"content":null,"tool_calls":[{"id":"a","function":{"name":"read_file","arguments":"{broken"}}]}}]}"#), kind: .openAIChat))
        XCTAssertThrowsError(try client.decodeResponse(data(#"{"message":{"content":""}}"#), kind: .ollama))
    }

    private func mockClient() -> ProviderClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ProviderFixtureProtocol.self]
        return ProviderClient(session: URLSession(configuration: configuration))
    }

    func testModelListingSendsSelectedUserAgent() async throws {
        var config = provider(.openAIResponses, base: "https://ua-models.invalid/v1")
        config.userAgent = "opencode"
        _ = try await mockClient().models(provider: config, apiKey: "test")
        XCTAssertEqual(UserAgentRecorder.shared.value(forHost: "ua-models.invalid"), "opencode")
    }

    func testHTTPErrorIncludesStatusAndRequestIDAndRedactsKey() async throws {
        do {
            _ = try await mockClient().complete(provider: provider(.openAIChat, base: "https://error.invalid/v1"), apiKey: "secret-test-key", messages: [ChatMessage(role: .user, content: "Hi")], tools: [])
            XCTFail("Expected HTTP error")
        } catch let error as ProviderClientError {
            guard case .http(let status, let message, let requestID) = error else { return XCTFail("Unexpected error: \(error)") }
            XCTAssertEqual(status, 429)
            XCTAssertEqual(requestID, "req_fixture")
            XCTAssertTrue(message.contains("rate limit"))
            XCTAssertFalse(message.contains("secret-test-key"))
        }
    }

    func testModelsListAndAnthropicPagination() async throws {
        let client = mockClient()
        let openAI = try await client.models(provider: provider(.openAIResponses, base: "https://models.invalid/v1/responses"), apiKey: "test")
        XCTAssertEqual(openAI, ["a", "z"])
        let anthropic = try await client.models(provider: provider(.anthropic, base: "https://models.invalid/v1"), apiKey: "test")
        XCTAssertEqual(anthropic, ["claude-a", "claude-b"])
        var ollama = provider(.ollama, base: "https://models.invalid", model: "qwen3")
        ollama.requiresAPIKey = false
        let local = try await client.models(provider: ollama, apiKey: "")
        XCTAssertEqual(local, ["qwen3:latest"])
    }

    func testCompleteUsesInjectedSession() async throws {
        let response = try await mockClient().complete(provider: provider(.openAIChat, base: "https://reply.invalid/v1"), apiKey: "test", messages: [ChatMessage(role: .user, content: "Hi")], tools: [])
        XCTAssertEqual(response.text, "Hello")
    }
}

private final class UserAgentRecorder: @unchecked Sendable {
    static let shared = UserAgentRecorder()
    private let lock = NSLock()
    private var values: [String: String] = [:]

    func record(host: String, value: String?) {
        lock.lock(); defer { lock.unlock() }
        values[host] = value
    }

    func value(forHost host: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        return values[host]
    }
}

/// Immutable URL-based fixtures allow independent tests to share this protocol safely.
private final class ProviderFixtureProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        UserAgentRecorder.shared.record(host: url.host ?? "", value: request.value(forHTTPHeaderField: "User-Agent"))
        let status: Int
        let json: String
        if url.host == "error.invalid" {
            status = 429
            json = #"{"error":{"message":"rate limit secret-test-key","type":"rate_limit_error"}}"#
        } else if url.host == "reply.invalid" {
            status = 200
            json = #"{"choices":[{"message":{"content":"Hello"}}]}"#
        } else if url.path == "/api/tags" {
            status = 200
            json = #"{"models":[{"name":"qwen3:latest"}]}"#
        } else if request.value(forHTTPHeaderField: "anthropic-version") != nil {
            status = 200
            if URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.contains(where: { $0.name == "after_id" && $0.value == "claude-a" }) == true {
                json = #"{"data":[{"id":"claude-b"}],"has_more":false,"last_id":"claude-b"}"#
            } else {
                json = #"{"data":[{"id":"claude-a"}],"has_more":true,"last_id":"claude-a"}"#
            }
        } else {
            status = 200
            json = #"{"data":[{"id":"z"},{"id":"a"},{"id":"z"}]}"#
        }
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json", "x-request-id": "req_fixture"]) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(json.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
