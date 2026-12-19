/*
 *  PROJECT ToooT (Tests)
 *  Hosted-instrument MIDI input, delivered off the main thread.
 */

import XCTest
import CoreMIDI
@testable import ToooT_Core
@testable import ToooT_UI

@MainActor
final class HostedMIDIReceiveTests: XCTestCase {

    /// CoreMIDI delivers on its own thread. A block that inherited main-actor
    /// isolation traps here instead of staging the events.
    func testReceiveBlockRunsOffTheMainThread() {
        let ring = AtomicRingBuffer<HostedMIDIEvent>(capacity: 64)
        Self.deliverInBackground(words: [0x2093_3C64, 0x2093_3C00, 0x2083_3C40, 0x20B3_0740],
                                 to: AudioHost.hostedMIDIReceiveBlock(ring: ring))

        var received: [[UInt8]] = []
        while let event = ring.pop() {
            XCTAssertEqual(event.trackerChannel, -1)
            received.append([event.status, event.d1, event.d2])
        }
        XCTAssertEqual(received, [
            [0x93, 0x3C, 0x64],   // note on
            [0x83, 0x3C, 0x00],   // note on with velocity 0 becomes note off
            [0x83, 0x3C, 0x40],   // note off
            [0xB3, 0x07, 0x40],   // control change
        ])
    }

    private nonisolated static func deliverInBackground(words: [UInt32],
                                                        to block: @escaping MIDIReceiveBlock) {
        nonisolated(unsafe) let block = block
        let done = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            var list = MIDIEventList()
            var packet = MIDIEventListInit(&list, ._1_0)
            for word in words {
                var word = word
                packet = MIDIEventListAdd(&list, MemoryLayout<MIDIEventList>.size, packet, 0, 1, &word)
            }
            withUnsafePointer(to: &list) { block($0, nil) }
            done.signal()
        }
        done.wait()
    }
}
