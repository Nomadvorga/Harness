import Foundation
import CoreFoundation

/// Provider-reported counts. Cached input is a subset of input; reasoning is a subset of output.
public struct TokenUsage: Codable, Hashable, Sendable {
    public var inputTokens: Int
    public var outputTokens: Int
    public var cachedInputTokens: Int
    public var reasoningTokens: Int

    public init(inputTokens: Int = 0, outputTokens: Int = 0, cachedInputTokens: Int = 0, reasoningTokens: Int = 0) {
        self.inputTokens = max(0, inputTokens)
        self.outputTokens = max(0, outputTokens)
        self.cachedInputTokens = min(self.inputTokens, max(0, cachedInputTokens))
        self.reasoningTokens = min(self.outputTokens, max(0, reasoningTokens))
    }

    public var totalTokens: Int { usageSum(inputTokens, outputTokens) }

    public func adding(_ other: TokenUsage) -> TokenUsage {
        // Public stored properties can be edited after initialization. Bound each request's
        // subsets before aggregation so bad data cannot spill into another request's totals.
        TokenUsage(inputTokens: usageSum(inputTokens, other.inputTokens),
                   outputTokens: usageSum(outputTokens, other.outputTokens),
                   cachedInputTokens: usageSum(min(max(0, inputTokens), cachedInputTokens), min(max(0, other.inputTokens), other.cachedInputTokens)),
                   reasoningTokens: usageSum(min(max(0, outputTokens), reasoningTokens), min(max(0, other.outputTokens), other.reasoningTokens)))
    }

    /// Returns nil when no recognized numeric counts were reported; an explicit zero is actual usage.
    /// Anthropic reports uncached, cache-created and cache-read input separately; normalize their sum.
    public static func decode(_ root: [String: Any], kind: ProviderKind) -> TokenUsage? {
        let usage: [String: Any]
        if kind == .ollama {
            usage = root
        } else if let value = root["usage"] as? [String: Any] {
            usage = value
        } else if kind == .anthropic, let message = root["message"] as? [String: Any],
                  let value = message["usage"] as? [String: Any] {
            usage = value
        } else {
            return nil
        }

        let input: Int?
        let output: Int?
        var cached: Int? = nil
        var reasoning: Int? = nil
        switch kind {
        case .openAIChat:
            // DeepSeek-compatible endpoints expose cache hits/misses at the usage root.
            let cacheHits = count(usage["prompt_cache_hit_tokens"])
            cached = count((usage["prompt_tokens_details"] as? [String: Any])?["cached_tokens"]) ?? cacheHits
            let cacheMisses = count(usage["prompt_cache_miss_tokens"])
            input = count(usage["prompt_tokens"])
                ?? (cacheHits == nil && cacheMisses == nil ? nil : usageSum(cacheHits ?? 0, cacheMisses ?? 0))
            output = count(usage["completion_tokens"])
            reasoning = count((usage["completion_tokens_details"] as? [String: Any])?["reasoning_tokens"])
        case .openAIResponses:
            input = count(usage["input_tokens"])
            output = count(usage["output_tokens"])
            cached = count((usage["input_tokens_details"] as? [String: Any])?["cached_tokens"])
            reasoning = count((usage["output_tokens_details"] as? [String: Any])?["reasoning_tokens"])
        case .anthropic:
            let uncached = count(usage["input_tokens"])
            let created = count(usage["cache_creation_input_tokens"])
            cached = count(usage["cache_read_input_tokens"])
            input = uncached == nil && created == nil && cached == nil ? nil : usageSum(usageSum(uncached ?? 0, created ?? 0), cached ?? 0)
            output = count(usage["output_tokens"])
        case .ollama:
            input = count(usage["prompt_eval_count"])
            output = count(usage["eval_count"])
        }
        guard input != nil || output != nil else { return nil }
        return TokenUsage(inputTokens: input ?? 0, outputTokens: output ?? 0,
                          cachedInputTokens: min(cached ?? 0, input ?? 0),
                          reasoningTokens: min(reasoning ?? 0, output ?? 0))
    }

    private static func count(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        // Preserve integral NSNumber values above Double's exact-integer range.
        if let integer = Int(number.stringValue) { return integer >= 0 ? integer : nil }
        let double = number.doubleValue
        guard double.isFinite, double >= 0 else { return nil }
        return Int(exactly: double)
    }

    private enum CodingKeys: String, CodingKey { case inputTokens, outputTokens, cachedInputTokens, reasoningTokens }
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(inputTokens: try container.decodeIfPresent(Int.self, forKey: .inputTokens) ?? 0,
                  outputTokens: try container.decodeIfPresent(Int.self, forKey: .outputTokens) ?? 0,
                  cachedInputTokens: try container.decodeIfPresent(Int.self, forKey: .cachedInputTokens) ?? 0,
                  reasoningTokens: try container.decodeIfPresent(Int.self, forKey: .reasoningTokens) ?? 0)
    }
}

