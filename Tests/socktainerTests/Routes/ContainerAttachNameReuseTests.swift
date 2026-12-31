import ContainerAPIClient
import ContainerResource
import Foundation
import Testing
import Vapor
import VaporTesting

@testable import socktainer

/// An attach can look its container up, then wait, while the container is removed and its name
/// taken by a new one.
@Suite("Attach — container replaced while the attach was on its way")
struct ContainerAttachNameReuseTests {
    @Test(
        "a late attach to a removed container gets 404 and leaves the new container's attach waiting",
        arguments: [(stdin: "0", staleLookups: 2), (stdin: "1", staleLookups: 2), (stdin: "1", staleLookups: 3)])
    func staleHTTPAttach(stdin: String, staleLookups: Int) async throws {
        let name = Self.uniqueName("late-attach")
        let removed = try Self.snapshot(name, createdAt: 100)
        let current = try Self.snapshot(name, createdAt: 200)
        let newer = try await WaitingAttach(container: current)
        let client = ReplacedContainerClient(removed: removed, current: current, staleLookups: staleLookups)
        try await Self.withAttachApp(client: client) { app in
            let unblock = Self.endAttachThatWaits(for: removed)
            try await app.testing().test(.POST, "/v1.51/containers/\(name)/attach?stream=1&stdout=1&stdin=\(stdin)") { response async in
                #expect(response.status == .notFound)
            }
            unblock.cancel()
        }
        #expect(await newer.isWaiting)
        await newer.leave()
    }

    @Test("a late attach to a container that is gone gets 404 and does not wait")
    func attachToRemovedContainer() async throws {
        let name = Self.uniqueName("late-attach-gone")
        let removed = try Self.snapshot(name, createdAt: 100)
        try await Self.withAttachApp(client: ReplacedContainerClient(removed: removed, current: nil)) { app in
            let unblock = Self.endAttachThatWaits(for: removed)
            try await app.testing().test(.POST, "/v1.51/containers/\(name)/attach?stream=1&stdout=1") { response async in
                #expect(response.status == .notFound)
            }
            unblock.cancel()
        }
        #expect(await PendingAttachStart.shared.parkedToken(containerId: name) == nil)
    }

    @Test("a late WebSocket attach to a removed container is closed and leaves the new container's attach waiting")
    func staleWebSocketAttach() async throws {
        let name = Self.uniqueName("late-ws-attach")
        let removed = try Self.snapshot(name, createdAt: 100)
        let current = try Self.snapshot(name, createdAt: 200)
        let newer = try await WaitingAttach(container: current)
        try await Self.withAttachApp(client: ReplacedContainerClient(removed: removed, current: current)) { app in
            try await app.server.start(address: .hostname("127.0.0.1", port: 0))
            let port = try #require(app.http.server.shared.localAddress?.port)
            let connected = app.eventLoopGroup.any().makePromise(of: WebSocket.self)
            try await WebSocket.connect(
                to: "ws://127.0.0.1:\(port)/v1.51/containers/\(name)/attach/ws?stream=1&stdout=1", on: app.eventLoopGroup
            ) { connected.succeed($0) }.get()
            let socket = try await connected.futureResult.get()

            #expect(try await pollUntil(timeoutSeconds: 5) { socket.isClosed })

            await PendingAttachStart.shared.release(hexId: DockerContainerID.hexId(for: removed))
            #expect(socket.closeCode == .policyViolation)
            try? await socket.close()
            await app.server.shutdown()
        }
        #expect(await newer.isWaiting)
        await newer.leave()
    }

    @Test("an attach to a new container ends the one left by a container removed behind socktainer's back")
    func leftoverAttachReplaced() async throws {
        let name = Self.uniqueName("leftover-attach")
        let current = try Self.snapshot(name, createdAt: 200)
        let leftover = try await WaitingAttach(container: try Self.snapshot(name, createdAt: 100))
        let pipes = try #require(StdioPipes.make(.all))

        let token = try await ContainerAttachRoute.parkForStart(
            container: current, pipes: pipes, client: ReplacedContainerClient(removed: current, current: current))

        #expect(await leftover.isWaiting == false)
        #expect(await PendingAttachStart.shared.cancel(containerId: name, token: token))
        pipes.closeAll()
        await leftover.leave()
    }

    @Test("a second attach to the same container is still refused with 409")
    func secondAttachRefused() async throws {
        let container = try Self.snapshot(Self.uniqueName("second-attach"), createdAt: 100)
        let first = try await WaitingAttach(container: container)
        let pipes = try #require(StdioPipes.make(.all))

        let refusal = await #expect(throws: Abort.self) {
            try await ContainerAttachRoute.parkForStart(
                container: container, pipes: pipes, client: ReplacedContainerClient(removed: container, current: container))
        }

