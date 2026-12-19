/*
 *  PROJECT ToooT (ToooT_UI)
 *  Copyright (c) 2026 mstits. Released under the MIT License (see LICENSE).
 */

import MetalKit
import ToooT_Core
import ToooT_IO
import CoreGraphics
import Darwin
import SwiftUI
import UniformTypeIdentifiers

#if os(macOS)
import AppKit
#endif

// MARK: - Uniform struct (must match Metal shader layout byte-for-byte)

struct PatternScrollUniforms {
    var fractionalRowOffset: Float
    var currentEngineRow:    Float
    var totalRows:           UInt32
    var totalChannels:       UInt32
    var visibleRows:         UInt32
    var cursorChannel:       UInt32
    var cursorRow:           UInt32
    var cellWidth:           Float
    var cellHeight:          Float
    var channelOffset:       Float
}

// MARK: - Renderer

public final class MetalPatternRenderer: NSObject, MTKViewDelegate, @unchecked Sendable {
    private let device:        MTLDevice
    private let commandQueue:  MTLCommandQueue
    private var pipelineState: MTLRenderPipelineState?
    nonisolated(unsafe) var engineStatePtr: UnsafeMutablePointer<EngineSharedState>?
    private var frontBuffer: MTLBuffer
    private var backBuffer:  MTLBuffer
    private let kTotalRows:    Int = 64
    private let kVisibleRows:  Int = 23
    private let kChannelWidth: CGFloat = 120.0
    nonisolated(unsafe) var cursorX: UInt32 = 0
    nonisolated(unsafe) var cursorY: UInt32 = 0
    nonisolated(unsafe) var horizontalScrollX: Float = 0
    nonisolated(unsafe) var currentPattern: Int = 0
    nonisolated(unsafe) var textureInvalidationTrigger: Int = 0
    nonisolated(unsafe) var eventsPtr: UnsafeMutablePointer<TrackerEvent>?
    /// Renderer-owned copy of the synced pattern's events (64 × kMaxChannels).
    /// The shared slab behind `eventsPtr` is epoch-grace-freed after every
    /// snapshot publish, and a draw that ran between that free and the next
    /// SwiftUI sync would read deallocated memory through the cached pointer —
    /// so packing reads ONLY this private copy, which is never freed while
    /// the renderer lives.
    private let patternCopy: UnsafeMutablePointer<TrackerEvent>
    private let machNumer: Double
    private let machDenom: Double
    private var lastPackedPattern: Int = -1
    private var lastPackedTrigger: Int = -1
    nonisolated(unsafe) private var isPrepared: Bool = false
    nonisolated(unsafe) private var isPacking:  Bool = false

    // ── Tracker grid note entry (all MainActor-only, set by MetalPatternView) ──
    // The Metal grid is the editing surface for the tracker: cursor + keyboard
    // note entry live here because the renderer already knows the grid's cell
    // geometry (the shader's row/channel math). Cursor state itself lives in
    // PlaybackState (cursorX = channel column, cursorY = pattern row) so the
    // uniforms in draw(in:) can highlight it and other tabs can read it.
    weak var editState: PlaybackState?
    weak var editTimeline: Timeline?
    /// Base MIDI note for the Z-key row of the tracker keyboard (C-4 by default).
    /// Shifted ±1 octave with '+' / '-'.
    private var baseOctaveMIDI: Int = 60
    /// Velocity stamped on notes entered from the grid. 1–9 / 0 keys set it
    /// (0.1…0.9 / 1.0) and rewrite any note under the cursor.
    private var entryVelocity: Float = 0.8
    /// Channels addressable by arrow keys / clicks — 16 fit the default
    /// 120-pt cell width on a 1920-pt window; kMaxChannels stays available to
    /// programmatic paths (plugins, JIT shell).
    private static let kAddressableChannels = 16
    /// Tracker keyboard → semitone offset from `baseOctaveMIDI`. Lower rows are
    /// fully chromatic (FastTracker convention); the upper row covers the white
    /// keys only — the digit row is reserved for velocity entry.
    private static let noteKeys: [String: Int] = [
        "z": 0,  "s": 1,  "x": 2,  "d": 3,  "c": 4,  "v": 5,  "g": 6,
        "b": 7,  "h": 8,  "n": 9,  "j": 10, "m": 11, ",": 12,
        "q": 12, "w": 14, "e": 16, "r": 17, "t": 19, "y": 21,
        "u": 23, "i": 24, "o": 26, "p": 28
    ]

