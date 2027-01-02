import ContainerAPIClient
import ContainerizationOS
import Foundation
import Testing

@testable import socktainer

/// Regression tests for socktainer/socktainer#472: attaching to a stopped container used to boot
/// and start it, so attached `docker compose up`, which attaches to every service before starting
/// any, started them all at once and ignored `depends_on`. The attach route now parks its pipes in
/// PendingAttachStart and `POST /start` boots the container with them.
@Suite("PendingAttachStart")
struct PendingAttachStartTests {

    private func makePipes() throws -> StdioPipes {
        try #require(StdioPipes.make(.all))
    }

    private func started(as processId: String) throws -> PendingAttachStart.Started {
        let container = try makeContainerSnapshot(nativeId: "c1", networks: [], labels: [:], status: .stopped)
        return .init(container: container, process: StubProcess(id: processId), codeGeneration: 0)
    }

    @Test("a start that finishes before the attach waits still reaches it")
    func finishBeforeWait() async throws {
        let registry = PendingAttachStart()
        let pipes = try makePipes()
        defer { pipes.closeAll() }
        let token = try #require(await registry.park(containerId: "c1", hexId: "c1-hex", pipes: pipes))
        #expect(await registry.adopt(containerId: "c1", token: token))

        #expect(await registry.claim(containerId: "c1") != nil)
        await registry.finish(containerId: "c1", result: .success(try started(as: "p1")))

        let started = try await registry.waitForStart(containerId: "c1", token: token)
        #expect(started.process.id == "p1")
    }

    @Test("an attach waiting for the start resumes once the start finishes")
    func waitThenFinish() async throws {
        let registry = PendingAttachStart()
        let pipes = try makePipes()
        defer { pipes.closeAll() }
        let token = try #require(await registry.park(containerId: "c1", hexId: "c1-hex", pipes: pipes))
        #expect(await registry.adopt(containerId: "c1", token: token))

        let waiter = Task { try await registry.waitForStart(containerId: "c1", token: token) }
        try await Task.sleep(nanoseconds: 20_000_000)
        #expect(await registry.claim(containerId: "c1") != nil)
        await registry.finish(containerId: "c1", result: .success(try started(as: "p2")))

        #expect(try await waiter.value.process.id == "p2")
    }

    @Test("a failed start ends the waiting attach with an error")
    func failedStart() async throws {
        let registry = PendingAttachStart()
        let pipes = try makePipes()
        defer { pipes.closeAll() }
        let token = try #require(await registry.park(containerId: "c1", hexId: "c1-hex", pipes: pipes))
        #expect(await registry.adopt(containerId: "c1", token: token))

        let waiter = Task { try await registry.waitForStart(containerId: "c1", token: token) }
        try await Task.sleep(nanoseconds: 20_000_000)
        _ = await registry.claim(containerId: "c1")
        await registry.finish(containerId: "c1", result: .failure(StubError()))

        await #expect(throws: StubError.self) { try await waiter.value }
    }

    @Test("a client that leaves before the start gets its pipes back, and the start finds none")
    func cancelBeforeClaim() async throws {
        let registry = PendingAttachStart()
        let pipes = try makePipes()
        defer { pipes.closeAll() }
        let token = try #require(await registry.park(containerId: "c1", hexId: "c1-hex", pipes: pipes))

        let waiter = Task { try await registry.waitForStart(containerId: "c1", token: token) }
        try await Task.sleep(nanoseconds: 20_000_000)

        #expect(await registry.cancel(containerId: "c1", token: token), "the caller owns the pipes and must close them")
        await #expect(throws: PendingAttachStart.WaitError.self) { try await waiter.value }
        #expect(await registry.claim(containerId: "c1") == nil, "a later start must not boot with a departed client's pipes")
    }

