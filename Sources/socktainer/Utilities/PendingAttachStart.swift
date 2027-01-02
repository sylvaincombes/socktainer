import ContainerAPIClient
import ContainerResource
import Foundation
import Logging

/// Holds the stdio of stopped containers that a client attached to before starting them.
///
/// Docker holds an attach to a container that is not running open until the container starts.
/// `docker run` and `docker start -a` attach first and then send `POST /start`, and attached
/// `docker compose up` attaches to every service and then starts each one, in dependency order,
/// with `POST /start`. Apple Container takes a container's stdio when it boots, so the attach
/// route cannot connect pipes to a container that `/start` boots later. Instead it parks its
/// pipes here; `/start` boots the container with them and hands the started process back to
/// the attach stream that is waiting for it.
///
/// The attach route must not boot the container itself. A booted container reports as running,
/// and Compose skips `POST /start` for a running container, so every service would start at
/// attach time, in no particular order, without `/start`'s DNS registration and healthcheck
/// (socktainer/socktainer#472).
///
/// The pipes are parked before the response that streams them is sent, and the code that watches
/// that client for a disconnect only runs once the stream starts. If the client goes away in
/// between, or the TCP upgrade fails, nothing would ever release them. So the stream *adopts* its
/// entry when it starts, `/start` only takes pipes that have been adopted, and an entry nobody
/// adopts in time is released.
actor PendingAttachStart {
    static let shared = PendingAttachStart()

    /// How long a parked entry may wait for its stream to adopt it. Streams adopt within
    /// milliseconds; this only bounds an attach whose response never ran.
    private let adoptionTimeoutNs: UInt64

    init(adoptionTimeoutNs: UInt64 = 10_000_000_000) {
        self.adoptionTimeoutNs = adoptionTimeoutNs
    }

    /// A container started with parked pipes. `container`: with the name it was started
    /// under, which a rename may have changed since the attach. `codeGeneration`: the exit-code
    /// generation the start opened, so a monitor that begins late cannot record over a later
    /// start's code.
    struct Started: Sendable {
        let container: ContainerSnapshot
        let process: ClientProcess
        let codeGeneration: Int
    }

    enum WaitError: Error {
        /// The container was not started with the parked pipes: `/start` failed, or the client
        /// disconnected first.
        case notStarted
    }

    private struct Entry {
        let token: UUID
        let hexId: String
        let pipes: StdioPipes
        var adopted = false
        var adoptionWaiters: [CheckedContinuation<Void, Never>] = []
        var claimed = false
        var result: Result<Started, Error>?
        var waiter: CheckedContinuation<Started, Error>?
    }

    private var entries: [String: Entry] = [:]
    /// The launches under way, by Docker ID, each with the attaches that wait for its end.
    private var launching: [String: [CheckedContinuation<Void, Never>]] = [:]
    private let log = Logger(label: "socktainer.attach.pending")

    /// Parks `pipes` until the container is started. Returns nil when another attach is already
    /// waiting on the same container; Apple Container gives a container one set of stdio.
    /// `hexId` tells the container apart from others with the same name. `leftover`: the attach of
    /// an earlier one (`tokenOfAnotherContainer`), to end first. A launch under way can no longer
    /// take the pipes, so this waits for its end. The caller must then check that the container
    /// has not started, and go on to `limitAdoption` or `cancel`.
    func park(containerId: String, hexId: String, pipes: StdioPipes, replacing leftover: UUID? = nil) async -> UUID? {
        while launching[hexId] != nil {
            await withCheckedContinuation { launching[hexId]?.append($0) }
        }
        if let leftover { endLeftover(containerId: containerId, token: leftover) }
        guard entries[containerId] == nil else { return nil }
        let token = UUID()
        entries[containerId] = Entry(token: token, hexId: hexId, pipes: pipes)
        log.info("[attach] parked stdio for \(containerId) until it is started")
        return token
    }

    func attachesAwaitingLaunch(hexId: String) -> Int { launching[hexId]?.count ?? 0 }

    /// Releases the entry unless a stream adopts it in time. Called once the response is all that
    /// is left to do, so that a slow container lookup does not count.
    func limitAdoption(containerId: String, token: UUID) {
        let timeout = adoptionTimeoutNs
        Task {
            try? await Task.sleep(nanoseconds: timeout)
            await self.releaseIfUnadopted(containerId: containerId, token: token)
        }
    }

    /// Called by the attach stream once it is running and watching its client. False when the
    /// entry is gone because nobody adopted it in time; its pipes are closed by then.
    func adopt(containerId: String, token: UUID) -> Bool {
        let containerId = currentName(of: token, parkedAs: containerId)
        guard var entry = entries[containerId], entry.token == token else { return false }
        entry.adopted = true
        let waiters = entry.adoptionWaiters
        entry.adoptionWaiters = []
        entries[containerId] = entry
        waiters.forEach { $0.resume() }
        return true
    }

    private func releaseIfUnadopted(containerId: String, token: UUID) {
        let containerId = currentName(of: token, parkedAs: containerId)
        guard let entry = entries[containerId], entry.token == token, !entry.adopted, !entry.claimed else { return }
        end(containerId: containerId, entry: entry)
        log.info("[attach] attach stream for \(containerId) never started; released its stdio")
    }

    private func end(containerId: String, entry: Entry) {
        entries.removeValue(forKey: containerId)
        entry.pipes.closeAll()
        entry.waiter?.resume(throwing: WaitError.notStarted)
        entry.adoptionWaiters.forEach { $0.resume() }
    }

    /// Ends the attach waiting for a container that was removed. Pipes that a start has claimed
    /// are left to it: it fails and ends the attach itself.
    func release(hexId: String) {
        for (containerId, entry) in entries where entry.hexId == hexId && !entry.claimed {
            end(containerId: containerId, entry: entry)
            log.info("[attach] \(containerId) was removed before it was started; released its stdio")
        }
    }

    /// Moves the attach waiting for a container that was renamed to its new name, where the next
    /// start looks for it.
    func renamed(hexId: String, to newName: String) {
        guard let (oldName, entry) = entries.first(where: { $0.value.hexId == hexId && !$0.value.claimed }) else { return }
        if let leftover = tokenOfAnotherContainer(containerId: newName, hexId: hexId) {
            endLeftover(containerId: newName, token: leftover)
        }
        guard entries[newName] == nil else { return }
        entries.removeValue(forKey: oldName)
        entries[newName] = entry
    }

    private func currentName(of token: UUID, parkedAs containerId: String) -> String {
        entries.first { $0.value.token == token }?.key ?? containerId
    }

    /// The token of an attach waiting under this name for another container than `hexId`: a newer
    /// one, or an earlier one removed e.g. with Apple's CLI.
    func tokenOfAnotherContainer(containerId: String, hexId: String) -> UUID? {
        guard let entry = entries[containerId], entry.hexId != hexId else { return nil }
        return entry.token
    }

    private func endLeftover(containerId: String, token: UUID) {
        guard let entry = entries[containerId], entry.token == token, !entry.claimed else { return }
        end(containerId: containerId, entry: entry)
        log.info("[attach] \(containerId) is now another container; released the stdio parked for the earlier one")
    }

    /// The token of the attach waiting now, for `claim(containerId:parkedAs:)`.
    func parkedToken(containerId: String) -> UUID? {
        entries[containerId]?.token
    }

    /// Called by the start path before it boots the container. Returns the parked pipes, which
    /// the caller then owns, or nil when no attach is waiting, or, given `parked` (`parkedToken`),
    /// not that one. A start that arrives before the attach stream has adopted its entry waits
    /// for it, so the pipes only go to a container whose output has a reader. Given `hexId`, this
    /// begins a launch, which the caller must end with `launchEnded`.
    func claim(containerId: String, hexId: String? = nil, parkedAs parked: UUID? = nil) async -> StdioPipes? {
        if let hexId {
            launching[hexId, default: []] += []
            if let leftover = tokenOfAnotherContainer(containerId: containerId, hexId: hexId) {
                endLeftover(containerId: containerId, token: leftover)
            }
        }
        guard var entry = entries[containerId], !entry.claimed else { return nil }
        if let parked, entry.token != parked { return nil }
        if !entry.adopted {
            let token = entry.token
            await withCheckedContinuation { continuation in
                entry.adoptionWaiters.append(continuation)
                entries[containerId] = entry
            }
            guard let current = entries[containerId], current.token == token, current.adopted, !current.claimed else {
                return nil
            }
            entry = current
        }
        entry.claimed = true
        entries[containerId] = entry
        return entry.pipes
    }

    /// Called by the start path once its launch has started the container, or failed to.
    func launchEnded(hexId: String) {
        launching.removeValue(forKey: hexId)?.forEach { $0.resume() }
    }

    /// Called by the start path once it has started the container with the claimed pipes, or
    /// failed to. Hands the result to the waiting attach.
    func finish(containerId: String, result: Result<Started, Error>) {
        guard var entry = entries[containerId], entry.claimed else { return }
        if let waiter = entry.waiter {
            entries.removeValue(forKey: containerId)
            waiter.resume(with: result)
        } else {
            entry.result = result
            entries[containerId] = entry
        }
    }

    /// Waits for the container to be started with the pipes parked under `token`.
    func waitForStart(containerId: String, token: UUID) async throws -> Started {
        let containerId = currentName(of: token, parkedAs: containerId)
        guard var entry = entries[containerId], entry.token == token else { throw WaitError.notStarted }
        if let result = entry.result {
            entries.removeValue(forKey: containerId)
            return try result.get()
        }
        return try await withCheckedThrowingContinuation { continuation in
            entry.waiter = continuation
            entries[containerId] = entry
        }
    }

    /// Withdraws pipes parked under `token` because their client or container went away. True
    /// when they were withdrawn before `/start` claimed them, in which case the caller still owns
    /// them and must close them; false when `/start` already took them over, or they are gone.
    func cancel(containerId: String, token: UUID) -> Bool {
        let containerId = currentName(of: token, parkedAs: containerId)
        guard let entry = entries[containerId], entry.token == token, !entry.claimed else { return false }
        entries.removeValue(forKey: containerId)
        entry.waiter?.resume(throwing: WaitError.notStarted)
        entry.adoptionWaiters.forEach { $0.resume() }
        log.info("[attach] withdrew the attach to \(containerId) before it was started; released its stdio")
        return true
    }

    /// Waits for `/start` to start the container with `pipes`, or for the client to go away
    /// first, whichever happens first. `clientGone` returns once the client has disconnected.
    /// Returns nil when the container was not started; the pipes are closed by then.
    static func awaitStart(
        containerId: String,
        token: UUID,
        pipes: StdioPipes,
        clientGone: @escaping @Sendable () async -> Void
    ) async -> Started? {
        guard await shared.adopt(containerId: containerId, token: token) else { return nil }
        let watcher = Task {
            await clientGone()
            if await shared.cancel(containerId: containerId, token: token) {
                pipes.closeAll()
            }
        }
        defer { watcher.cancel() }
        return try? await shared.waitForStart(containerId: containerId, token: token)
    }
}