    public init?(engineStatePtr: UnsafeMutablePointer<EngineSharedState>?) {
        let device = MTLCreateSystemDefaultDevice()!
        guard let queue = device.makeCommandQueue() else { return nil }
        self.device = device
        self.commandQueue = queue
        self.engineStatePtr = engineStatePtr
        var tbInfo = mach_timebase_info_data_t()
        mach_timebase_info(&tbInfo)
        self.machNumer = Double(tbInfo.numer)
        self.machDenom = Double(tbInfo.denom)
        let bufferSize = 64 * kMaxChannels * MemoryLayout<UInt32>.size
        self.frontBuffer = device.makeBuffer(length: bufferSize, options: .storageModeShared)!
        self.backBuffer  = device.makeBuffer(length: bufferSize, options: .storageModeShared)!
        let copy = UnsafeMutablePointer<TrackerEvent>.allocate(capacity: 64 * kMaxChannels)
        copy.initialize(repeating: .empty, count: 64 * kMaxChannels)
        self.patternCopy = copy
        super.init()
        Task { [weak self] in
            let pso = try? await MetalResourceManager.shared.preparePatternPipeline(pixelFormat: .bgra8Unorm)
            self?.pipelineState = pso
            self?.isPrepared = true
        }
    }

    deinit {
        patternCopy.deinitialize(count: 64 * kMaxChannels)
        patternCopy.deallocate()
    }

    @MainActor
    func syncDisplayState(engineStatePtr: UnsafeMutablePointer<EngineSharedState>?, cursorX: Int, cursorY: Int, horizontalScrollX: Float, currentPattern: Int, textureInvalidationTrigger: Int, eventsPtr: UnsafeMutablePointer<TrackerEvent>) {
        // Snapshot the pattern being synced into renderer-owned memory first:
        // `eventsPtr` is the live main-thread slab here, but it is epoch-grace
        // freed after the NEXT publish, so the draw thread must never follow
        // the cached pointer — it packs from the copy (see packPatternIfNeeded).
        let pattern = currentPattern.clamped(to: 0...99)
        patternCopy.update(from: eventsPtr.advanced(by: pattern * 64 * kMaxChannels),
                           count: 64 * kMaxChannels)
        self.engineStatePtr = engineStatePtr
        self.cursorX = UInt32(cursorX); self.cursorY = UInt32(cursorY)
        self.horizontalScrollX = horizontalScrollX; self.currentPattern = currentPattern
        self.textureInvalidationTrigger = textureInvalidationTrigger; self.eventsPtr = eventsPtr
    }

    // MARK: - Tracker grid input (MainActor only — called from NSView events)

    /// Key handling for the grid. Returns true when the key was consumed;
    /// unhandled keys (Space, ⌘-combos, plain text) fall through to the
    /// responder chain so text fields, ⌘Z undo and ⌘K palette keep working
    /// while the grid is focused. (Space has no transport key equivalent —
    /// a plain-Space menu shortcut would capture spacebar in every text
    /// field — so Space reaches the responder chain unconsumed.)
    @MainActor
    func handleKeyDown(_ event: NSEvent) -> Bool {
        guard let state = editState else { return false }
        // Any ⌘/⌥/⌃ modifier means an app shortcut — never intercept it.
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard mods.subtracting(.capsLock).isEmpty else { return false }

        switch event.keyCode {
        case 123: moveCursor(state, dx: -1); return true   // ←
        case 124: moveCursor(state, dx:  1); return true   // →
        case 125: moveCursor(state, dy:  1); return true   // ↓
        case 126: moveCursor(state, dy: -1); return true   // ↑
        case 36:  moveCursor(state, dy:  1); return true   // Return — tracker "advance"
        case 51, 117: clearCell(state); return true        // ⌫ / ⌦ — clear cell
        default: break
        }

        guard let key = event.charactersIgnoringModifiers?.lowercased(), key.count == 1,
              let ch = key.first else { return false }

        if let digit = ch.wholeNumberValue {
            entryVelocity = digit == 0 ? 1.0 : Float(digit) / 10.0
            applyVelocityUnderCursor(state)
            return true
        }
        switch key {
        case "=", "+": baseOctaveMIDI = min(96, baseOctaveMIDI + 12); return true
        case "-", "_": baseOctaveMIDI = max(24, baseOctaveMIDI - 12); return true
        default: break
        }
        if let semi = Self.noteKeys[key] {
            writeNote(state, midi: (baseOctaveMIDI + semi).clamped(to: 0...127))
            return true
        }
        return false
    }

