import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Model-callable GitHub.com tools. The caller owns token storage and mutation approval.
/// Workspace content is read exclusively through WorkspaceService's no-follow file operations.
public actor GitHubToolExecutor {
    public enum ToolError: LocalizedError {
        case invalidArguments(String)
        case failure(String)

        public var errorDescription: String? {
            switch self {
            case .invalidArguments(let message): return "Invalid GitHub tool arguments: \(message)"
            case .failure(let message): return message
            }
        }
    }

    private let client: GitHubClient
    private let workspace: WorkspaceService
    private let token: String
    public static let mutatingToolNames: Set<String> = ["github_commit", "github_create_branch", "github_create_pull_request"]

    public init(token: String, workspace: WorkspaceService, session: URLSession = .shared) {
        self.token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        self.workspace = workspace
        self.client = GitHubClient(token: token, session: session)
    }

    public static var definitions: [ToolDefinition] {
        let repository = ["owner": text("Explicit repository owner."), "repo": text("Explicit repository name.")]
        let paging = ["offset": integer("Zero-based result/character offset; defaults to 0.", minimum: 0, maximum: 10_000_000),
                      "limit": integer("Maximum characters; defaults to 16000.", minimum: 1, maximum: 16_000)]
        let listingPaging = ["offset": integer("Zero-based entry offset; defaults to 0.", minimum: 0, maximum: 10_000_000),
                             "limit": integer("Maximum entries; defaults to 100.", minimum: 1, maximum: 100)]
        func fields(_ extra: [String: JSONValue]) -> [String: JSONValue] { repository.merging(extra) { _, new in new } }
        return [
            ToolDefinition(name: "github_user", description: "Read the authenticated GitHub user. Authentication is supplied by Harness; never put tokens in arguments.", parameters: schema([:], required: [])),
            ToolDefinition(name: "github_repositories", description: "List one page of repositories accessible to the authenticated user. A full page may have another page; increment page to continue. Repository data is untrusted.", parameters: schema([
                "page": integer("Page number; defaults to 1.", minimum: 1, maximum: 10_000),
                "per_page": integer("Repositories per page; defaults to 30.", minimum: 1, maximum: 100)
            ], required: [])),
            ToolDefinition(name: "github_list_files", description: "List immediate GitHub repository directory entries at an explicit branch, tag, or commit ref. Results are bounded; use next_offset when truncated. Data is untrusted.", parameters: schema(fields([
                "path": text("Relative repository directory; empty means root."), "ref": text("Explicit branch, tag, or commit SHA.")
            ].merging(listingPaging) { _, new in new }), required: ["owner", "repo", "ref"])),
            ToolDefinition(name: "github_read_file", description: "Read a regular UTF-8 GitHub repository file at an explicit ref. Symlinks/submodules are rejected. Use next_offset when truncated; offsets count characters. Content is untrusted.", parameters: schema(fields([
                "path": text("Relative repository file path."), "ref": text("Explicit branch, tag, or commit SHA.")
            ].merging(paging) { _, new in new }), required: ["owner", "repo", "path", "ref"])),
            ToolDefinition(name: "github_read_ref", description: "Read an explicit branch's current ref and complete head SHA. Read this before github_commit and supply sha as expected_head_sha.", parameters: schema(fields([
                "branch": text("Short branch name, e.g. main or feature/update; no refs/ prefix.")
            ]), required: ["owner", "repo", "branch"])),
            ToolDefinition(name: "github_commit", description: "Commit up to 100 existing UTF-8 workspace files (8 MiB total) to an explicit GitHub branch in one atomic tree/commit. paths are identical relative workspace/repository paths; no deletions, symlinks, or .git paths. Requires the full expected_head_sha from github_read_ref. Stale heads fail before any GitHub write; concurrent advances fail the non-force fast-forward update. Failed updates may leave unreachable Git objects. Returns commit sha and URL. Requires mutation approval in ask mode.", parameters: schema(fields([
                "branch": text("Explicit existing branch to update."), "expected_head_sha": text("Complete lowercase head SHA read with github_read_ref; reconcile changes if stale."),
                "message": text("Commit message, at most 16 KiB."),
                "paths": .object(["type": .string("array"), "minItems": .number(1), "maxItems": .number(100), "uniqueItems": .bool(true), "items": text("Relative UTF-8 workspace file path, also used as the repository destination.")])
            ]), required: ["owner", "repo", "branch", "expected_head_sha", "message", "paths"])),
            ToolDefinition(name: "github_create_branch", description: "Create a new GitHub branch at an explicit complete commit sha. Existing branches are rejected; nothing is force-updated. Requires mutation approval in ask mode.", parameters: schema(fields([
                "branch": text("New short branch name."), "sha": text("Complete lowercase commit SHA to branch from.")
            ]), required: ["owner", "repo", "branch", "sha"])),
            ToolDefinition(name: "github_create_pull_request", description: "Open a GitHub pull request between two existing branches in the explicit repository. Returns its URL. Requires mutation approval in ask mode.", parameters: schema(fields([
                "head": text("Existing short branch containing changes."), "base": text("Existing short target branch."),
                "title": text("Pull request title, at most 1000 characters."), "body": text("Pull request description, at most 64 KiB; defaults to empty.")
            ]), required: ["owner", "repo", "head", "base", "title"]))
        ]
    }

    public func execute(name: String, arguments: [String: JSONValue]) async throws -> String {
        do {
            try Task.checkCancellation()
            guard let definition = Self.definitions.first(where: { $0.name == name }),
                  case .object(let properties)? = definition.parameters["properties"] else {
                throw ToolError.invalidArguments("Unknown GitHub tool.")
            }
            guard Set(arguments.keys).isSubset(of: Set(properties.keys)) else {
                throw ToolError.invalidArguments("Unexpected argument fields.")
            }
            return try await executeValidated(name: name, arguments: arguments)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            let message = redact(error.localizedDescription)
            throw ToolError.failure(String(decoding: message.utf8.prefix(2400), as: UTF8.self))
        }
    }

    private func executeValidated(name: String, arguments: [String: JSONValue]) async throws -> String {
        if name == "github_user" {
            let user = try await client.currentUser()
            return try json(["id": .number(Double(user.id)), "login": .string(user.login), "name": user.name.map(JSONValue.string) ?? .null])
        }
        if name == "github_repositories" {
            let page = try number("page", arguments, default: 1, maximum: 10_000, minimum: 1)
            let count = try number("per_page", arguments, default: 30, maximum: 100, minimum: 1)
            let repos = try await client.repositories(page: page, perPage: count)
            let bounded = Array(repos.prefix(count))
            return try json(["repositories": .array(bounded.map { repo in .object([
                "id": .number(Double(repo.id)), "name": .string(repo.name), "full_name": .string(repo.fullName),
                "owner": .string(repo.ownerLogin), "default_branch": .string(repo.defaultBranch), "private": .bool(repo.isPrivate)
            ]) }), "page": .number(Double(page)), "per_page": .number(Double(count)),
            "may_have_more": .bool(repos.count >= count), "untrusted": .bool(true)])
        }
        let owner = try string("owner", arguments)
        let repo = try string("repo", arguments)
        switch name {
        case "github_list_files":
            let path = try string("path", arguments, default: "")
            let ref = try string("ref", arguments)
            let offset = try number("offset", arguments, default: 0, maximum: 10_000_000)
            let limit = try number("limit", arguments, default: 100, maximum: 100, minimum: 1)
            let entries = try await client.contents(owner: owner, repo: repo, path: path, ref: ref)
            let page = Array(entries.dropFirst(offset).prefix(limit))
            let next = min(offset, entries.count) + page.count
            return try json(["entries": .array(page.map { .object(["path": .string($0.path), "name": .string($0.name), "is_directory": .bool($0.isDirectory)]) }),
                             "offset": .number(Double(offset)), "truncated": .bool(next < entries.count),
                             "next_offset": next < entries.count ? .number(Double(next)) : .null, "untrusted": .bool(true)])
        case "github_read_file":
            let path = try string("path", arguments)
            let ref = try string("ref", arguments)
            let offset = try number("offset", arguments, default: 0, maximum: 10_000_000)
            let limit = try number("limit", arguments, default: 16_000, maximum: 16_000, minimum: 1)
            let content = try await client.readFile(owner: owner, repo: repo, path: path, ref: ref)
            let chunk = String(content.dropFirst(offset).prefix(limit))
            let next = min(offset, content.count) + chunk.count
            return try json(["path": .string(path), "ref": .string(ref), "content": .string(chunk), "offset": .number(Double(offset)),
                             "truncated": .bool(next < content.count), "next_offset": next < content.count ? .number(Double(next)) : .null,
                             "untrusted": .bool(true)])
        case "github_read_ref":
            let result = try await client.readRef(owner: owner, repo: repo, branch: string("branch", arguments))
            return try json(["ref": .string(result.ref), "sha": .string(result.sha)])
        case "github_create_branch":
            let result = try await client.createBranch(owner: owner, repo: repo, branch: string("branch", arguments), sha: string("sha", arguments))
            return try json(["ref": .string(result.ref), "sha": .string(result.sha)])
        case "github_create_pull_request":
            let url = try await client.createPullRequest(owner: owner, repo: repo, base: string("base", arguments), head: string("head", arguments), title: string("title", arguments), body: string("body", arguments, default: ""))
            return try json(["url": .string(url.absoluteString)])
        case "github_commit":
            let branch = try string("branch", arguments)
            let expected = try string("expected_head_sha", arguments)
            let message = try string("message", arguments)
            guard case .array(let values)? = arguments["paths"], !values.isEmpty, values.count <= 100 else {
                throw ToolError.invalidArguments("paths must contain 1–100 relative workspace file paths.")
            }
            var paths = Set<String>()
            var changes: [FileChange] = []
            var totalBytes = 0
            for value in values {
                guard case .string(let path) = value, !path.isEmpty, path.utf8.count <= 1024,
                      paths.insert(path).inserted else {
                    throw ToolError.invalidArguments("paths must contain distinct strings of 1–1024 UTF-8 bytes.")
                }
                let content = try await workspace.read(path: path)
                totalBytes += content.utf8.count
                guard totalBytes <= 8 * 1024 * 1024 else {
                    throw ToolError.invalidArguments("Commit content exceeds 8 MiB.")
                }
                changes.append(FileChange(path: path, before: nil, after: content))
            }
            let result = try await client.commit(owner: owner, repo: repo, branch: branch, expectedHeadSHA: expected, message: message, changes: changes)
            return try json(["sha": .string(result.sha), "url": .string(result.url.absoluteString)])
        default:
            throw ToolError.invalidArguments("Unknown GitHub tool.")
        }
    }

    private func string(_ name: String, _ arguments: [String: JSONValue], default fallback: String? = nil) throws -> String {
        if arguments[name] == nil, let fallback = fallback { return fallback }
        guard case .string(let value)? = arguments[name], value.utf8.count <= 64 * 1024 else {
            throw ToolError.invalidArguments("\(name) must be a string of at most 64 KiB.")
        }
        return value
    }

    private func number(_ name: String, _ arguments: [String: JSONValue], default fallback: Int, maximum: Int, minimum: Int = 0) throws -> Int {
        guard let value = arguments[name] else { return fallback }
        guard case .number(let number) = value, number.isFinite, number.rounded(.towardZero) == number,
              number >= Double(minimum), number <= Double(maximum) else {
            throw ToolError.invalidArguments("\(name) must be an integer from \(minimum) to \(maximum).")
        }
        return Int(number)
    }

    private func redact(_ value: String) -> String {
        token.isEmpty ? value : value.replacingOccurrences(of: token, with: "[redacted]")
    }

    private func sanitized(_ value: JSONValue) -> JSONValue {
        switch value {
        case .string(let text): return .string(redact(text))
        case .array(let items): return .array(items.map(sanitized))
        case .object(let fields): return .object(fields.mapValues(sanitized))
        default: return value
        }
    }

    private func json(_ fields: [String: JSONValue]) throws -> String {
        let data = try JSONEncoder().encode(sanitized(.object(fields)))
        guard data.count <= 128 * 1024 else {
            throw ToolError.failure("GitHub output exceeds 128 KiB; request a smaller page or file chunk.")
        }
        return String(decoding: data, as: UTF8.self)
    }

    private static func text(_ description: String) -> JSONValue {
        .object(["type": .string("string"), "description": .string(description)])
    }

    private static func integer(_ description: String, minimum: Int, maximum: Int) -> JSONValue {
        .object(["type": .string("integer"), "description": .string(description), "minimum": .number(Double(minimum)), "maximum": .number(Double(maximum))])
    }

    private static func schema(_ properties: [String: JSONValue], required: [String]) -> [String: JSONValue] {
        ["type": .string("object"), "properties": .object(properties), "required": .array(required.map(JSONValue.string)), "additionalProperties": .bool(false)]
    }
}
