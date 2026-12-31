import Foundation
import Testing

@testable import socktainer

@Suite("BlockingDiskExecutor — disk work keeps off the shared threads")
struct BlockingDiskExecutorTests {
    @Test("other tasks still run while every shared thread's worth of disk work is blocked")
    func otherTasksRunMeanwhile() async {
        let blocked = ProcessInfo.processInfo.activeProcessorCount * 2
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = blocked
        let executor = BlockingDiskExecutor(queue: queue)
        let diskReady = DispatchSemaphore(value: 0)

        let finished = await withTaskGroup(of: Bool.self) { group in
            for _ in 0..<blocked {
                group.addTask(executorPreference: executor) { Self.waitForDisk(diskReady) }
            }
            await Task { for _ in 0..<blocked { diskReady.signal() } }.value
            return await group.reduce(into: 0) { count, done in count += done ? 1 : 0 }
        }

        #expect(finished == blocked)
    }

    private static func waitForDisk(_ ready: DispatchSemaphore) -> Bool {
        ready.wait(timeout: .now() + 10) == .success
    }
}