    /// Click-to-cursor: maps a click in view coordinates onto the grid cell the
    /// shader would draw there (inverse of the uniform math in draw(in:)) and
    /// makes the view first responder so the keyboard follows the mouse.
    @MainActor
    func handleMouseDown(at point: NSPoint, in view: NSView) {
        guard let state = editState else { return }
        let size = view.bounds.size
        guard size.width > 1, size.height > 1 else { return }
        let scale = view.window?.backingScaleFactor ?? 1
        let cellWidthNDC = (120.0 / max(1, size.width * scale)) * 2.0
        let ndcX = (point.x / size.width) * 2.0 - 1.0
        // Inverse of the shader's `ndcLeft = -1 + (ch - channelOffset) * cellWidth`:
        // the clicked channel is floor(channelOffset + (ndcX + 1) / cellWidth).
        // Floor must be taken over the SUM — `floor(scroll) + floor(cell)` (the
        // old double truncation) is one column off whenever the fractional
        // parts of the scroll offset and the in-cell position together carry
        // past the next integer.
        // horizontalScrollX is Float (shader-space), ndcX/cellWidthNDC are
        // CGFloat (view coordinates) — convert the view-space term to Float to
        // match the surrounding shader-math types.
        let ch = Int(state.horizontalScrollX + Float((ndcX + 1.0) / cellWidthNDC))
        let slot = Int((size.height - point.y) / size.height * 23.0)          // 23 visible rows, slot 0 on top
        let engineRow = Int(engineStatePtr?.pointee.currentEngineRow ?? 0)
        let row = ((engineRow - 11 + slot) % 64 + 64) % 64                    // shader: engineRow - visibleRows/2 + slot
        state.cursorX = ch.clamped(to: 0...(Self.kAddressableChannels - 1))
        state.cursorY = row.clamped(to: 0...63)
        state.selectedRow = state.cursorY
    }

    @MainActor
    private func moveCursor(_ state: PlaybackState, dx: Int = 0, dy: Int = 0) {
        state.cursorX = (state.cursorX + dx).clamped(to: 0...(Self.kAddressableChannels - 1))
        state.cursorY = (state.cursorY + dy).clamped(to: 0...63)
        state.selectedRow = state.cursorY
    }

    @MainActor
    private func cellIndex(_ state: PlaybackState) -> Int {
        let ch  = state.cursorX.clamped(to: 0...(kMaxChannels - 1))
        let row = state.cursorY.clamped(to: 0...63)
        // The event slab holds 100 patterns — a currentPattern from an
        // unclamped order-list byte would offset the cell write/read past the
        // allocation, so pin it to the slab before indexing.
        let pattern = state.currentPattern.clamped(to: 0...99)
        return (pattern * 64 + row) * kMaxChannels + ch
    }

    @MainActor
    private func writeNote(_ state: PlaybackState, midi: Int) {
        let freq = Float(440.0 * pow(2.0, (Double(midi) - 69.0) / 12.0))
        state.snapshotForUndo(label: "Note Entry")
        state.sequencerData.events[cellIndex(state)] = TrackerEvent(
            type: .noteOn, channel: UInt8(state.cursorX),
            instrument: UInt8(state.selectedInstrument),
            value1: freq, value2: entryVelocity)
        editTimeline?.publishSnapshot()
        state.textureInvalidationTrigger += 1
        previewNote(freq: freq, state: state)
    }

    @MainActor
    private func clearCell(_ state: PlaybackState) {
        guard state.sequencerData.events[cellIndex(state)].type != .empty else { return }
        state.snapshotForUndo(label: "Clear Cell")
        state.sequencerData.events[cellIndex(state)] = .empty
        editTimeline?.publishSnapshot()
        state.textureInvalidationTrigger += 1
    }

