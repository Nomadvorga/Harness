import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import HarnessCore

final class RuntimeClientTests: XCTestCase {
    private var sessions: [URLSession] = []
    private var registrations: [String] = []

    override func tearDown() {
        sessions.forEach { $0.invalidateAndCancel() }
        registrations.forEach { RuntimeURLProtocol.unregister($0) }
        sessions = []; registrations = []
        super.tearDown()
    }

    private func client(endpoint: String = "https://runtime.example", token: String = "test-secret", handler: @escaping (URLRequest) throws -> RuntimeURLProtocol.Stub) -> RuntimeClient {
        let id = RuntimeURLProtocol.register(handler)
        registrations.append(id)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RuntimeURLProtocol.self]
        configuration.httpAdditionalHeaders = ["X-Runtime-Test-ID": id]
        let session = URLSession(configuration: configuration)
        sessions.append(session)
        return RuntimeClient(configuration: .init(endpoint: endpoint), token: token, session: session)
    }

    private func requestBody(_ request: URLRequest) throws -> [String: Any] {
        var data = request.httpBody
        if data == nil, let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var result = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while true {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count == 0 { break }
                if count < 0 { throw stream.streamError ?? CocoaError(.fileReadUnknown) }
                result.append(contentsOf: buffer.prefix(count))
            }
            data = result
        }
        return try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(data)) as? [String: Any])
    }

    func testConfigurationPersistsOnlyEndpoint() throws {
        let configuration = RuntimeConfiguration(endpoint: "https://runtime.example")
        let encoded = try JSONEncoder().encode(configuration)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: String])
        XCTAssertEqual(object, ["endpoint": "https://runtime.example"])
        XCTAssertEqual(try JSONDecoder().decode(RuntimeConfiguration.self, from: encoded), configuration)
    }

    func testExecuteUsesBearerOnlyInHeaderAndPreservesResult() async throws {
        let runtime = client(endpoint: "https://runtime.example/prefix/") { request in
            XCTAssertEqual(request.url?.absoluteString, "https://runtime.example/prefix/v1/execute")
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-secret")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
            XCTAssertEqual(request.timeoutInterval, 135)
            let body = try self.requestBody(request)
            XCTAssertEqual(body["name"] as? String, "python")
            let arguments = try XCTUnwrap(body["arguments"] as? [String: Any])
            XCTAssertEqual(arguments["code"] as? String, "print('hello')")
            XCTAssertEqual(arguments["cwd"] as? String, "src")
            XCTAssertEqual(arguments["timeout_seconds"] as? Double, 2)
            XCTAssertNil(body["token"])
            return .init(json: #"{"stdout":"hello\n","stderr":"","exit_code":0,"timed_out":false,"truncated":false}"#)
        }
        let result = try await runtime.execute(name: "python", arguments: ["code": .string("print('hello')"), "cwd": .string("src"), "timeout_seconds": .number(2)])
        let body = try JSONDecoder().decode(JSONValue.self, from: Data(result.utf8))
        XCTAssertEqual(body.objectValue?["stdout"], .string("hello\n"))
    }

    func testInfoUsesAuthenticatedGETWithoutBody() async throws {
        let runtime = client { request in
            XCTAssertEqual(request.url?.path, "/v1/info")
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertNil(request.httpBody)
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-secret")
            return .init(json: #"{"sandboxed":false,"cancel_supported":false}"#)
        }
        let result = try await runtime.execute(name: "runtime_info", arguments: [:])
        XCTAssertTrue(result.contains("cancel_supported"))
    }

    func testInvalidEndpointsTokensAndUnknownArgumentsNeverSend() async throws {
        for endpoint in ["", "ftp://runtime.example", "https://user:secret@runtime.example", "https://runtime.example?token=x", "https://runtime.example#fragment", "http://runtime.example"] {
            let runtime = client(endpoint: endpoint) { _ in XCTFail("Unsafe endpoint sent a request"); return .init(json: "{}") }
            do { _ = try await runtime.execute(name: "runtime_info", arguments: [:]); XCTFail("Expected endpoint rejection") }
            catch RuntimeClientError.invalidConfiguration { }
        }
        for token in ["", "bad\nheader", String(repeating: "x", count: 513)] {
            let runtime = client(token: token) { _ in XCTFail("Invalid token sent a request"); return .init(json: "{}") }
            do { _ = try await runtime.execute(name: "runtime_info", arguments: [:]); XCTFail("Expected token rejection") }
            catch RuntimeClientError.invalidConfiguration { }
        }
        let runtime = client { _ in XCTFail("Invalid arguments sent a request"); return .init(json: "{}") }
        for (name, arguments) in [("shell", [String: JSONValue]()), ("runtime_info", ["token": JSONValue.string("secret")])] {
            do { _ = try await runtime.execute(name: name, arguments: arguments); XCTFail("Expected argument rejection") }
            catch RuntimeClientError.invalidArguments { }
        }
    }

    func testLoopbackHTTPIsAllowed() async throws {
        let runtime = client(endpoint: "http://127.0.0.1:8765") { request in
            XCTAssertEqual(request.url?.absoluteString, "http://127.0.0.1:8765/v1/info")
            return .init(json: "{}")
        }
        _ = try await runtime.execute(name: "runtime_info", arguments: [:])
    }

    func testHTTPFailuresDoNotEchoUntrustedBodyOrToken() async throws {
        let runtime = client { _ in .init(json: #"{"error":"test-secret"}"#, status: 401) }
        do { _ = try await runtime.execute(name: "runtime_info", arguments: [:]); XCTFail("Expected unauthorized") }
        catch RuntimeClientError.http(let status) {
            XCTAssertEqual(status, 401)
            XCTAssertFalse(RuntimeClientError.http(status).localizedDescription.contains("test-secret"))
        }
    }

    func testRedirectStatusIsRejected() async throws {
        let runtime = client { _ in .init(json: "{}", status: 302, headers: ["Location": "https://attacker.invalid"]) }
        do { _ = try await runtime.execute(name: "runtime_info", arguments: [:]); XCTFail("Expected redirect rejection") }
        catch RuntimeClientError.redirectRejected { }
    }

    func testDeclaredAndStreamedOversizedResponsesAreRejected() async throws {
        let oversized = Data(repeating: 32, count: 256 * 1024 + 1)
        for headers in [["Content-Length": "262145"], [:]] {
            let runtime = client { _ in .init(data: oversized, headers: headers, chunkSize: 4096) }
            do { _ = try await runtime.execute(name: "runtime_info", arguments: [:]); XCTFail("Expected response limit") }
            catch RuntimeClientError.responseTooLarge { }
        }
    }

    func testMalformedNonObjectAndInvalidUTF8ResponsesAreRejected() async throws {
        for data in [Data("not JSON".utf8), Data("[]".utf8), Data([0xff])] {
            let runtime = client { _ in .init(data: data) }
            do { _ = try await runtime.execute(name: "runtime_info", arguments: [:]); XCTFail("Expected invalid response") }
            catch RuntimeClientError.invalidResponse { }
        }
    }

    func testPreCancelledTaskSendsNothing() async throws {
        let runtime = client { _ in XCTFail("Cancelled task sent request"); return .init(json: "{}") }
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await runtime.execute(name: "runtime_info", arguments: [:])
        }
        do { _ = try await task.value; XCTFail("Expected cancellation") }
        catch is CancellationError { }
    }

    func testDefinitionsAndMutationsCoverOnlyRemoteTools() {
        XCTAssertEqual(Set(RuntimeClient.definitions.map(\.name)), Set(["bash", "python", "node", "runtime_info", "runtime_read_file", "runtime_write_file", "runtime_list_files"]))
        XCTAssertEqual(RuntimeClient.mutatingToolNames, Set(["bash", "python", "node", "runtime_write_file"]))
        XCTAssertTrue(RuntimeClient.definitions.first { $0.name == "bash" }?.description.contains("Not a sandbox") == true)
    }
}

final class RuntimeURLProtocol: URLProtocol, @unchecked Sendable {
    struct Stub {
        var data: Data
        var status: Int
        var headers: [String: String]
        var chunkSize: Int
        init(data: Data, status: Int = 200, headers: [String: String] = [:], chunkSize: Int = 4096) {
            self.data = data; self.status = status; self.headers = headers; self.chunkSize = chunkSize
        }
        init(json: String, status: Int = 200, headers: [String: String] = [:]) {
            self.init(data: Data(json.utf8), status: status, headers: headers)
        }
    }
    private static let lock = NSLock()
    private static var handlers: [String: (URLRequest) throws -> Stub] = [:]
    private let stateLock = NSLock()
    private var stopped = false

    static func register(_ handler: @escaping (URLRequest) throws -> Stub) -> String {
        lock.lock(); defer { lock.unlock() }
        let id = UUID().uuidString
        handlers[id] = handler
        return id
    }
    static func unregister(_ id: String) {
        lock.lock(); defer { lock.unlock() }
        handlers[id] = nil
    }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.lock()
        let handler = request.value(forHTTPHeaderField: "X-Runtime-Test-ID").flatMap { Self.handlers[$0] }
        Self.lock.unlock()
        do {
            let stub = try XCTUnwrap(handler)(request)
            let response = try XCTUnwrap(HTTPURLResponse(url: XCTUnwrap(request.url), statusCode: stub.status, httpVersion: "HTTP/1.1", headerFields: stub.headers))
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            var offset = 0
            while offset < stub.data.count {
                stateLock.lock(); let stopped = self.stopped; stateLock.unlock()
                if stopped { return }
                let end = min(offset + stub.chunkSize, stub.data.count)
                client?.urlProtocol(self, didLoad: stub.data.subdata(in: offset..<end))
                offset = end
            }
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }
    override func stopLoading() {
        stateLock.lock(); stopped = true; stateLock.unlock()
    }
}
