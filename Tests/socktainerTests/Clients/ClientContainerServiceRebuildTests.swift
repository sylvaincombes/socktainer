import ContainerResource
import Foundation
import Testing

@testable import socktainer

@Suite("ClientContainerService — a container rebuilt before its first start")
struct ClientContainerServiceRebuildTests {
    @Test("a rebuild keeps the Docker ID of a container created outside socktainer")
    func rebuildKeepsDockerId() throws {
        let native = try makeContainerSnapshot(nativeId: "orders", networks: [], labels: [:])
        let created = Date(timeIntervalSince1970: 1_766_500_000.25)

        let rebuilt = ContainerSnapshot(
            configuration: ClientContainerService.pinningCreation(native, creationDate: { _ in created }), status: .stopped, networks: [])

        #expect(DockerContainerID.hexId(for: rebuilt) == DockerContainerID.hexId(nativeId: "orders", createdAt: created))
    }

    @Test("an upload is refused once its container was replaced or started")
    func uploadTargetMustBeUnchanged() throws {
        let target = try orders(createdAt: "1766500000.25")
        let hexId = DockerContainerID.hexId(for: target)
        let replacement = try orders(createdAt: "1766500042.75")
        let started = ContainerSnapshot(configuration: target.configuration, status: .running, networks: [])

        #expect(throws: Never.self) {
            try ClientContainerService.requireStillStopped(
                ContainerSnapshot(configuration: target.configuration, status: .stopped, networks: []), hexId: hexId)
        }
        #expect {
            try ClientContainerService.requireStillStopped(replacement, hexId: hexId)
        } throws: { error in
            guard case ClientArchiveError.containerNotFound = error else { return false }
            return true
        }
        #expect {
            try ClientContainerService.requireStillStopped(started, hexId: hexId)
        } throws: { error in
            guard case ClientArchiveError.operationFailed = error else { return false }
            return true
        }
    }

    @Test("a create whose reply was lost counts as done, so no second container gets the same rootfs")
    func lostCreateReplyCountsAsCreated() async throws {
        let created = try orders(createdAt: "1766500000.25")

        try await ClientContainerService.create(hexId: DockerContainerID.hexId(for: created)) {
            throw ReplyLost()
        } lookup: {
            created
        }
    }

    @Test("a create that left no container, or found another one under its name, still fails")
    func failedCreateIsReported() async throws {
        let hexId = DockerContainerID.hexId(for: try orders(createdAt: "1766500000.25"))
        let other = try orders(createdAt: "1766500042.75")

        for lookup in [{ nil }, { other }, { throw ClientContainerError.notFound(id: "orders") }] as [@Sendable () async throws -> ContainerSnapshot?] {
            await #expect(throws: ReplyLost.self) {
                try await ClientContainerService.create(hexId: hexId, by: { throw ReplyLost() }, lookup: lookup)
            }
        }
    }

    private struct ReplyLost: Error {}

    private func orders(createdAt: String) throws -> ContainerSnapshot {
        try makeContainerSnapshot(
            nativeId: "orders", networks: [], labels: [AppleContainerTimestampResolver.legacyCreationTimestampLabel: createdAt])
    }
}