    @MainActor
    private func applyVelocityUnderCursor(_ state: PlaybackState) {
        guard state.sequencerData.events[cellIndex(state)].type == .noteOn else { return }
        state.snapshotForUndo(label: "Velocity")
        state.sequencerData.events[cellIndex(state)].value2 = entryVelocity
        editTimeline?.publishSnapshot()
        state.textureInvalidationTrigger += 1
    }

    /// Audible feedback for grid entry — same routing as
    /// PianoRollView.previewNote: through MIDI2Manager's UI ring when a manager
    /// has ever been wired (SPSC discipline: the engine's eventBuffer must keep
    /// a single producer), direct-push only while this view is provably the
    /// eventBuffer's only producer (no manager has EVER wired). The deferred
    /// noteOff re-checks wiring inside its Task so a manager appearing during
    /// the 150 ms sleep can never turn this view into a second producer — and
    /// when one did appear, the noteOff routes through its UI ring instead of
    /// being dropped (a dropped noteOff leaves a voice ringing forever).
    /// D-60: when a host handle is reachable, the per-instance host route
    /// (`AudioHost.pushUIMIDIEvent`) wins over the process-global statics.
    @MainActor
    private func previewNote(freq: Float, state: PlaybackState) {
        let ch = UInt8(clamping: state.cursorX)
        if let host = editTimeline?.audioHost,
           host.pushUIMIDIEvent(TrackerEvent(type: .noteOn, channel: ch, instrument: UInt8(state.selectedInstrument), value1: freq, value2: entryVelocity)) {
            Task { try? await Task.sleep(nanoseconds: 150_000_000); _ = host.pushUIMIDIEvent(TrackerEvent(type: .noteOff, channel: ch)) }
        } else if let midi = MIDI2Manager.active {
            midi.pushUIEvent(TrackerEvent(type: .noteOn, channel: ch, instrument: UInt8(state.selectedInstrument), value1: freq, value2: entryVelocity))
            Task { try? await Task.sleep(nanoseconds: 150_000_000); midi.pushUIEvent(TrackerEvent(type: .noteOff, channel: ch)) }
        } else if !MIDI2Manager.hasEverWired {
            _ = editTimeline?.audioEngine?.eventBuffer.push(TrackerEvent(type: .noteOn, channel: ch, instrument: UInt8(state.selectedInstrument), value1: freq, value2: entryVelocity))
            Task {
                try? await Task.sleep(nanoseconds: 150_000_000)
                if let midi = MIDI2Manager.active {
                    midi.pushUIEvent(TrackerEvent(type: .noteOff, channel: ch))
                } else if !MIDI2Manager.hasEverWired {
                    _ = editTimeline?.audioEngine?.eventBuffer.push(TrackerEvent(type: .noteOff, channel: ch))
                }
                // (active == nil but hasEverWired == true → the manager went
                // away; still no safe producer, drop the noteOff as before.)
            }
        }
    }

    private func packPatternIfNeeded() {
        // Packs from the renderer-owned snapshot syncDisplayState took of the
        // synced pattern — never from `eventsPtr`, whose slab is grace-freed
        // after every snapshot publish and would read deallocated memory if a
        // draw landed between that free and the next SwiftUI sync.
        let pattern = currentPattern.clamped(to: 0...99); let trigger = textureInvalidationTrigger
        guard !isPacking, (pattern != lastPackedPattern || trigger != lastPackedTrigger) else { return }
        lastPackedPattern = pattern; lastPackedTrigger = trigger; isPacking = true
        let cellPtr = backBuffer.contents().assumingMemoryBound(to: UInt32.self)
        memset(backBuffer.contents(), 0, 64 * kMaxChannels * 4)
        for row in 0..<64 {
            let rowOffset = row * kMaxChannels
            for ch in 0..<kMaxChannels {
                let event = patternCopy[rowOffset + ch]
                if event.type == .empty && event.effectCommand == 0 { continue }
                var note: UInt32 = 0
                if event.type == .noteOn && event.value1 > 0 { note = UInt32(clamping: Int(12.0 * log2(Double(event.value1) / 440.0) + 69.0)) }
                // High bit (31) set means this is a valid cell. 
                // We pack: [31: ActiveFlag, 24-30: EffectParam, 16-23: EffectCmd, 8-15: Instrument, 0-7: Note]
                cellPtr[row * kMaxChannels + ch] = 0x80000000 | note | (UInt32(event.instrument) << 8) | (UInt32(event.effectCommand) << 16) | (UInt32(event.effectParam) << 24)
            }
        }
        let old = frontBuffer; frontBuffer = backBuffer; backBuffer = old; isPacking = false
    }

