import ContainerResource

/// Compose recreates a container by creating its replacement as `<short id>_<name>`, where
/// the short id is the old container's, then removing the old one and renaming the new one.
enum ComposeReplacement {
    private static let shortIDLength = 12

    static func replacedShortID(inName name: String) -> String? {
        let parts = name.split(separator: "_", maxSplits: 1)
        guard parts.count == 2, parts[0].count == shortIDLength,
            parts[0].allSatisfy({ $0.isHexDigit && !$0.isUppercase })
        else { return nil }
        return String(parts[0])
    }

    static func isReplacement(name: String, of existing: ContainerSnapshot?) -> Bool {
        guard let existing, let shortID = replacedShortID(inName: name) else { return false }
        return DockerContainerID.hexId(for: existing).hasPrefix(shortID)
    }

    /// The names the replacement `name` takes once renamed that a container other than `replaced`
    /// holds. Its rename would fail, and Compose has removed the old container by then.
    static func takenNames(
        name: String, replacing replaced: ContainerSnapshot, dnsNames: RequestedDNSNames,
        attachments: [AttachmentConfiguration], labels: [String: String], containers: [ContainerSnapshot]
    ) -> [String] {
        let heldNames = Set(
            containers.filter { $0.id != replaced.id }.flatMap { $0.configuration.networks.flatMap(canonicalNames) })
        let finalName = String(name.dropFirst(shortIDLength + 1))
        return dnsNames.attachments(attachments, renamedTo: finalName, labels: labels)
            .flatMap(canonicalNames).filter(heldNames.contains)
    }

    private static func canonicalNames(_ attachment: AttachmentConfiguration) -> [String] {
        ([attachment.options.hostname] + attachment.options.aliases).map(AttachmentOptions.canonicalHostname)
    }

    static func takenNamesReason(_ names: [String]) -> String {
        "Conflict. The network names \(names.joined(separator: ", ")) are already in use by another container. "
            + "The container being replaced was left as it is."
    }
}
