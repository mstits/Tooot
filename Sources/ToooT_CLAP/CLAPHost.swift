/*
 *  PROJECT ToooT (ToooT_CLAP)
 *  BSD-3-licensed CLAP plugin host — discovery, instantiation, real-time processing.
 *
 *  Why CLAP:
 *    • BSD-3-Clause license is MIT-compatible (unlike GPL-only JUCE).
 *    • No vendor registration, no per-host licensing fee, no commercial gate.
 *    • Designed from the ground up for real-time safety.
 *    • Growing ecosystem: Bitwig / Reaper / Ardour / FL all host CLAP; u-he /
 *      FabFilter / Arturia / Surge XT all ship CLAP builds.
 */

import Foundation
import ToooT_CLAP_C

/// Describes a CLAP plugin discovered on disk but not yet instantiated.
public struct CLAPPluginInfo: Identifiable, Sendable {
    public var id: String { pluginID }
    public let bundlePath: String
    public let pluginID:   String
    public let name:       String
    public let vendor:     String
    public let version:    String
    public let features:   [String]
}

/// Discovery + browsing. Cheap to construct; rescans on demand.
public final class CLAPHostManager: @unchecked Sendable {

    public private(set) var availablePlugins: [CLAPPluginInfo] = []

    /// CLAP spec locations on macOS.
    public static let searchPaths: [String] = [
        "/Library/Audio/Plug-Ins/CLAP",
        NSString(string: "~/Library/Audio/Plug-Ins/CLAP").expandingTildeInPath
    ]

    public init() { discoverPlugins() }

    public func discoverPlugins() {
        var found: [CLAPPluginInfo] = []
        let fm = FileManager.default
        for root in Self.searchPaths {
            guard let enumerator = fm.enumerator(atPath: root) else { continue }
            for case let entry as String in enumerator {
                guard entry.hasSuffix(".clap") else { continue }
                let fullPath = (root as NSString).appendingPathComponent(entry)
                found.append(contentsOf: Self.readDescriptors(bundlePath: fullPath))
                enumerator.skipDescendants()
            }
        }
        availablePlugins = found
    }

    private static func readDescriptors(bundlePath: String) -> [CLAPPluginInfo] {
        guard let bundle = tooot_clap_bundle_open(bundlePath) else { return [] }
        defer { tooot_clap_bundle_close(bundle) }
        guard let factoryPtr = tooot_clap_bundle_factory(bundle) else { return [] }
        let factory = factoryPtr.pointee

        guard let getCount = factory.get_plugin_count,
              let getDesc  = factory.get_plugin_descriptor else { return [] }

        let count = Int(getCount(factoryPtr))
        var out: [CLAPPluginInfo] = []
        out.reserveCapacity(count)
        for i in 0..<count {
            guard let descPtr = getDesc(factoryPtr, UInt32(i)) else { continue }
            let desc = descPtr.pointee
            out.append(CLAPPluginInfo(
                bundlePath: bundlePath,
                pluginID:   desc.id.map    { String(cString: $0) } ?? "",
                name:       desc.name.map  { String(cString: $0) } ?? "",
                vendor:     desc.vendor.map{ String(cString: $0) } ?? "",
                version:    desc.version.map{String(cString: $0) } ?? "",
                features:   Self.readFeatures(desc.features)
            ))
        }
        return out
    }

    private static func readFeatures(_ arr: UnsafePointer<UnsafePointer<CChar>?>?) -> [String] {
        guard let arr else { return [] }
        var out: [String] = []
        var i = 0
        while let s = arr[i] {
            out.append(String(cString: s))
            i += 1
        }
        return out
    }
}

/// A loaded CLAP plugin instance. Owns the bundle handle, the plugin vtable,
/// and the host struct it handed to the plugin.
public final class CLAPPluginInstance: @unchecked Sendable {

    public let info: CLAPPluginInfo
    public internal(set) var isActive: Bool = false

    private let bundle: OpaquePointer                          // tooot_clap_bundle_t*
    private let plugin: UnsafePointer<clap_plugin_t>
    private let hostPtr: UnsafeMutablePointer<clap_host_t>
    private let hostStrings: [UnsafeMutablePointer<CChar>]     // strdup'd, freed on deinit

