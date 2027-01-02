import ContainerResource
import Foundation
import os

/// The writable root filesystem socktainer provisions for a never-started container
/// on its first directory or symlink upload, handed to Apple Container through
/// `ContainerCreateOptions.rootFsOverride` so the upload is part of the filesystem
/// the container boots from.
///
/// Apple Container records the override in the container's
/// `runtime-configuration.json`; that record, not a file name, says which file a
/// container owns.
///
/// Each instance provisions in its own state directory: a file being filled is in no record
/// yet, so the startup sweep of another instance would take it for an orphan.
struct ContainerRootfs: Sendable {
    static var shared: ContainerRootfs { configured.withLock { $0 } }

    private static let configured = OSAllocatedUnfairLock(
        initialState: ContainerRootfs(appSupport: AppleContainerTimestampResolver.appSupportURL))

    static func configure(appSupport: URL, stateDirectory: URL) {
        configured.withLock { $0 = ContainerRootfs(appSupport: appSupport, stateDirectory: stateDirectory) }
    }

    let appSupport: URL
    let ownedDirectory: URL

    private static let ownedDirectoryName = "socktainer-rootfs"
    private static let ownedFileExtension = "ext4"

    init(appSupport: URL, stateDirectory: URL? = nil) {
        self.appSupport = appSupport
        ownedDirectory = (stateDirectory ?? appSupport).appendingPathComponent(Self.ownedDirectoryName)
    }

    private var bundlesDirectory: URL {
        appSupport.appendingPathComponent("containers")
    }

    private func bundleDirectory(containerId: String) -> URL {
        bundlesDirectory.appendingPathComponent(containerId)
    }

    private func bundleRootfs(containerId: String) -> URL {
        bundleDirectory(containerId: containerId).appendingPathComponent("rootfs.ext4")
    }

    private func bundleRootfsDescription(containerId: String) -> URL {
        bundleDirectory(containerId: containerId).appendingPathComponent("rootfs.json")
    }

    private func runtimeConfiguration(containerId: String) -> URL {
        bundleDirectory(containerId: containerId).appendingPathComponent("runtime-configuration.json")
    }

    private struct Record: Decodable {
        struct CreateOptions: Decodable {
            let rootFsOverride: Filesystem?
        }
        let options: CreateOptions
    }

    /// Nil when the record is missing, unreadable, or no longer carries the create options.
    private func understoodRecord(containerId: String) -> Record? {
        guard let data = try? Data(contentsOf: runtimeConfiguration(containerId: containerId)) else { return nil }
        return try? JSONDecoder().decode(Record.self, from: data)
    }

    private func ownedOverride(in record: Record) -> Filesystem? {
        guard let override = record.options.rootFsOverride, isOwned(URL(fileURLWithPath: override.source)) else {
            return nil
        }
        return override
    }

    func override(containerId: String) -> Filesystem? {
        understoodRecord(containerId: containerId).flatMap(ownedOverride(in:))
    }

    private struct ImageSnapshotRecord: Decodable {
        let containerRootFilesystem: Filesystem?
    }

    /// The image filesystem Apple Container would clone at first boot.
    func imageSnapshot(containerId: String) -> Filesystem? {
        guard let data = try? Data(contentsOf: runtimeConfiguration(containerId: containerId)),
            let snapshot = try? JSONDecoder().decode(ImageSnapshotRecord.self, from: data).containerRootFilesystem,
            FileManager.default.fileExists(atPath: snapshot.source)
        else { return nil }
        return snapshot
    }

    func ownedPath(containerId: String) -> URL? {
        override(containerId: containerId).map { URL(fileURLWithPath: $0.source) }
    }

    func ownedAllocatedSize(containerId: String) -> UInt64 {
        guard let owned = ownedPath(containerId: containerId),
            let size = try? owned.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize
        else { return 0 }
        return UInt64(size)
    }

    func writablePath(containerId: String) -> URL {
        ownedPath(containerId: containerId) ?? bundleRootfs(containerId: containerId)
    }

    func hasBooted(containerId: String) -> Bool {
        FileManager.default.fileExists(atPath: bundleRootfsDescription(containerId: containerId).path)
            || FileManager.default.fileExists(atPath: bundleRootfs(containerId: containerId).path)
    }

    /// Whichever instance provisioned it: a container is also rebuilt, renamed and deleted
    /// through another one than it was created through.
    private func isOwned(_ file: URL) -> Bool {
        file.deletingLastPathComponent().lastPathComponent == Self.ownedDirectoryName
            && file.pathExtension == Self.ownedFileExtension
    }

    private static let provisionTokenLength = UUID().uuidString.count

    /// Named by Docker ID: a container created again under the same native id has another one,
    /// and a renamed container keeps its own.
    private func newOwnedFile(hexId: String) -> URL {
        ownedDirectory
            .appendingPathComponent("\(hexId)-\(UUID().uuidString.lowercased())")
            .appendingPathExtension(Self.ownedFileExtension)
    }

