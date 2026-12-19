/*
 *  PROJECT ToooT (ToooT_Core)
 *  Modulation routing — patchable source → destination graph evaluated
 *  once per render tick.
 *
 *  Audio routing in ToooT is a fixed shape (channel → bus → master); we
 *  don't generalise it into a graph. But modulation (LFO → cutoff,
 *  envelope → pitch, sidechain → send, MIDI CC → plugin param) is
 *  genuinely a DAG. This module ships the data layer + RT-safe evaluator.
 *
 *  Design:
 *    • `ModBuffer` holds a flat `[Float]` of source values, one slot per
 *      registered source. Read-only on the audio thread; written on the
 *      audio thread by source evaluators (LFO, envelope) before slots
 *      are consumed by destination writes.
 *    • `ModSlot` describes one connection: source index, destination
 *      kind + index, scalar amount.
 *    • `ModSnapshot` is the immutable, atomic-swappable description of
 *      the current routing graph — published from the main thread, read
 *      from the audio thread.
 *
 *  RT safety: evaluation is `@inline(__always)` over a flat `UnsafePointer`,
 *  no allocations, no Swift class touches. Topological ordering is done
 *  at edit time on the main thread.
 */

import Foundation

/// Where a modulation slot writes its value. Keep this list small — every
/// case becomes a switch arm in the hot path.
public enum ModDestination: UInt8, Sendable, Codable {
    case channelVolume   = 1
    case channelPan      = 2
    case channelSend     = 3   // destinationIndex packs (channel * kAuxBusCount + bus)
    case busVolume       = 4
    case masterVolume    = 5
}

/// Where a modulation slot reads its source value from. The source index
/// is an offset into the `ModBuffer`; the kind is metadata so the source
/// evaluator can populate the buffer correctly each tick.
public enum ModSourceKind: UInt8, Sendable, Codable {
    case lfo            = 1   // sin(2π · rate · time)
    case sidechainPeak  = 2   // tracks res.sidechainPeak
    case envelope       = 3   // ADSR drive (pre-baked)
    case midiCC         = 4   // last-seen MIDI CC value
}

/// One modulation source. Multiple slots can reference the same source
/// (e.g. one LFO modulating both cutoff and pan).
public struct ModSource: Sendable, Codable, Hashable {
    public var kind: ModSourceKind
    /// `kind == .lfo`     → rate in Hz (Float bits in `param`).
    /// `kind == .sidechainPeak` → unused.
    /// `kind == .envelope` → take/region ID hash (unused for v1).
    /// `kind == .midiCC`  → CC number (0–127).
    public var param: UInt32
    public init(kind: ModSourceKind, param: UInt32 = 0) {
        self.kind = kind; self.param = param
    }
}

public struct ModSlot: Sendable, Codable, Hashable {
    public var sourceIndex:    Int32
    public var destinationKind: ModDestination
    public var destinationIndex: Int32
    public var amount:         Float
    /// `true` → bipolar [-amount, +amount]; `false` → unipolar [0, amount].
    public var bipolar:        Bool
    public init(sourceIndex: Int32, destinationKind: ModDestination,
                destinationIndex: Int32, amount: Float, bipolar: Bool = false) {
        self.sourceIndex = sourceIndex
        self.destinationKind = destinationKind
        self.destinationIndex = destinationIndex
        self.amount = amount
        self.bipolar = bipolar
    }
}

/// Atomic-swappable description of the modulation graph. Built on the main
/// thread; read on the audio thread. Slots are pre-sorted topologically
/// so a single linear sweep evaluates correctly without recursion.
public final class ModSnapshot: @unchecked Sendable {
    public let sources: [ModSource]
    public let slots:   [ModSlot]
    /// Pre-computed pointer access for the slots — keeps the evaluator
    /// allocation-free. Backed by an explicitly owned raw allocation that is
    /// freed in `deinit`: the previous implementation escaped the base
    /// address of a `withUnsafeBufferPointer` closure, which is formally
    /// undefined the moment the closure returns (the array's buffer is not
    /// guaranteed to outlive it, even for a stored `ContiguousArray`).
    public let slotsPtr: UnsafePointer<ModSlot>?
    private let slotsBacking: UnsafeMutablePointer<ModSlot>?
    private let slotsBackingCount: Int

    public init(sources: [ModSource], slots: [ModSlot]) {
        self.sources = sources
        self.slots = slots
        if slots.isEmpty {
            self.slotsBacking = nil
            self.slotsBackingCount = 0
            self.slotsPtr = nil
        } else {
            let p = UnsafeMutablePointer<ModSlot>.allocate(capacity: slots.count)
            p.initialize(from: slots, count: slots.count)
            self.slotsBacking = p
            self.slotsBackingCount = slots.count
            self.slotsPtr = UnsafePointer(p)
        }
    }

    deinit {
        if let p = slotsBacking {
            p.deinitialize(count: slotsBackingCount)
            p.deallocate()
        }
    }

    public static let empty = ModSnapshot(sources: [], slots: [])
}
