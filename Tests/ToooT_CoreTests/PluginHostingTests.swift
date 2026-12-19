/*
 *  PROJECT ToooT (Tests)
 *  Copyright (c) 2026 mstits. Released under the MIT License (see LICENSE).
 *  Plugin hosting — AUv3 discovery, load state, and rack bookkeeping.
 */

import XCTest
import ToooT_Core
import ToooT_Plugins
import ToooT_UI
import AVFoundation

final class PluginHostingTests: XCTestCase {

    @MainActor
    func testPluginDiscovery() async {
        let manager = AUv3HostManager()
        manager.discoverPlugins()

        // Falsifiable contract of a completed scan: the manager records that it
        // scanned, and the result is a well-defined (possibly empty) list — on a
        // headless CI runner zero plugins is a valid outcome, but the scan itself
        // must have run and be reproducible.
        XCTAssertTrue(manager.hasScanned, "AUv3 discovery must record a completed scan")
        let first = manager.availablePlugins.count
        manager.discoverPlugins()
        XCTAssertEqual(manager.availablePlugins.count, first,
                       "Discovery must be deterministic (first \(first), second \(manager.availablePlugins.count))")
        print("Discovered \(first) AUv3 plugins.")
    }

    @MainActor
    func testExternalInstrumentLoading() async throws {
        // Mock a MusicDevice component description (e.g., A DLSMusicDevice)
        let desc = AudioComponentDescription(
            componentType: kAudioUnitType_MusicDevice,
            componentSubType: 0x646c7320, // 'dls '
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )

        // Check if this component exists on the system BEFORE host.setup() —
        // setup() builds the full AVAudioEngine stack, which can throw on a
        // headless runner; that must surface as an XCTSkip, not a hard failure.
        // Absence is environmental → visible skip, never a silent pass.
        guard AVAudioUnitComponentManager.shared().components(matching: desc).first != nil else {
            throw XCTSkip("DLSMusicDevice not present on this system")
        }

        let host = AudioHost()
        try await host.setup()
        try await host.loadPlugin(component: desc, for: 0)
        XCTAssertTrue(host.loadedPluginsSnapshot.contains { $0.id == "0_inst" },
                      "Host must record the loaded instrument in channel 0's instrument slot " +
                      "(slots: \(host.loadedPluginsSnapshot.map { $0.id }))")
    }

    @MainActor
    func testEffectLoading() async throws {
        // Mock an Effect component description (e.g., Peak Limiter)
        let desc = AudioComponentDescription(
            componentType: kAudioUnitType_Effect,
            componentSubType: 0x6c696d69, // 'limi'
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )

        // Component-existence guard BEFORE host.setup() — same headless-runner
        // rationale as testExternalInstrumentLoading: a throw inside setup()
        // must be an XCTSkip, not a hard failure.
        guard AVAudioUnitComponentManager.shared().components(matching: desc).first != nil else {
            throw XCTSkip("PeakLimiter not present on this system")
        }

        let host = AudioHost()
        try await host.setup()
        try await host.loadPlugin(component: desc, for: 0)
        XCTAssertTrue(host.loadedPluginsSnapshot.contains { $0.id.hasPrefix("0_") },
                      "Host must record the loaded effect in channel 0's insert slots " +
                      "(slots: \(host.loadedPluginsSnapshot.map { $0.id }))")
    }
}
