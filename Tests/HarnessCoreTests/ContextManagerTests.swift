import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import HarnessCore

final class ContextManagerTests: XCTestCase {
    func testPolicyDefaultsAndPartialDecode() throws {
        let defaults = ContextPolicy()
        XCTAssertEqual(defaults.contextWindow, 128_000)
        XCTAssertTrue(defaults.autoCompact)
        XCTAssertEqual(defaults.thresholdPercent, 80)
        XCTAssertEqual(defaults.keepRecentMessages, 8)
        XCTAssertEqual(try JSONDecoder().decode(ContextPolicy.self, from: Data("{}".utf8)), defaults)
        let partial = try JSONDecoder().decode(ContextPolicy.self, from: Data(#"{"autoCompact":false}"#.utf8))
        XCTAssertFalse(partial.autoCompact)
        XCTAssertEqual(partial.contextWindow, 128_000)
        XCTAssertEqual(try JSONDecoder().decode(ContextPolicy.self, from: JSONEncoder().encode(defaults)), defaults)
    }

    func testPolicyEffectiveValuesClampMutatedAndDecodedSettings() throws {
        var policy = ContextPolicy(contextWindow: Int.min, thresholdPercent: Int.max, keepRecentMessages: Int.min)
        XCTAssertEqual(policy.effectiveContextWindow, 1_024)
        XCTAssertEqual(policy.effectiveThresholdPercent, 100)
        XCTAssertEqual(policy.effectiveKeepRecentMessages, 1)
        policy.contextWindow = Int.max
        policy.thresholdPercent = Int.min
        policy.keepRecentMessages = Int.max
        XCTAssertEqual(policy.effectiveContextWindow, 2_000_000)
        XCTAssertEqual(policy.effectiveThresholdPercent, 1)
        XCTAssertEqual(policy.effectiveKeepRecentMessages, 1_000)
        let restored = try JSONDecoder().decode(ContextPolicy.self, from: JSONEncoder().encode(policy))
        XCTAssertEqual(restored.effectiveContextWindow, policy.effectiveContextWindow)
        XCTAssertTrue(ContextManager.shouldCompact(estimatedTokens: Int.max, policy: restored))
    }

    func testThresholdIsInclusiveAndRespectsAutoCompaction() {
        var policy = ContextPolicy()
        XCTAssertFalse(ContextManager.shouldCompact(estimatedTokens: 102_399, policy: policy))
        XCTAssertTrue(ContextManager.shouldCompact(estimatedTokens: 102_400, policy: policy))
        XCTAssertTrue(ContextManager.shouldCompact(estimatedTokens: 128_000, policy: policy))
        XCTAssertFalse(ContextManager.shouldCompact(estimatedTokens: 0, policy: policy))
        XCTAssertFalse(ContextManager.shouldCompact(estimatedTokens: -1, policy: policy))
        policy.autoCompact = false
        XCTAssertFalse(ContextManager.shouldCompact(estimatedTokens: Int.max, policy: policy))
    }

    func testFractionalTokenThresholdRoundsUp() {
        let policy = ContextPolicy(contextWindow: 1_025, thresholdPercent: 1)
        XCTAssertFalse(ContextManager.shouldCompact(estimatedTokens: 10, policy: policy))
        XCTAssertTrue(ContextManager.shouldCompact(estimatedTokens: 11, policy: policy))
    }

    func testSplitEmptyAndShortHistory() {
        let empty = ContextManager.split([], keepRecent: 8)
        XCTAssertTrue(empty.older.isEmpty)
        XCTAssertTrue(empty.recent.isEmpty)
        let messages = [user("First"), assistant("Answer")]
        let short = ContextManager.split(messages, keepRecent: 8)
        XCTAssertTrue(short.older.isEmpty)
        XCTAssertEqual(short.recent, messages)
        XCTAssertEqual(ContextManager.split(messages, keepRecent: Int.max).recent, messages)
    }

    func testSplitStartsRecentAtUserAndKeepsAtLeastRequestedTail() {
        let messages = [user("One"), assistant("A"), user("Two"), assistant("B"), user("Three"), assistant("C")]
        let parts = ContextManager.split(messages, keepRecent: 3)
        XCTAssertEqual(parts.older, Array(messages.prefix(2)))
        XCTAssertEqual(parts.recent, Array(messages.suffix(4)))
        XCTAssertEqual(parts.older + parts.recent, messages)
        XCTAssertEqual(parts.recent.first?.role, .user)
    }

    func testSplitKeepsParallelToolCallsAndResultsTogether() {
        let messages = [
            user("One"), assistant("A"), user("Read files"),
            ChatMessage(role: .assistant, content: "", toolCalls: [call("a"), call("b")]),
            result("a"), result("b"), assistant("Read both"), user("Next"), assistant("Done")
        ]
        let insideToolGroup = ContextManager.split(messages, keepRecent: 4)
        XCTAssertEqual(insideToolGroup.older, Array(messages.prefix(2)))
        XCTAssertEqual(insideToolGroup.recent, Array(messages.dropFirst(2)))
        let afterToolGroup = ContextManager.split(messages, keepRecent: 2)
        XCTAssertEqual(afterToolGroup.older, Array(messages.prefix(7)))
        XCTAssertEqual(afterToolGroup.recent, Array(messages.suffix(2)))
    }

    func testSplitNeverCrossesOutstandingToolCallEvenAtUserBoundary() {
        let messages = [
            user("Read"), ChatMessage(role: .assistant, content: "", toolCalls: [call("a"), call("b")]),
            result("a"), user("Interrupt"), assistant("Waiting")
        ]
        let parts = ContextManager.split(messages, keepRecent: 1)
        XCTAssertTrue(parts.older.isEmpty)
        XCTAssertEqual(parts.recent, messages)
    }

    func testSplitWithoutUserBoundaryRetainsEverything() {
        let messages = [ChatMessage(role: .system, content: "Instructions"), assistant("Partial"), result("orphan")]
        let parts = ContextManager.split(messages, keepRecent: 1)
        XCTAssertTrue(parts.older.isEmpty)
        XCTAssertEqual(parts.recent, messages)
    }

    func testNonpositiveKeepRecentStillKeepsWholeLastUserTurn() {
        let messages = [user("One"), assistant("A"), user("Two"), assistant("B")]
        for keep in [0, -4, Int.min] {
            let parts = ContextManager.split(messages, keepRecent: keep)
            XCTAssertEqual(parts.older, Array(messages.prefix(2)))
            XCTAssertEqual(parts.recent, Array(messages.suffix(2)))
        }
    }

    func testCompactionUsesOneToolFreeSummaryAndKeepsSystemAndRecentIdentity() async throws {
        let system = ChatMessage(role: .system, content: "Original instructions")
        let messages = [system, user("Old task"), assistant("Old result"), user("Current task"), assistant("Current result")]
        let result = try await ContextManager.compact(messages: messages, provider: provider("summary.invalid"), apiKey: "test", client: mockClient(), keepRecent: 2)
        XCTAssertEqual(result.summary, "The old task was completed; continue the current task.")
        XCTAssertEqual(result.messages.count, 5)
        XCTAssertEqual(result.messages[0], system)
        XCTAssertEqual(result.messages[1].role, .user)
        XCTAssertTrue(result.messages[1].content.contains("[Earlier conversation summary]"))
        XCTAssertTrue(result.messages[1].content.contains(result.summary))
        XCTAssertEqual(result.messages[2].role, .assistant)
        XCTAssertEqual(Array(result.messages.suffix(2)), Array(messages.suffix(2)))
    }

    func testCompactionWithNoOlderTurnsDoesNotCallProvider() async throws {
        let messages = [ChatMessage(role: .system, content: "Instructions"), user("Current"), assistant("Answer")]
        let result = try await ContextManager.compact(messages: messages, provider: provider("must-not-call.invalid"), apiKey: "test", client: mockClient(), keepRecent: 2)
        XCTAssertEqual(result.messages, messages)
        XCTAssertTrue(result.summary.isEmpty)
        XCTAssertNil(result.usage)
    }

    func testOversizedInputThrowsRatherThanDroppingOldMessages() async throws {
        let messages = [user(String(repeating: "x", count: 240_001)), assistant("Old result"), user("Current")]
        do {
            _ = try await ContextManager.compact(messages: messages, provider: provider("must-not-call.invalid"), apiKey: "test", client: mockClient(), keepRecent: 1)
            XCTFail("Expected bounded input rejection")
        } catch ContextManager.CompactionError.inputTooLarge { }
        XCTAssertEqual(messages[0].content.count, 240_001)
        XCTAssertEqual(messages.count, 3)
    }

    func testSummaryIncludesAttachmentTextAndReferencesWithoutImageBytes() async throws {
        let image = try MessageAttachment(name: "evidence.png", mediaType: "image/png", data: Data([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a] + Array("SECRET_IMAGE_PAYLOAD".utf8)))
        let text = try MessageAttachment(name: "notes.txt", mediaType: "text/plain", data: Data("Attachment evidence text".utf8))
        var old = user("Old task")
        old.attachments = [image, text]
        let messages = [old, assistant("Old result"), user("Current task")]
        let result = try await ContextManager.compact(messages: messages, provider: provider("summary-attachments.invalid"), apiKey: "test", client: mockClient(), keepRecent: 1)
        let marker = result.messages[0].content
        XCTAssertTrue(marker.contains(image.id.uuidString))
        XCTAssertTrue(marker.contains(text.id.uuidString))
        XCTAssertTrue(marker.contains("evidence.png"))
        XCTAssertTrue(marker.contains("image/png"))
        XCTAssertTrue(marker.contains("notes.txt"))
        XCTAssertTrue(marker.contains("image content omitted from summary input"))
        XCTAssertFalse(marker.contains(image.data.base64EncodedString()))
        XCTAssertFalse(marker.contains("SECRET_IMAGE_PAYLOAD"))
        XCTAssertEqual(result.messages.last, messages.last)
    }

    func testOversizedAttachmentTextThrowsBeforeProviderCall() async throws {
        let attachment = try MessageAttachment(name: "large.txt", mediaType: "text/plain", data: Data(repeating: 120, count: 240_001))
        var old = user("Old task")
        old.attachments = [attachment]
        do {
            _ = try await ContextManager.compact(messages: [old, assistant("Old result"), user("Current")], provider: provider("must-not-call.invalid"), apiKey: "test", client: mockClient(), keepRecent: 1)
            XCTFail("Expected attachment input rejection")
        } catch ContextManager.CompactionError.inputTooLarge { }
        XCTAssertEqual(old.attachments?.first?.data.count, 240_001)
    }

    func testProviderErrorAndEmptySummaryNeverReturnReplacementHistory() async throws {
        let messages = [user("Old task"), assistant("Old result"), user("Current")]
        for host in ["summary-error.invalid", "summary-empty.invalid"] {
            do {
                _ = try await ContextManager.compact(messages: messages, provider: provider(host), apiKey: "test", client: mockClient(), keepRecent: 1)
                XCTFail("Expected summary failure")
            } catch { }
            XCTAssertEqual(messages.map(\.content), ["Old task", "Old result", "Current"])
        }
    }

    func testThresholdTokenCountAndSchemaAwareEstimate() {
        XCTAssertEqual(ContextPolicy().compactionThresholdTokens, 102_400)
        XCTAssertEqual(ContextPolicy(contextWindow: 1_025, thresholdPercent: 1).compactionThresholdTokens, 11)
        let messages = [user("Context")]
        XCTAssertEqual(ContextManager.estimateTokens(messages: messages), TokenEstimator.estimate(messages))
        let tool = ToolDefinition(name: "read", description: String(repeating: "説明", count: 500), parameters: [
            "type": .string("object"), "properties": .object(["path": .object(["type": .string("string")])])
        ])
        XCTAssertGreaterThan(ContextManager.estimateTokens(messages: messages, tools: [tool]), TokenEstimator.estimate(messages) + 1_000)
        XCTAssertGreaterThan(ContextManager.estimateTokens(messages: [], tools: [tool]), 1_000)
    }

    func testSplitTracksOpaqueResponsesCallsWithoutConvenienceMirror() {
        var raw = assistant("")
        raw.responsesOutput = [.object(["type": .string("reasoning"), "encrypted_content": .string("opaque-secret")]), rawCall("raw-a"), rawCall("raw-b")]
        let messages = [user("One"), assistant("A"), user("Read"), raw, result("raw-a"), user("Interrupt"), result("raw-b"), assistant("Both read"), user("Next")]
        let inside = ContextManager.split(messages, keepRecent: 4)
        XCTAssertEqual(inside.older, Array(messages.prefix(2)))
        XCTAssertEqual(inside.recent, Array(messages.dropFirst(2)))
        let after = ContextManager.split(messages, keepRecent: 1)
        XCTAssertEqual(after.older, Array(messages.prefix(8)))
        XCTAssertEqual(after.recent, [messages[8]])
        XCTAssertEqual(inside.recent[1].responsesOutput, raw.responsesOutput)
    }

    func testSplitRetainsMalformedOpaqueCallAndAllFollowingTurns() {
        var raw = assistant("")
        raw.responsesOutput = [.object(["type": .string("function_call"), "name": .string("read_file"), "arguments": .string("{}")])]
        let messages = [user("Old"), assistant("Done"), user("Read"), raw, user("Interrupt"), assistant("Waiting")]
        let parts = ContextManager.split(messages, keepRecent: 1)
        XCTAssertEqual(parts.older, Array(messages.prefix(2)))
        XCTAssertEqual(parts.recent, Array(messages.dropFirst(2)))
    }

    func testCompactionPreservesRecentOpaqueResponsesExactly() async throws {
        var raw = assistant("")
        raw.responsesOutput = [.object(["type": .string("reasoning"), "encrypted_content": .string("opaque-secret")]), rawCall("recent-call")]
        let messages = [user("Old task"), assistant("Old result"), user("Current task"), raw, result("recent-call"), assistant("Current result")]
        let compacted = try await ContextManager.compact(messages: messages, provider: provider("summary.invalid"), apiKey: "test", client: mockClient(), keepRecent: 2)
        XCTAssertEqual(Array(compacted.messages.suffix(4)), Array(messages.suffix(4)))
        XCTAssertEqual(compacted.messages[3].responsesOutput, raw.responsesOutput)
    }

    func testSummaryReadsPublicOpaqueCallFieldsWithoutEncryptedReasoning() async throws {
        var raw = assistant("")
        raw.responsesOutput = [
            .object(["type": .string("reasoning"), "encrypted_content": .string("NEVER_SUMMARIZE_THIS_OPAQUE_SECRET")]),
            rawCall("opaque-call"),
            .object(["type": .string("message"), "content": .array([.object(["type": .string("output_text"), "text": .string("Public assistant observation")])])])
        ]
        let messages = [user("Old task"), raw, result("opaque-call"), user("Current task")]
        let compacted = try await ContextManager.compact(messages: messages, provider: provider("summary-opaque.invalid"), apiKey: "test", client: mockClient(), keepRecent: 1)
        XCTAssertFalse(compacted.messages.contains { $0.content.contains("NEVER_SUMMARIZE_THIS_OPAQUE_SECRET") })
        XCTAssertEqual(compacted.messages.last, messages.last)
    }

    func testLargeHistoryUsesBoundedHierarchicalSummariesAndAggregatesUsage() async throws {
        let messages = largeHistory()
        let compacted = try await ContextManager.compact(messages: messages, provider: provider("summary-chunks.invalid"), apiKey: "test", client: mockClient(), keepRecent: 1)
        XCTAssertEqual(compacted.summary, "FIRST and SECOND preserved; pending work remains.")
        XCTAssertEqual(compacted.usage, TokenUsage(inputTokens: 300, outputTokens: 30, cachedInputTokens: 75, reasoningTokens: 6))
        XCTAssertEqual(compacted.messages.last, messages.last)
        XCTAssertEqual(compacted.messages.count, 3)
        XCTAssertLessThan(ContextManager.estimateTokens(messages: compacted.messages), ContextManager.estimateTokens(messages: messages))
    }

    func testLaterChunkFailureNeverReturnsPartiallyCompactedHistory() async throws {
        let messages = largeHistory()
        let original = messages
        let usage = ContextUsageRecorder()
        do {
            _ = try await ContextManager.compact(messages: messages, provider: provider("summary-chunks-failure.invalid"), apiKey: "test", client: mockClient(), keepRecent: 1, onUsage: { await usage.append($0) })
            XCTFail("Expected second chunk to fail")
        } catch { }
        XCTAssertEqual(messages, original)
        let charged = await usage.values
        XCTAssertEqual(charged, [TokenUsage(inputTokens: 100, outputTokens: 10, cachedInputTokens: 25, reasoningTokens: 2)])
    }

    func testPreflightRejectsAnOversizedToolGroupWithoutSeparatingItsResults() async throws {
        let messages = [user("Old task"), ChatMessage(role: .assistant, content: "", toolCalls: [call("a"), call("b")]),
                        ChatMessage(role: .tool, content: String(repeating: "x", count: 130_000), toolCallID: "a"),
                        ChatMessage(role: .tool, content: String(repeating: "y", count: 130_000), toolCallID: "b"), user("Current")]
        do {
            _ = try await ContextManager.compact(messages: messages, provider: provider("must-not-call.invalid"), apiKey: "test", client: mockClient(), keepRecent: 1)
            XCTFail("Expected indivisible tool-group rejection")
        } catch ContextManager.CompactionError.inputTooLarge { }
        XCTAssertEqual(messages[1].toolCalls.count, 2)
    }

    func testChunkBudgetIsPreflightedBeforeAnyProviderCall() async throws {
        var messages: [ChatMessage] = []
        for index in 0..<17 { messages += [user("Old task \(index) " + String(repeating: "x", count: 130_000)), assistant("Done")] }
        messages.append(user("Current"))
        do {
            _ = try await ContextManager.compact(messages: messages, provider: provider("must-not-call.invalid"), apiKey: "test", client: mockClient(), keepRecent: 1)
            XCTFail("Expected bounded request-budget rejection")
        } catch ContextManager.CompactionError.inputTooLarge { }
    }

    func testUsageIsReportedBeforeInvalidSummaryRejection() async throws {
        let usage = ContextUsageRecorder()
        let messages = [user("Old task"), assistant("Old result"), user("Current")]
        do {
            _ = try await ContextManager.compact(messages: messages, provider: provider("summary-invalid-usage.invalid"), apiKey: "test", client: mockClient(), keepRecent: 1, onUsage: { await usage.append($0) })
            XCTFail("Expected invalid summary rejection")
        } catch ContextManager.CompactionError.invalidSummary { }
        let charged = await usage.values
        XCTAssertEqual(charged, [TokenUsage(inputTokens: 100, outputTokens: 10)])
    }

    func testUsageIsReportedBeforeCancellationDiscardsSummary() async throws {
        let usage = ContextUsageRecorder()
        let messages = [user("Old task"), assistant("Old result"), user("Current")]
        let operation = Task {
            try await ContextManager.compact(messages: messages, provider: provider("summary-invalid-usage.invalid"), apiKey: "test", client: mockClient(), keepRecent: 1, onUsage: { value in
                await usage.append(value)
                withUnsafeCurrentTask { $0?.cancel() }
            })
        }
        do {
            _ = try await operation.value
            XCTFail("Expected cancellation after billed response")
        } catch is CancellationError { }
        let charged = await usage.values
        XCTAssertEqual(charged.count, 1)
        XCTAssertEqual(charged.first?.inputTokens, 100)
    }

    func testSmallContextBudgetsEveryHierarchicalSummaryRequest() async throws {
        var config = provider("summary-small-context.invalid")
        config.contextPolicy = ContextPolicy(contextWindow: 8_000)
        var messages: [ChatMessage] = []
        for index in 0..<20 {
            messages += [user("Old task \(index) " + String(repeating: "x", count: 2_000)), assistant("Completed \(index)")]
        }
        messages.append(user("Current task"))
        let usage = ContextUsageRecorder()
        let compacted = try await ContextManager.compact(messages: messages, provider: config, apiKey: "test", client: mockClient(), keepRecent: 1, onUsage: { await usage.append($0) })
        let requests = await usage.values
        XCTAssertGreaterThan(requests.count, 2, "Small windows must chunk this history and then reduce summaries")
        XCTAssertEqual(compacted.summary, "Old task facts preserved; continue pending work.")
        XCTAssertEqual(compacted.messages.last, messages.last)
    }

    func testSmallContextRejectsIndivisibleOversizedTurnBeforeNetwork() async throws {
        var config = provider("must-not-call.invalid")
        config.contextPolicy = ContextPolicy(contextWindow: 8_000)
        let messages = [user("Old task " + String(repeating: "x", count: 24_000)), assistant("Done"), user("Current task")]
        do {
            _ = try await ContextManager.compact(messages: messages, provider: config, apiKey: "test", client: mockClient(), keepRecent: 1)
            XCTFail("An indivisible turn must not exceed the configured summary request budget")
        } catch ContextManager.CompactionError.inputTooLarge { }
        XCTAssertEqual(messages[0].content.utf8.count, 24_009)
    }

    private func largeHistory() -> [ChatMessage] {
        [user("Old task FIRST " + String(repeating: "x", count: 170_000)),
         ChatMessage(role: .assistant, content: "", toolCalls: [call("a"), call("b")]), result("a"), result("b"), assistant("Read both"),
         user("Old task SECOND " + String(repeating: "y", count: 170_000)), assistant("Done"), user("Current task")]
    }

    private func rawCall(_ id: String) -> JSONValue {
        .object(["type": .string("function_call"), "call_id": .string(id), "name": .string("read_file"), "arguments": .string("{}")])
    }

    private func user(_ text: String) -> ChatMessage { ChatMessage(role: .user, content: text) }
    private func assistant(_ text: String) -> ChatMessage { ChatMessage(role: .assistant, content: text) }
    private func call(_ id: String) -> ToolCall { ToolCall(id: id, name: "read_file", arguments: "{}") }
    private func result(_ id: String) -> ChatMessage { ChatMessage(role: .tool, content: "File contents", toolCallID: id) }
    private func provider(_ host: String) -> ProviderConfig {
        ProviderConfig(name: "Summary", kind: .openAIChat, baseURL: "https://\(host)/v1", model: "test")
    }
    private func mockClient() -> ProviderClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ContextSummaryFixture.self]
        return ProviderClient(session: URLSession(configuration: config))
    }
}