    @Test("a client that leaves once the start has taken its pipes does not get them back")
    func cancelAfterClaim() async throws {
        let registry = PendingAttachStart()
        let pipes = try makePipes()
        defer { pipes.closeAll() }
        let token = try #require(await registry.park(containerId: "c1", hexId: "c1-hex", pipes: pipes))
        #expect(await registry.adopt(containerId: "c1", token: token))

        #expect(await registry.claim(containerId: "c1") != nil)
        #expect(await registry.cancel(containerId: "c1", token: token) == false, "the start path owns the pipes now")

        await registry.finish(containerId: "c1", result: .success(try started(as: "p3")))
        #expect(try await registry.waitForStart(containerId: "c1", token: token).process.id == "p3")
    }

    @Test("a second attach to the same stopped container is refused")
    func secondAttachRefused() async throws {
        let registry = PendingAttachStart()
        let first = try makePipes()
        let second = try makePipes()
        defer {
            first.closeAll()
            second.closeAll()
        }

        #expect(await registry.park(containerId: "c1", hexId: "c1-hex", pipes: first) != nil)
        #expect(await registry.park(containerId: "c1", hexId: "c1-hex", pipes: second) == nil)
        #expect(await registry.park(containerId: "c2", hexId: "c2-hex", pipes: second) != nil, "other containers are unaffected")
    }

    @Test("pipes whose stream never started are released, and the container can be attached again")
    func unadoptedEntryReleased() async throws {
        let registry = PendingAttachStart(adoptionTimeoutNs: 50_000_000)
        let pipes = try makePipes()
        let token = try #require(await registry.park(containerId: "c1", hexId: "c1-hex", pipes: pipes))
        await registry.limitAdoption(containerId: "c1", token: token)

        try await Task.sleep(nanoseconds: 200_000_000)

        #expect(await registry.claim(containerId: "c1") == nil, "a start must not boot with pipes nobody reads")
        let again = try makePipes()
        defer { again.closeAll() }
        #expect(await registry.park(containerId: "c1", hexId: "c1-hex", pipes: again) != nil, "a new attach must not get 409")
    }

    @Test("a start that arrives before the stream adopts its pipes waits for it")
    func claimWaitsForAdoption() async throws {
        let registry = PendingAttachStart()
        let pipes = try makePipes()
        defer { pipes.closeAll() }
        let token = try #require(await registry.park(containerId: "c1", hexId: "c1-hex", pipes: pipes))

        let claim = Task { await registry.claim(containerId: "c1") }
        try await Task.sleep(nanoseconds: 20_000_000)
        #expect(await registry.adopt(containerId: "c1", token: token))

        #expect(await claim.value != nil)
    }

    @Test("a start waiting for adoption gets nothing when the entry is released instead")
    func claimGivesUpWhenUnadopted() async throws {
        let registry = PendingAttachStart(adoptionTimeoutNs: 50_000_000)
        let pipes = try makePipes()
        let token = try #require(await registry.park(containerId: "c1", hexId: "c1-hex", pipes: pipes))
        await registry.limitAdoption(containerId: "c1", token: token)

        #expect(await registry.claim(containerId: "c1") == nil)
    }

    @Test("an adopted entry outlives the adoption timeout")
    func adoptedEntryKept() async throws {
        let registry = PendingAttachStart(adoptionTimeoutNs: 50_000_000)
        let pipes = try makePipes()
        defer { pipes.closeAll() }
        let token = try #require(await registry.park(containerId: "c1", hexId: "c1-hex", pipes: pipes))
        await registry.limitAdoption(containerId: "c1", token: token)
        #expect(await registry.adopt(containerId: "c1", token: token))

        try await Task.sleep(nanoseconds: 200_000_000)

        #expect(await registry.claim(containerId: "c1") != nil, "Compose can take minutes to start a dependent service")
    }

    @Test("a start with no attach waiting boots without parked pipes")
    func claimWithoutAttach() async {
        #expect(await PendingAttachStart().claim(containerId: "nobody-attached") == nil)
    }

