/*
 *  PROJECT ToooT (ToooT_UI)
 *  Copyright (c) 2026 mstits. Released under the MIT License (see LICENSE).
 *  Industrial Plugin Rack — Modular Signal Chain.
 */

import SwiftUI
import AVFAudio
import ToooT_Core

@MainActor
public struct PluginRackView: View {
    @Bindable var state: PlaybackState
    /// Live audio host — supplied by the workspace so the rack can list
    /// currently-loaded AUv3 plugins and pop their native view via
    /// `AUv3PluginWindow`.
    var host: AudioHost?

    @State private var pluginUIWindow: PluginUIIdentifier? = nil

    let filterPlugs: [PluginType] = [.amplitude, .backwards, .depth, .echo, .fade, .invert, .normalize, .silence, .toneGenerator]
    let digitalPlugs: [PluginType] = [.complexFade, .fadeNote, .fadeVolume, .noteTranslate, .propagate, .revert]
    let ioPlugs: [PluginType] = [.importMIDI, .importClassicApp, .ioAIFF, .ioWave, .ioQuickTime]
    let auv3Plugs: [PluginType] = [.externalInstrument]

    public init(state: PlaybackState, host: AudioHost? = nil) {
        self.state = state
        self.host = host
    }

    public var body: some View {
        ZStack {
            StudioTheme.industrialGlow().ignoresSafeArea()

            ScrollView {
                VStack(alignment: .leading, spacing: 40) {
                    LoadedPluginsSection(host: host, openPluginUI: { id in
                        pluginUIWindow = PluginUIIdentifier(id: id)
                    })
                    RackSection(title: "EXTERNAL AUv3 HOST", subtitle: "Kontakt, Massive, Serum (macOS 15+)", plugs: auv3Plugs, color: .purple, state: state)
                    RackSection(title: "ANALOG-EMU OFFLINE", subtitle: "High-Precision Sample Forge", plugs: filterPlugs, color: .cyan, state: state)
                    RackSection(title: "DIGITAL LOGIC ENGINE", subtitle: "Algorithmic Pattern Mutators", plugs: digitalPlugs, color: .green, state: state)
                    RackSection(title: "SIGNAL BRIDGING", subtitle: "External IO & Transpilation", plugs: ioPlugs, color: .orange, state: state)
                }
                .padding(30)
            }
        }
        .sheet(item: $pluginUIWindow) { ident in
            if let host, let au = host.loadedPluginsSnapshot.first(where: { $0.id == ident.id })?.au {
                AUv3PluginWindow(unit: au, title: ident.id)
            }
        }
    }
}

/// Identifier wrapper so we can drive a `.sheet(item:)` off the plugin id.
private struct PluginUIIdentifier: Identifiable, Hashable { let id: String }

/// Lists currently-loaded AUv3 plugins on the rack. Each row offers a
/// "Show UI" button that pops the plugin's native NSViewController via
/// `AUv3PluginWindow` (cached per instance). A plugin the render path does
/// NOT actually process (chain full, or a per-channel insert waiting on the
/// AudioRenderNode pre-sum hook) gets a BYPASS badge plus a per-row status
/// line — loaded must never be mistaken for audible.
private struct LoadedPluginsSection: View {
    let host: AudioHost?
    let openPluginUI: (String) -> Void

