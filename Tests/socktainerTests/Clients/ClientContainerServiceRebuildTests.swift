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
}
