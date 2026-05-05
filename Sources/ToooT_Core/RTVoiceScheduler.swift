/*
 *  PROJECT ToooT (ToooT_Core)
 *  Real-time-friendly worker pool for parallelizing voice processing inside
 *  the audio render block.
 *
 *  Defaults to off. Opt in by setting `EngineSharedState.realtimeMulticoreEnabled = 1`.
 *  When enabled, AudioRenderNode partitions active voices across this pool's
 *  workers and waits on a single done-semaphore before continuing serial mix-down.
 *
 *  Workers run on `Thread` objects created at scheduler start with
 *  `qualityOfService = .userInteractive`, which the scheduler approximates as
 *  the closest non-realtime priority. Coordination uses Mach-backed
 *  `DispatchSemaphore` — fast under low contention, kernel call only when
 *  blocked. Workers never allocate, never lock anything other than the
 *  go/done semaphores.
 *
 *  Caveat: this is not the fully Apple-blessed os_workgroup_join path. Until
 *  this opt-in has been validated under stress on multiple Apple Silicon
 *  generations, projects that rely on absolute-lowest-latency live monitoring
 *  should leave `realtimeMulticoreEnabled` at zero.
 */

import Foundation

public final class RTVoiceScheduler: @unchecked Sendable {

    /// One slot per worker. Reads happen on the worker thread; writes happen
    /// on the dispatching thread (audio thread) before signaling the worker's
    /// go-semaphore — so the semaphore ordering establishes happens-before
    /// without any explicit locks.
    private struct Job {
        var startIdx: Int = 0
        var count: Int = 0
    }

    private var workerCount: Int = 0
    private var goSems:  [DispatchSemaphore] = []
    private let doneSem: DispatchSemaphore = DispatchSemaphore(value: 0)
    private var threads: [Thread] = []
    private var jobs:    [Job] = []
    private var blockBox: BlockBox? = nil
    private var stopRequested: Bool = false

    /// Holds the user-supplied closure across worker calls. Reference type so
    /// workers see the same pointer the dispatcher just wrote.
    private final class BlockBox {
        var callable: (Int) -> Void = { _ in }
    }

    public init() {}

    /// Spin up `n` worker threads. Idempotent — returns immediately if already started.
    public func start(workerCount n: Int) {
        guard self.workerCount == 0 else { return }
        guard n > 0 else { return }
        self.workerCount = n
        self.goSems = (0..<n).map { _ in DispatchSemaphore(value: 0) }
        self.jobs   = Array(repeating: Job(), count: n)
        self.blockBox = BlockBox()
        for w in 0..<n {
            let thread = Thread { [weak self] in self?.workerLoop(index: w) }
            thread.qualityOfService = .userInteractive
            thread.name = "ToooT-RT-Voice-\(w)"
            thread.start()
            threads.append(thread)
        }
    }

    /// Tear down the worker pool. Workers see `stopRequested == true` after
    /// their next go-signal and exit. Safe to call multiple times.
    public func stop() {
        guard workerCount > 0 else { return }
        stopRequested = true
        for s in goSems { s.signal() }
        // Drain done signals — each worker signals exactly once on exit.
        for _ in 0..<workerCount { _ = doneSem.wait(timeout: .now() + .seconds(2)) }
        threads.removeAll()
        goSems.removeAll()
        jobs.removeAll()
        blockBox = nil
        stopRequested = false
        workerCount = 0
    }

    /// Partition [0, total) across the worker pool and run `block(idx)` once
    /// per idx, possibly in parallel. Blocks the caller until every worker
    /// has finished. If the pool is not started or `total <= 1`, runs the
    /// loop serially on the calling thread — the cheapest correct fallback.
    public func parallelFor(total: Int, block: @escaping (Int) -> Void) {
        guard workerCount > 0, total > 1, let box = blockBox else {
            for i in 0..<total { block(i) }
            return
        }
        let n = min(workerCount, total)
        let chunk = (total + n - 1) / n
        box.callable = block
        for w in 0..<n {
            let s = w * chunk
            let c = min(chunk, total - s)
            jobs[w].startIdx = s
            jobs[w].count = c
            goSems[w].signal()
        }
        for _ in 0..<n { doneSem.wait() }
    }

    private func workerLoop(index w: Int) {
        while true {
            goSems[w].wait()
            if stopRequested {
                doneSem.signal()
                return
            }
            if let box = blockBox {
                let job = jobs[w]
                let end = job.startIdx + job.count
                var i = job.startIdx
                while i < end {
                    box.callable(i)
                    i &+= 1
                }
            }
            doneSem.signal()
        }
    }
}
