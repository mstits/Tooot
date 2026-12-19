/*
 *  PROJECT ToooT (ToooT_Plugins)
 *  Copyright (c) 2026 mstits. Released under the MIT License (see LICENSE).
 *
 *  AUv3 discovery utility.
 *
 *  Real hosting (per-channel insert chains, render-block wiring, state save/load)
 *  lives in `AudioHost` (ToooT_UI). This type exists solely to enumerate the
 *  AVAudioUnitComponent list for browser UIs and UAT coverage.
 */

import Foundation
import AVFoundation
import os.log

/// Discovers external Audio Units (instruments and effects).
///
/// `init()` no longer eagerly scans. The first launch with a fresh AUv3
/// cache can take 1–3 s for `AVAudioUnitComponentManager` to enumerate
/// every installed plug-in; doing that synchronously inside Timeline's
/// init blocks the main actor through cold launch. Callers either:
///
///   1. Call `discoverPlugins()` synchronously (UATRunner does this — it
///      wants the result deterministically).
///   2. `await discoverPluginsAsync()` from a background Task during
///      cold launch (Timeline does this — UI gets populated when the
///      scan finishes, no main-thread block).
///   3. Read `availablePlugins` directly — empty until discovery has run.
///
/// D-80: the scan state is synchronized. The manager is `@unchecked
/// Sendable` and its scanner runs on a detached task while the main actor
/// reads — plain vars were a data race. Both fields now live behind one
/// `NSLock`; readers get an immutable value snapshot (the array is a value
/// type, so the copy under the lock never aliases the scan's buffer).
public final class AUv3HostManager: @unchecked Sendable {
    private let stateLock = NSLock()
    private var scannedPlugins: [AVAudioUnitComponent] = []
    private var scannedOnce = false

    /// Every discovered AUv3 component (effects + instruments). Empty until
    /// the first scan completes; the returned array is a snapshot — later
    /// scans never mutate a previously returned value.
    public var availablePlugins: [AVAudioUnitComponent] {
        stateLock.lock()
        defer { stateLock.unlock() }
        return scannedPlugins
    }

    /// Whether a scan has completed (successfully or not — the flag marks
    /// "a scan ran", which is what UAT asserts).
    public var hasScanned: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return scannedOnce
    }

    public init() {}

    private static let scanLog = OSLog(
        subsystem: "com.apple.ProjectToooT", category: "ColdLaunch")

    public func discoverPlugins() {
        let id = OSSignpostID(log: Self.scanLog)
        os_signpost(.begin, log: Self.scanLog, name: "AUv3 scan", signpostID: id)
        defer { os_signpost(.end, log: Self.scanLog, name: "AUv3 scan", signpostID: id) }

        let effectDesc = AudioComponentDescription(
            componentType: kAudioUnitType_Effect,
            componentSubType: 0,
            componentManufacturer: 0,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        let instrumentDesc = AudioComponentDescription(
            componentType: kAudioUnitType_MusicDevice,
            componentSubType: 0,
            componentManufacturer: 0,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        let manager = AVAudioUnitComponentManager.shared()
        let effects = manager.components(matching: effectDesc)
        let instruments = manager.components(matching: instrumentDesc)
        // One locked publication: readers never observe a torn
        // (plugins, hasScanned) pair.
        stateLock.lock()
        scannedPlugins = effects + instruments
        scannedOnce = true
        stateLock.unlock()
    }

    /// Off-main-thread scan. Call once during cold launch from a Task —
    /// `availablePlugins` is populated on completion. Safe to call multiple
    /// times; later calls overwrite the previous result.
    public func discoverPluginsAsync() async {
        await Task.detached(priority: .utility) { [self] in
            self.discoverPlugins()
        }.value
    }
}