/// User-configured rates in currency units per million tokens. No provider prices are inferred.
/// Cache creation uses the regular input rate; this three-rate model has no cache-write surcharge.
public struct ModelPricing: Codable, Hashable, Sendable {
    public var inputPerMillion: Double
    public var outputPerMillion: Double
    public var cachedInputPerMillion: Double

    public init(inputPerMillion: Double = 0, outputPerMillion: Double = 0, cachedInputPerMillion: Double = 0) {
        self.inputPerMillion = Self.rate(inputPerMillion)
        self.outputPerMillion = Self.rate(outputPerMillion)
        self.cachedInputPerMillion = Self.rate(cachedInputPerMillion)
    }

    /// Output counts already include reasoning. Cached input replaces, rather than adds to, input cost.
    public func cost(for usage: TokenUsage) -> Double {
        let input = max(0, usage.inputTokens)
        let cached = min(input, max(0, usage.cachedInputTokens))
        let cost = Double(input - cached) / 1_000_000 * Self.rate(inputPerMillion)
            + Double(cached) / 1_000_000 * Self.rate(cachedInputPerMillion)
            + Double(max(0, usage.outputTokens)) / 1_000_000 * Self.rate(outputPerMillion)
        // A finite but absurd configured rate must not produce infinity, which JSONEncoder
        // cannot persist and would otherwise prevent saving the entire conversation.
        return cost.isFinite ? cost : .greatestFiniteMagnitude
    }

    private static func rate(_ value: Double) -> Double { value.isFinite ? max(0, value) : 0 }
    private enum CodingKeys: String, CodingKey { case inputPerMillion, outputPerMillion, cachedInputPerMillion }
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(inputPerMillion: try container.decodeIfPresent(Double.self, forKey: .inputPerMillion) ?? 0,
                  outputPerMillion: try container.decodeIfPresent(Double.self, forKey: .outputPerMillion) ?? 0,
                  cachedInputPerMillion: try container.decodeIfPresent(Double.self, forKey: .cachedInputPerMillion) ?? 0)
    }
}

public enum TokenEstimator {
    /// Conservative text heuristic, not a tokenizer or a provider usage report.
    /// Counts UTF-8 bytes at roughly three per token plus message/tool/file framing. Images use
    /// a conservative 4,096-token allowance each, independent of base64 length; actual vision
    /// usage depends on model, dimensions and detail settings and can exceed this heuristic.
    /// Tool schemas and the runner's extra system prompt are outside this messages-only estimate.
    public static func estimate(_ messages: [ChatMessage]) -> Int {
        guard !messages.isEmpty else { return 0 }
        var result = 3 // Assistant reply priming.
        for message in messages {
            var bytes = usageSum(message.content.utf8.count, message.role.rawValue.utf8.count)
            bytes = usageSum(bytes, message.toolCallID?.utf8.count ?? 0)
            for call in message.toolCalls {
                bytes = usageSum(bytes, usageSum(call.id.utf8.count, usageSum(call.name.utf8.count, call.arguments.utf8.count)))
            }
            if let output = message.responsesOutput, let encoded = try? JSONEncoder().encode(output) {
                // Raw Responses items contain the same text/calls; do not count both representations.
                bytes = max(bytes, encoded.count)
            }
            for attachment in message.attachments ?? [] {
                if attachment.isImage {
                    // Image bytes are not ordinary text tokens; never count their base64 encoding.
                    result = usageSum(result, 4096)
                } else {
                    // UTF-8 file bytes plus name, MIME type, UUID boundaries and untrusted-data framing.
                    let metadata = usageSum(256, usageSum(attachment.name.utf8.count, attachment.mediaType.utf8.count))
                    bytes = usageSum(bytes, usageSum(attachment.data.count, metadata))
                }
            }
            let contentTokens = bytes / 3 + (bytes % 3 == 0 ? 0 : 1)
            result = usageSum(result, usageSum(contentTokens, 12))
            for _ in message.toolCalls { result = usageSum(result, 12) }
        }
        return result
    }
}

public enum UsageFormatting {
    public static func tokens(_ count: Int) -> String {
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "en_US")
        formatter.numberStyle = .decimal
        formatter.maximumFractionDigits = 0
        return formatter.string(from: NSNumber(value: max(0, count))) ?? String(max(0, count))
    }

    public static func currency(_ amount: Double, currencyCode: String = "USD") -> String {
        let value = amount.isFinite ? max(0, amount) : 0
        // Keep positive sub-micro amounts distinguishable from free usage at this precision.
        if value > 0 && value < 0.000001 { return "<" + currency(0.000001, currencyCode: currencyCode) }
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "en_US")
        formatter.numberStyle = .currency
        formatter.currencyCode = currencyCode
        formatter.minimumFractionDigits = 2
        formatter.maximumFractionDigits = value > 0 && value < 0.01 ? 6 : 4
        return formatter.string(from: NSNumber(value: value)) ?? String(format: "%.4f %@", value, currencyCode)
    }
}

/// Saturating arithmetic keeps malformed or enormous remote counts from trapping on overflow.
private func usageSum(_ left: Int, _ right: Int) -> Int {
    let (result, overflow) = max(0, left).addingReportingOverflow(max(0, right))
    return overflow ? Int.max : result
}