    private static func hexId(ofOwnedFile file: URL) -> String {
        String(file.deletingPathExtension().lastPathComponent.dropLast(provisionTokenLength + 1))
    }

    private func ownedFiles() -> [URL] {
        let files = (try? FileManager.default.contentsOfDirectory(at: ownedDirectory, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == Self.ownedFileExtension }
    }

    func provision(hexId: String, cloning snapshot: Filesystem, readOnly: Bool) throws -> Filesystem {
        try FileManager.default.createDirectory(at: ownedDirectory, withIntermediateDirectories: true)
        let owned = newOwnedFile(hexId: hexId)
        try Self.cloneOrCopySparsely(snapshot.source, to: owned.path)
        return .block(format: "ext4", source: owned.path, destination: "/", options: readOnly ? ["ro"] : [])
    }

    /// The state directory may be on another volume, where nothing can be cloned. An image is
    /// 512 GB, nearly all holes, which `FileManager` would write out.
    private static func cloneOrCopySparsely(_ source: String, to destination: String) throws {
        let flags = copyfile_flags_t(COPYFILE_ALL | COPYFILE_CLONE | COPYFILE_DATA_SPARSE)
        guard copyfile(source, destination, nil, flags) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    func withProvisionedRootfs(
        hexId: String,
        cloning snapshot: Filesystem,
        readOnly: Bool,
        adopt: (Filesystem) async throws -> Void
    ) async throws {
        let override = try provision(hexId: hexId, cloning: snapshot, readOnly: readOnly)
        do {
            try await adopt(override)
        } catch {
            removeUnlessReferenced(URL(fileURLWithPath: override.source))
            throw error
        }
    }

    /// A create can fail for the caller after Apple Container recorded the container: its
    /// reply was lost. The startup sweep removes a file kept here that nothing references.
    private func removeUnlessReferenced(_ file: URL) {
        guard unreferencedOwnedFiles().contains(where: { $0.lastPathComponent == file.lastPathComponent }) else { return }
        try? FileManager.default.removeItem(at: file)
    }

    /// Resolved before the native delete: the record naming the file goes with the bundle.
    func deleting(containerId: String, by nativeDelete: () async throws -> Void) async throws {
        let owned = ownedPath(containerId: containerId)
        try await nativeDelete()
        if let owned {
            try? FileManager.default.removeItem(at: owned)
        }
    }

    /// Nil when the records cannot be listed: every container's files would look orphaned.
    /// Loose files, such as Finder's `.DS_Store`, are no containers.
    private func recordedContainers() -> [String]? {
        do {
            return try FileManager.default.contentsOfDirectory(at: bundlesDirectory, includingPropertiesForKeys: [.isRegularFileKey])
                .filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) != true }
                .map(\.lastPathComponent)
        } catch CocoaError.fileReadNoSuchFile {
            return []
        } catch {
            return nil
        }
    }

    /// By name, which is unique: a record keeps the path a state directory had before it was moved.
    /// Nil as soon as one record is not understood: its owned file would look orphaned.
    private func referencedOwnedFileNames() -> Set<String>? {
        guard let recordedContainers = recordedContainers() else { return nil }
        var referenced = Set<String>()
        for containerId in recordedContainers {
            guard let record = understoodRecord(containerId: containerId) else { return nil }
            if let override = ownedOverride(in: record) {
                referenced.insert(URL(fileURLWithPath: override.source).lastPathComponent)
            }
        }
        return referenced
    }

    private func unreferencedOwnedFiles() -> [URL] {
        guard let referenced = referencedOwnedFileNames() else { return [] }
        return ownedFiles()
            .filter { !referenced.contains($0.lastPathComponent) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// For a `--rm` container Apple Container reaps itself, record included. Its exit is
    /// observed just before that record goes, so a file not deleted yet is tried again.
    func releaseReaped(hexId: String, retries: Int = 30, retryDelay: Duration = .milliseconds(100)) async {
        var remaining = Set(
            ownedFiles().filter { Self.hexId(ofOwnedFile: $0) == hexId }.map(\.lastPathComponent))
        var attempt = 0
        while !remaining.isEmpty {
            for file in unreferencedOwnedFiles() where remaining.contains(file.lastPathComponent) {
                guard (try? FileManager.default.removeItem(at: file)) != nil else { continue }
                remaining.remove(file.lastPathComponent)
            }
            guard !remaining.isEmpty, attempt < retries, !Task.isCancelled else { return }
            attempt += 1
            try? await Task.sleep(for: retryDelay)
        }
    }

    /// Only safe while no create is in flight: a file provisioned for a create whose
    /// record is not written yet is indistinguishable from an orphan.
    @discardableResult
    func sweep() -> [URL] {
        let orphans = unreferencedOwnedFiles()
        orphans.forEach { try? FileManager.default.removeItem(at: $0) }
        return orphans
    }
}
