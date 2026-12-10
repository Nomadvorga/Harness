import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// File operations are anchored to directory descriptors and never follow symbolic links.
public actor WorkspaceService {
    public enum WorkspaceError: LocalizedError {
        case invalidPath(String)
        case notAFile(String)
        case tooLarge(String)
        case invalidUTF8(String)
        case fileSystem(String, Int32)

        public var errorDescription: String? {
            switch self {
            case .invalidPath(let path): return "Path is outside the workspace or contains a symbolic link: \(path)"
            case .notAFile(let path): return "Not a regular file: \(path)"
            case .tooLarge(let path): return "Text file exceeds the 8 MiB limit: \(path)"
            case .invalidUTF8(let path): return "File is not UTF-8 text: \(path)"
            case .fileSystem(let operation, let code): return "\(operation): \(String(cString: strerror(code)))"
            }
        }
    }

    private let root: URL
    private let rootDescriptor: Int32
    private static let maximumTextBytes = 8 * 1024 * 1024

    public init(root: URL) throws {
        guard root.isFileURL else { throw WorkspaceError.invalidPath(root.absoluteString) }
        let canonical = root.standardizedFileURL.resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: canonical, withIntermediateDirectories: true)
        let descriptor = open(canonical.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw WorkspaceError.fileSystem("Open workspace", errno) }
        self.root = canonical
        self.rootDescriptor = descriptor
    }

    deinit { close(rootDescriptor) }

    public func list(path: String = "") throws -> [WorkspaceEntry] {
        let components = try components(for: path, allowRoot: true)
        let descriptor = try directory(components, create: false)
        guard let stream = fdopendir(descriptor) else {
            let code = errno
            close(descriptor)
            throw WorkspaceError.fileSystem("List directory", code)
        }
        defer { closedir(stream) }
        var entries: [WorkspaceEntry] = []
        errno = 0
        while let entry = readdir(stream) {
            let nameCapacity = MemoryLayout.size(ofValue: entry.pointee.d_name)
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: nameCapacity) {
                    String(cString: $0)
                }
            }
            if name == "." || name == ".." { continue }
            var info = stat()
            guard fstatat(descriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                throw WorkspaceError.fileSystem("Inspect directory entry", errno)
            }
            let kind = info.st_mode & mode_t(S_IFMT)
            // Links and devices are never exposed to the agent.
            guard kind == mode_t(S_IFDIR) || kind == mode_t(S_IFREG) else { continue }
            entries.append(WorkspaceEntry(path: (components + [name]).joined(separator: "/"), isDirectory: kind == mode_t(S_IFDIR)))
            errno = 0
        }
        guard errno == 0 else { throw WorkspaceError.fileSystem("Read directory", errno) }
        return entries.sorted {
            if $0.isDirectory != $1.isDirectory { return $0.isDirectory }
            return $0.path < $1.path
        }
    }

    public func read(path: String) throws -> String {
        let parts = try components(for: path)
        let parent = try directory(Array(parts.dropLast()), create: false)
        defer { close(parent) }
        return try readFile(parent: parent, name: parts.last!, path: path)
    }

    public func write(path: String, content: String) throws -> FileChange {
        let parts = try components(for: path)
        let bytes = Data(content.utf8)
        guard bytes.count <= Self.maximumTextBytes else { throw WorkspaceError.tooLarge(path) }
        let parent = try directory(Array(parts.dropLast()), create: true)
        defer { close(parent) }
        let name = parts.last!
        var info = stat()
        let before: String?
        if fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0 {
            guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else {
                throw WorkspaceError.invalidPath(path)
            }
            before = try readFile(parent: parent, name: name, path: path)
        } else {
            let code = errno
            guard code == ENOENT else { throw WorkspaceError.fileSystem("Inspect file", code) }
            before = nil
        }
        let temporary = ".harness-\(UUID().uuidString).tmp"
        let descriptor = openat(parent, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard descriptor >= 0 else { throw WorkspaceError.fileSystem("Create file", errno) }
        defer {
            close(descriptor)
            unlinkat(parent, temporary, 0)
        }
        try bytes.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                #if canImport(Darwin)
                let count = Darwin.write(descriptor, buffer.baseAddress!.advanced(by: offset), buffer.count - offset)
                #else
                let count = Glibc.write(descriptor, buffer.baseAddress!.advanced(by: offset), buffer.count - offset)
                #endif
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw WorkspaceError.fileSystem("Write file", errno) }
                offset += count
            }
        }
        if before != nil { _ = fchmod(descriptor, info.st_mode & mode_t(0o777)) }
        guard renameat(parent, temporary, parent, name) == 0 else {
            throw WorkspaceError.fileSystem("Replace file", errno)
        }
        return FileChange(path: parts.joined(separator: "/"), before: before, after: content)
    }

    /// Compares and writes within one actor turn, so another workspace operation cannot
    /// replace the file between an editor's stale-snapshot check and its atomic write.
    public func compareAndWrite(path: String, expected: String, content: String) throws -> FileChange {
        let current = try read(path: path)
        guard current.utf8.elementsEqual(expected.utf8) else {
            throw WorkspaceError.fileSystem("File changed since it was read; read it again before editing", EBUSY)
        }
        return try write(path: path, content: content)
    }

    /// Imports a user-selected UTF-8 file, choosing a fresh name to preserve existing files.
    public func importFile(from source: URL) throws -> String {
        guard source.isFileURL else { throw WorkspaceError.invalidPath(source.absoluteString) }
        #if canImport(Darwin)
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        #endif
        let data = try Data(contentsOf: source, options: .mappedIfSafe)
        guard data.count <= Self.maximumTextBytes else { throw WorkspaceError.tooLarge(source.lastPathComponent) }
        guard let content = String(data: data, encoding: .utf8) else { throw WorkspaceError.invalidUTF8(source.lastPathComponent) }
        let original = source.lastPathComponent
        _ = try components(for: original)
        let stem = (original as NSString).deletingPathExtension
        let suffix = (original as NSString).pathExtension
        var candidate = original
        var number = 2
        while true {
            var info = stat()
            if fstatat(rootDescriptor, candidate, &info, AT_SYMLINK_NOFOLLOW) != 0 {
                guard errno == ENOENT else { throw WorkspaceError.fileSystem("Inspect import destination", errno) }
                break
            }
            candidate = "\(stem)-\(number)" + (suffix.isEmpty ? "" : ".\(suffix)")
            number += 1
        }
        return try write(path: candidate, content: content).path
    }

    public func exportURL(path: String) throws -> URL {
        let parts = try components(for: path)
        let parent = try directory(Array(parts.dropLast()), create: false)
        defer { close(parent) }
        let descriptor = try regularFile(parent: parent, name: parts.last!, path: path)
        close(descriptor)
        // Revalidate the pathname as well: exports are URLs consumed outside this actor.
        let url = parts.reduce(root) { $0.appendingPathComponent($1) }
        guard url.resolvingSymlinksInPath().path == url.path,
              root.resolvingSymlinksInPath().path == root.path else { throw WorkspaceError.invalidPath(path) }
        return url
    }

    private func components(for path: String, allowRoot: Bool = false) throws -> [String] {
        guard !path.hasPrefix("/"), !path.contains("\\"), !path.contains("\0") else {
            throw WorkspaceError.invalidPath(path)
        }
        let parts = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard !parts.contains(".."), (allowRoot || !parts.filter({ $0 != "." }).isEmpty) else {
            throw WorkspaceError.invalidPath(path)
        }
        return parts.filter { $0 != "." }
    }

    /// Returns an owned descriptor. Every component is opened without following links.
    private func directory(_ parts: [String], create: Bool) throws -> Int32 {
        // dup() shares the directory offset, which would exhaust subsequent root listings.
        var current = openat(rootDescriptor, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard current >= 0 else { throw WorkspaceError.fileSystem("Open directory", errno) }
        do {
            for part in parts {
                var next = openat(current, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                if next < 0 && errno == ENOENT && create {
                    if mkdirat(current, part, mode_t(0o700)) != 0 && errno != EEXIST {
                        throw WorkspaceError.fileSystem("Create directory", errno)
                    }
                    next = openat(current, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                }
                guard next >= 0 else { throw WorkspaceError.invalidPath(parts.joined(separator: "/")) }
                close(current)
                current = next
            }
            return current
        } catch {
            close(current)
            throw error
        }
    }

    private func regularFile(parent: Int32, name: String, path: String) throws -> Int32 {
        let descriptor = openat(parent, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw WorkspaceError.fileSystem("Open \(path)", errno) }
        var info = stat()
        guard fstat(descriptor, &info) == 0 else {
            let code = errno
            close(descriptor)
            throw WorkspaceError.fileSystem("Inspect file", code)
        }
        guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else {
            close(descriptor)
            throw WorkspaceError.notAFile(path)
        }
        return descriptor
    }

    private func readFile(parent: Int32, name: String, path: String) throws -> String {
        let descriptor = try regularFile(parent: parent, name: name, path: path)
        defer { close(descriptor) }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while true {
            #if canImport(Darwin)
            let count = Darwin.read(descriptor, &buffer, buffer.count)
            #else
            let count = Glibc.read(descriptor, &buffer, buffer.count)
            #endif
            if count < 0 && errno == EINTR { continue }
            guard count >= 0 else { throw WorkspaceError.fileSystem("Read file", errno) }
            if count == 0 { break }
            guard data.count + count <= Self.maximumTextBytes else { throw WorkspaceError.tooLarge(path) }
            data.append(contentsOf: buffer.prefix(count))
        }
        guard let text = String(data: data, encoding: .utf8) else { throw WorkspaceError.invalidUTF8(path) }
        return text
    }
}