    // D-81: per-path bundle refcounting. dlopen refcounts the dylib itself,
    // but `tooot_clap_bundle_close` also calls `entry->deinit()` — CLAP's
    // process-global entry hook — so a second instance's close ran deinit
    // under the first. One bundle handle per path is opened here, shared by
    // every instance of that plugin, and closed only by the last release.
    // Instances are created on the load path (main thread) and freed on
    // deinit; the lock serializes open/release so a concurrent open of the
    // same path waits for the release's entry->deinit to complete first.
    private static let bundleLock = NSLock()
    // Both dictionaries are only touched while bundleLock is held.
    nonisolated(unsafe) private static var openBundles: [String: OpaquePointer] = [:]
    nonisolated(unsafe) private static var bundleRefCounts: [String: Int] = [:]

    /// Retains (or opens) the shared bundle handle for `path`. Must be
    /// balanced with `releaseBundle` exactly once per successful retain.
    private static func retainBundle(path: String) -> OpaquePointer? {
        bundleLock.lock()
        defer { bundleLock.unlock() }
        if let existing = openBundles[path] {
            bundleRefCounts[path, default: 0] += 1
            return existing
        }
        // Opening runs dlopen + entry->init; holding the lock across it
        // keeps a racing release of the same path ordered after the init.
        guard let bundle = tooot_clap_bundle_open(path) else { return nil }
        openBundles[path] = bundle
        bundleRefCounts[path] = 1
        return bundle
    }

    /// Releases one retain of the shared bundle handle for `path`; the last
    /// release closes it (entry->deinit + dlclose).
    private static func releaseBundle(path: String) {
        bundleLock.lock()
        defer { bundleLock.unlock() }
        guard let bundle = openBundles[path] else { return }
        bundleRefCounts[path, default: 0] -= 1
        if bundleRefCounts[path] ?? 0 <= 0 {
            openBundles.removeValue(forKey: path)
            bundleRefCounts.removeValue(forKey: path)
            tooot_clap_bundle_close(bundle)
        }
    }

    /// Instantiates `info.pluginID` from its bundle. Initializes, activates, and
    /// starts processing. Returns nil if any step fails.
    public init?(info: CLAPPluginInfo, sampleRate: Double, maxFrames: UInt32) {
        guard let bundle = Self.retainBundle(path: info.bundlePath) else { return nil }
        // Factory lookup failure must release the retain we just took,
        // otherwise the shared handle would stay open forever.
        guard let factoryPtr = tooot_clap_bundle_factory(bundle) else {
            Self.releaseBundle(path: info.bundlePath)
            return nil
        }

        // Allocate + zero-init host struct, then fill.
        let host = UnsafeMutablePointer<clap_host_t>.allocate(capacity: 1)
        host.initialize(to: clap_host_t())

        let nameC    = strdup("PROJECT ToooT")!
        let vendorC  = strdup("mstits")!
        let urlC     = strdup("https://github.com/mstits/Tooot")!
        let versionC = strdup("1.0")!
        let strings: [UnsafeMutablePointer<CChar>] = [nameC, vendorC, urlC, versionC]

        host.pointee = clap_host_t(
            clap_version:     clap_version_t(major: 1, minor: 2, revision: 0),
            host_data:        nil,
            name:             UnsafePointer(nameC),
            vendor:           UnsafePointer(vendorC),
            url:              UnsafePointer(urlC),
            version:          UnsafePointer(versionC),
            get_extension:    nil,
            request_restart:  nil,
            request_process:  nil,
            request_callback: nil
        )

        // Create + init + activate.
        let factory = factoryPtr.pointee
        guard let create = factory.create_plugin else {
            Self.cleanup(host: host, strings: strings, bundlePath: info.bundlePath)
            return nil
        }
        let plugin: UnsafePointer<clap_plugin_t>? = info.pluginID.withCString { idC in
            create(factoryPtr, host, idC)
        }
        guard let plugin else {
            Self.cleanup(host: host, strings: strings, bundlePath: info.bundlePath)
            return nil
        }

        if let initFn = plugin.pointee.`init`, !initFn(plugin) {
            plugin.pointee.destroy?(plugin)
            Self.cleanup(host: host, strings: strings, bundlePath: info.bundlePath)
            return nil
        }
        if let activate = plugin.pointee.activate,
           !activate(plugin, sampleRate, 1, maxFrames) {
            plugin.pointee.destroy?(plugin)
            Self.cleanup(host: host, strings: strings, bundlePath: info.bundlePath)
            return nil
        }
        // D-81: start_processing's return is checked, not assumed — a plugin
        // that refuses to start must not be hosted as an active instance.
        if let start = plugin.pointee.start_processing, !start(plugin) {
            fputs("CLAPHost: \(info.name) start_processing failed — load aborted\n", stderr)
            plugin.pointee.deactivate?(plugin)
            plugin.pointee.destroy?(plugin)
            Self.cleanup(host: host, strings: strings, bundlePath: info.bundlePath)
            return nil
        }

        self.bundle      = bundle
        self.plugin      = plugin
        self.info        = info
        self.hostPtr     = host
        self.hostStrings = strings
        self.isActive    = true
    }