        #expect(refusal?.status == .conflict)
        #expect(await first.isWaiting)
        await first.leave()
    }

    @Test("an attach whose container cannot be looked up again fails and does not wait")
    func failedLookup() async throws {
        let container = try Self.snapshot(Self.uniqueName("lookup-fails"), createdAt: 100)
        let pipes = try #require(StdioPipes.make(.all))

        await #expect(throws: LookupFailed.self) {
            try await ContainerAttachRoute.parkForStart(container: container, pipes: pipes, client: FailingLookupClient())
        }

        #expect(await PendingAttachStart.shared.parkedToken(containerId: container.id) == nil)
        #expect(throws: (any Error).self, "its pipes are closed") { try pipes.stdout?.write.write(contentsOf: Data([0])) }
    }

    @Test("a lookup slower than the adoption limit does not end the attach")
    func slowLookup() async throws {
        let registry = PendingAttachStart(adoptionTimeoutNs: 300_000_000)
        let container = try Self.snapshot("slow-lookup", createdAt: 100)
        let pipes = try #require(StdioPipes.make(.all))
        defer { pipes.closeAll() }

        let token = try await ContainerAttachRoute.parkForStart(
            container: container, pipes: pipes,
            client: ReplacedContainerClient(removed: container, current: container, lookupDelayNs: 900_000_000), registry: registry)

        #expect(await registry.adopt(containerId: container.id, token: token))
    }

    @Test("an attach whose stream never starts is released")
    func streamNeverStarts() async throws {
        let registry = PendingAttachStart(adoptionTimeoutNs: 50_000_000)
        let container = try Self.snapshot("no-stream", createdAt: 100)
        let pipes = try #require(StdioPipes.make(.all))

        _ = try await ContainerAttachRoute.parkForStart(
            container: container, pipes: pipes, client: ReplacedContainerClient(removed: container, current: container), registry: registry)

        #expect(try await pollUntil(timeoutSeconds: 5) { await registry.parkedToken(containerId: container.id) == nil })
    }

    private static func uniqueName(_ prefix: String) -> String { "\(prefix)-\(UUID().uuidString.lowercased())" }

    private static func snapshot(_ name: String, createdAt: Int) throws -> ContainerSnapshot {
        try makeContainerSnapshot(
            nativeId: name, networks: [],
            labels: [AppleContainerTimestampResolver.legacyCreationTimestampLabel: "\(createdAt)"], status: .stopped)
    }

    /// Ends the response of an attach that waits when it should have failed, so that the test
    /// fails instead of hanging.
    private static func endAttachThatWaits(for container: ContainerSnapshot) -> Task<Void, any Error> {
        Task {
            while true {
                try await Task.sleep(nanoseconds: 500_000_000)
                await PendingAttachStart.shared.release(hexId: DockerContainerID.hexId(for: container))
            }
        }
    }

    private static func withAttachApp(
        client: ReplacedContainerClient, test: @escaping (Application) async throws -> Void
    ) async throws {
        try await withApp(configure: { _ in }) { app in
            let router = app.regexRouter(with: app.logger)
            app.setRegexRouter(router)
            router.installMiddleware(on: app)
            try app.register(collection: ContainerAttachRoute(client: client))
            try app.register(collection: ContainerAttachWSRoute(client: client))
            try await test(app)
        }
    }
}

private struct WaitingAttach {
    let containerId: String
    let pipes: StdioPipes
    let token: UUID

    init(container: ContainerSnapshot) async throws {
        containerId = container.id
        pipes = try #require(StdioPipes.make(.all))
        token = try #require(
            await PendingAttachStart.shared.park(
                containerId: container.id, hexId: DockerContainerID.hexId(for: container), pipes: pipes))
        #expect(await PendingAttachStart.shared.adopt(containerId: container.id, token: token))
    }

    var isWaiting: Bool {
        get async { await PendingAttachStart.shared.parkedToken(containerId: containerId) == token }
    }

    func leave() async {
        _ = await PendingAttachStart.shared.cancel(containerId: containerId, token: token)
        pipes.closeAll()
    }
}

/// Returns `removed` to the first `staleLookups` lookups, two of which every attach begins with,
/// then `current`.
private actor ReplacedContainerClient: ClientContainerProtocol {
    private let removed: ContainerSnapshot
    private let current: ContainerSnapshot?
    private let staleLookups: Int
    private let lookupDelayNs: UInt64
    private var lookups = 0

    init(removed: ContainerSnapshot, current: ContainerSnapshot?, staleLookups: Int = 2, lookupDelayNs: UInt64 = 0) {
        self.staleLookups = staleLookups
        self.lookupDelayNs = lookupDelayNs
        self.removed = removed
        self.current = current
    }

    func getContainer(id: String) async throws -> ContainerSnapshot? {
        try await Task.sleep(nanoseconds: lookupDelayNs)
        lookups += 1
        return lookups <= staleLookups ? removed : current
    }

    func list(showAll: Bool, filters: [String: [String]]) async throws -> [ContainerSnapshot] { [] }
    nonisolated func enforceContainerRunning(container: ContainerSnapshot) throws {}
    func start(id: String, detachKeys: String?) async throws {}
    func stop(id: String, signal: String?, timeout: Int?) async throws {}
    func restart(id: String, signal: String?, timeout: Int?) async throws {}
    func kill(id: String, signal: String?) async throws {}
    func delete(id: String) async throws {}
    func wait(id: String, condition: ContainerWaitCondition) async throws -> RESTContainerWait { RESTContainerWait(statusCode: 0) }
    func prune(filters: [String: [String]]) async throws -> (deletedContainers: [String], spaceReclaimed: Int64) { ([], 0) }
}

private struct LookupFailed: Error {}

private struct FailingLookupClient: ClientContainerProtocol {
    func getContainer(id: String) async throws -> ContainerSnapshot? { throw LookupFailed() }
    func list(showAll: Bool, filters: [String: [String]]) async throws -> [ContainerSnapshot] { [] }
    func enforceContainerRunning(container: ContainerSnapshot) throws {}
    func start(id: String, detachKeys: String?) async throws {}
    func stop(id: String, signal: String?, timeout: Int?) async throws {}
    func restart(id: String, signal: String?, timeout: Int?) async throws {}
    func kill(id: String, signal: String?) async throws {}
    func delete(id: String) async throws {}
    func wait(id: String, condition: ContainerWaitCondition) async throws -> RESTContainerWait { RESTContainerWait(statusCode: 0) }
    func prune(filters: [String: [String]]) async throws -> (deletedContainers: [String], spaceReclaimed: Int64) { ([], 0) }
}
