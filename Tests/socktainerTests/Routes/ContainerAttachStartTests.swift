import ContainerAPIClient
import ContainerResource
import ContainerizationOS
import Foundation
import Testing
import Vapor
import VaporTesting

@testable import socktainer

@Suite("Attach — the run a waiting attach gets")
struct ContainerAttachStartTests {
    @Test("an attach gets the output of a container renamed before its start", arguments: ["0", "1"])
    func renamedBeforeStart(stdin: String) async throws {
        let host = try ContainerHost(name: Self.uniqueName("web"))
        let newName = Self.uniqueName("web-1")

        let output = try await Self.attach(to: host, stdin: stdin) {
            await host.rename(to: newName)
            try await host.start()
        }

        #expect(output.contains("ready"))
        #expect(await ContainerExitCodeStore.shared.get(id: newName) == 0, "recorded for the name it ran under")
    }

    @Test("an attach by name reports the exit with the Docker ID", arguments: ["0", "1"])
    func attachByName(stdin: String) async throws {
        let name = Self.uniqueName("worker")
        let host = try ContainerHost(name: name)
        let broadcaster = EventBroadcaster()

        let output = try await Self.attach(to: host, stdin: stdin, broadcaster: broadcaster) { try await host.start() }

        #expect(output.contains("ready"))
        #expect(await broadcaster.emittedRecently(id: host.hexId, action: "die", within: 60))
        #expect(await !broadcaster.emittedRecently(id: name, action: "die", within: 60))
    }

    @Test("a WebSocket attach by name reports the exit with the Docker ID")
    func webSocketAttachByName() async throws {
        let name = Self.uniqueName("ws-worker")
        let host = try ContainerHost(name: name)
        let broadcaster = EventBroadcaster()
        try await Self.withAttachApp(client: HostClient(host: host), broadcaster: broadcaster) { app in
            try await app.server.start(address: .hostname("127.0.0.1", port: 0))
            let port = try #require(app.http.server.shared.localAddress?.port)
            let connected = app.eventLoopGroup.any().makePromise(of: WebSocket.self)
            try await WebSocket.connect(
                to: "ws://127.0.0.1:\(port)/v1.51/containers/\(name)/attach/ws?stream=1&stdout=1", on: app.eventLoopGroup
            ) { connected.succeed($0) }.get()
            let socket = try await connected.futureResult.get()
            #expect(try await pollUntil(timeoutSeconds: 30) { await PendingAttachStart.shared.parkedToken(containerId: name) != nil })

            try await host.start()

            #expect(try await pollUntil(timeoutSeconds: 10) { socket.isClosed })
            await app.server.shutdown()
        }
        #expect(await broadcaster.emittedRecently(id: host.hexId, action: "die", within: 60))
        #expect(await !broadcaster.emittedRecently(id: name, action: "die", within: 60))
    }

    @Test("an attach that comes after the start does not wait for the next one")
    func startedBefore() async throws {
        let host = try ContainerHost(name: Self.uniqueName("started-before"))
        let stopped = await host.container
        let exit = Gate()
        try await host.start(exit: exit)

        await Self.expectRefusedAsRunning { try await Self.park(stopped, on: host) }
        await exit.open()
    }

    @Test("an attach that comes during a start does not wait for the next one")
    func duringStart() async throws {
        let host = try ContainerHost(name: Self.uniqueName("during-start"))
        let stopped = await host.container
        let (launch, exit) = (Gate(), Gate())
        let start = Task { try await host.start(launch: launch, exit: exit) }
        try #require(try await pollUntil(timeoutSeconds: 30) { await launch.reached })

        let attach = Task { try await Self.park(stopped, on: host) }
        try #require(try await pollUntil(timeoutSeconds: 30) { await PendingAttachStart.shared.attachesAwaitingLaunch(hexId: host.hexId) == 1 })
        await launch.open()
        try await start.value

        await Self.expectRefusedAsRunning { try await attach.value }
        await exit.open()
    }

