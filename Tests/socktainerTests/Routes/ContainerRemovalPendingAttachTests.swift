import Foundation
import Testing

@testable import socktainer

@Suite("Container removal — waiting attach")
struct ContainerRemovalPendingAttachTests {
    private struct DeleteFailed: Error {}

    private struct WaitingAttach {
        let nativeId: String
        let hexId: String
        let token: UUID
        let pipes: StdioPipes

        init(nativeId: String, createdAt: TimeInterval) async throws {
            self.nativeId = nativeId
            hexId = DockerContainerID.hexId(nativeId: nativeId, createdAt: Date(timeIntervalSince1970: createdAt))
            pipes = try #require(StdioPipes.make(.all))
            token = try #require(await PendingAttachStart.shared.park(containerId: nativeId, hexId: hexId, pipes: pipes))
            #expect(await PendingAttachStart.shared.adopt(containerId: nativeId, token: token))
        }

        var isWaiting: Bool {
            get async { await PendingAttachStart.shared.parkedToken(containerId: nativeId) == token }
        }

        func leave() async {
            _ = await PendingAttachStart.shared.cancel(containerId: nativeId, token: token)
            pipes.closeAll()
        }
    }

    private static func uniqueName(_ prefix: String) -> String { "\(prefix)-\(UUID().uuidString.lowercased())" }

    @Test("delete and prune end the waiting attach, only after a successful delete")
    func removeInstanceEndsAttach() async throws {
        let attach = try await WaitingAttach(nativeId: Self.uniqueName("rm-attach"), createdAt: 100)
        let store = RestartPolicyOverrideStore()

        await #expect(throws: DeleteFailed.self) {
            try await ClientContainerService.removeInstance(hexId: attach.hexId, nativeId: attach.nativeId, store: store) {
                throw DeleteFailed()
            }
        }
        #expect(await attach.isWaiting, "a container that is still there keeps its attach")

        try await ClientContainerService.removeInstance(hexId: attach.hexId, nativeId: attach.nativeId, store: store) {}
        #expect(await attach.isWaiting == false)
        await attach.leave()
    }

    @Test("removing a container leaves the attach of a new container with its name")
    func replacementKeepsAttach() async throws {
        let name = Self.uniqueName("rm-attach-replaced")
        let replacement = try await WaitingAttach(nativeId: name, createdAt: 200)
        let removedHexId = DockerContainerID.hexId(nativeId: name, createdAt: Date(timeIntervalSince1970: 100))

        try await ClientContainerService.removeInstance(
            hexId: removedHexId, nativeId: name, store: RestartPolicyOverrideStore()
        ) {}

        #expect(await replacement.isWaiting)
        await replacement.leave()
    }

    @Test("--rm cleanup ends the waiting attach")
    func autoRemoveEndsAttach() async throws {
        let attach = try await WaitingAttach(nativeId: Self.uniqueName("autorm-attach"), createdAt: 100)

        await ContainerAutoRemoveCleanup.perform(
            hexId: attach.hexId, nativeId: attach.nativeId, fallbackImage: "alpine:3.20", fallbackLabels: [:],
            dnsServer: nil, broadcaster: nil, removeVolumes: { _ in })

        #expect(await attach.isWaiting == false)
        await attach.leave()
    }
}
