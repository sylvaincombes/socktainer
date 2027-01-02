import ContainerResource
import ContainerizationExtras
import Foundation
import Testing

@testable import socktainer

private let finalName = "shop-db-1"

private func composeLabels(replica: String) -> [String: String] {
    [
        "com.docker.compose.project": "shop",
        "com.docker.compose.service": "db",
        "com.docker.compose.container-number": replica,
    ]
}

private func attachment(
    id: String, hostname: String? = nil, network: String, aliases: [String],
    labels: [String: String], isReplacement: Bool = false
) -> AttachmentConfiguration {
    AttachmentConfiguration(
        network: network,
        options: ContainerCreateRoute.attachmentOptions(
            dnsMode: .appleDNS, dnsDomain: "test", id: id, hostname: "\(id)-unique", requestedHostname: hostname,
            network: network, aliases: aliases, labels: labels, isReplacement: isReplacement))
}

/// The configuration create passes to Apple Container in `apple-dns` mode.
private func createdConfiguration(
    id: String, hostname: String? = nil, networks: [(name: String, aliases: [String])],
    labels: [String: String] = [:], isReplacement: Bool = false
) throws -> ContainerConfiguration {
    var configuration = try makeContainerSnapshot(nativeId: id, networks: [], labels: labels).configuration
    configuration.labels[RequestedDNSNames.label] =
        RequestedDNSNames(dnsMode: .appleDNS, dnsDomain: "test", hostname: hostname, networks: networks)?.labelValue
    configuration.networks = networks.map {
        attachment(id: id, hostname: hostname, network: $0.name, aliases: $0.aliases, labels: labels, isReplacement: isReplacement)
    }
    return configuration
}

private func names(_ configuration: ContainerConfiguration) -> [String: [String]] {
    Dictionary(uniqueKeysWithValues: configuration.networks.map { ($0.network, [$0.options.hostname] + $0.options.aliases) })
}

@Suite("Compose replacement detection")
struct ComposeReplacementTests {
    private let old: ContainerSnapshot
    private let shortID: String

    init() throws {
        old = try makeContainerSnapshot(nativeId: finalName, networks: [], labels: composeLabels(replica: "1"))
        shortID = String(DockerContainerID.hexId(for: old).prefix(12))
    }

    @Test("a name that starts with the existing container's short ID is its replacement")
    func matchingPrefix() {
        #expect(ComposeReplacement.replacedShortID(inName: "\(shortID)_\(finalName)") == shortID)
        #expect(ComposeReplacement.isReplacement(name: "\(shortID)_\(finalName)", of: old))
    }

    @Test("a container that only looks like a replacement is not one")
    func unrelatedContainer() {
        let otherID = shortID == "0123456789ab" ? "ba9876543210" : "0123456789ab"
        #expect(!ComposeReplacement.isReplacement(name: "\(otherID)_\(finalName)", of: old))
        #expect(!ComposeReplacement.isReplacement(name: "\(shortID)_\(finalName)", of: nil))
    }

    @Test(
        "other names carry no replaced ID",
        arguments: ["shop-db-1", "0123456789a_shop-db-1", "0123456789abc_shop-db-1", "0123456789AB_shop-db-1", "0123456789xy_shop-db-1", "0123456789ab_", "0123456789ab"])
    func ordinaryNames(name: String) {
        #expect(ComposeReplacement.replacedShortID(inName: name) == nil)
    }
}

@Suite("DNS names of a renamed container in apple-dns mode")
struct AppleDNSRenameTests {
    private let temporaryName = "0123456789ab_shop-db-1"
    private let networks = [(name: "shop_default", aliases: [finalName, "db"]), (name: "shop_admin", aliases: [finalName, "db", "postgres"])]