    @Test("an attach that comes during a start that fails waits for the next one")
    func duringFailedStart() async throws {
        let host = try ContainerHost(name: Self.uniqueName("failed-start"))
        let stopped = await host.container
        let launch = Gate()
        let start = Task { try await host.start(launch: launch, failing: true) }
        try #require(try await pollUntil(timeoutSeconds: 30) { await launch.reached })

        let attach = Task { try await Self.park(stopped, on: host) }
        try #require(try await pollUntil(timeoutSeconds: 30) { await PendingAttachStart.shared.attachesAwaitingLaunch(hexId: host.hexId) == 1 })
        await launch.open()
        await #expect(throws: ClientContainerError.self) { try await start.value }

        let token = try await attach.value
        #expect(await PendingAttachStart.shared.parkedToken(containerId: stopped.id) == token)
        await PendingAttachStart.shared.release(hexId: host.hexId)
    }

    @Test("an attach keeps waiting when its container is renamed just before or after it parks", arguments: [0, 1])
    func renamedWhileParking(lookupsBeforeRename: Int) async throws {
        let host = try ContainerHost(name: Self.uniqueName("renamed-while-parking"))
        let found = await host.container
        let newName = Self.uniqueName("renamed")
        if lookupsBeforeRename == 0 { await host.rename(to: newName) }
        let client = LookupClient { lookup, reference in
            if lookup == lookupsBeforeRename { await host.rename(to: newName) }
            return await host.lookup(reference)
        }

        let token = try await ContainerAttachRoute.parkForStart(
            container: found, pipes: try #require(StdioPipes.make(.all)), client: client)

        #expect(await PendingAttachStart.shared.parkedToken(containerId: newName) == token)
        await PendingAttachStart.shared.release(hexId: host.hexId)
    }

    @Test("an attach to a container that starts and is then replaced does not reach the new one")
    func replacedAfterStart() async throws {
        let name = Self.uniqueName("replaced-after-start")
        let (old, new) = (try Self.snapshot(name, createdAt: 100), try Self.snapshot(name, createdAt: 200))
        var started = old
        started.status = .running
        let client = LookupClient { [started] lookup, reference in
            switch lookup {
            case 1, 2: old
            case 3: started
            default: reference == name ? new : nil
            }
        }
        let unblock = Task {
            while true {
                try await Task.sleep(nanoseconds: 500_000_000)
                await PendingAttachStart.shared.release(hexId: DockerContainerID.hexId(for: new))
            }
        }
        defer { unblock.cancel() }
        try await Self.withAttachApp(client: client) { app in
            try await app.testing().test(.POST, "/v1.51/containers/\(name)/attach?stream=1&stdout=1") { response async in
                #expect(response.status == .notFound)
            }
        }
    }

    fileprivate static func snapshot(_ name: String, createdAt: Int) throws -> ContainerSnapshot {
        try makeContainerSnapshot(
            nativeId: name, networks: [], labels: [AppleContainerTimestampResolver.legacyCreationTimestampLabel: "\(createdAt)"],
            status: .stopped)
    }

    private static func withAttachApp(
        client: any ClientContainerProtocol, broadcaster: EventBroadcaster = EventBroadcaster(),
        test: @escaping (Application) async throws -> Void
    ) async throws {
        try await withApp(configure: { _ in }) { app in
            let router = app.regexRouter(with: app.logger)
            app.setRegexRouter(router)
            router.installMiddleware(on: app)
            app.storage[EventBroadcasterKey.self] = broadcaster
            try app.register(collection: ContainerAttachRoute(client: client))
            try app.register(collection: ContainerAttachWSRoute(client: client))
            try await test(app)
        }
    }

    private static func uniqueName(_ prefix: String) -> String { "\(prefix)-\(UUID().uuidString.lowercased())" }

    private static func park(_ container: ContainerSnapshot, on host: ContainerHost) async throws -> UUID {
        let token = try await ContainerAttachRoute.parkForStart(
            container: container, pipes: try #require(StdioPipes.make(.all)), client: HostClient(host: host))
        return token
    }

    private static func expectRefusedAsRunning(_ attach: () async throws -> UUID) async {
        let error = await #expect(throws: (any Error).self) { try await attach() }
        #expect((error as? any AbortError)?.status == .conflict)
    }

    /// The output of an attach by name, `whenWaiting` having run once it waits. One that is never
    /// served is ended, so that the test fails instead of hanging.
    private static func attach(
        to host: ContainerHost, stdin: String, broadcaster: EventBroadcaster = EventBroadcaster(),
        whenWaiting: @escaping @Sendable () async throws -> Void
    ) async throws -> String {
        let name = await host.container.id
        let served = Task {
            try #require(try await pollUntil(timeoutSeconds: 30) { await PendingAttachStart.shared.parkedToken(containerId: name) != nil })
            try await whenWaiting()
        }
        let unblock = Task {
            try await served.value
            try await Task.sleep(nanoseconds: 3_000_000_000)
            await PendingAttachStart.shared.release(hexId: host.hexId)
        }
        defer { unblock.cancel() }
        var output = ""
        try await withAttachApp(client: HostClient(host: host), broadcaster: broadcaster) { app in
            try await app.testing().test(.POST, "/v1.51/containers/\(name)/attach?stream=1&stdout=1&stdin=\(stdin)") { response async in
                output = response.body.string
            }
        }
        try await served.value
        return output
    }
}

/// Holds whoever waits until opened.
private actor Gate {
    private(set) var reached = false
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        reached = true
        if !opened { await withCheckedContinuation { waiters.append($0) } }
    }

    func open() {
        opened = true
        waiters.forEach { $0.resume() }
        waiters = []
    }
}

private struct LaunchRefused: Error {}

/// Apple's service with one container, whose process prints "ready".
private actor ContainerHost {
    private(set) var container: ContainerSnapshot
    nonisolated let hexId: String

    init(name: String) throws {
        container = try ContainerAttachStartTests.snapshot(name, createdAt: 100)
        hexId = DockerContainerID.hexId(for: container)
    }

    func lookup(_ reference: String) -> ContainerSnapshot? { reference == container.id || reference == hexId ? container : nil }

    func rename(to name: String) async {
        container.configuration.labels[DockerContainerID.idSeedLabel] = container.id
        container.configuration.id = name
        await PendingAttachStart.shared.renamed(hexId: hexId, to: name)
    }

    fileprivate func setStatus(_ status: RuntimeStatus) {
        container.status = status
        if status == .running { container.startedDate = Date() }
    }

    nonisolated func start(launch: Gate? = nil, exit: Gate? = nil, failing: Bool = false) async throws {
        let name = await container.id
        let steps = ContainerStartSteps(
            lookup: { await self.lookup(name) },
            prepare: { _ in },
            bootstrap: { stdio in
                try stdio[1]?.write(contentsOf: Data("ready\n".utf8))
                for end in stdio { try end?.close() }
                return InitProcess(host: self, exit: exit)
            },
            beforeStart: { _ in
                await launch?.wait()
                if failing { throw LaunchRefused() }
            },
            waitForExit: { _ in 0 },
            retryDelayNs: 0,
            admission: VMLifecycleAdmission(limit: 1))
        _ = try await ClientContainerService.startSerialized(id: name, hexId: hexId, reason: .user, attach: nil, steps: steps)
    }
}

private struct InitProcess: ClientProcess {
    let id = "init"
    let host: ContainerHost
    let exit: Gate?

    func start() async throws { await host.setStatus(.running) }
    func resize(_ size: ContainerizationOS.Terminal.Size) async throws {}
    func kill(_ signal: Int32) async throws {}
    func wait() async throws -> Int32 {
        await exit?.wait()
        await host.setStatus(.stopped)
        return 0
    }
}

private struct HostClient: ClientContainerProtocol {
    let host: ContainerHost

    func getContainer(id: String) async throws -> ContainerSnapshot? { await host.lookup(id) }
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

/// Answers each lookup with `answer`, given its number, from 1, and the reference.
private actor LookupClient: ClientContainerProtocol {
    private let answer: @Sendable (Int, String) async -> ContainerSnapshot?
    private var lookups = 0

    init(answer: @escaping @Sendable (Int, String) async -> ContainerSnapshot?) { self.answer = answer }

    func getContainer(id: String) async throws -> ContainerSnapshot? {
        lookups += 1
        return await answer(lookups, id)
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
