import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import HarnessCore

final class RuntimeWorkspaceBridgeTests: XCTestCase {
    private func setup(_ handler: @escaping (URLRequest) throws -> RuntimeURLProtocol.Stub) throws -> (WorkspaceService, RuntimeWorkspaceBridge) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let workspace = try WorkspaceService(root: root)
        let id = RuntimeURLProtocol.register(handler)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RuntimeURLProtocol.self]
        config.httpAdditionalHeaders = ["X-Runtime-Test-ID": id]
        let session = URLSession(configuration: config)
        addTeardownBlock {
            session.invalidateAndCancel()
            RuntimeURLProtocol.unregister(id)
            try? FileManager.default.removeItem(at: root)
        }
        let client = RuntimeClient(configuration: .init(endpoint: "https://runtime.example"), token: "fixture-token", session: session)
        return (workspace, RuntimeWorkspaceBridge(workspace: workspace, runtime: client))
    }

    func testPullCopiesCompleteTextIntoNativeWorkspace() async throws {
        let (workspace, bridge) = try setup { _ in .init(json: #"{"content":"print('ok')\n","truncated":false}"#) }
        _ = try await bridge.execute(name: "runtime_pull_file", arguments: ["path": .string("src/test.py")])
        let text = try await workspace.read(path: "src/test.py")
        XCTAssertEqual(text, "print('ok')\n")
    }

    func testTruncatedMalformedAndOversizedPullPreserveNativeFile() async throws {
        let samples: [[String: JSONValue]] = [
            ["content": .string("partial"), "truncated": .bool(true)],
            ["content": .string("missing marker")],
            ["content": .string(String(repeating: "a", count: 24_001)), "truncated": .bool(false)]
        ]
        for fields in samples {
            let data = try JSONEncoder().encode(fields)
            let (workspace, bridge) = try setup { _ in .init(data: data) }
            _ = try await workspace.write(path: "keep.txt", content: "original")
            do { _ = try await bridge.execute(name: "runtime_pull_file", arguments: ["path": .string("keep.txt")]); XCTFail("Expected rejection") }
            catch AgentRunner.RunnerError.invalidArguments { }
            let text = try await workspace.read(path: "keep.txt")
            XCTAssertEqual(text, "original")
        }
    }

    func testOversizedPushAndTraversalDoNotSend() async throws {
        let (workspace, bridge) = try setup { _ in XCTFail("Invalid transfer reached host"); return .init(json: "{}") }
        _ = try await workspace.write(path: "large.txt", content: String(repeating: "x", count: 24_001))
        for path in ["large.txt", "../escape.txt"] {
            do { _ = try await bridge.execute(name: "runtime_push_file", arguments: ["path": .string(path)]); XCTFail("Expected rejection") }
            catch { }
        }
    }
}
