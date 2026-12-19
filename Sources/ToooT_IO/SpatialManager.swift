/*
 *  PROJECT ToooT (ToooT_IO)
 *  Copyright (c) 2026 mstits. Released under the MIT License (see LICENSE).
 *  PHASE 3D Spatial Audio Manager.
 */

import Foundation
import PHASE
import AVFoundation

/// High-performance 3D Spatial Audio Manager using Apple PHASE.
/// Ready for Vision Pro and Immersive 2026 workflows.
public final class SpatialManager: @unchecked Sendable {
    
    private let engine: PHASEEngine
    private let listener: PHASEListener
    private var sources: [Int: PHASESource] = [:]
    private var streamNodes: [Int: PHASEPushStreamNode] = [:]
    private var soundEvents: [Int: PHASESoundEvent] = [:]
    
    // Pre-allocated mono buffers for zero-allocation push
    private var bufferPools: [Int: [AVAudioPCMBuffer]] = [:]
    private var poolIndices: [Int: Int] = [:]
    private let poolSize = 3

    private let audioFormat: AVAudioFormat

    /// Guards the mutable source/stream/pool dictionaries. The manager is
    /// `@unchecked Sendable` with two writer/reader classes: the MAIN thread
    /// through `updateVoicePosition`/`getOrCreateSource` and the REAL-TIME
    /// thread through `pushAudio` (reads `streamNodes`/`bufferPools`/
    /// `poolIndices`). Before this lock the RT read raced the main-thread
    /// dict mutation — a dictionary crash, not just a torn value. The
    /// critical sections stay bounded: main-thread channel setup builds its
    /// PHASE objects and pool buffers OUTSIDE the lock and publishes the
    /// dictionary entries in one short section (holding the lock across the
    /// build blocked `pushAudio` behind main-thread allocation work — an
    /// RT-safety violation), and the RT critical section is two dictionary
    /// reads + `scheduleBuffer` (which locks internally in PHASE anyway) —
    /// no allocation, no unbounded work inside the lock.
    private let stateLock = NSLock()

    /// Initialize PHASE at the project's sample rate. Must match `AudioEngine.sampleRate`
    /// — the push-stream nodes reject buffers whose format doesn't line up.
    public init(sampleRate: Double = 44100) {
        self.engine = PHASEEngine(updateMode: .automatic)
        self.listener = PHASEListener(engine: engine)

        // Mono format for spatialization (PHASE head-relative mixer wants mono sources).
        self.audioFormat = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1)!
        
        // Position listener at center
        listener.transform = matrix_identity_float4x4
        try? engine.rootObject.addChild(listener)
        
