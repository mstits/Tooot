/*
 *  PROJECT ToooT (ToooT_Core)
 *  Real-time-friendly worker pool for parallelizing voice processing inside
 *  the audio render block.
 *
 *  Defaults to off. Opt in by setting `EngineSharedState.realtimeMulticoreEnabled = 1`.
 *  When enabled, AudioRenderNode partitions active voices across this pool's
 *  workers and waits on a single done-semaphore before continuing serial mix-down.
 *
 *  Workers run on `Thread` objects created with
 *  `qualityOfService = .userInteractive`, which the scheduler approximates as
 *  the closest non-realtime priority. Coordination uses Mach-backed
 *  `DispatchSemaphore` — fast under low contention, kernel call only when
 *  blocked. Workers never allocate, never lock anything other than the
 *  go/done semaphores.
 *
 *  The pool is PRE-ARMED (D-56): AudioRenderNode starts it at construction
 *  with the fixed voice-pass body, so the render block never spawns threads
 *  and never assigns a fresh capturing closure — a tick dispatch writes only
 *  the plain `Job` index ranges into pre-allocated slots and signals the go
 *  semaphores. Zero heap allocation per tick.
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
    /// without any explicit locks. This covers both the job ranges and the
    /// per-tick parameters the fixed body reads on the dispatcher's fields.
    private struct Job {
        var startIdx: Int = 0
        var count: Int = 0
    }

    private var workerCount: Int = 0
    private var goSems:  [DispatchSemaphore] = []
    private let doneSem: DispatchSemaphore = DispatchSemaphore(value: 0)
    private var threads: [Thread] = []
    private var jobs:    [Job] = []
    /// The fixed per-index body, stored ONCE at `start(workerCount:body:)` —
    /// it captures only long-lived references, so no per-tick closure (and no
    /// per-tick heap allocation) is ever created on the audio thread.
    private var fixedBody: (@Sendable (Int) -> Void)? = nil
    /// Legacy generic path (V27-era tests, ad-hoc parallelism): holds the
    /// caller-supplied closure across worker calls. The realtime engine path
    /// never touches it — it uses `run(total:)` with the fixed body.
    private var blockBox: BlockBox? = nil
    private var stopRequested: Bool = false

    /// Holds a caller-supplied closure across worker calls for the legacy
    /// `parallelFor` path. Reference type so workers see the same pointer the
    /// dispatcher just wrote.
    private final class BlockBox {
        var callable: (Int) -> Void = { _ in }
    }

    public init() {}

    /// Spin up `n` worker threads with the fixed per-index body. Idempotent —
    /// returns immediately if already started. Called OFF the audio thread
    /// (AudioRenderNode init pre-arms the pool); the render block only ever
    /// calls `run(total:)`.
    public func start(workerCount n: Int, body: @escaping @Sendable (Int) -> Void) {
        guard self.workerCount == 0 else { return }
        guard n > 0 else { return }
        self.workerCount = n
        self.fixedBody = body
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

    /// Legacy start WITHOUT a fixed body: the pool then serves only the
    /// generic `parallelFor` path (`run(total:)` has nothing to dispatch).
    /// Kept for callers that drive the pool through `parallelFor`.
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
        fixedBody = nil
        blockBox = nil
        stopRequested = false
        workerCount = 0
    }

    /// Dispatch [0, total) across the pre-armed pool using the fixed body.
    /// Parameter-carried (D-56): the only per-call work is writing each
    /// worker's plain index range into its pre-allocated `Job` slot — no
    /// closure is created, nothing is heap-allocated. Blocks the caller until
    /// every worker has finished. Falls back to an inline serial loop when
    /// the pool is not started or `total <= 1` — the cheapest correct path.
    public func run(total: Int) {
        guard total > 0 else { return }
        guard workerCount > 0, total > 1, let body = fixedBody else {
            if let body = fixedBody {
                for i in 0..<total { body(i) }
            }
            return
        }
        let n = min(workerCount, total)
        let chunk = (total + n - 1) / n
        for w in 0..<n {
            let s = w * chunk
            jobs[w].startIdx = s
            jobs[w].count = min(chunk, total - s)
            goSems[w].signal()
        }
        for _ in 0..<n { doneSem.wait() }
    }

    /// Legacy generic entry point: partition [0, total) and run `block(idx)`
    /// once per idx, possibly in parallel. Kept for callers that supply their
    /// own closure per call (the realtime engine path uses `run(total:)` —
    /// assigning a fresh capturing closure every audio tick was the D-56
    /// heap allocation this file was restructured to remove). Falls back to a
    /// serial loop when the pool is not started or `total <= 1`.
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
            let job = jobs[w]
            let end = job.startIdx + job.count
            var i = job.startIdx
            if let body = fixedBody {
                while i < end {
                    body(i)
                    i &+= 1
                }
            } else if let box = blockBox {
                while i < end {
                    box.callable(i)
                    i &+= 1
                }
            }
            doneSem.signal()
        }
    }
}
