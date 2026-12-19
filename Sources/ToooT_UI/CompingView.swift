/*
 *  Take-comping view — paints comp regions across stacked recorded takes.
 *
 *  Drag horizontally on a take row to paint that take active for the
 *  dragged range. The painted region wins on overlap (last-write); the
 *  engine consumes the result via `Timeline.buildTakeLanes(from:)` which
 *  becomes a `TakeLaneSnapshot` on the next render-thread publish.
 */

import SwiftUI
import ToooT_Core

@MainActor
public struct CompingView: View {
    public var state: PlaybackState
    public var channel: Int
    public var bpm: Int
    /// Publishes take-lane edits into the render snapshot (D-91): a painted
    /// region is only audible after a publish that rebuilds `takeLanes`.
    public var timeline: Timeline?

    /// Beats visible across the canvas width. 32 = a typical 8-bar window.
    @State private var visibleBeats: Double = 32
    /// In-progress drag — start beat + take ID being painted.
    @State private var dragStart: (beat: Double, takeID: UUID)? = nil
    @State private var dragCurrent: Double? = nil

    public init(state: PlaybackState, channel: Int, bpm: Int, timeline: Timeline? = nil) {
        self.state = state; self.channel = channel; self.bpm = bpm; self.timeline = timeline
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Channel \(channel) — \(takeCount) takes")
                    .font(.headline)
                Spacer()
                Text("Drag a take row to paint it active")
                    .font(.caption).foregroundStyle(.secondary)
            }
            GeometryReader { geo in
                Canvas { ctx, size in
                    drawGrid(ctx: ctx, size: size)
                    drawTakes(ctx: ctx, size: size)
                    drawRegions(ctx: ctx, size: size)
                    drawDragPreview(ctx: ctx, size: size)
                }
                .gesture(dragGesture(width: geo.size.width))
            }
            .frame(minHeight: max(120, CGFloat(takeCount * 60)))
        }
        .padding()
    }

    private var lane: TakeLane? { state.takeLanes[channel] }
    private var takeCount: Int { lane?.takes.count ?? 0 }

    private func dragGesture(width: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 4)
            .onChanged { value in
                guard let lane else { return }
                let rowHeight: Double = 60
                let row = Int(value.startLocation.y / CGFloat(rowHeight))
                guard row >= 0 && row < lane.takes.count else { return }
                let beat = beatFromX(value.startLocation.x, width: width)
                let cur  = beatFromX(value.location.x, width: width)
                if dragStart == nil {
                    dragStart = (beat: beat, takeID: lane.takes[row].id)
                }
                dragCurrent = cur
            }
            .onEnded { _ in
                guard let start = dragStart, let cur = dragCurrent, let lane else {
                    dragStart = nil; dragCurrent = nil; return
                }
                let lo = min(start.beat, cur)
                let hi = max(start.beat, cur)
                if hi - lo > 0.05 {
                    lane.paintRegion(CompRegion(startBeat: lo, endBeat: hi,
                                                takeID: start.takeID))
                    // D-91: publish the edit — the rest of the take-editing
                    // path (commit/replace) goes through publishSnapshot,
                    // which rebuilds the snapshot's takeLanes; without it a
                    // painted region reached the engine only on the next
                    // unrelated publish.
                    timeline?.publishSnapshot()
                }
                dragStart = nil; dragCurrent = nil
            }
    }

    private func beatFromX(_ x: CGFloat, width: CGFloat) -> Double {
        guard width > 0 else { return 0 }
        return max(0, Double(x) / Double(width)) * visibleBeats
    }
    private func xFromBeat(_ beat: Double, width: CGFloat) -> CGFloat {
        CGFloat(beat / max(0.001, visibleBeats)) * width
    }

    private func drawGrid(ctx: GraphicsContext, size: CGSize) {
        let path = Path { p in
            for beat in 0...Int(visibleBeats) {
                let x = xFromBeat(Double(beat), width: size.width)
                p.move(to: CGPoint(x: x, y: 0))
                p.addLine(to: CGPoint(x: x, y: size.height))
            }
        }
        ctx.stroke(path, with: .color(.gray.opacity(0.2)), lineWidth: 0.5)
    }

    private func drawTakes(ctx: GraphicsContext, size: CGSize) {
        guard let lane else { return }
        let rowHeight: CGFloat = 60
        for (i, take) in lane.takes.enumerated() {
            let y = CGFloat(i) * rowHeight
            let rect = CGRect(x: 0, y: y, width: size.width, height: rowHeight - 4)
            ctx.fill(Path(rect), with: .color(.secondary.opacity(0.08)))
            ctx.draw(Text(take.name).font(.caption2), at: CGPoint(x: 8, y: y + 12), anchor: .topLeading)
            ctx.draw(Text(String(format: "%.1f s", take.durationSeconds))
                .font(.caption2).foregroundStyle(.secondary),
                at: CGPoint(x: 8, y: y + 28), anchor: .topLeading)
        }
    }

    private func drawRegions(ctx: GraphicsContext, size: CGSize) {
        guard let lane else { return }
        let rowHeight: CGFloat = 60
        for region in lane.regions {
            guard let rowIdx = lane.takes.firstIndex(where: { $0.id == region.takeID }) else { continue }
            let y = CGFloat(rowIdx) * rowHeight
            let xs = xFromBeat(region.startBeat, width: size.width)
            let xe = xFromBeat(region.endBeat,   width: size.width)
            let r = CGRect(x: xs, y: y + 4, width: max(2, xe - xs), height: rowHeight - 8)
            ctx.fill(Path(r), with: .color(.accentColor.opacity(0.45)))
            ctx.stroke(Path(r), with: .color(.accentColor), lineWidth: 1)
        }
    }

    private func drawDragPreview(ctx: GraphicsContext, size: CGSize) {
        guard let start = dragStart, let cur = dragCurrent, let lane else { return }
        guard let rowIdx = lane.takes.firstIndex(where: { $0.id == start.takeID }) else { return }
        let rowHeight: CGFloat = 60
        let y = CGFloat(rowIdx) * rowHeight
        let lo = min(start.beat, cur)
        let hi = max(start.beat, cur)
        let xs = xFromBeat(lo, width: size.width)
        let xe = xFromBeat(hi, width: size.width)
        let r = CGRect(x: xs, y: y + 4, width: max(2, xe - xs), height: rowHeight - 8)
        ctx.fill(Path(r), with: .color(.accentColor.opacity(0.2)))
    }
}
