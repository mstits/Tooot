/*
 *  AUv3 plugin native UI bridge.
 *
 *  Wraps `AUAudioUnit.requestViewController(completionHandler:)` in a
 *  SwiftUI sheet. The returned `NSViewController` is the plugin's native
 *  view (already running out-of-process for v3 plugins on macOS — no host
 *  performance impact).
 *
 *  Caching: we cache the `NSViewController` per plugin instance so opening
 *  the same plugin twice doesn't redo the XPC handshake. Eviction happens
 *  when `AudioHost.unloadPlugin(...)` is called — that lifecycle is the
 *  caller's responsibility (matches how `insertPlugins` itself is managed).
 */

import SwiftUI
import AppKit
import AVFAudio
import AudioUnit
import AVFoundation
import CoreAudioKit
import ToooT_Plugins

@MainActor
public final class AUv3ViewCache {
    public static let shared = AUv3ViewCache()
    private var cache: [ObjectIdentifier: NSViewController] = [:]

    public func viewController(for au: AUAudioUnit) async -> NSViewController? {
        let key = ObjectIdentifier(au)
        if let cached = cache[key] { return cached }
        return await withCheckedContinuation { (cont: CheckedContinuation<NSViewController?, Never>) in
            au.requestViewController { [weak self] vc in
                if let vc {
                    Task { @MainActor in
                        self?.cache[key] = vc
                        cont.resume(returning: vc)
                    }
                } else {
                    cont.resume(returning: nil)
                }
            }
        }
    }

    public func evict(_ au: AUAudioUnit) {
        cache.removeValue(forKey: ObjectIdentifier(au))
    }
}

/// SwiftUI host for an `NSViewController`. Used by the AUv3 plugin
/// window — the NSViewController is the plugin's own UI.
public struct AUv3HostedView: NSViewControllerRepresentable {
    public let controller: NSViewController
    public init(controller: NSViewController) { self.controller = controller }
    public func makeNSViewController(context: Context) -> NSViewController { controller }
    public func updateNSViewController(_ vc: NSViewController, context: Context) {}
}

/// Presents a plugin's native view in a SwiftUI window/sheet. If the
/// plugin doesn't ship a custom UI, falls back to a generic parameter
/// list driven by `AUParameterTree`.
@MainActor
public struct AUv3PluginWindow: View {
    public let unit: AUAudioUnit
    public let title: String
    @State private var hostedVC: NSViewController? = nil
    @State private var loaded: Bool = false

    public init(unit: AUAudioUnit, title: String = "Plugin") {
        self.unit = unit; self.title = title
    }

    public var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(title).font(.headline)
                Spacer()
                Text(unit.audioUnitName ?? "AU").font(.caption).foregroundStyle(.secondary)
            }
            .padding(8)
            .background(.thinMaterial)

            if let vc = hostedVC {
                AUv3HostedView(controller: vc)
                    .frame(minWidth: 400, minHeight: 300)
            } else if loaded {
                GenericParameterListView(unit: unit)
            } else {
                ProgressView("Loading plugin UI…")
                    .frame(minWidth: 400, minHeight: 200)
            }
        }
        .task {
            let vc = await AUv3ViewCache.shared.viewController(for: unit)
            self.hostedVC = vc
            self.loaded = true
        }
    }
}

/// Generic parameter editor used when a plugin doesn't ship a custom UI.
/// Walks the parameter tree, presents one slider per `AUParameter`.
public struct GenericParameterListView: View {
    public let unit: AUAudioUnit

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 6) {
                if let tree = unit.parameterTree {
                    ForEach(tree.allParameters, id: \.address) { param in
                        ParameterRow(param: param)
                    }
                } else {
                    Text("Plugin exposes no parameter tree.")
                        .foregroundStyle(.secondary)
                }
            }
            .padding(12)
        }
    }
}

private struct ParameterRow: View {
    let param: AUParameter
    @State private var value: Float = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(param.displayName).font(.caption.bold())
                Spacer()
                Text(String(format: "%.2f", value)).font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }
            Slider(value: Binding(
                get: { Double(value) },
                set: { newVal in
                    value = Float(newVal)
                    param.setValue(value, originator: nil)
                }
            ), in: Double(param.minValue)...Double(param.maxValue))
        }
        .padding(.vertical, 2)
        .onAppear { value = param.value }
    }
}
