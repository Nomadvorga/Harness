import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Only the endpoint is persisted. Supply the bearer token separately, for example from Keychain.
public struct RuntimeConfiguration: Codable, Equatable, Sendable {
    public var endpoint: String
    public init(endpoint: String) { self.endpoint = endpoint }
}

public enum RuntimeClientError: Error, LocalizedError, Sendable {
    case invalidConfiguration(String), invalidArguments(String), invalidResponse(String)
    case http(Int), redirectRejected, responseTooLarge

    public var errorDescription: String? {
        switch self {
        case .invalidConfiguration(let detail), .invalidArguments(let detail), .invalidResponse(let detail): return detail
        case .http(let status): return "Remote runtime returned HTTP \(status). Check the endpoint and bearer token."
        case .redirectRejected: return "Remote runtime redirects are refused to protect the bearer token."
        case .responseTooLarge: return "Remote runtime response exceeded the bounded response limit."
        }
    }
}

/// Executes trusted code on a separately administered host, never on the iOS device.
/// Cancellation stops the HTTP request only. The server has no cancellation endpoint, so
/// an accepted command may continue, including side effects, until its host timeout.
public struct RuntimeClient: Sendable {
    public let configuration: RuntimeConfiguration
    private let token: String
    private let session: URLSession
    public static let mutatingToolNames: Set<String> = ["bash", "python", "node", "runtime_write_file"]

    public init(configuration: RuntimeConfiguration, token: String, session: URLSession = .shared) {
        self.configuration = configuration
        self.token = token
        self.session = session
    }

    public static var definitions: [ToolDefinition] {
        let cwd = text("Relative host workspace directory; defaults to root. Absolute paths, parent traversal and symlinks are rejected.")
        let timeout: JSONValue = .object(["type": .string("number"), "minimum": .number(0.1), "maximum": .number(120), "description": .string("Host timeout in seconds, defaults to 30; maximum 120.")])
        return [
            ToolDefinition(name: "bash", description: "Execute trusted Bash on the configured remote host. Can modify host files and access its network. Not a sandbox. Output is bounded; cancellation may leave remote execution running until timeout.", parameters: schema(["command": text("Bash command."), "cwd": cwd, "timeout_seconds": timeout], required: ["command"])),
            ToolDefinition(name: "python", description: "Execute trusted Python code on the remote host, with the same host permissions as the runtime account. Not a sandbox. Output is bounded; cancellation only stops waiting.", parameters: schema(["code": text("Python source code."), "cwd": cwd, "timeout_seconds": timeout], required: ["code"])),
            ToolDefinition(name: "node", description: "Execute trusted Node.js code on the remote host. Not a sandbox. Output is bounded; cancellation only stops waiting.", parameters: schema(["code": text("JavaScript source code."), "cwd": cwd, "timeout_seconds": timeout], required: ["code"])),
            ToolDefinition(name: "runtime_info", description: "Read remote runtime availability, limits and execution security model.", parameters: schema([:], required: [])),
            ToolDefinition(name: "runtime_read_file", description: "Read bounded UTF-8 text from a relative remote workspace file. Rejects traversal and symlinks.", parameters: schema(["path": text("Relative file path.")], required: ["path"])),
            ToolDefinition(name: "runtime_write_file", description: "Write UTF-8 text to a relative remote workspace file. Parent directory must exist. Rejects traversal and symlinks.", parameters: schema(["path": text("Relative file path."), "content": text("UTF-8 text, at most 32000 characters.")], required: ["path", "content"])),
            ToolDefinition(name: "runtime_list_files", description: "List bounded immediate entries of a relative remote directory, excluding symlinks.", parameters: schema(["path": text("Relative directory; defaults to root.")], required: []))
        ]
    }

