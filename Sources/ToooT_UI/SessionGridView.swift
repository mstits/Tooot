/*
 *  PROJECT ToooT (ToooT_UI)
 *  Session / clip-launch grid view — the Ableton Live paradigm.
 *
 *  Rows = scenes (across all tracks). Columns = tracks. Cells are launchable
 *  clips; clicking one queues it for the next quantized boundary. Scene launch
 *  fires every non-empty cell in that row. Column "stop" clears the playing
 *  clip on that track.
 *
 *  Backed by ToooT_Core.SessionGrid — the model carries all state. This view
 *  is pure presentation + input. Persistence rides through .mad TOOO chunk.
 */

import SwiftUI
import ToooT_Core

@MainActor
public struct SessionGridView: View {
    @Bindable var state: PlaybackState
    @State private var grid: SessionGrid
    /// Snapshot publisher for the open document — launch/stop actions call
    /// `publishSnapshot()` directly so the render thread sees the new live
    /// set instead of waiting for the next edit-driven publish.
    let timeline: Timeline?

    @State private var selectedRow: Int = 0
    @State private var selectedCol: Int = 0
    @State private var quantization: LaunchQuantization = .bar

    public init(state: PlaybackState, timeline: Timeline?) {
        self.state = state
        self.timeline = timeline
        // Single source of truth: route the view's grid through PlaybackState
        // so the live `livePlayback` / `liveSinceBeat` state reaches
        // `Timeline.publishSnapshot` → `SessionLiveSnapshot` → render thread.
        // Pre-fix the view kept its own `@State` SessionGrid which the engine
        // never saw; clicking a cell launched into the void.
        let g: SessionGrid
        if let existing = state.sessionGrid {
            g = existing
        } else {
            g = Self.loadOrSeed(state: state)
            state.sessionGrid = g
        }
        self._grid = State(initialValue: g)
    }

