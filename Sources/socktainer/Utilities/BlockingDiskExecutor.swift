import Foundation

/// Runs async work that blocks on the disk for seconds on the queue of the volume copy-ups, so
/// it holds none of the threads Swift's tasks share and keeps to that queue's limit.
final class BlockingDiskExecutor: TaskExecutor {
    static let shared = BlockingDiskExecutor(queue: VolumeCopyUp.copyUpQueue)

    private let queue: OperationQueue

    init(queue: OperationQueue) {
        self.queue = queue
    }

    func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        queue.addOperation { job.runSynchronously(on: self.asUnownedTaskExecutor()) }
    }
}
