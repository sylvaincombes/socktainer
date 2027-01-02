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
}