    public var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            body_
        }
        .background(Color.black.opacity(0.95))
    }

    // MARK: - Toolbar

    private var toolbar: some View {
        HStack(spacing: 10) {
            Label("SESSION", systemImage: "square.grid.3x3.fill")
                .font(.system(size: 10, weight: .black, design: .monospaced))
                .foregroundColor(.orange)
            Text("\(grid.numRows) scenes × \(grid.numCols) tracks")
                .font(.system(size: 9, design: .monospaced))
                .foregroundColor(.secondary)
            Spacer()
            Picker("Quantize", selection: $quantization) {
                ForEach([LaunchQuantization.immediate, .eighth, .quarter, .half, .bar, .twoBar, .fourBar],
                        id: \.self) { q in
                    Text(q.displayLabel).tag(q)
                }
            }
            .pickerStyle(.menu).controlSize(.mini).frame(width: 110)
            .help("Launch quantization — clip launches snap to this grid")
            Button("Stop All") { stopAll() }.controlSize(.mini).help("Stop every live column")
            Button("Save") { saveIntoState() }.controlSize(.mini).help("Save session-grid state into the project")
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(Color.black.opacity(0.6))
    }

    // MARK: - Grid body

    private var body_: some View {
        GeometryReader { geo in
            ScrollView([.horizontal, .vertical]) {
                HStack(alignment: .top, spacing: 0) {
                    sceneColumn
                    tracksGrid
                }
            }
        }
    }

    private var sceneColumn: some View {
        VStack(spacing: 0) {
            Rectangle().fill(Color.white.opacity(0.05))
                .frame(width: 80, height: 24)
                .overlay(Text("Scene").font(.system(size: 9, design: .monospaced))
                                      .foregroundColor(.secondary))
            ForEach(0..<grid.numRows, id: \.self) { row in
                HStack(spacing: 4) {
                    Button {
                        launchScene(row)
                    } label: {
                        Image(systemName: "play.fill").font(.system(size: 9)).foregroundColor(.orange)
                    }.buttonStyle(.plain)
                    Text(grid.sceneNames[row]).font(.system(size: 10, design: .monospaced))
                        .lineLimit(1)
                }
                .padding(.horizontal, 6)
                .frame(width: 80, height: 48, alignment: .leading)
                .background(row % 2 == 0 ? Color.white.opacity(0.03) : .clear)
                .overlay(Rectangle().frame(height: 0.5).foregroundColor(.white.opacity(0.1)),
                         alignment: .bottom)
            }
            Rectangle().fill(.clear).frame(width: 80, height: 32)   // spacer above stop row
        }
    }

    private var tracksGrid: some View {
        VStack(spacing: 0) {
            // Column headers (track names)
            HStack(spacing: 0) {
                ForEach(0..<grid.numCols, id: \.self) { col in
                    Text("Track \(col + 1)")
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .foregroundColor(.secondary)
                        .frame(width: 110, height: 24)
                        .background(Color.white.opacity(0.05))
                }
            }
            // Cell grid
            ForEach(0..<grid.numRows, id: \.self) { row in
                HStack(spacing: 0) {
                    ForEach(0..<grid.numCols, id: \.self) { col in
                        cellView(row: row, col: col)
                    }
                }
            }
            // Per-column stop row
            HStack(spacing: 0) {
                ForEach(0..<grid.numCols, id: \.self) { col in
                    Button { stopColumn(col) } label: {
                        Image(systemName: "stop.fill")
                            .font(.system(size: 11)).foregroundColor(.red.opacity(0.7))
                            .frame(width: 110, height: 32)
                            .background(Color.white.opacity(0.04))
                    }.buttonStyle(.plain)
                }
            }
        }
    }

    private func cellView(row: Int, col: Int) -> some View {
        let cell = grid.cell(row: row, col: col) ?? SessionCell()
        let isPending = grid.pendingLaunches[col]?.row == row
        let isPlaying = grid.livePlayback[col] == row
        let hasClip = cell.clip != nil

        return Button {
            if hasClip {
                launch(row: row, col: col)
            } else {
                addClip(row: row, col: col)
            }
        } label: {
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 4)
                    .fill(cellFill(hasClip: hasClip, isPending: isPending, isPlaying: isPlaying))
                    .padding(3)
                if hasClip, let clip = cell.clip {
                    HStack(spacing: 4) {
                        Image(systemName: isPlaying ? "play.fill" : (isPending ? "hourglass" : "circle.fill"))
                            .font(.system(size: 9))
                            .foregroundColor(isPlaying ? .green : (isPending ? .yellow : .white.opacity(0.5)))
                        Text(clip.name.isEmpty ? "Clip" : clip.name)
                            .font(.system(size: 9, weight: .medium))
                            .foregroundColor(.white)
                            .lineLimit(1)
                    }
                    .padding(.leading, 10)
                } else {
                    Image(systemName: "plus")
                        .font(.system(size: 10))
                        .foregroundColor(.white.opacity(0.15))
                        .frame(maxWidth: .infinity)
                }
            }
            .frame(width: 110, height: 48)
        }
        .buttonStyle(.plain)
        .contextMenu {
            if hasClip {
                Button("Clear") { grid.clear(row: row, col: col) }
            }
        }
    }

    private func cellFill(hasClip: Bool, isPending: Bool, isPlaying: Bool) -> Color {
        if isPlaying { return Color.green.opacity(0.4) }
        if isPending { return Color.yellow.opacity(0.3) }
        if hasClip   { return Color.blue.opacity(0.25) }
        return Color.white.opacity(0.03)
    }

    // MARK: - Actions

    /// Playhead position in project beats — (pattern * 64 + row) / 4, the
    /// same formula `Timeline.currentProjectBeat` feeds to `advanceLaunches`;
    /// the render path's session loop math compares `liveSinceBeat` in this
    /// domain too.
    private var currentProjectBeat: Beats {
        Beats(Double(state.currentPattern * 64 + state.currentEngineRow) / 4.0)
    }

    /// Beat spans the transport actually occupies: pattern p spans
    /// [p*16, p*16+16) beats (1 pattern = 64 rows = 16 beats), one per entry
    /// of the first `songLength` order slots — the render reads
    /// `orderList[orderIdx]` per row and wraps at songLength. Entries floor
    /// at 0 like AudioRenderNode's order lookup, and pattern 0 joins the set
    /// whenever the list is shorter than songLength because order indices
    /// past the list fall back to it. Feeds `launchCell`'s span-aware
    /// boundary search so a quantized launch can't land in a skipped
    /// pattern's span.
    private var playableSpans: [Range<Double>] {
        let length = max(0, state.songLength)
        var patterns = Set(state.orderList.prefix(length).map { max(0, $0) })
        if state.orderList.count < length || patterns.isEmpty {
            patterns.insert(0)
        }
        return patterns.map { Double($0) * 16.0 ..< Double($0) * 16.0 + 16.0 }
    }

    /// Launch clock handed to `launchCell` / `launchScene`, picked by
    /// transport state. Playing: the project beat plus the order list's
    /// playable spans, so the quantized boundary re-anchors out of skipped
    /// patterns. Stopped or paused: the legacy row-domain beat (row / 4, no
    /// spans) — a boundary quantized from an editing pattern's project beat
    /// can sit at or past the highest playable span, where
    /// `nextPlayableBoundary` returns nil and the launch is dropped. The
    /// launch action's own `publishSnapshot` runs `advanceLaunches` at the
    /// engine's frozen playhead beat, so a stopped launch quantized at or
    /// below that beat promotes to livePlayback immediately and is silent
    /// until play; only a boundary above the frozen playhead stays pending
    /// and promotes once playback crosses it. Caveat: a pending that sits at
    /// or past the highest playable beat can never be crossed — the playhead
    /// wraps to a lower span first — so Timeline's per-tick prune re-anchors
    /// it to the next playable span start (or the song start when none
    /// remains) instead of letting it pend forever.
    private var launchClock: (beat: Beats, spans: [Range<Double>]?) {
        if state.isPlaying {
            return (currentProjectBeat, playableSpans)
        }
        return (Beats(Double(state.currentEngineRow) / 4.0), nil)
    }

    /// `launchClock` with the wrap product decision applied. While playing, a
    /// quantized boundary at or above the reachable ceiling (the highest
    /// playable span's end — the last bar for `.bar`, last ~4 bars for
    /// `.fourBar`) gets nil from `nextPlayableBoundary`: the playhead wraps to
    /// a lower span instead of crossing the boundary, so queueing there would
    /// strand the pending forever. The launch is not dropped — it queues at
    /// the lowest playable span start, which sits at or below the playhead
    /// (the ceiling was reached), so the launch action's own
    /// `publishSnapshot` promotes it immediately: `advanceLaunches` moves
    /// every pending with `atBeat <= nowBeat` into livePlayback, so the clip
    /// goes live AT ONCE with `liveSinceBeat` anchored at the lowest playable
    /// span start — phase-locked to the top of the song, not deferred to a
    /// wrap. The lowest span start is itself on the quant grid (span starts
    /// are multiples of 16 beats and every quant step divides 16), so
    /// `launchCell`'s own boundary search queues exactly there. Stopped or
    /// paused there is no ceiling to hit (no spans are passed), so the clock
    /// passes through unchanged.
    private func launchClockForLaunch(quant: LaunchQuantization)
        -> (beat: Beats, spans: [Range<Double>]?, wrapped: Bool) {
        let (beat, spans) = launchClock
        guard state.isPlaying, let spans,
              SessionGrid.nextPlayableBoundary(after: beat, quant: quant,
                                               playableSpans: spans) == nil
        else { return (beat, spans, false) }
        return (Beats(spans.map(\.lowerBound).min() ?? 0), spans, true)
    }

    private func launch(row: Int, col: Int) {
        let (beat, spans, wrapped) = launchClockForLaunch(quant: quantization)
        grid.launchCell(row: row, col: col, nowBeat: beat,
                        quant: quantization, playableSpans: spans)
        if wrapped {
            state.showStatus("Queued at song start — phase-locked to top of song")
        }
        timeline?.publishSnapshot()
    }

    private func launchScene(_ row: Int) {
        let (beat, spans, wrapped) = launchClockForLaunch(quant: quantization)
        grid.launchScene(row, nowBeat: beat,
                         quant: quantization, playableSpans: spans)
        // Only an occupied scene actually queues something, so only one
        // that launched reports the wrap.
        let launched = (0..<grid.numCols).contains { grid.cell(row: row, col: $0)?.clip != nil }
        if wrapped && launched {
            state.showStatus("Queued at song start — phase-locked to top of song")
        }
        timeline?.publishSnapshot()
    }

    private func stopColumn(_ col: Int) {
        // Route through the model: SessionGrid.stopColumn also clears
        // `liveSinceBeat`, which the view-level map clears used to leave
        // stale — restart constraints were then computed from dead beats.
        grid.stopColumn(col)
        timeline?.publishSnapshot()
    }

    private func stopAll() {
        // The model has no stopAll; route every column that carries session
        // state through SessionGrid.stopColumn so pending, live and
        // liveSinceBeat all clear (the bare dictionary clears used to leave
        // liveSinceBeat stale). Keying on the state maps rather than
        // 0..<numCols also stops columns left over from a grid that shrank.
        let cols = Set(grid.pendingLaunches.keys)
            .union(grid.livePlayback.keys)
            .union(grid.liveSinceBeat.keys)
        for col in cols.sorted() {
            grid.stopColumn(col)
        }
        timeline?.publishSnapshot()
    }

    private func addClip(row: Int, col: Int) {
        var cell = SessionCell()
        cell.clip = Clip(kind: .pattern, name: "Clip \(row + 1)-\(col + 1)",
                        start: .zero, duration: Beats(4), sourceIndex: 0)
        grid.setCell(cell, row: row, col: col)
    }

    // MARK: - Persistence

    private func saveIntoState() {
        state.pluginStates.merge(grid.exportAsPluginStateData()) { _, new in new }
        state.showStatus("Session saved — write .mad to persist")
    }

    private static func loadOrSeed(state: PlaybackState) -> SessionGrid {
        if let existing = SessionGrid.importFromPluginStateData(state.pluginStates) {
            return existing
        }
        return SessionGrid(rows: 8, columns: 8)
    }
}

private extension LaunchQuantization {
    var displayLabel: String {
        switch self {
        case .immediate: return "Now"
        case .eighth:    return "1/8"
        case .quarter:   return "1/4"
        case .half:      return "1/2"
        case .bar:       return "1 Bar"
        case .twoBar:    return "2 Bar"
        case .fourBar:   return "4 Bar"
        }
    }
}