    var body: some View {
        let snapshot = host?.loadedPluginsSnapshot ?? []
        let activation = host?.loadedPluginsActivationSnapshot ?? []
        let statusByID = Dictionary(uniqueKeysWithValues: activation.map { ($0.id, $0) })
        let inactive = activation.filter { !$0.active }
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .bottom) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("LOADED AUv3 INSERTS").font(.system(size: 11, weight: .black, design: .monospaced)).foregroundColor(.purple)
                    Text(inactive.isEmpty
                         ? "\(snapshot.count) live · click to open native UI"
                         : "\(snapshot.count) loaded · \(inactive.count) bypassed — bypassed slots do not process audio")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundColor(inactive.isEmpty ? .white.opacity(0.4) : .orange)
                }
                Spacer()
                Rectangle().fill(Color.purple.opacity(0.3)).frame(height: 1).padding(.bottom, 4)
            }
            if snapshot.isEmpty {
                Text("No plugins loaded yet — load via the AUv3 browser to see them here.")
                    .font(.system(size: 10)).foregroundColor(.secondary).padding(.vertical, 8)
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 200))], spacing: 8) {
                    ForEach(snapshot.map { $0.id }, id: \.self) { id in
                        Button(action: { openPluginUI(id) }) {
                            HStack {
                                Image(systemName: "fx").font(.system(size: 10, weight: .bold)).foregroundColor(.purple)
                                Text(id).font(.system(size: 10, weight: .medium, design: .monospaced)).foregroundColor(.white)
                                if let st = statusByID[id], !st.active {
                                    Text("BYPASS")
                                        .font(.system(size: 7, weight: .black, design: .monospaced))
                                        .foregroundColor(.orange)
                                        .padding(.horizontal, 4)
                                        .padding(.vertical, 2)
                                        .background(Capsule().fill(Color.orange.opacity(0.15)))
                                }
                                Spacer()
                                Image(systemName: "rectangle.expand.vertical").font(.system(size: 9)).foregroundColor(.secondary)
                            }
                            .padding(10)
                            .background(StudioTheme.glassPanel())
                            .cornerRadius(6)
                            .overlay(RoundedRectangle(cornerRadius: 6).stroke(
                                (statusByID[id]?.active ?? false) ? Color.purple.opacity(0.4) : Color.orange.opacity(0.5),
                                lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                    }
                }
                if !inactive.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        // Key paths cannot address tuple elements, so iterate
                        // the snapshot by index.
                        ForEach(inactive.indices, id: \.self) { i in
                            HStack(alignment: .top, spacing: 6) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .font(.system(size: 8, weight: .bold))
                                    .foregroundColor(.orange)
                                Text("\(inactive[i].id) — \(inactive[i].reason)")
                                    .font(.system(size: 9, weight: .medium, design: .monospaced))
                                    .foregroundColor(.orange.opacity(0.9))
                            }
                        }
                    }
                    .padding(.top, 4)
                }
            }
        }
    }
}

struct RackSection: View {
    let title: String; let subtitle: String; let plugs: [PluginType]; let color: Color
    @Bindable var state: PlaybackState

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .bottom) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.system(size: 11, weight: .black, design: .monospaced)).foregroundColor(color)
                    Text(subtitle).font(.system(size: 8, weight: .bold)).foregroundColor(.white.opacity(0.4))
                }
                Spacer()
                Rectangle().fill(color.opacity(0.3)).frame(height: 1).padding(.bottom, 4)
            }

            LazyVGrid(columns: [GridItem(.adaptive(minimum: 140))], spacing: 12) {
                ForEach(plugs, id: \.self) { plug in
                    RackSlot(plug: plug, state: state, color: color)
                }
            }
        }
    }
}

struct RackSlot: View {
    let plug: PluginType; @Bindable var state: PlaybackState; let color: Color
    @State private var isHovering = false
    
    var body: some View {
        Button(action: { state.activePluginDialog = plug }) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Circle().fill(color).frame(width: 6, height: 6)
                        .shadow(color: color, radius: 4)
                    Spacer()
                    Image(systemName: "power").font(.system(size: 8, weight: .black)).foregroundColor(.white.opacity(0.3))
                }
                
                Text(plug.rawValue.uppercased())
                    .font(.system(size: 9, weight: .black, design: .monospaced))
                    .foregroundColor(.white)
                
                HStack(spacing: 2) {
                    ForEach(0..<8) { _ in
                        Rectangle().fill(Color.white.opacity(0.1)).frame(width: 4, height: 2)
                    }
                }
            }
            .padding(12)
            .background(StudioTheme.glassPanel())
            .cornerRadius(8)
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(isHovering ? color.opacity(0.6) : Color.white.opacity(0.05), lineWidth: 1))
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
    }
}
