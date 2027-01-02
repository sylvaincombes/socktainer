import ContainerResource
import Foundation

/// The DNS names a container was created with in `apple-dns` mode, kept in `label` so a
/// rename can register them again under the new container name.
struct RequestedDNSNames: Codable, Equatable {
    static let label = "socktainer.dns.requested-names"

    let dnsDomain: String
    let hostname: String?
    let aliasesByNetwork: [String: [String]]

    /// Nil when Apple Container's DNS serves none of the container's names.
    init?(dnsMode: DNSMode, dnsDomain: String?, hostname: String?, networks: [(name: String, aliases: [String])]) {
        let namedNetworks = networks.filter { !NetworkAliasDNS.isReservedNetwork($0.name) }
        guard dnsMode == .appleDNS, let dnsDomain, !namedNetworks.isEmpty else { return nil }
        self.dnsDomain = dnsDomain
        self.hostname = hostname
        aliasesByNetwork = Dictionary(namedNetworks.map { ($0.name, $0.aliases) }, uniquingKeysWith: { first, _ in first })
    }

    init?(labels: [String: String]) {
        guard let value = labels[Self.label],
            let names = try? JSONDecoder().decode(Self.self, from: Data(value.utf8))
        else { return nil }
        self = names
    }

    var labelValue: String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return (try? encoder.encode(self)).flatMap { String(data: $0, encoding: .utf8) }
    }

    func attachments(_ current: [AttachmentConfiguration], renamedTo id: String, labels: [String: String]) -> [AttachmentConfiguration] {
        current.map { attachment in
            guard let aliases = aliasesByNetwork[attachment.network] else { return attachment }
            let names = ContainerCreateRoute.attachmentOptions(
                dnsMode: .appleDNS, dnsDomain: dnsDomain, id: id, hostname: attachment.options.hostname,
                requestedHostname: hostname, network: attachment.network, aliases: aliases, labels: labels)
            return AttachmentConfiguration(
                network: attachment.network,
                options: AttachmentOptions(
                    hostname: names.hostname, macAddress: attachment.options.macAddress,
                    mtu: attachment.options.mtu, aliases: names.aliases))
        }
    }
}
