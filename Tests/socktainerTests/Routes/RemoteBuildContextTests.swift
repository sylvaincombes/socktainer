import Foundation
import Logging
import Testing
import Vapor

@testable import socktainer

/// `POST /build?remote=<URL>` fetches its context from the URL (issue #631).
struct RemoteBuildContextTests {
    @Test func aDockerfileIsNotAnArchive() {
        #expect(RemoteBuildContext.kind(of: Data("FROM alpine\nRUN true\n".utf8)) == .dockerfile)
        #expect(RemoteBuildContext.kind(of: Data()) == .dockerfile)
        // Long enough to reach the tar magic's offset, without it.
        #expect(RemoteBuildContext.kind(of: Data(repeating: 0x23, count: 600)) == .dockerfile)
    }

    @Test func aTarIsRecognisedByItsHeader() {
        var header = Data(repeating: 0, count: 512)
        header.replaceSubrange(257..<262, with: Data("ustar".utf8))
        #expect(RemoteBuildContext.kind(of: header) == .archive)
    }

    @Test(arguments: [[0x1f, 0x8b, 0x08], [0x42, 0x5a, 0x68, 0x39], [0xfd, 0x37, 0x7a, 0x58, 0x5a, 0x00], [0x28, 0xb5, 0x2f, 0xfd]] as [[UInt8]])
    func aCompressedArchiveIsRecognisedByItsMagic(magic: [UInt8]) {
        #expect(RemoteBuildContext.kind(of: Data(magic + [0, 0, 0, 0])) == .archive)
    }

    @Test(arguments: ["file:///etc/passwd", "ftp://host/ctx.tar", "not a url", "https://"])
    func onlyAnHttpUrlOfAFileIsFetched(remote: String) async {
        do {
            _ = try await BuildRoute.fetchRemoteContext(remote, logger: Logger(label: "test"))
            Issue.record("expected \(remote) to be refused")
        } catch let abort as Abort {
            #expect(abort.status == .badRequest)
        } catch {
            Issue.record("expected an Abort, got \(error)")
        }
    }

    // MARK: - Git repositories (issue #680)

    @Test func aGitRepositoryIsRecognisedWithItsRefAndDirectory() {
        #expect(GitBuildContext(remote: "https://github.com/org/repo.git") == GitBuildContext(remote: "https://github.com/org/repo.git#"))
        let full = GitBuildContext(remote: "https://github.com/org/repo.git#v1.2:docker/app")
        #expect(full?.repository == "https://github.com/org/repo.git")
        #expect(full?.ref == "v1.2")
        #expect(full?.subdirectory == "docker/app")
        #expect(GitBuildContext(remote: "git://host/repo#main")?.ref == "main")
        #expect(GitBuildContext(remote: "git@github.com:org/repo.git#:sub")?.subdirectory == "sub")
        #expect(GitBuildContext(remote: "git@github.com:org/repo.git#:sub")?.ref == nil)
        #expect(GitBuildContext(remote: "github.com/org/repo")?.repository == "https://github.com/org/repo")
    }

    @Test(arguments: ["https://example.com/Dockerfile", "https://example.com/context.tar.gz", "http://127.0.0.1:8080/repo.github", "ftp://host/repo.git", ""])
    func anythingElseIsNotAGitRepository(remote: String) {
        #expect(GitBuildContext(remote: remote) == nil)
    }

    @Test func onlyTheOneRefIsFetchedAndNothingReadsAsAnOption() {
        let commands = GitBuildContext(remote: "https://github.com/org/repo.git#main")!.commands(into: "/tmp/ctx")
        #expect(commands[1] == ["-C", "/tmp/ctx", "fetch", "--quiet", "--depth", "1", "--", "https://github.com/org/repo.git", "main"])
        #expect(GitBuildContext(remote: "https://github.com/org/repo.git")!.commands(into: "/tmp/ctx")[1].last == "HEAD")
        #expect(GitBuildContext(remote: "https://github.com/org/repo.git#--upload-pack=evil")?.refusal != nil)
        #expect(GitBuildContext(remote: "https://github.com/org/repo.git#main:../../etc")?.refusal != nil)
        #expect(GitBuildContext(remote: "https://github.com/org/repo.git#main:/etc")?.refusal != nil)
        #expect(GitBuildContext(remote: "https://github.com/org/repo.git#main:docker")?.refusal == nil)
    }

    @Test func aMissingGitIsSaidSo() async {
        let context = GitBuildContext(remote: "https://github.com/org/repo.git")!
        do {
            _ = try await context.fetch(into: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString), git: "/nonexistent/git")
            Issue.record("expected the fetch to fail")
        } catch let abort as Abort {
            #expect(abort.reason.contains("needs git"))
        } catch {
            Issue.record("expected an Abort, got \(error)")
        }
    }
}
