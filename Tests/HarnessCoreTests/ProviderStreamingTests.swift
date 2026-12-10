import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import HarnessCore

final class ProviderStreamingTests: XCTestCase {
    private func provider(_ kind: ProviderKind = .openAIResponses, host: String = "stream-required.invalid") -> ProviderConfig {
        ProviderConfig(name: "Gateway", kind: kind, baseURL: "https://\(host)/v1", model: "gpt-6.1-sol")
    }

    private func payload(_ request: URLRequest) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
    }

    private func client() -> ProviderClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StreamingFixtureProtocol.self]
        return ProviderClient(session: URLSession(configuration: config))
    }

    func testResponsesUsesStreamingAndTopLevelInstructionsByDefault() throws {
        let request = try ProviderClient().completionRequest(provider: provider(), apiKey: "test-key", messages: [
            ChatMessage(role: .system, content: "First"), ChatMessage(role: .system, content: "Second"),
            ChatMessage(role: .user, content: "Привет")
        ], tools: AgentRunner.tools)
        let body = try payload(request)
        XCTAssertEqual(body["stream"] as? Bool, true)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "text/event-stream")
        XCTAssertEqual(body["instructions"] as? String, "First\n\nSecond")
        XCTAssertEqual(body["include"] as? [String], ["reasoning.encrypted_content"])
        let input = try XCTUnwrap(body["input"] as? [[String: Any]])
        XCTAssertEqual(input.count, 1)
        XCTAssertEqual(input[0]["role"] as? String, "user")
        let content = try XCTUnwrap(input[0]["content"] as? [[String: Any]])
        XCTAssertEqual(content[0]["type"] as? String, "input_text")
        XCTAssertEqual(content[0]["text"] as? String, "Привет")
        XCTAssertEqual((body["reasoning"] as? [String: Any])?["effort"] as? String, "medium")
    }

    func testStreamingOverrideAndLegacyProviderDecoding() throws {
        let source = #"{"id":"7B9E7D40-DA61-4C3F-9F0F-414EA66B0D3D","name":"Gateway","kind":"openAIResponses","baseURL":"https://example.invalid/v1","model":"gpt-6.1-sol","requiresAPIKey":true,"reasoningEffort":"medium"}"#
        var config = try JSONDecoder().decode(ProviderConfig.self, from: Data(source.utf8))
        XCTAssertTrue(config.usesStreaming)
        config.streamResponses = false
        config.reasoningEffort = ""
        let request = try ProviderClient().completionRequest(provider: config, apiKey: "test-key", messages: [], tools: [])
        XCTAssertEqual(try payload(request)["stream"] as? Bool, false)
        XCTAssertNil(try payload(request)["reasoning"])
        XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/json")
        XCTAssertEqual(try JSONDecoder().decode(ProviderConfig.self, from: JSONEncoder().encode(config)), config)
        config.kind = .openAIChat
        config.streamResponses = nil
        XCTAssertFalse(config.usesStreaming)
        config.streamResponses = true
        XCTAssertTrue(config.usesStreaming)
        config.kind = .anthropic
        XCTAssertFalse(config.usesStreaming)
        config.kind = .ollama
        XCTAssertFalse(config.usesStreaming)
    }

    func testStreamingOnlyGatewayAcceptsFirstRequest() async throws {
        let response = try await client().complete(provider: provider(), apiKey: "test-key", messages: [ChatMessage(role: .user, content: "Hi")], tools: AgentRunner.tools)
        XCTAssertEqual(response.text, "Привет 🌍")
        XCTAssertNotNil(response.responsesOutput)
    }

    func testJSONReplyStillWorksWhenGatewayIgnoresStreaming() async throws {
        let response = try await client().complete(provider: provider(host: "json-fallback.invalid"), apiKey: "test-key", messages: [], tools: [])
        XCTAssertEqual(response.text, "Привет 🌍")
    }

    func testResponsesPreservesOpaqueReasoningWithToolCallAndSavedHistory() throws {
        let source = #"{"status":"completed","output":[{"type":"reasoning","id":"rs_1","summary":[],"encrypted_content":"opaque"},{"type":"function_call","id":"fc_1","call_id":"call_1","name":"read_file","arguments":"{}"}]}"#
        let client = ProviderClient()
        let response = try client.decodeCompletion(Data("event: response.completed\r\ndata: {\"response\":\(source)}\r\n\r\n".utf8), kind: .openAIResponses)
        var assistant = ChatMessage(role: .assistant, content: response.text, toolCalls: response.toolCalls)
        assistant.responsesOutput = response.responsesOutput
        let restored = try JSONDecoder().decode(ChatMessage.self, from: JSONEncoder().encode(assistant))
        let request = try client.completionRequest(provider: provider(), apiKey: "test-key", messages: [restored, ChatMessage(role: .tool, content: "file", toolCallID: "call_1")], tools: [])
        let input = try XCTUnwrap(try payload(request)["input"] as? [[String: Any]])
        XCTAssertEqual(input.count, 3, "Do not duplicate synthesized function calls when replaying raw output")
        XCTAssertEqual(input[0]["encrypted_content"] as? String, "opaque")
        XCTAssertEqual(input[1]["call_id"] as? String, "call_1")
        XCTAssertEqual(input[2]["type"] as? String, "function_call_output")
        let chatRequest = try client.completionRequest(provider: provider(.openAIChat), apiKey: "test-key", messages: [restored], tools: [])
        XCTAssertFalse(String(decoding: try XCTUnwrap(chatRequest.httpBody), as: UTF8.self).contains("opaque"), "Opaque Responses data must stay out of other protocols")
    }

    func testChatStreamCombinesTextAndParallelToolArgumentFragments() throws {
        let stream = #"""
        : heartbeat

        data: {"choices":[{"index":0,"delta":{"content":"Checking 🌍","tool_calls":[{"index":1,"id":"b","function":{"name":"list_files","arguments":"{"}},{"index":0,"id":"a","function":{"name":"read_file","arguments":"{\"path\":"}}]},"finish_reason":null}]}

        data: {"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"function":{"arguments":"\"a.txt\"}"}},{"index":1,"function":{"arguments":"}"}}]},"finish_reason":"tool_calls"}]}

        data: {"choices":[],"usage":{"total_tokens":10}}

        data: [DONE]

        """#
        let response = try ProviderClient().decodeCompletion(Data(stream.utf8), kind: .openAIChat)
        XCTAssertEqual(response.text, "Checking 🌍")
        XCTAssertEqual(response.toolCalls, [ToolCall(id: "a", name: "read_file", arguments: #"{"path":"a.txt"}"#), ToolCall(id: "b", name: "list_files", arguments: "{}")])
    }

    func testChatStreamingRequestsUsageAndJSONRequestsDoNot() throws {
        var config = provider(.openAIChat)
        config.streamResponses = true
        let streaming = try payload(ProviderClient().completionRequest(provider: config, apiKey: "test", messages: [], tools: []))
        XCTAssertEqual((streaming["stream_options"] as? [String: Any])?["include_usage"] as? Bool, true)
        config.streamResponses = false
        let json = try payload(ProviderClient().completionRequest(provider: config, apiKey: "test", messages: [], tools: []))
        XCTAssertNil(json["stream_options"])
    }

    func testChatStreamPreservesCumulativeUsageAndSparseDetails() throws {
        let stream = #"""
        data: {"choices":[{"index":0,"delta":{"content":"Hi"},"finish_reason":null}],"usage":{"prompt_tokens":100,"completion_tokens":5,"prompt_tokens_details":{"cached_tokens":70},"completion_tokens_details":{"reasoning_tokens":3}}}

        data: {"choices":[{"index":0,"delta":{},"finish_reason":"stop"}],"usage":{"completion_tokens":20,"completion_tokens_details":{"reasoning_tokens":15}}}

        data: {"choices":[],"usage":{"total_tokens":120,"prompt_tokens_details":null}}

        data: [DONE]

        """#
        let response = try ProviderClient().decodeCompletion(Data(stream.utf8), kind: .openAIChat)
        XCTAssertEqual(response.text, "Hi")
        XCTAssertEqual(response.usage, TokenUsage(inputTokens: 100, outputTokens: 20, cachedInputTokens: 70, reasoningTokens: 15))
        XCTAssertEqual(response.usage?.totalTokens, 120, "Usage frames are cumulative snapshots, never increments")
    }

    func testResponsesCompletedEventPreservesUsageAndOpaqueUnknownOutput() throws {
        let output = #"[{"type":"reasoning","id":"r1","encrypted_content":"secret-opaque","summary":[]},{"type":"future_output","opaque":{"nested":[1,true,null]}},{"type":"message","content":[{"type":"output_text","text":"Hi","annotations":[]}]}]"#
        let source = "event: response.completed\ndata: {\"response\":{\"status\":\"completed\",\"output\":\(output),\"usage\":{\"input_tokens\":100,\"output_tokens\":20,\"input_tokens_details\":{\"cached_tokens\":70},\"output_tokens_details\":{\"reasoning_tokens\":15}}}}\n\n"
        let response = try ProviderClient().decodeCompletion(Data(source.utf8), kind: .openAIResponses)
        XCTAssertEqual(response.usage, TokenUsage(inputTokens: 100, outputTokens: 20, cachedInputTokens: 70, reasoningTokens: 15))
        XCTAssertEqual(response.responsesOutput, try JSONDecoder().decode([JSONValue].self, from: Data(output.utf8)))
        var assistant = ChatMessage(role: .assistant, content: response.text)
        assistant.responsesOutput = response.responsesOutput
        let request = try ProviderClient().completionRequest(provider: provider(), apiKey: "test", messages: [assistant], tools: [])
        let input = try XCTUnwrap(try payload(request)["input"] as? [[String: Any]])
        let replay = try JSONDecoder().decode([JSONValue].self, from: JSONSerialization.data(withJSONObject: input))
        XCTAssertEqual(replay, response.responsesOutput, "Unknown output and encrypted reasoning must survive exact structural replay")
    }

    func testInterruptedStreamDoesNotReturnUsageOrPartialTools() {
        let source = #"""
        data: {"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"call","function":{"name":"read_file","arguments":"{}"}}]},"finish_reason":"tool_calls"}],"usage":{"prompt_tokens":100,"completion_tokens":20}}

        """#
        XCTAssertThrowsError(try ProviderClient().decodeCompletion(Data(source.utf8), kind: .openAIChat))
    }

    func testMultilineEventsAndRefusals() throws {
        let stream = "data: {\"choices\":\n" + "data: [{\"index\":0,\"delta\":{\"refusal\":\"Cannot help\"},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n"
        XCTAssertEqual(try ProviderClient().decodeCompletion(Data(stream.utf8), kind: .openAIChat).text, "Cannot help")
    }

    func testRejectsInterruptedMalformedAndFailedStreams() {
        let sources: [(ProviderKind, String)] = [
            (.openAIChat, #"data: {"choices":[{"delta":{"content":"partial"}}]}"#),
            (.openAIChat, "data: [DONE]\n\n"),
            (.openAIChat, "data: {broken}\n\n"),
            (.openAIChat, "data: {\"choices\":[{\"delta\":{\"content\":\"partial\"},\"finish_reason\":\"length\"}]}\n\ndata: [DONE]\n\n"),
            (.openAIResponses, #"data: {"type":"response.output_text.delta","delta":"partial"}"#),
            (.openAIResponses, #"data: {"type":"response.failed","response":{"error":{"message":"failed upstream"}}}"#),
            (.openAIResponses, #"data: {"type":"response.incomplete","response":{"incomplete_details":{"reason":"max_output_tokens"}}}"#),
            (.openAIResponses, #"data: {"type":"error","message":"stream rejected"}"#)
        ]
        for (kind, source) in sources {
            XCTAssertThrowsError(try ProviderClient().decodeCompletion(Data(source.utf8), kind: kind), source)
        }
    }

    func testInBandStreamErrorRedactsKey() async throws {
        do {
            _ = try await client().complete(provider: provider(host: "stream-error.invalid"), apiKey: "test-secret", messages: [], tools: [])
            XCTFail("Expected stream error")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("upstream failed"))
            XCTAssertFalse(error.localizedDescription.contains("test-secret"))
        }
    }

    func testHTTP400ExplainsRequestAndPreservesGatewayDetailsWithoutKey() async throws {
        do {
            _ = try await client().complete(provider: provider(host: "gateway-error.invalid"), apiKey: "test-secret", messages: [], tools: [])
            XCTFail("Expected HTTP error")
        } catch {
            let text = error.localizedDescription
            for expected in ["HTTP 400", "Upstream request failed", "stream_required", "param: stream", "Responses API", "gpt-6.1-sol", "stream=true", "Streaming response"] {
                XCTAssertTrue(text.contains(expected), text)
            }
            XCTAssertFalse(text.contains("test-secret"), "Redact both response details and request ID")
        }
    }
}

private final class StreamingFixtureProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        do {
            let url = try XCTUnwrap(request.url)
            let json = #"{"status":"completed","output":[{"type":"message","id":"msg_1","role":"assistant","status":"completed","content":[{"type":"output_text","text":"Привет 🌍","annotations":[]}]}]}"#
            var status = 200
            var contentType = "text/event-stream"
            var source = "event: response.completed\ndata: {\"type\":\"response.completed\",\"response\":\(json)}\n\n"
            if url.host == "stream-required.invalid" {
                var bytes = request.httpBody ?? Data()
                if bytes.isEmpty, let stream = request.httpBodyStream {
                    stream.open(); defer { stream.close() }
                    var buffer = [UInt8](repeating: 0, count: 4096)
                    while stream.hasBytesAvailable {
                        let count = stream.read(&buffer, maxLength: buffer.count)
                        if count <= 0 { break }
                        bytes.append(contentsOf: buffer.prefix(count))
                    }
                }
                let body = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
                if body["stream"] as? Bool != true || body["instructions"] as? String == nil {
                    status = 400
                    source = #"{"error":{"message":"Upstream request failed: stream=true and instructions required"}}"#
                }
            } else if url.host == "json-fallback.invalid" {
                contentType = "application/json"
                source = json
            } else if url.host == "stream-error.invalid" {
                source = "event: error\ndata: {\"type\":\"error\",\"message\":\"upstream failed test-secret\"}\n\n"
            } else if url.host == "gateway-error.invalid" {
                status = 400
                contentType = "application/json"
                source = #"{"error":{"message":"Upstream request failed","code":"stream_required","param":"stream","details":{"message":"rejected test-secret"}}}"#
            }
            let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": contentType, "x-request-id": "req-test-secret"]))
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            // Deliberately split inside UTF-8 and SSE frames, as a real connection may do.
            let bytes = Data(source.utf8)
            for offset in stride(from: 0, to: bytes.count, by: 7) {
                client?.urlProtocol(self, didLoad: bytes.subdata(in: offset..<min(offset + 7, bytes.count)))
            }
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}