    @Test("awaitStart releases the parked pipes when the client goes away first")
    func awaitStartClientGone() async throws {
        let id = "pending-attach-gone-\(UUID().uuidString.lowercased())"
        let pipes = try makePipes()
        let token = try #require(await PendingAttachStart.shared.park(containerId: id, hexId: "\(id)-hex", pipes: pipes))

        let process = await PendingAttachStart.awaitStart(containerId: id, token: token, pipes: pipes, clientGone: {})

        // awaitStart closed the pipes it withdrew; a later start finds none to boot with.
        #expect(process == nil)
        #expect(await PendingAttachStart.shared.claim(containerId: id) == nil)
    }

    @Test("awaitStart returns the process once the container is started")
    func awaitStartStarted() async throws {
        let id = "pending-attach-started-\(UUID().uuidString.lowercased())"
        let pipes = try makePipes()
        defer { pipes.closeAll() }
        let token = try #require(await PendingAttachStart.shared.park(containerId: id, hexId: "\(id)-hex", pipes: pipes))

        let starter = Task {
            try await Task.sleep(nanoseconds: 20_000_000)
            _ = await PendingAttachStart.shared.claim(containerId: id)
            await PendingAttachStart.shared.finish(containerId: id, result: .success(try self.started(as: "p4")))
        }
        let started = await PendingAttachStart.awaitStart(
            containerId: id, token: token, pipes: pipes,
            clientGone: { while !Task.isCancelled { try? await Task.sleep(nanoseconds: 10_000_000) } })
        try await starter.value

        #expect(started?.process.id == "p4")
    }

    @Test("removing the container ends its waiting attach and closes its pipes")
    func releaseEndsWaitingAttach() async throws {
        let registry = PendingAttachStart()
        let pipes = try makePipes()
        defer { pipes.closeAll() }
        let output = try nonBlockingDuplicate(of: try #require(pipes.stdout).read)
        defer { close(output) }
        let token = try #require(await registry.park(containerId: "c1", hexId: "c1-hex", pipes: pipes))
        #expect(await registry.adopt(containerId: "c1", token: token))
        let waiter = Task { try await registry.waitForStart(containerId: "c1", token: token) }
        try await Task.sleep(nanoseconds: 20_000_000)

        await registry.release(hexId: "c1-hex")

        #expect(await registry.cancel(containerId: "c1", token: token) == false, "it has already ended")
        await #expect(throws: PendingAttachStart.WaitError.self) { try await waiter.value }
        #expect(isEndOfFile(output))
    }

    @Test("a start waiting for the stream gets nothing once the container is removed")
    func releaseBeforeAdoption() async throws {
        let registry = PendingAttachStart()
        let pipes = try makePipes()
        defer { pipes.closeAll() }
        let token = try #require(await registry.park(containerId: "c1", hexId: "c1-hex", pipes: pipes))
        let claim = Task { await registry.claim(containerId: "c1") }
        try await Task.sleep(nanoseconds: 20_000_000)

        await registry.release(hexId: "c1-hex")

        #expect(await registry.adopt(containerId: "c1", token: token) == false)
        #expect(await claim.value == nil)
    }

    @Test("a removal leaves pipes that a start has taken to that start")
    func releaseAfterClaim() async throws {
        let registry = PendingAttachStart()
        let pipes = try makePipes()
        defer { pipes.closeAll() }
        let token = try #require(await registry.park(containerId: "c1", hexId: "c1-hex", pipes: pipes))
        #expect(await registry.adopt(containerId: "c1", token: token))
        #expect(await registry.claim(containerId: "c1") != nil)

        await registry.release(hexId: "c1-hex")
        await registry.finish(containerId: "c1", result: .failure(StubError()))

        await #expect(throws: StubError.self) { try await registry.waitForStart(containerId: "c1", token: token) }
    }

    @Test("an attach replaces one waiting for another container of the same name only when told to")
    func parkReplacesRemovedContainersAttach() async throws {
        let registry = PendingAttachStart()
        let (old, new) = (try makePipes(), try makePipes())
        defer {
            old.closeAll()
            new.closeAll()
        }
        let oldToken = try #require(await registry.park(containerId: "c1", hexId: "old-hex", pipes: old))
        #expect(await registry.adopt(containerId: "c1", token: oldToken))

        #expect(await registry.park(containerId: "c1", hexId: "new-hex", pipes: new) == nil)
        #expect(await registry.tokenOfAnotherContainer(containerId: "c1", hexId: "old-hex") == nil)
        let leftover = try #require(await registry.tokenOfAnotherContainer(containerId: "c1", hexId: "new-hex"))
        #expect(leftover == oldToken)

        let newToken = try #require(await registry.park(containerId: "c1", hexId: "new-hex", pipes: new, replacing: leftover))

        #expect(await registry.adopt(containerId: "c1", token: newToken))
        await #expect(throws: PendingAttachStart.WaitError.self) {
            try await registry.waitForStart(containerId: "c1", token: oldToken)
        }
    }