    public func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}
    public func draw(in view: MTKView) {
        guard isPrepared, let pso = pipelineState, let pass = view.currentRenderPassDescriptor, let cmdBuf = commandQueue.makeCommandBuffer(), let encoder = cmdBuf.makeRenderCommandEncoder(descriptor: pass), let drawable = view.currentDrawable else { return }
        packPatternIfNeeded()
        encoder.setRenderPipelineState(pso)
        var frac: Float = 0; var row: Float = 0
        if let es = engineStatePtr?.pointee {
            row = floor(es.playheadPosition); frac = es.playheadPosition - row
            if es.isPlaying != 0 && es.rowDurationSeconds > 0 && es.fractionalRowHostTime > 0 {
                let elapsed = Float(Double(mach_absolute_time() - es.fractionalRowHostTime) * machNumer / machDenom * 1e-9)
                if elapsed < es.rowDurationSeconds { frac = min(frac + elapsed / es.rowDurationSeconds, 0.9999) }
            }
        }
        var uniforms = PatternScrollUniforms(fractionalRowOffset: frac, currentEngineRow: row, totalRows: 64, totalChannels: UInt32(kMaxChannels), visibleRows: 23, cursorChannel: cursorX, cursorRow: cursorY, cellWidth: Float((120.0 / view.drawableSize.width) * 2.0), cellHeight: 2.0 / 23.0, channelOffset: horizontalScrollX)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<PatternScrollUniforms>.size, index: 0)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<PatternScrollUniforms>.size, index: 0)
        encoder.setFragmentBuffer(frontBuffer, offset: 0, index: 1)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: 24 * kMaxChannels)
        encoder.endEncoding(); cmdBuf.present(drawable); cmdBuf.commit()
    }
}

/// MTKView subclass that turns the tracker grid into a first-class editing
/// surface: it accepts keyboard focus and forwards key/mouse events to the
/// coordinator's note-entry handler. Space is deliberately NOT handled here —
/// a plain-Space menu or view shortcut would capture spacebar in every text
/// field — so Space reaches the responder chain unconsumed.
final class TrackerGridEditView: MTKView {
    var onKeyDown: (@MainActor (NSEvent) -> Bool)?
    var onMouseDown: (@MainActor (NSPoint) -> Void)?

    override var acceptsFirstResponder: Bool { true }

    override func keyDown(with event: NSEvent) {
        if onKeyDown?(event) != true { super.keyDown(with: event) }
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        onMouseDown?(convert(event.locationInWindow, from: nil))
    }
}

public struct MetalPatternView: NSViewRepresentable {
    @Bindable var state: PlaybackState; let host: AudioHost?; let timeline: Timeline?
    public func makeCoordinator() -> MetalPatternRenderer { MetalPatternRenderer(engineStatePtr: nil)! }
    public func makeNSView(context: Context) -> MTKView {
        let v = TrackerGridEditView()
        v.delegate = context.coordinator
        v.device = MTLCreateSystemDefaultDevice()
        v.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1); v.isPaused = false; v.enableSetNeedsDisplay = false; v.preferredFramesPerSecond = 120
        let coordinator = context.coordinator
        v.onKeyDown = { event in coordinator.handleKeyDown(event) }
        v.onMouseDown = { [weak v] point in
            guard let v else { return }
            coordinator.handleMouseDown(at: point, in: v)
        }
        return v
    }
    public func updateNSView(_ nsView: MTKView, context: Context) {
        // Re-bind the edit targets every pass — the coordinator's key/mouse
        // handlers act on the live PlaybackState + Timeline.
        context.coordinator.editState = state
        context.coordinator.editTimeline = timeline
        context.coordinator.syncDisplayState(engineStatePtr: timeline?.audioEngine?.sharedStatePtr, cursorX: state.cursorX, cursorY: state.cursorY, horizontalScrollX: state.horizontalScrollX, currentPattern: state.currentPattern, textureInvalidationTrigger: state.textureInvalidationTrigger, eventsPtr: state.sequencerData.events)
    }
}
