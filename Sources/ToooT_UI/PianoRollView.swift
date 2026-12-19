/*
 *  PROJECT ToooT (ToooT_UI)
 *  Copyright (c) 2026 mstits. Released under the MIT License (see LICENSE).
 *  Piano Roll Editor — High-Density MIDI Grid.
 */

import SwiftUI
import ToooT_Core
import ToooT_IO

public struct PianoRollView: View {
    @Bindable var state: PlaybackState
    let timeline: Timeline?

    @State private var dragIsErasing: Bool = false
    @State private var dragLastCol: Int = -1
    @State private var dragLastNote: Int = -1
    /// Expression lane selection — which CC is visible under the note grid.
    @State private var selectedCC: CCLane = .velocity
    @State private var ccDragLastCol: Int = -1

    public init(state: PlaybackState, timeline: Timeline? = nil) {
        self.state = state
        self.timeline = timeline
    }

    private let noteHeight: CGFloat = 14.0
    private let kCols: Int = 64
    private let ccLaneHeight: CGFloat = 70
    /// Velocity written on every newly-created noteOn. The engine reads
    /// `value2 >= 0` as the voice velocity (a 0 velocity ramps the voice gain
    /// to silence — SynthVoice.trigger), and only `value2 < 0` means "use the
    /// instrument's defaultVolume". TrackerEvent's memberwise default is 0, so
    /// every noteOn construction MUST pass an explicit velocity.
    private let defaultNoteVelocity: Float = 0.8

    /// Expression lanes: velocity is read/written on each note directly; CC lanes
    /// (modulation, pan, brightness) persist in `PlaybackState.ccLanes`,
    /// keyed "pat.<pattern>.ch.<channel>.cc.<cc>", so they round-trip
    /// through .mad's TOOO payload. Velocity and pitch bend are per-event
    /// slab fields, not lanes; the CC-number cases are the lane-backed ones.
    public enum CCLane: String, CaseIterable, Identifiable {
        case velocity = "Velocity"
        case modWheel = "Mod (CC1)"
        case expression = "Expression (CC11)"
        case pan = "Pan (CC10)"
        case pitchBend = "Pitch Bend"
        public var id: String { rawValue }
        public var ccNumber: Int? {
            switch self { case .velocity, .pitchBend: return nil
                          case .modWheel: return 1
                          case .expression: return 11
                          case .pan: return 10 }
        }
    }

    public var body: some View {
        ZStack {
            StudioTheme.industrialGlow().ignoresSafeArea()
            
            VStack(spacing: 0) {
                // Toolbar for Piano Roll
                HStack {
                    Label("PIANO ROLL", systemImage: "pianokeys").font(.system(size: 10, weight: .black, design: .monospaced)).foregroundColor(.blue)
                    Spacer()
                    HStack(spacing: 12) {
                        Text("Zoom").font(.system(size: 8, weight: .bold)).foregroundColor(.gray)
                        Slider(value: $state.xZoom, in: 1.0...10.0).frame(width: 100).controlSize(.mini)
                    }
                    Divider().frame(height: 12).padding(.horizontal, 8)
                    Text("CH \(state.selectedChannel + 1)").font(.system(size: 9, weight: .bold, design: .monospaced)).foregroundColor(.gray)
                }
                .padding(.horizontal, 16).padding(.vertical, 8)
                .background(StudioTheme.glassPanel())
                
                HStack(spacing: 0) {
                    // Vertical Keyboard
                    ScrollView(showsIndicators: false) {
                        VStack(spacing: 0) {
                            ForEach((0...127).reversed(), id: \.self) { note in
                                PianoKeyView(note: note) { previewNote(note) }
                                    .frame(width: 50, height: noteHeight)
                            }
                        }
                    }
                    .scrollDisabled(true) // Should sync with grid scroll
                    
                    // Grid + CC lane
                    VStack(spacing: 0) {
                        ScrollView([.horizontal, .vertical]) {
                            ZStack(alignment: .topLeading) {
                                Canvas { context, size in
                                    drawGrid(context: context, size: size)
                                    drawNotes(context: context, size: size)
                                    drawPlayhead(context: context, size: size)
                                }
                                .frame(width: 1200 * state.xZoom, height: 128 * noteHeight)
                                .gesture(DragGesture(minimumDistance: 0).onChanged { handleDrag($0) }.onEnded { _ in dragLastCol = -1; dragLastNote = -1 })
                            }
                        }

                        // Expression / CC lane strip
                        ccLaneToolbar
                        ScrollView(.horizontal, showsIndicators: false) {
                            Canvas { context, size in
                                drawCCLane(context: context, size: size)
                            }
                            .frame(width: 1200 * state.xZoom, height: ccLaneHeight)
                            .gesture(DragGesture(minimumDistance: 0)
                                .onChanged { handleCCDrag($0) }
                                .onEnded { _ in ccDragLastCol = -1 })
                        }
                        .background(Color.black.opacity(0.4))
                    }
                }
            }
        }
    }