private actor ContextUsageRecorder {
    private(set) var values: [TokenUsage] = []
    func append(_ value: TokenUsage) { values.append(value) }
}

private final class ContextSummaryFixture: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        do {
            let url = try XCTUnwrap(request.url)
            XCTAssertNotEqual(url.host, "must-not-call.invalid", "A no-op or oversized compaction must not use the network")
            var data = request.httpBody ?? Data()
            if data.isEmpty, let stream = request.httpBodyStream {
                stream.open(); defer { stream.close() }
                var buffer = [UInt8](repeating: 0, count: 4_096)
                while stream.hasBytesAvailable {
                    let count = stream.read(&buffer, maxLength: buffer.count)
                    if count <= 0 { break }
                    data.append(contentsOf: buffer.prefix(count))
                }
            }
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertNil(body["tools"], "Summarization must not expose workspace tools")
            let turns = try XCTUnwrap(body["messages"] as? [[String: Any]])
            XCTAssertEqual(turns.count, 2, "One request should contain instructions and the complete earlier transcript")
            let transcriptText = try XCTUnwrap(turns[1]["content"] as? String)
            if url.host == "summary-small-context.invalid" {
                let summaryMessages = try turns.map { turn -> ChatMessage in
                    ChatMessage(role: try XCTUnwrap(MessageRole(rawValue: try XCTUnwrap(turn["role"] as? String))), content: try XCTUnwrap(turn["content"] as? String))
                }
                XCTAssertLessThanOrEqual(ContextManager.estimateTokens(messages: summaryMessages) + 2_000, 8_000,
                                         "The full summary instruction and output reserve must fit the configured window")
            }
            XCTAssertTrue(transcriptText.contains("Old task"))
            XCTAssertFalse(transcriptText.contains("Current task"))
            let jsonStart = try XCTUnwrap(transcriptText.firstIndex(of: "["))
            let transcriptData = Data(transcriptText[jsonStart...].utf8)
            XCTAssertLessThanOrEqual(transcriptData.count, 240_000)
            let records = try XCTUnwrap(JSONSerialization.jsonObject(with: transcriptData) as? [[String: Any]])
            var pending = Set<String>()
            for record in records {
                for call in record["toolCalls"] as? [[String: Any]] ?? [] {
                    pending.insert(try XCTUnwrap(call["id"] as? String))
                }
                if let id = record["toolCallID"] as? String { XCTAssertNotNil(pending.remove(id), "A tool result must share a chunk with its call") }
            }
            XCTAssertTrue(pending.isEmpty, "Every tool group must be complete within a summary chunk")
            if url.host == "summary-opaque.invalid" {
                XCTAssertEqual(records[1]["content"] as? String, "Public assistant observation")
                let calls = try XCTUnwrap(records[1]["toolCalls"] as? [[String: Any]])
                XCTAssertEqual(calls.first?["id"] as? String, "opaque-call")
                XCTAssertEqual(calls.first?["name"] as? String, "read_file")
                XCTAssertFalse(transcriptText.contains("NEVER_SUMMARIZE_THIS_OPAQUE_SECRET"))
                XCTAssertFalse(transcriptText.contains("encrypted_content"))
            }
            if url.host == "summary-attachments.invalid" {
                let transcript = try XCTUnwrap(turns[1]["content"] as? String)
                let jsonStart = try XCTUnwrap(transcript.firstIndex(of: "["))
                let records = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(transcript[jsonStart...].utf8)) as? [[String: Any]])
                let attachments = try XCTUnwrap(records.first?["attachments"] as? [[String: Any]])
                XCTAssertEqual(attachments.count, 2)
                XCTAssertEqual(attachments[0]["name"] as? String, "evidence.png")
                XCTAssertEqual(attachments[0]["mediaType"] as? String, "image/png")
                XCTAssertNotNil(attachments[0]["id"])
                XCTAssertNil(attachments[0]["textContent"])
                XCTAssertTrue((attachments[0]["note"] as? String ?? "").contains("Image content omitted"))
                XCTAssertEqual(attachments[1]["name"] as? String, "notes.txt")
                XCTAssertEqual(attachments[1]["mediaType"] as? String, "text/plain")
                XCTAssertEqual(attachments[1]["textContent"] as? String, "Attachment evidence text")
                XCTAssertFalse(transcript.contains("SECRET_IMAGE_PAYLOAD"))
                XCTAssertFalse(transcript.contains(Data([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a] + Array("SECRET_IMAGE_PAYLOAD".utf8)).base64EncodedString()))
                for attachment in attachments {
                    XCTAssertNil(attachment["data"])
                    XCTAssertNil(attachment["dataURL"])
                }
            }
            let status: Int
            let json: String
            if url.host == "summary-small-context.invalid" {
                status = 200
                json = #"{"choices":[{"message":{"content":"Old task facts preserved; continue pending work."}}],"usage":{"prompt_tokens":100,"completion_tokens":10}}"#
            } else if url.host == "summary-invalid-usage.invalid" {
                status = 200
                json = String(decoding: try JSONSerialization.data(withJSONObject: [
                    "choices": [["message": ["content": String(repeating: "x", count: 64_001)]]],
                    "usage": ["prompt_tokens": 100, "completion_tokens": 10]
                ]), as: UTF8.self)
            } else if url.host == "summary-chunks-failure.invalid", transcriptText.contains("SECOND") {
                status = 400
                json = #"{"error":{"message":"second summary chunk rejected"}}"#
            } else if url.host == "summary-chunks.invalid" || url.host == "summary-chunks-failure.invalid" {
                let summary: String
                if transcriptText.contains("[Earlier summary fragment") {
                    XCTAssertTrue(transcriptText.contains("FIRST"))
                    XCTAssertTrue(transcriptText.contains("SECOND"))
                    summary = "FIRST and SECOND preserved; pending work remains."
                } else if transcriptText.contains("FIRST") {
                    summary = "Old task FIRST completed with tool evidence."
                } else {
                    XCTAssertTrue(transcriptText.contains("SECOND"))
                    summary = "Old task SECOND completed."
                }
                status = 200
                json = String(decoding: try JSONSerialization.data(withJSONObject: [
                    "choices": [["message": ["content": summary]]],
                    "usage": ["prompt_tokens": 100, "completion_tokens": 10, "prompt_tokens_details": ["cached_tokens": 25], "completion_tokens_details": ["reasoning_tokens": 2]]
                ]), as: UTF8.self)
            } else if url.host == "summary-error.invalid" {
                status = 400
                json = #"{"error":{"message":"summary rejected"}}"#
            } else if url.host == "summary-empty.invalid" {
                status = 200
                json = #"{"choices":[{"message":{"content":"   "}}]}"#
            } else {
                status = 200
                json = #"{"choices":[{"message":{"content":"The old task was completed; continue the current task."}}]}"#
            }
            let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"]))
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(json.utf8))
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}
