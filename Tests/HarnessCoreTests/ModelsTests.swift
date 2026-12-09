import Foundation
import XCTest
@testable import HarnessCore

final class ModelsTests: XCTestCase {
    func testJSONValuePreservesNestedJSONTypes() throws {
        let source = #"{"text":"hello","number":2.5,"bool":true,"null":null,"list":[false,3,{"key":"value"}]}"#
        let value = try JSONDecoder().decode(JSONValue.self, from: Data(source.utf8))
        XCTAssertEqual(value.objectValue?["text"]?.stringValue, "hello")
        XCTAssertEqual(value.objectValue?["number"], .number(2.5))
        XCTAssertEqual(value.objectValue?["bool"], .bool(true))
        XCTAssertEqual(value.objectValue?["null"], .null)
        XCTAssertEqual(value.objectValue?["list"], .array([.bool(false), .number(3), .object(["key": .string("value")])]))
        let encoded = try JSONEncoder().encode(value)
        XCTAssertEqual(try JSONDecoder().decode(JSONValue.self, from: encoded), value)
        XCTAssertTrue(JSONSerialization.isValidJSONObject(value.foundation))
    }

    func testJSONValueSupportsTopLevelScalarAndRejectsInvalidJSON() throws {
        XCTAssertEqual(try JSONDecoder().decode(JSONValue.self, from: Data("false".utf8)), .bool(false))
        XCTAssertEqual(try JSONDecoder().decode(JSONValue.self, from: Data("0".utf8)), .number(0))
        XCTAssertEqual(try JSONDecoder().decode(JSONValue.self, from: Data("null".utf8)), .null)
        XCTAssertThrowsError(try JSONDecoder().decode(JSONValue.self, from: Data("not JSON".utf8)))
    }

    func testProviderConfigurationRoundTripPreservesIdentityAndDefaults() throws {
        let provider = ProviderConfig(name: "Local", kind: .ollama, baseURL: "http://model.local:11434", model: "example", requiresAPIKey: false)
        XCTAssertEqual(provider.reasoningEffort, "medium")
        let data = try JSONEncoder().encode(provider)
        XCTAssertEqual(try JSONDecoder().decode(ProviderConfig.self, from: data), provider)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertNil(object["apiKey"], "Credentials must remain outside persisted provider configuration")
    }

    func testConversationRoundTripPreservesToolTranscriptAndWorkspace() throws {
        var conversation = Conversation()
        let call = ToolCall(id: "call_1", name: "read_file", arguments: #"{"path":"README.md"}"#)
        conversation.messages = [
            ChatMessage(role: .user, content: "Read the project"),
            ChatMessage(role: .assistant, content: "", toolCalls: [call]),
            ChatMessage(role: .tool, content: "Contents", toolCallID: call.id)
        ]
        conversation.events = [AgentEvent(title: "Read file", detail: "README.md", kind: .success)]
        conversation.providerID = UUID()
        let restored = try JSONDecoder().decode(Conversation.self, from: JSONEncoder().encode(conversation))
        XCTAssertEqual(restored, conversation)
        XCTAssertEqual(restored.messages[1].toolCalls, [call])
        XCTAssertEqual(restored.messages[2].toolCallID, call.id)
        XCTAssertNotEqual(Conversation().workspaceID, conversation.workspaceID)
    }

    func testFileChangeKeepsCreationSeparateFromEmptyFileEdit() throws {
        let created = FileChange(path: "new.swift", before: nil, after: "let x = 1")
        let edited = FileChange(path: "empty.swift", before: "", after: "let x = 2")
        XCTAssertNil(created.before)
        XCTAssertEqual(edited.before, "")
        XCTAssertEqual(try JSONDecoder().decode(FileChange.self, from: JSONEncoder().encode(created)), created)
        XCTAssertEqual(WorkspaceEntry(path: "Sources", isDirectory: true).id, "Sources")
    }
}