    @Test("a replacement registers only its own name, on each network")
    func replacementClaimsNoSharedName() throws {
        let replacement = try createdConfiguration(
            id: temporaryName, hostname: "database", networks: networks, labels: composeLabels(replica: "1"), isReplacement: true)
        #expect(
            names(replacement) == [
                "shop_default": ["0123456789ab_shop-db-1.shop_default.test"],
                "shop_admin": ["0123456789ab_shop-db-1.shop_admin.test"],
            ])
    }

    @Test("a renamed replacement has the names of a container created under the final name", arguments: [nil, "database"])
    func renamedReplacementGetsSharedNames(hostname: String?) throws {
        let labels = composeLabels(replica: "1")
        let replacement = try createdConfiguration(
            id: temporaryName, hostname: hostname, networks: networks, labels: labels, isReplacement: true)
        let direct = try createdConfiguration(id: finalName, hostname: hostname, networks: networks, labels: labels)

        let renamed = ClientContainerService.renamedConfiguration(replacement, to: finalName)

        #expect(names(renamed) == names(direct))
        #expect(names(renamed)["shop_default"]?.contains("db.shop_default.test") == true)
    }

    @Test("a renamed second replica answers to its new name and not to the service name")
    func renamedSecondReplica() throws {
        let replacement = try createdConfiguration(
            id: "0123456789ab_shop-db-2", networks: [(name: "shop_default", aliases: ["shop-db-2", "db"])],
            labels: composeLabels(replica: "2"), isReplacement: true)
        let renamed = ClientContainerService.renamedConfiguration(replacement, to: "shop-db-2")
        #expect(names(renamed) == ["shop_default": ["shop-db-2.shop_default.test"]])
    }

    @Test("docker rename leaves no old name, even when repeated")
    func plainRename() throws {
        let created = try createdConfiguration(id: "postgres-old", networks: [(name: "backend", aliases: ["database"])])
        let once = ClientContainerService.renamedConfiguration(created, to: "postgres-new")
        let twice = ClientContainerService.renamedConfiguration(once, to: "postgres-main")
        #expect(names(once) == ["backend": ["postgres-new.backend.test", "database.backend.test"]])
        #expect(names(twice) == ["backend": ["postgres-main.backend.test", "database.backend.test"]])
    }

    @Test("rename keeps the default network's names, the MAC address and the MTU")
    func unrelatedAttachmentSettingsSurvive() throws {
        let mac = try MACAddress("02:42:ac:11:00:02")
        var created = try createdConfiguration(id: "postgres-old", networks: [(name: "backend", aliases: [])])
        created.networks = [
            AttachmentConfiguration(
                network: "backend", options: AttachmentOptions(hostname: "postgres-old.backend.test", macAddress: mac, mtu: 1400)),
            AttachmentConfiguration(network: "default", options: AttachmentOptions(hostname: "postgres-old-unique")),
        ]
        let renamed = ClientContainerService.renamedConfiguration(created, to: "postgres-new")
        #expect(names(renamed) == ["backend": ["postgres-new.backend.test"], "default": ["postgres-old-unique"]])
        #expect(renamed.networks.first?.options.macAddress == mac)
        #expect(renamed.networks.first?.options.mtu == 1400)
    }

    @Test("a container without the label keeps its attachments and its Docker ID")
    func containerWithoutLabel() throws {
        var created = try createdConfiguration(id: "postgres-old", networks: [(name: "backend", aliases: ["database"])])
        created.labels[RequestedDNSNames.label] = nil
        let renamed = ClientContainerService.renamedConfiguration(created, to: "postgres-new")
        #expect(names(renamed) == names(created))
        #expect(DockerContainerID.hexId(creating: renamed) == DockerContainerID.hexId(creating: created))
    }

    @Test("names are kept only for named networks in apple-dns mode")
    func labelScope() {
        let backend = [(name: "backend", aliases: ["database"])]
        #expect(RequestedDNSNames(dnsMode: .appleDNS, dnsDomain: "test", hostname: nil, networks: backend)?.labelValue != nil)
        #expect(RequestedDNSNames(dnsMode: .socktainerDNS, dnsDomain: "test", hostname: nil, networks: backend) == nil)
        #expect(RequestedDNSNames(dnsMode: .appleDNS, dnsDomain: nil, hostname: nil, networks: backend) == nil)
        #expect(
            RequestedDNSNames(dnsMode: .appleDNS, dnsDomain: "test", hostname: nil, networks: [(name: "default", aliases: [])]) == nil)
    }
}

@Suite("Names a Compose replacement needs that another container holds")
struct ComposeReplacementTakenNamesTests {
    private func snapshot(
        id: String, hostname: String? = nil, aliases: [String], labels: [String: String] = [:], network: String = "shop_default"
    ) throws -> ContainerSnapshot {
        var snapshot = try makeContainerSnapshot(nativeId: id, networks: [], labels: labels)
        snapshot.configuration.networks = [
            attachment(id: id, hostname: hostname, network: network, aliases: aliases, labels: labels)
        ]
        return snapshot
    }

    private func takenNames(
        replica: String = "1", hostname: String? = nil, aliases: [String] = [finalName, "db", "postgres"],
        others: [ContainerSnapshot]
    ) throws -> [String] {
        let labels = composeLabels(replica: replica)
        let name = "shop-db-\(replica)"
        let old = try snapshot(id: name, hostname: hostname, aliases: [name, "db"], labels: labels)
        let replacementName = "\(DockerContainerID.hexId(for: old).prefix(12))_\(name)"
        let networks = [(name: "shop_default", aliases: aliases)]
        let replacement = try createdConfiguration(
            id: replacementName, hostname: hostname, networks: networks, labels: labels, isReplacement: true)
        return ComposeReplacement.takenNames(
            name: replacementName, replacing: old, dnsNames: try #require(RequestedDNSNames(labels: replacement.labels)),
            attachments: replacement.networks, labels: labels, containers: [old] + others)
    }

    @Test("an alias another container holds is reported")
    func aliasHeldByAnotherContainer() throws {
        let analytics = try snapshot(id: "analytics", aliases: ["postgres"])
        #expect(try takenNames(others: [analytics]) == ["postgres.shop_default.test"])
    }

    @Test("a hostname another container holds is reported")
    func hostnameHeldByAnotherContainer() throws {
        let analytics = try snapshot(id: "analytics", aliases: ["database"])
        #expect(try takenNames(hostname: "database", others: [analytics]) == ["database.shop_default.test"])
    }

    @Test("names are compared the way Apple Container compares them")
    func caseInsensitive() throws {
        let analytics = try snapshot(id: "analytics", aliases: ["Postgres.shop_default.test."])
        #expect(try takenNames(others: [analytics]) == ["postgres.shop_default.test"])
    }

    @Test("names held only by the container being replaced are free")
    func namesOfTheReplacedContainer() throws {
        #expect(try takenNames(aliases: [finalName, "db"], others: []).isEmpty)
    }

    @Test("the same alias on another network is free")
    func aliasOnAnotherNetwork() throws {
        let analytics = try snapshot(id: "analytics", aliases: ["postgres"], network: "analytics_default")
        #expect(try takenNames(others: [analytics]).isEmpty)
    }

    @Test("a second replica needs only its own name, not the first one's")
    func secondReplica() throws {
        let first = try snapshot(id: finalName, aliases: [finalName, "db"], labels: composeLabels(replica: "1"))
        #expect(try takenNames(replica: "2", aliases: ["shop-db-2", "db"], others: [first]).isEmpty)
        let squatter = try snapshot(id: "analytics", aliases: ["shop-db-2"])
        #expect(try takenNames(replica: "2", aliases: ["shop-db-2", "db"], others: [first, squatter]) == ["shop-db-2.shop_default.test"])
    }
}