    deinit {
        if isActive {
            plugin.pointee.stop_processing?(plugin)
            plugin.pointee.deactivate?(plugin)
        }
        plugin.pointee.destroy?(plugin)
        // D-81: release (not close) — the bundle stays open while any other
        // instance of the same plugin lives, and only the last release runs
        // entry->deinit + dlclose.
        Self.releaseBundle(path: info.bundlePath)
        hostStrings.forEach { free($0) }
        hostPtr.deallocate()
    }

    private static func cleanup(host: UnsafeMutablePointer<clap_host_t>,
                                strings: [UnsafeMutablePointer<CChar>],
                                bundlePath: String) {
        releaseBundle(path: bundlePath)
        strings.forEach { free($0) }
        host.deallocate()
    }

    /// Processes a block of audio in-place on (bufferL, bufferR).
    /// Called from the CoreAudio render thread — must not allocate.
    public func process(bufferL: UnsafeMutablePointer<Float>,
                        bufferR: UnsafeMutablePointer<Float>,
                        frames:  UInt32) {
        guard isActive, let processFn = plugin.pointee.process else { return }

        var lOpt: UnsafeMutablePointer<Float>? = bufferL
        var rOpt: UnsafeMutablePointer<Float>? = bufferR

        withUnsafeMutablePointer(to: &lOpt) { lpp in
            withUnsafeMutablePointer(to: &rOpt) { rpp in
                // CLAP wants an array of channel pointers: data32[0] = L, data32[1] = R.
                var inChannels:  [UnsafeMutablePointer<Float>?] = [bufferL, bufferR]
                var outChannels: [UnsafeMutablePointer<Float>?] = [bufferL, bufferR]

                inChannels.withUnsafeMutableBufferPointer { inBuf in
                    outChannels.withUnsafeMutableBufferPointer { outBuf in
                        var audioIn = clap_audio_buffer_t(
                            data32: inBuf.baseAddress,
                            data64: nil,
                            channel_count: 2,
                            latency: 0,
                            constant_mask: 0)
                        var audioOut = clap_audio_buffer_t(
                            data32: outBuf.baseAddress,
                            data64: nil,
                            channel_count: 2,
                            latency: 0,
                            constant_mask: 0)
                        var inEvents  = clap_input_events_t(
                            ctx: nil,
                            size: { _ in 0 },
                            get:  { _, _ in nil })
                        var outEvents = clap_output_events_t(
                            ctx: nil,
                            try_push: { _, _ in false })

                        // Each pointer field is captured into clap_process_t and used
                        // synchronously inside processFn. Nested withUnsafeMutablePointer
                        // ensures the addresses are stable for the duration of the call —
                        // satisfies the [#TemporaryPointers] check.
                        withUnsafeMutablePointer(to: &audioIn) { aiP in
                            withUnsafeMutablePointer(to: &audioOut) { aoP in
                                withUnsafeMutablePointer(to: &inEvents) { ieP in
                                    withUnsafeMutablePointer(to: &outEvents) { oeP in
                                        var proc = clap_process_t(
                                            steady_time:         0,
                                            frames_count:        frames,
                                            transport:           nil,
                                            audio_inputs:        aiP,
                                            audio_inputs_count:  1,
                                            audio_outputs:       aoP,
                                            audio_outputs_count: 1,
                                            in_events:           ieP,
                                            out_events:          oeP)
                                        _ = processFn(plugin, &proc)
                                    }
                                }
                            }
                        }
                        _ = lpp; _ = rpp
                    }
                }
            }
        }
    }
}
