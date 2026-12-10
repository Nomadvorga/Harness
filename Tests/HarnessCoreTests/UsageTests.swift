import Foundation
import XCTest
@testable import HarnessCore

final class UsageTests: XCTestCase {
    private func root(_ json: String) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
    }

    func testChatUsageIncludesCacheAndReasoningSubsetsWithoutDoubleCounting() throws {
        let source = try root(#"{"usage":{"prompt_tokens":1200,"completion_tokens":350,"total_tokens":1550,"prompt_tokens_details":{"cached_tokens":800},"completion_tokens_details":{"reasoning_tokens":250}}}"#)
        let usage = try XCTUnwrap(TokenUsage.decode(source, kind: .openAIChat))
        XCTAssertEqual(usage, TokenUsage(inputTokens: 1200, outputTokens: 350, cachedInputTokens: 800, reasoningTokens: 250))
        XCTAssertEqual(usage.totalTokens, 1550)
    }

    func testDeepSeekCacheFieldsUsePromptTotalAndDoNotAddHitsTwice() throws {
        let complete = try root(#"{"usage":{"prompt_tokens":1000,"completion_tokens":20,"prompt_cache_hit_tokens":800,"prompt_cache_miss_tokens":200}}"#)
        let expected = TokenUsage(inputTokens: 1000, outputTokens: 20, cachedInputTokens: 800)
        XCTAssertEqual(TokenUsage.decode(complete, kind: .openAIChat), expected)
        let splitOnly = try root(#"{"usage":{"completion_tokens":20,"prompt_cache_hit_tokens":800,"prompt_cache_miss_tokens":200}}"#)
        XCTAssertEqual(TokenUsage.decode(splitOnly, kind: .openAIChat), expected)
        let standardDetails = try root(#"{"usage":{"prompt_tokens":1000,"prompt_cache_hit_tokens":800,"prompt_tokens_details":{"cached_tokens":600}}}"#)
        XCTAssertEqual(TokenUsage.decode(standardDetails, kind: .openAIChat)?.cachedInputTokens, 600)
    }

    func testResponsesUsageUsesResponsesFieldNames() throws {
        let source = try root(#"{"usage":{"input_tokens":900,"output_tokens":140,"input_tokens_details":{"cached_tokens":700},"output_tokens_details":{"reasoning_tokens":100}}}"#)
        XCTAssertEqual(TokenUsage.decode(source, kind: .openAIResponses), TokenUsage(inputTokens: 900, outputTokens: 140, cachedInputTokens: 700, reasoningTokens: 100))
        XCTAssertNil(TokenUsage.decode(source, kind: .openAIChat))
    }

    func testAnthropicNormalizesCacheCreationAndCacheReadIntoTotalInput() throws {
        let source = try root(#"{"usage":{"input_tokens":100,"cache_creation_input_tokens":300,"cache_read_input_tokens":600,"output_tokens":200}}"#)
        let usage = try XCTUnwrap(TokenUsage.decode(source, kind: .anthropic))
        XCTAssertEqual(usage, TokenUsage(inputTokens: 1000, outputTokens: 200, cachedInputTokens: 600))
        XCTAssertEqual(usage.totalTokens, 1200)
        XCTAssertEqual(ModelPricing(inputPerMillion: 3, outputPerMillion: 15, cachedInputPerMillion: 0.3).cost(for: usage), 0.00438, accuracy: 0.00000001)
    }

    func testAnthropicStreamStartAndDeltaUsageCanBeAdded() throws {
        let start = try root(#"{"type":"message_start","message":{"usage":{"input_tokens":20,"cache_read_input_tokens":80,"output_tokens":0}}}"#)
        let delta = try root(#"{"type":"message_delta","usage":{"output_tokens":30}}"#)
        let first = try XCTUnwrap(TokenUsage.decode(start, kind: .anthropic))
        let last = try XCTUnwrap(TokenUsage.decode(delta, kind: .anthropic))
        XCTAssertEqual(first.adding(last), TokenUsage(inputTokens: 100, outputTokens: 30, cachedInputTokens: 80))
    }

    func testOllamaUsesNativeEvaluationCounts() throws {
        let source = try root(#"{"done":true,"prompt_eval_count":88,"eval_count":42,"total_duration":12345}"#)
        XCTAssertEqual(TokenUsage.decode(source, kind: .ollama), TokenUsage(inputTokens: 88, outputTokens: 42))
    }

    func testMissingUsageDiffersFromReportedZero() throws {
        for kind in ProviderKind.allCases {
            XCTAssertNil(TokenUsage.decode([:], kind: kind))
            XCTAssertNil(TokenUsage.decode(["usage": [:]], kind: kind))
        }
        XCTAssertEqual(TokenUsage.decode(try root(#"{"usage":{"prompt_tokens":0,"completion_tokens":0}}"#), kind: .openAIChat), TokenUsage())
        XCTAssertEqual(TokenUsage.decode(["eval_count": 0], kind: .ollama), TokenUsage())
        XCTAssertNil(TokenUsage.decode(["usage": ["prompt_tokens_details": ["cached_tokens": 10]]], kind: .openAIChat))
        XCTAssertNil(TokenUsage.decode(["usage": ["output_tokens_details": ["reasoning_tokens": 10]]], kind: .openAIResponses))
    }

    func testInvalidCountsAreIgnoredAndSubsetCountsAreBounded() throws {
        let invalidCounts: [Any] = [true, false, -1, 1.5, "12", NSNull(), Double.infinity, Double.nan, Double.greatestFiniteMagnitude]
        for invalid in invalidCounts {
            XCTAssertNil(TokenUsage.decode(["usage": ["prompt_tokens": invalid]], kind: .openAIChat))
        }
        let usage = TokenUsage.decode(["usage": ["input_tokens": 20, "output_tokens": 5,
            "input_tokens_details": ["cached_tokens": 100], "output_tokens_details": ["reasoning_tokens": 10]]], kind: .openAIResponses)
        XCTAssertEqual(usage, TokenUsage(inputTokens: 20, outputTokens: 5, cachedInputTokens: 20, reasoningTokens: 5))
        XCTAssertEqual(TokenUsage.decode(["usage": ["prompt_tokens": 12.0]], kind: .openAIChat), TokenUsage(inputTokens: 12))
        XCTAssertEqual(TokenUsage.decode(["usage": ["prompt_tokens": Int.max]], kind: .openAIChat)?.inputTokens, Int.max)
        XCTAssertEqual(TokenUsage.decode(["usage": ["prompt_tokens": 9_007_199_254_740_993]], kind: .openAIChat)?.inputTokens, 9_007_199_254_740_993)
    }

    func testUsageDefaultsRoundTripAdditionAndOverflow() throws {
        XCTAssertEqual(TokenUsage(), TokenUsage(inputTokens: 0, outputTokens: 0, cachedInputTokens: 0, reasoningTokens: 0))
        let first = TokenUsage(inputTokens: 100, outputTokens: 40, cachedInputTokens: 80, reasoningTokens: 20)
        let second = TokenUsage(inputTokens: 200, outputTokens: 60, cachedInputTokens: 50, reasoningTokens: 30)
        XCTAssertEqual(first.adding(second), TokenUsage(inputTokens: 300, outputTokens: 100, cachedInputTokens: 130, reasoningTokens: 50))
        XCTAssertEqual(try JSONDecoder().decode(TokenUsage.self, from: JSONEncoder().encode(first)), first)
        XCTAssertEqual(try JSONDecoder().decode(TokenUsage.self, from: Data("{}".utf8)), TokenUsage())
        XCTAssertEqual(TokenUsage(inputTokens: Int.max, outputTokens: 1).totalTokens, Int.max)
        XCTAssertEqual(TokenUsage(inputTokens: Int.max).adding(first).inputTokens, Int.max)
        XCTAssertEqual(TokenUsage(inputTokens: -5, outputTokens: -2), TokenUsage())
        XCTAssertEqual(Set([first, first, second]).count, 2)
    }

    func testLegacyUsageAndPricingDecodeWithMissingAndNullFields() throws {
        let legacy = Data(#"{"inputTokens":120,"outputTokens":30}"#.utf8)
        XCTAssertEqual(try JSONDecoder().decode(TokenUsage.self, from: legacy), TokenUsage(inputTokens: 120, outputTokens: 30))
        let nullFields = Data(#"{"inputTokens":null,"cachedInputTokens":null,"reasoningTokens":null}"#.utf8)
        XCTAssertEqual(try JSONDecoder().decode(TokenUsage.self, from: nullFields), TokenUsage())
        let invalidCounts = Data(#"{"inputTokens":20,"outputTokens":-3,"cachedInputTokens":100,"reasoningTokens":8}"#.utf8)
        XCTAssertEqual(try JSONDecoder().decode(TokenUsage.self, from: invalidCounts), TokenUsage(inputTokens: 20, cachedInputTokens: 20))
        let oldPricing = Data(#"{"inputPerMillion":2,"outputPerMillion":10}"#.utf8)
        XCTAssertEqual(try JSONDecoder().decode(ModelPricing.self, from: oldPricing), ModelPricing(inputPerMillion: 2, outputPerMillion: 10))
        let negativePricing = Data(#"{"inputPerMillion":-2,"outputPerMillion":null}"#.utf8)
        XCTAssertEqual(try JSONDecoder().decode(ModelPricing.self, from: negativePricing), ModelPricing())
    }

    func testEachRequestsInvalidSubsetsAreBoundedBeforeAggregation() {
        XCTAssertEqual(TokenUsage(inputTokens: 20, outputTokens: 5, cachedInputTokens: 100, reasoningTokens: 50),
                       TokenUsage(inputTokens: 20, outputTokens: 5, cachedInputTokens: 20, reasoningTokens: 5))
        var invalid = TokenUsage(inputTokens: 20, outputTokens: 5)
        invalid.cachedInputTokens = 100
        invalid.reasoningTokens = 50
        let uncached = TokenUsage(inputTokens: 100, outputTokens: 50)
        XCTAssertEqual(invalid.adding(uncached), TokenUsage(inputTokens: 120, outputTokens: 55, cachedInputTokens: 20, reasoningTokens: 5))
        invalid.inputTokens = -20
        invalid.outputTokens = -5
        XCTAssertEqual(invalid.adding(uncached), uncached)
    }

    func testConfiguredPricingChargesCacheInsteadOfRegularInputAndReasoningOnlyOnce() throws {
        let pricing = ModelPricing(inputPerMillion: 2, outputPerMillion: 10, cachedInputPerMillion: 0.5)
        let usage = TokenUsage(inputTokens: 1_000_000, outputTokens: 100_000, cachedInputTokens: 250_000, reasoningTokens: 90_000)
        XCTAssertEqual(pricing.cost(for: usage), 2.625, accuracy: 0.00000001)
        XCTAssertEqual(ModelPricing().cost(for: usage), 0)
        XCTAssertEqual(try JSONDecoder().decode(ModelPricing.self, from: JSONEncoder().encode(pricing)), pricing)
        XCTAssertEqual(try JSONDecoder().decode(ModelPricing.self, from: Data("{}".utf8)), ModelPricing())
        XCTAssertEqual(ModelPricing(inputPerMillion: 2).cost(for: TokenUsage(inputTokens: 1_000_000)), 2)
    }

    func testPricingClampsInvalidConfiguredRatesAndOutOfRangeCacheCounts() {
        let pricing = ModelPricing(inputPerMillion: 2, outputPerMillion: 10, cachedInputPerMillion: 0.5)
        XCTAssertEqual(pricing.cost(for: TokenUsage(inputTokens: 100, cachedInputTokens: 500)), 0.00005, accuracy: 0.00000001)
        XCTAssertEqual(ModelPricing(inputPerMillion: -1, outputPerMillion: .infinity, cachedInputPerMillion: .nan), ModelPricing())
        var mutated = pricing
        mutated.inputPerMillion = -.infinity
        mutated.outputPerMillion = -2
        mutated.cachedInputPerMillion = .nan
        XCTAssertEqual(mutated.cost(for: TokenUsage(inputTokens: 100, outputTokens: 100)), 0)
    }

    func testExtremeFinitePricingCannotPreventPersistence() throws {
        let pricing = ModelPricing(inputPerMillion: .greatestFiniteMagnitude, outputPerMillion: .greatestFiniteMagnitude)
        let cost = pricing.cost(for: TokenUsage(inputTokens: Int.max, outputTokens: Int.max))
        XCTAssertTrue(cost.isFinite)
        XCTAssertEqual(cost, Double.greatestFiniteMagnitude)
        XCTAssertNoThrow(try JSONEncoder().encode(["estimatedCost": cost]))
        XCTAssertEqual(pricing.cost(for: TokenUsage()), 0)
    }

    func testEstimatorUsesUTF8IncludesFramingAndGrowsWithTextAndTools() {
        XCTAssertEqual(TokenEstimator.estimate([]), 0)
        let ascii = [ChatMessage(role: .user, content: String(repeating: "a", count: 300))]
        let unicode = [ChatMessage(role: .user, content: String(repeating: "🌍", count: 300))]
        let asciiEstimate = TokenEstimator.estimate(ascii)
        XCTAssertGreaterThan(asciiEstimate, 100, "Message framing must be included")
        XCTAssertGreaterThan(TokenEstimator.estimate(unicode), asciiEstimate * 3, "Use bytes, not character count")
        let calls = [ChatMessage(role: .assistant, content: "", toolCalls: [ToolCall(id: "call_1", name: "write_file", arguments: "{\"content\":\"" + String(repeating: "x", count: 3000) + "\"}")])]
        XCTAssertGreaterThan(TokenEstimator.estimate(calls), 1000)
        let withToolResult = calls + [ChatMessage(role: .tool, content: String(repeating: "y", count: 3000), toolCallID: "call_1")]
        XCTAssertGreaterThan(TokenEstimator.estimate(withToolResult), TokenEstimator.estimate(calls) + 1000)
    }

    func testEstimatorIncludesOpaqueResponsesDataWithoutDoubleCountingVisibleContent() {
        let text = String(repeating: "a", count: 3000)
        var message = ChatMessage(role: .assistant, content: text)
        let basic = TokenEstimator.estimate([message])
        message.responsesOutput = [.object(["type": .string("message"), "content": .string(text)])]
        let raw = TokenEstimator.estimate([message])
        XCTAssertGreaterThanOrEqual(raw, basic)
        XCTAssertLessThan(raw, basic * 2)
        message.responsesOutput?.append(.object(["type": .string("reasoning"), "encrypted_content": .string(String(repeating: "x", count: 6000))]))
        XCTAssertGreaterThan(TokenEstimator.estimate([message]), raw + 1900)
    }

    func testEstimatorCountsUTF8AttachmentBytesAndImageAllowanceWithoutBase64Length() throws {
        var message = ChatMessage(role: .user, content: "Review these")
        let basic = TokenEstimator.estimate([message])
        let ascii = try MessageAttachment(name: "note.txt", mediaType: "text/plain", data: Data(String(repeating: "a", count: 900).utf8))
        message.attachments = [ascii]
        let textEstimate = TokenEstimator.estimate([message])
        XCTAssertGreaterThan(textEstimate - basic, 300, "Include text file bytes and file framing")
        let unicode = try MessageAttachment(name: "note.txt", mediaType: "text/plain", data: Data(String(repeating: "🌍", count: 900).utf8))
        message.attachments = [unicode]
        XCTAssertGreaterThan(TokenEstimator.estimate([message]), textEstimate + 800, "Attached text must use UTF-8 bytes rather than character count")

        let smallImage = try MessageAttachment(name: "photo.jpg", mediaType: "image/jpeg", data: Data([0xff, 0xd8, 0xff]))
        let largerImage = try MessageAttachment(name: "photo.jpg", mediaType: "image/jpeg", data: Data([0xff, 0xd8, 0xff]) + Data(repeating: 0, count: 48_000))
        message.attachments = [smallImage]
        let imageEstimate = TokenEstimator.estimate([message])
        XCTAssertGreaterThanOrEqual(imageEstimate - basic, 4096)
        message.attachments = [largerImage]
        XCTAssertEqual(TokenEstimator.estimate([message]), imageEstimate, "Do not count base64 payload length as text tokens")
        message.attachments = [ascii, smallImage]
        XCTAssertGreaterThan(TokenEstimator.estimate([message]), textEstimate + 4000, "Image and text estimates must both contribute")
    }

    func testFormattingKeepsCountsReadableAndSmallConfiguredCostsVisible() {
        XCTAssertEqual(UsageFormatting.tokens(1_234_567), "1,234,567")
        XCTAssertEqual(UsageFormatting.tokens(-1), "0")
        XCTAssertEqual(UsageFormatting.currency(0), "$0.00")
        XCTAssertEqual(UsageFormatting.currency(1.25), "$1.25")
        XCTAssertEqual(UsageFormatting.currency(0.000123), "$0.000123")
        XCTAssertEqual(UsageFormatting.currency(0.0000001), "<$0.000001")
        XCTAssertEqual(UsageFormatting.currency(.leastNonzeroMagnitude), "<$0.000001")
        XCTAssertEqual(UsageFormatting.currency(-1), "$0.00")
        XCTAssertEqual(UsageFormatting.currency(.infinity), "$0.00")
        XCTAssertEqual(UsageFormatting.currency(.nan), "$0.00")
        XCTAssertTrue(UsageFormatting.currency(2, currencyCode: "EUR").contains("2.00"))
    }
}