        Task.detached(priority: .userInitiated) {
            try? self.engine.start()
        }
    }
    
    private func getOrCreateSource(for channel: Int) -> PHASESource {
        stateLock.lock()
        if let existing = sources[channel] {
            stateLock.unlock()
            return existing
        }
        stateLock.unlock()

        // Build everything the channel needs WITHOUT `stateLock` held: source
        // creation, PHASE graph registration, sound-event start and the pool
        // allocation are all main-thread work that allocates, and the RT
        // thread's `pushAudio` blocks on `stateLock` behind it. Until the
        // publication below, `pushAudio` simply finds no entries for
        // `channel` and returns — audio is not spatialized for that window.
        let source = PHASESource(engine: engine)
        try? engine.rootObject.addChild(source)
        let components = setupPHASEStream(for: channel, source: source)

        // Publish the built components in ONE short critical section (two
        // dictionary writes each, no allocation). Both writers are
        // main-thread callers, so the re-check below never fires today; it
        // keeps a future second publisher from clobbering a published
        // channel with a duplicate build.
        stateLock.lock()
        if let existing = sources[channel] {
            stateLock.unlock()
            return existing
        }
        sources[channel] = source
        if let node = components.node {
            streamNodes[channel] = node
            // Publish the pool only when it actually holds buffers — an
            // empty pool published with index 0 would crash `pushAudio`'s
            // `pool[idx]` subscript; leaving it unpublished makes
            // `pushAudio` return instead.
            if !components.pool.isEmpty {
                bufferPools[channel] = components.pool
                poolIndices[channel] = 0
            }
        }
        if let event = components.event {
            soundEvents[channel] = event
        }
        stateLock.unlock()
        return source
    }

    /// Builds one channel's spatial stream: mixer + stream-node definitions,
    /// the registered sound-event asset, the started `PHASESoundEvent` with
    /// its push-stream node, and the pre-allocated buffer pool. Creates and
    /// allocates WITHOUT holding `stateLock` (see `getOrCreateSource`) and
    /// mutates no shared state — the caller publishes the returned components.
    private func setupPHASEStream(for channel: Int, source: PHASESource)
        -> (node: PHASEPushStreamNode?, event: PHASESoundEvent?, pool: [AVAudioPCMBuffer]) {
        // 1. Mixer Definition (Spatial head-relative for true 3D)
        let spatialPipeline = PHASESpatialPipeline(flags: [.directPathTransmission])!
        let spatialMixerDefinition = PHASESpatialMixerDefinition(spatialPipeline: spatialPipeline)
        spatialMixerDefinition.distanceModelParameters = PHASEGeometricSpreadingDistanceModelParameters()

        // 2. Stream Node Definition
        let streamNodeDefinition = PHASEPushStreamNodeDefinition(
            mixerDefinition: spatialMixerDefinition,
            format: audioFormat,
            identifier: "stream-\(channel)"
        )

        // 3. Register Asset
        let assetIdentifier = "event-\(channel)"
        do {
            try engine.assetRegistry.registerSoundEventAsset(
                rootNode: streamNodeDefinition,
                identifier: assetIdentifier
            )
        } catch {
            print("Failed to register PHASE sound event asset: \(error)")
        }

        // 4. Mixer Parameters
        let mixerParameters = PHASEMixerParameters()
        mixerParameters.addSpatialMixerParameters(
            identifier: spatialMixerDefinition.identifier,
            source: source,
            listener: listener
        )

        // 5. Start Sound Event
        guard let soundEvent = try? PHASESoundEvent(
            engine: engine,
            assetIdentifier: assetIdentifier,
            mixerParameters: mixerParameters
        ) else { return (nil, nil, []) }

        var node: PHASEPushStreamNode?
        var pool: [AVAudioPCMBuffer] = []
        if let streamNode = soundEvent.pushStreamNodes["stream-\(channel)"] {
            node = streamNode
            // Pre-allocate buffer pool for this channel
            for _ in 0..<poolSize {
                if let buf = AVAudioPCMBuffer(pcmFormat: audioFormat, frameCapacity: 4096) {
                    pool.append(buf)
                }
            }
        }
        soundEvent.start()
        return (node, soundEvent, pool)
    }
    
    /// Pre-warms PHASE sources and stream nodes for the first `count` channels on the main thread.
    /// Must be called before playback starts so that `pushAudio(channel:buffer:frames:)` —
    /// which is called from the CoreAudio real-time thread — never creates PHASE objects
    /// on the wrong thread (PHASE API is not real-time-thread-safe).
    public func preloadChannels(count: Int) {
        for i in 0..<count {
            _ = getOrCreateSource(for: i)
        }
    }

    /// Moves one channel's PHASE source. Main-thread publisher (D-92): the
    /// spatial drag reaches this through `AudioHost.publishSpatialPositions`;
    /// a channel that was never pre-warmed gets its source created here,
    /// which is why the dictionary access is locked (see `stateLock`).
    public func updateVoicePosition(channel: Int, x: Float, y: Float, z: Float) {
        let source = getOrCreateSource(for: channel)
        
        // Update 3D Transform
        var transform = matrix_identity_float4x4
        transform.columns.3 = SIMD4<Float>(x, y, z, 1.0)
        source.transform = transform
    }
    
    /// Routes actual audio data from the tracker engine into PHASE.
    /// This is called from the high-priority audio thread.
    public func pushAudio(channel: Int, buffer: UnsafePointer<Float>, frames: Int) {
        // D-92 (producer half): the dictionaries this reads are also mutated
        // by main-thread `updateVoicePosition` source creation — the lock is
        // what makes that coexistence memory-safe. Bounded critical section:
        // lookups, one memcpy and the schedule call; nothing allocates.
        stateLock.lock()
        defer { stateLock.unlock() }
        guard let node = streamNodes[channel],
              let pool = bufferPools[channel],
              let idx = poolIndices[channel] else { return }

        let pcmBuffer = pool[idx]
        pcmBuffer.frameLength = AVAudioFrameCount(frames)

        // Copy mono data into the pre-allocated AVAudioPCMBuffer
        if let dest = pcmBuffer.floatChannelData?[0] {
            memcpy(dest, buffer, frames * MemoryLayout<Float>.size)
        }

        // Schedule in PHASE engine
        node.scheduleBuffer(buffer: pcmBuffer)

        // Cycle pool index
        poolIndices[channel] = (idx + 1) % poolSize
    }
    
    public func setReverbPreset(_ preset: PHASEReverbPreset) {
        // Apply the preset to the PHASE engine's default reverb setting.
        // This affects all spatial sources in the scene simultaneously.
        engine.defaultReverbPreset = preset
    }
    
    /// Tears down all PHASE resources to prevent memory leaks.
    public func stop() {
        engine.stop()
        stateLock.lock()
        defer { stateLock.unlock() }
        for (_, event) in soundEvents { event.stopAndInvalidate() }
        soundEvents.removeAll()
        streamNodes.removeAll()
        sources.removeAll()
        bufferPools.removeAll()
        poolIndices.removeAll()
    }
}