    @Test("reusing the old name of a renamed container leaves the attach under its new name")
    func leftoverReleaseSparesRenamedContainer() async throws {
        let registry = PendingAttachStart()
        let (beforeRename, afterRename) = (try makePipes(), try makePipes())
        defer {
            beforeRename.closeAll()
            afterRename.closeAll()
        }
        _ = try #require(await registry.park(containerId: "web", hexId: "renamed-hex", pipes: beforeRename))
        let token = try #require(await registry.park(containerId: "web-old", hexId: "renamed-hex", pipes: afterRename))

        #expect(await registry.claim(containerId: "web", hexId: "new-hex") == nil)

        #expect(await registry.parkedToken(containerId: "web") == nil)
        #expect(await registry.parkedToken(containerId: "web-old") == token)
        await registry.release(hexId: "renamed-hex")
        #expect(await registry.parkedToken(containerId: "web-old") == nil)
    }

    @Test("a client that leaves after a rename gets its pipes back, and a reused name leaves it alone")
    func renameMovesWaitingAttach() async throws {
        let registry = PendingAttachStart()
        let (pipes, other) = (try makePipes(), try makePipes())
        defer {
            pipes.closeAll()
            other.closeAll()
        }
        let token = try #require(await registry.park(containerId: "web", hexId: "web-hex", pipes: pipes))

        await registry.renamed(hexId: "web-hex", to: "web-1")

        #expect(await registry.park(containerId: "web", hexId: "new-hex", pipes: other) != nil, "the old name is free")
        #expect(await registry.adopt(containerId: "web", token: token))
        #expect(await registry.parkedToken(containerId: "web-1") == token)
        #expect(await registry.cancel(containerId: "web", token: token))
        #expect(await registry.parkedToken(containerId: "web-1") == nil)
    }

    @Test("a start does not take the attach of a removed container of the same name")
    func claimSkipsRemovedContainersAttach() async throws {
        let registry = PendingAttachStart()
        let pipes = try makePipes()
        defer { pipes.closeAll() }
        let token = try #require(await registry.park(containerId: "c1", hexId: "old-hex", pipes: pipes))
        #expect(await registry.adopt(containerId: "c1", token: token))

        #expect(await registry.claim(containerId: "c1", hexId: "new-hex") == nil)
        #expect(await registry.parkedToken(containerId: "c1") == nil, "nothing can start it any more")
    }

    private func nonBlockingDuplicate(of handle: FileHandle) throws -> Int32 {
        let duplicate = dup(handle.fileDescriptor)
        try #require(duplicate >= 0)
        _ = fcntl(duplicate, F_SETFL, O_NONBLOCK)
        return duplicate
    }

    private func isEndOfFile(_ descriptor: Int32) -> Bool {
        var byte: UInt8 = 0
        return read(descriptor, &byte, 1) == 0
    }
}

private struct StubError: Error {}

private struct StubProcess: ClientProcess {
    let id: String
    func start() async throws {}
    func resize(_ size: Terminal.Size) async throws {}
    func kill(_ signal: Int32) async throws {}
    func wait() async throws -> Int32 { 0 }
}