    // MARK: - CC lane UI

    @ViewBuilder private var ccLaneToolbar: some View {
        HStack(spacing: 8) {
            Text("EXPR").font(.system(size: 9, weight: .bold)).foregroundColor(.gray)
            Picker("", selection: $selectedCC) {
                ForEach(CCLane.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented).controlSize(.mini)
            Spacer()
        }
        .padding(.horizontal, 8).padding(.vertical, 4)
        .background(Color.black.opacity(0.3))
    }

    private func drawCCLane(context: GraphicsContext, size: CGSize) {
        let rowWidth = size.width / CGFloat(kCols)
        // Beat markers.
        for col in stride(from: 0, to: kCols, by: 4) {
            let x = CGFloat(col) * rowWidth
            context.stroke(
                Path { p in p.move(to: CGPoint(x: x, y: 0)); p.addLine(to: CGPoint(x: x, y: size.height)) },
                with: .color(.white.opacity(0.06)), lineWidth: 0.5)
        }
        context.stroke(
            Path { p in p.move(to: CGPoint(x: 0, y: size.height / 2)); p.addLine(to: CGPoint(x: size.width, y: size.height / 2)) },
            with: .color(.white.opacity(0.08)), lineWidth: 0.5)

        // Read values per column.
        let pat = state.currentPattern; let ch = state.selectedChannel
        for col in 0..<kCols {
            let ev = state.sequencerData.events[slabIndex(col: col)]
            let value: Float = {
                switch selectedCC {
                case .velocity:  return ev.type == .noteOn ? ev.value2 : 0
                case .modWheel, .expression, .pan:
                    return state.ccLaneValue(pattern: pat, ch: ch, col: col, cc: selectedCC.ccNumber ?? 0)
                case .pitchBend:
                    // Convert the TrackerEvent's per-note bend (Int16 ±8192) to 0…1.
                    let v = Float(ev.perNotePitchBend)
                    return (v / 16384.0) + 0.5
                }
            }()
            guard value > 0.001 else { continue }
            let h = CGFloat(value) * size.height
            let rect = CGRect(x: CGFloat(col) * rowWidth + 1,
                              y: size.height - h,
                              width: max(1, rowWidth - 2),
                              height: h)
            let tint: Color = {
                switch selectedCC {
                case .velocity: return StudioTheme.accent
                case .modWheel, .expression: return .cyan
                case .pan: return .yellow
                case .pitchBend: return .orange
                }
            }()
            context.fill(Path(rect), with: .color(tint.opacity(0.75)))
        }
    }

    private func handleCCDrag(_ value: DragGesture.Value) {
        let gridWidth = 1200 * state.xZoom
        let rowWidth = gridWidth / CGFloat(kCols)
        let col = Int(value.location.x / rowWidth).clamped(to: 0...(kCols - 1))
        // Invert Y: top of lane = 1.0, bottom = 0.
        let laneY = value.location.y
        let normalized = Float(max(0, min(1, 1.0 - laneY / ccLaneHeight)))
        guard col != ccDragLastCol else { return }
        if ccDragLastCol == -1 {
            // First drag event: capture before any write. Velocity and pitch
            // bend mutate the event slab (pattern-grid scope); the CC-number
            // lanes live in the separate ccLanes dictionary and need their
            // own snapshot shape. A single drag writes one CC type only
            // (selectedCC is fixed for the gesture), so one entry covers it.
            let ch = state.selectedChannel
            switch selectedCC {
            case .velocity, .pitchBend:
                state.snapshotForUndo(label: "CC \(selectedCC.rawValue) ch\(ch)")
            case .modWheel, .expression, .pan:
                state.snapshotForUndoCCLanes(label: "CC \(selectedCC.rawValue) ch\(ch)")
            }
        }
        ccDragLastCol = col

        let pat = state.currentPattern; let ch = state.selectedChannel
        let idx = slabIndex(col: col)
        switch selectedCC {
        case .velocity:
            if state.sequencerData.events[idx].type == .noteOn {
                if ccDragLastCol == col && col >= 0 {
                    state.sequencerData.events[idx].value2 = normalized.clamped(to: 0.05...1)
                }
            }
        case .modWheel, .expression, .pan:
            state.setCCLaneValue(pattern: pat, ch: ch, col: col,
                                 cc: selectedCC.ccNumber ?? 0, value: normalized)
        case .pitchBend:
            // ±8192 range, centered at 0.5.
            let bend = Int16((normalized - 0.5) * 16384)
            state.sequencerData.events[idx].perNotePitchBend = bend
        }
        timeline?.publishSnapshot(); state.textureInvalidationTrigger += 1
    }
    
    private func handleDrag(_ value: DragGesture.Value) {
        let gridWidth = 1200 * state.xZoom
        let rowWidth = gridWidth / CGFloat(kCols)
        let col = Int(value.location.x / rowWidth).clamped(to: 0...(kCols-1))
        let note = 127 - Int(value.location.y / noteHeight).clamped(to: 0...127)
        
        guard col != dragLastCol || note != dragLastNote else { return }
        let idx = slabIndex(col: col)
        
        if dragLastCol == -1 {
            dragIsErasing = state.sequencerData.events[idx].type == .noteOn
            state.snapshotForUndo(label: "Piano Roll Paint")
        }
        
        dragLastCol = col; dragLastNote = note
        
        if dragIsErasing {
            state.sequencerData.events[idx] = .empty
        } else {
            let freq = Float(440.0 * pow(2.0, (Double(note) - 69.0) / 12.0))
            state.sequencerData.events[idx] = TrackerEvent(type: .noteOn, channel: UInt8(clamping: state.selectedChannel), instrument: UInt8(clamping: state.selectedInstrument), value1: freq, value2: defaultNoteVelocity)
            previewNote(note)
        }
        timeline?.publishSnapshot(); state.textureInvalidationTrigger += 1
    }

    private func drawGrid(context: GraphicsContext, size: CGSize) {
        let rowWidth = size.width / CGFloat(kCols)
        for col in 0..<kCols {
            let x = CGFloat(col) * rowWidth
            let isBeat = col % 4 == 0
            context.stroke(Path { p in p.move(to: CGPoint(x: x, y: 0)); p.addLine(to: CGPoint(x: x, y: size.height)) }, with: .color(isBeat ? Color.white.opacity(0.15) : Color.white.opacity(0.05)), lineWidth: isBeat ? 1 : 0.5)
        }
        for note in 0...127 {
            let y = CGFloat(127 - note) * noteHeight
            let isBlackKey = [1, 3, 6, 8, 10].contains(note % 12)
            if isBlackKey { context.fill(Path(CGRect(x: 0, y: y, width: size.width, height: noteHeight)), with: .color(Color.white.opacity(0.03))) }
            context.stroke(Path { p in p.move(to: CGPoint(x: 0, y: y)); p.addLine(to: CGPoint(x: size.width, y: y)) }, with: .color(Color.white.opacity(0.05)), lineWidth: 0.5)
        }
    }
    
    private func drawNotes(context: GraphicsContext, size: CGSize) {
        let rowWidth = size.width / CGFloat(kCols)
        for r in 0..<64 {
            let ev = state.sequencerData.events[slabIndex(col: r)]
            if ev.type == .noteOn && ev.value1 > 0 {
                let m = Int(round(12.0 * log2(Double(ev.value1) / 440.0) + 69.0)).clamped(to: 0...127)
                let rect = CGRect(x: CGFloat(r) * rowWidth + 1, y: CGFloat(127 - m) * noteHeight + 1, width: rowWidth - 2, height: noteHeight - 2)
                context.fill(Path(roundedRect: rect, cornerRadius: 2), with: .color(StudioTheme.accent))
                context.stroke(Path(roundedRect: rect, cornerRadius: 2), with: .color(.white.opacity(0.3)), lineWidth: 0.5)
            }
        }
    }
    
    private func drawPlayhead(context: GraphicsContext, size: CGSize) {
        guard state.isPlaying else { return }
        let x = CGFloat(Float(state.currentEngineRow) + state.fractionalRow) * (size.width / CGFloat(kCols))
        context.stroke(Path { p in p.move(to: CGPoint(x: x, y: 0)); p.addLine(to: CGPoint(x: x, y: size.height)) }, with: .color(.red), lineWidth: 2)
    }
    
    /// Event-slab index for `col` on the visible pattern/channel, clamped into
    /// the 100 × 64 × kMaxChannels allocation — `currentPattern` and
    /// `selectedChannel` are plain Int state with no centralized range
    /// invariant (selectedChannel is even scriptable), so raw use would
    /// offset reads and writes past the slab.
    private func slabIndex(col: Int) -> Int {
        let pattern = state.currentPattern.clamped(to: 0...99)
        let channel = state.selectedChannel.clamped(to: 0...(kMaxChannels - 1))
        return (pattern * 64 + col.clamped(to: 0...(kCols - 1))) * kMaxChannels + channel
    }

    private func previewNote(_ note: Int) {
        let freq = Float(440.0 * pow(2.0, (Double(note) - 69.0) / 12.0)); let ch = UInt8(clamping: state.selectedChannel)
        // SPSC discipline: the engine's eventBuffer must keep a single producer
        // (MIDI2Manager's pump thread). UI preview notes route through the
        // manager's UI-input ring. The direct-push fallback runs ONLY when no
        // manager has EVER been wired (hasEverWired latches forever): merely
        // checking `active == nil` is not enough, because deinit clears
        // `active` before the pump thread is provably done draining, and a
        // direct push into the ring at that moment would make this view a
        // second concurrent producer. In that never-wired case this view is
        // provably the eventBuffer's only producer. If a manager existed and
        // is now gone, the preview note is dropped (best-effort by design).
        //
        // D-60: prefer the per-instance host route — `MIDI2Manager.active`
        // is a process-global set by whichever window wired last, so the
        // static route can feed another window's engine (or go dead after
        // any host's manager deinits). A host-backed window pushes through
        // its OWN manager via AudioHost.pushUIMIDIEvent and never touches
        // the statics; the static path below stays for host-less callers.
        if let host = timeline?.audioHost,
           host.pushUIMIDIEvent(TrackerEvent(type: .noteOn, channel: ch, instrument: UInt8(state.selectedInstrument), value1: freq, value2: defaultNoteVelocity)) {
            Task { try? await Task.sleep(nanoseconds: 150_000_000); _ = host.pushUIMIDIEvent(TrackerEvent(type: .noteOff, channel: ch)) }
        } else if let midi = MIDI2Manager.active {
            midi.pushUIEvent(TrackerEvent(type: .noteOn, channel: ch, instrument: UInt8(state.selectedInstrument), value1: freq, value2: defaultNoteVelocity))
            Task { try? await Task.sleep(nanoseconds: 150_000_000); midi.pushUIEvent(TrackerEvent(type: .noteOff, channel: ch)) }
        } else if !MIDI2Manager.hasEverWired {
            _ = timeline?.audioEngine?.eventBuffer.push(TrackerEvent(type: .noteOn, channel: ch, instrument: UInt8(state.selectedInstrument), value1: freq, value2: defaultNoteVelocity))
            Task {
                try? await Task.sleep(nanoseconds: 150_000_000)
                // Re-check the wiring state INSIDE the Task: a manager may have
                // been wired while we slept. Pushing directly now would make
                // this view a second concurrent producer of the engine's SPSC
                // eventBuffer (the exact hazard the comment above describes).
                // But dropping the noteOff outright leaves the preview voice
                // ringing forever, so if a manager appeared during the sleep,
                // route the noteOff through its UI ring instead — the same
                // single-producer-safe path.
                if let midi = MIDI2Manager.active {
                    midi.pushUIEvent(TrackerEvent(type: .noteOff, channel: ch))
                } else if !MIDI2Manager.hasEverWired {
                    _ = timeline?.audioEngine?.eventBuffer.push(TrackerEvent(type: .noteOff, channel: ch))
                }
                // (active == nil but hasEverWired == true → the manager went
                // away; still no safe producer, drop the noteOff as before.)
            }
        }
    }
}

struct PianoKeyView: View {
    let note: Int; let action: () -> Void
    var body: some View {
        let isBlack = [1, 3, 6, 8, 10].contains(note % 12); let isC = (note % 12) == 0
        ZStack(alignment: .trailing) {
            Rectangle().fill(isBlack ? Color(white: 0.1) : Color(white: 0.9))
                .overlay(Rectangle().stroke(Color.black.opacity(0.2), lineWidth: 0.5))
            if isC { Text("C\(note / 12 - 1)").font(.system(size: 7, weight: .bold, design: .monospaced)).foregroundColor(isBlack ? .white : .black).padding(.trailing, 4) }
        }
        .contentShape(Rectangle())
        .onTapGesture { action() }
    }
}
