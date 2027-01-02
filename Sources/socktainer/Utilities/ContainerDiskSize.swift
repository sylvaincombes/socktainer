import ContainerAPIClient

/// The disk usage of a container, for the `SizeRw` and `SizeRootFs` of `size=true`.
enum ContainerDiskSize {
    /// Nil when Apple Container cannot tell (the container is gone, or the call fails): a list
    /// or an inspect must not fail for a size.
    static func of(
        _ id: String,
        rootfs: ContainerRootfs = .shared,
        bundleUsage: (String) async throws -> UInt64 = { try await ContainerClient().diskUsage(id: $0) }
    ) async -> Int64? {
        guard let bytes = try? await bundleUsage(id) else { return nil }
        return Int64(clamping: bytes + rootfs.ownedAllocatedSize(containerId: id))
    }
}
