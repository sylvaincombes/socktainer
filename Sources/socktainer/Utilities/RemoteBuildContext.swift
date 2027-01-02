import Foundation
import Vapor

/// What a remote build context (`POST /build?remote=<URL>`) turned out to be, told from its
/// first bytes as moby does, not from the URL or the content type.
enum RemoteBuildContext: Equatable {
    /// A tar archive, plain or compressed, to extract as the context.
    case archive
    /// Anything else: a Dockerfile, which is then the whole context.
    case dockerfile

    static func kind(of data: Data) -> RemoteBuildContext {
        let bytes = [UInt8](data.prefix(512))
        let startsWith = { (magic: [UInt8]) in bytes.count >= magic.count && Array(bytes.prefix(magic.count)) == magic }
        // gzip, bzip2, xz, zstd
        if startsWith([0x1f, 0x8b]) || startsWith([0x42, 0x5a, 0x68]) || startsWith([0xfd, 0x37, 0x7a, 0x58, 0x5a, 0x00])
            || startsWith([0x28, 0xb5, 0x2f, 0xfd])
        {
            return .archive
        }
        // A tar header carries "ustar" at offset 257.
        if bytes.count >= 262, Array(bytes[257..<262]) == Array("ustar".utf8) {
            return .archive
        }
        return .dockerfile
    }
}

/// A Git repository given as the build context (`docker build <repository>#<ref>:<directory>`),
/// recognised as moby does (issue #680).
struct GitBuildContext: Equatable {
    let repository: String
    /// A branch, a tag or a commit; nil for the default branch.
    let ref: String?
    /// The directory of the repository to build from; nil for its root.
    let subdirectory: String?

    /// nil when `remote` is not a Git repository: then it is a URL to download.
    init?(remote: String) {
        let parts = remote.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        var repository = parts[0]
        let lowered = repository.lowercased()
        let isWebRepository = (lowered.hasPrefix("http://") || lowered.hasPrefix("https://")) && lowered.hasSuffix(".git")
        guard isWebRepository || lowered.hasPrefix("git://") || lowered.hasPrefix("git@") || lowered.hasPrefix("github.com/") else { return nil }
        if lowered.hasPrefix("github.com/") { repository = "https://" + repository }
        let fragment = (parts.count > 1 ? parts[1] : "").split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        self.repository = repository
        self.ref = fragment.first.flatMap { $0.isEmpty ? nil : $0 }
        self.subdirectory = fragment.count > 1 && !fragment[1].isEmpty ? fragment[1] : nil
    }

    /// Why this context cannot be fetched; nil when it can. Nothing here may be read by `git`
    /// as an option, and the directory stays inside the repository.
    var refusal: String? {
        if repository.hasPrefix("-") || ref?.hasPrefix("-") == true { return "invalid Git repository or ref" }
        if let subdirectory, subdirectory.hasPrefix("/") || subdirectory.split(separator: "/").contains("..") {
            return "the directory \(subdirectory) is outside the repository"
        }
        return nil
    }

    /// The `git` commands that bring the one ref into `directory`, without its history.
    func commands(into directory: String) -> [[String]] {
        [
            ["init", "--quiet", directory],
            ["-C", directory, "fetch", "--quiet", "--depth", "1", "--", repository, ref ?? "HEAD"],
            ["-C", directory, "checkout", "--quiet", "FETCH_HEAD"],
        ]
    }

    /// Fetches the repository into `directory` and returns the directory to build from.
    func fetch(into directory: URL, git: String = "/usr/bin/git") async throws -> URL {
        if let refusal { throw Abort(.badRequest, reason: "unsupported remote build context: \(refusal)") }
        guard FileManager.default.isExecutableFile(atPath: git) else {
            throw Abort(.internalServerError, reason: "building from a Git repository needs git, which was not found at \(git)")
        }
        for arguments in commands(into: directory.path) {
            let failure = try await Self.run(git, arguments)
            if let failure {
                throw Abort(.internalServerError, reason: "error fetching the Git repository \(repository): \(failure)")
            }
        }
        let context = subdirectory.map { directory.appendingPathComponent($0) } ?? directory
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: context.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw Abort(.badRequest, reason: "the directory \(subdirectory ?? "") does not exist in the Git repository \(repository)")
        }
        return context
    }

    /// Runs `git`, never prompting and only over the usual transports; its error output when
    /// it fails, nil when it succeeds.
    private static func run(_ git: String, _ arguments: [String]) async throws -> String? {
        let errors = FileManager.default.temporaryDirectory.appendingPathComponent("git-\(UUID().uuidString).err")
        FileManager.default.createFile(atPath: errors.path, contents: nil)
        defer { try? FileManager.default.removeItem(at: errors) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: git)
        process.arguments = arguments
        process.environment = ProcessInfo.processInfo.environment.merging(
            ["GIT_TERMINAL_PROMPT": "0", "GIT_ALLOW_PROTOCOL": "https:http:git:ssh"]) { _, new in new }
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = try FileHandle(forWritingTo: errors)
        let status: Int32 = try await withCheckedThrowingContinuation { continuation in
            process.terminationHandler = { continuation.resume(returning: $0.terminationStatus) }
            do { try process.run() } catch { continuation.resume(throwing: error) }
        }
        guard status != 0 else { return nil }
        let output = (try? String(contentsOf: errors, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return output.isEmpty ? "git exited with status \(status)" : output
    }
}