    public func execute(name: String, arguments: [String: JSONValue]) async throws -> String {
        try Task.checkCancellation()
        guard let definition = Self.definitions.first(where: { $0.name == name }),
              case .object(let properties)? = definition.parameters["properties"] else {
            throw RuntimeClientError.invalidArguments("Unknown runtime tool: \(name).")
        }
        guard Set(arguments.keys).isSubset(of: Set(properties.keys)) else {
            throw RuntimeClientError.invalidArguments("Unknown runtime tool arguments.")
        }
        guard !token.isEmpty, token.utf8.count <= 512,
              token.unicodeScalars.allSatisfy({ (33...126).contains($0.value) }) else {
            throw RuntimeClientError.invalidConfiguration("Enter a valid runtime bearer token.")
        }
        let url = try endpointURL(info: name == "runtime_info")
        var request = URLRequest(url: url)
        request.httpMethod = name == "runtime_info" ? "GET" : "POST"
        request.timeoutInterval = 135
        request.httpShouldHandleCookies = false
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if name != "runtime_info" {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(JSONValue.object(["name": .string(name), "arguments": .object(arguments)]))
            guard (request.httpBody?.count ?? 0) <= 256 * 1024 else {
                throw RuntimeClientError.invalidArguments("Runtime request exceeds 256 KiB.")
            }
        }
        let operation = RuntimeRequest(configuration: session.configuration)
        let (data, response) = try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await operation.perform(request)
        } onCancel: { operation.cancel() }
        guard response.url == url else { throw RuntimeClientError.redirectRejected }
        guard (200..<300).contains(response.statusCode) else { throw RuntimeClientError.http(response.statusCode) }
        guard let result = String(data: data, encoding: .utf8),
              (try? JSONDecoder().decode(JSONValue.self, from: data))?.objectValue != nil else {
            throw RuntimeClientError.invalidResponse("Runtime returned invalid UTF-8 JSON.")
        }
        return result
    }

    private func endpointURL(info: Bool) throws -> URL {
        guard var parts = URLComponents(string: configuration.endpoint),
              ["https", "http"].contains(parts.scheme?.lowercased() ?? ""),
              let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil,
              parts.query == nil, parts.fragment == nil else {
            throw RuntimeClientError.invalidConfiguration("Runtime endpoint must be an HTTP(S) URL without credentials, query or fragment.")
        }
        // Cleartext is appropriate only for loopback development or an authenticated tunnel.
        guard parts.scheme?.lowercased() != "http" || ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host.lowercased()) else {
            throw RuntimeClientError.invalidConfiguration("Remote runtime connections require HTTPS; HTTP is allowed only on loopback.")
        }
        parts.path = parts.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        parts.path = "/" + (parts.path.isEmpty ? "" : parts.path + "/") + (info ? "v1/info" : "v1/execute")
        guard let url = parts.url else { throw RuntimeClientError.invalidConfiguration("Invalid runtime endpoint.") }
        return url
    }

    private static func text(_ description: String) -> JSONValue { .object(["type": .string("string"), "description": .string(description)]) }
    private static func schema(_ properties: [String: JSONValue], required: [String]) -> [String: JSONValue] {
        ["type": .string("object"), "properties": .object(properties), "required": .array(required.map(JSONValue.string)), "additionalProperties": .bool(false)]
    }
}

/// A dedicated session retains injected protocol classes for tests while enforcing redirects,
/// resource timeout and streaming bounds independently of the caller's session delegate.
private final class RuntimeRequest: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let configuration: URLSessionConfiguration
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var continuation: CheckedContinuation<(Data, HTTPURLResponse), Error>?
    private var data = Data()
    private var response: HTTPURLResponse?
    private var finished = false
    private static let maximumBytes = 256 * 1024

    init(configuration: URLSessionConfiguration) {
        self.configuration = configuration.copy() as! URLSessionConfiguration
        super.init()
    }

    func perform(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            guard !finished else { lock.unlock(); continuation.resume(throwing: CancellationError()); return }
            self.continuation = continuation
            // Leave transport overhead after the host's maximum 120-second execution.
            configuration.timeoutIntervalForRequest = 135
            configuration.timeoutIntervalForResource = 135
            configuration.httpAdditionalHeaders = configuration.httpAdditionalHeaders?.filter { key, _ in
                !["authorization", "cookie", "proxy-authorization"].contains(String(describing: key).lowercased())
            }
            configuration.httpCookieStorage = nil
            configuration.urlCache = nil
            configuration.urlCredentialStorage = nil
            configuration.httpShouldSetCookies = false
            configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
            let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
            self.session = session
            let task = session.dataTask(with: request)
            self.task = task
            lock.unlock()
            task.resume()
        }
    }

    func cancel() { finish(.failure(CancellationError())) }

    private func finish(_ result: Result<(Data, HTTPURLResponse), Error>) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        let continuation = self.continuation
        self.continuation = nil
        let session = self.session
        self.session = nil
        task = nil
        lock.unlock()
        session?.invalidateAndCancel()
        continuation?.resume(with: result)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
        finish(.failure(RuntimeClientError.redirectRejected))
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            finish(.failure(RuntimeClientError.invalidResponse("Runtime returned a non-HTTP response.")))
            return
        }
        guard !(300..<400).contains(http.statusCode) else {
            completionHandler(.cancel); finish(.failure(RuntimeClientError.redirectRejected)); return
        }
        guard response.expectedContentLength <= Int64(Self.maximumBytes) else {
            completionHandler(.cancel); finish(.failure(RuntimeClientError.responseTooLarge)); return
        }
        lock.lock(); self.response = http; lock.unlock()
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        guard data.count <= Self.maximumBytes - self.data.count else {
            lock.unlock(); finish(.failure(RuntimeClientError.responseTooLarge)); return
        }
        self.data.append(data)
        lock.unlock()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let data = self.data
        let response = self.response
        lock.unlock()
        if let error { finish(.failure(error)) }
        else if let response { finish(.success((data, response))) }
        else { finish(.failure(RuntimeClientError.invalidResponse("Runtime returned no HTTP response."))) }
    }
}
