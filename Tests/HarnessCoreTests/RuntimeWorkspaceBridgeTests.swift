import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import HarnessCore

final class RuntimeWorkspaceBridgeTests: XCTestCase {
    private func setup(onChange: @escaping @Sendable (FileChange) async -> Void = { _ in }, _ handler: @escaping (URLRequest) throws -> RuntimeURLProtocol.Stub) throws -> (WorkspaceService, RuntimeWorkspaceBridge) {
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
        return (workspace, RuntimeWorkspaceBridge(workspace: workspace, runtime: client, onChange: onChange))
    }

    func testPullCopiesCompleteTextIntoNativeWorkspace() async throws {
        let recorder = BridgeChangeRecorder()
        let (workspace, bridge) = try setup(onChange: { await recorder.append($0) }) { _ in .init(json: #"{"content":"print('ok')\n","truncated":false}"#) }
        _ = try await bridge.execute(name: "runtime_pull_file", arguments: ["path": .string("src/test.py")])
        let text = try await workspace.read(path: "src/test.py")
        XCTAssertEqual(text, "print('ok')\n")
        let changes = await recorder.changes
        XCTAssertEqual(changes.count, 1)
        XCTAssertEqual(changes.first?.path, "src/test.py")
        XCTAssertEqual(changes.first?.after, text)
    }

    func testPushPreservesPathAndExactUnicodeContent() async throws {
        let (workspace, bridge) = try setup { request in
            var data = request.httpBody ?? Data()
            if data.isEmpty, let stream = request.httpBodyStream {
                stream.open(); defer { stream.close() }
                var buffer = [UInt8](repeating: 0, count: 4096)
                while true {
                    let count = stream.read(&buffer, maxLength: buffer.count)
                    guard count >= 0 else { throw CocoaError(.fileReadUnknown) }
                    if count == 0 { break }
                    data.append(contentsOf: buffer.prefix(count))
                }
            }
            let body = try JSONDecoder().decode([String: JSONValue].self, from: data)
            XCTAssertEqual(body["name"], .string("runtime_write_file"))
            XCTAssertEqual(body["arguments"]?.objectValue?["path"], .string("src/hello.py"))
            XCTAssertEqual(body["arguments"]?.objectValue?["content"], .string("print('Привет 🌍')\n"))
            return .init(json: #"{"written":true}"#)
        }
        _ = try await workspace.write(path: "src/hello.py", content: "print('Привет 🌍')\n")
        _ = try await bridge.execute(name: "runtime_push_file", arguments: ["path": .string("src/hello.py")])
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

private actor BridgeChangeRecorder {
    var changes: [FileChange] = []
    func append(_ change: FileChange) { changes.append(change) }
}
