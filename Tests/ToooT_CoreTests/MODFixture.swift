/*
 *  PROJECT ToooT (Tests)
 *  Runtime-generated ProTracker MOD fixture.
 *
 *  Tests must never depend on files under a specific user's home directory,
 *  so every test that needs a MOD generates one here.
 *
 *  Layout: 20-byte title · 31×30-byte instrument headers · song length · 127 ·
 *          128-byte order table · "M.K." · patterns (64 rows × 4 ch × 4 B) ·
 *          64 bytes of signed 8-bit sine sample data.
 */

import Foundation

enum MODFixture {

    /// Writes a minimal valid ProTracker MOD.
    ///
    /// - `patterns`: number of patterns; the order table maps 0..<patterns.
    /// - `noteEveryRow`: stamp a noteOn (period 214, instrument 1) into every
    ///   cell so every order of the song produces audio.
    /// - `breakCell`: optionally stamp a pattern-break (effect 0x0D, BCD param)
    ///   into pattern 0 — the cell carries no note, so the transpiler decodes
    ///   it as `.patternBreak`.
    static func write(to url: URL,
                      patterns: Int,
                      noteEveryRow: Bool,
                      breakCell: (row: Int, channel: Int, param: UInt8)? = nil) throws {
        var data = Data(repeating: 0, count: 1084 + patterns * 64 * 4 * 4)

        // Instrument 1: 64-byte sample (32 words), finetune 0, volume 64,
        // full-length forward loop so triggered voices sustain.
        data[20 + 22] = 0x00; data[20 + 23] = 0x20   // big-endian length = 32 words = 64 bytes
        data[20 + 25] = 64                            // default volume
        data[20 + 26] = 0x00; data[20 + 27] = 0x00    // loop start word = 0
        data[20 + 28] = 0x00; data[20 + 29] = 0x20    // loop length = 32 words → whole sample

        data[950] = UInt8(patterns)
        data[951] = 127
        for i in 0..<patterns { data[952 + i] = UInt8(i) }
        data.replaceSubrange(1080..<1084, with: "M.K.".data(using: .ascii)!)

        for p in 0..<patterns {
            let base = 1084 + p * 64 * 4 * 4
            for row in 0..<64 {
                for ch in 0..<4 {
                    let off = base + (row * 4 * 4) + (ch * 4)
                    if let bc = breakCell, p == 0, row == bc.row, ch == bc.channel {
                        data[off + 2] = 0x1D   // sample_lo nibble = 1, effect = 0x0D
                        data[off + 3] = bc.param
                    } else if noteEveryRow {
                        data[off + 0] = 0x00; data[off + 1] = 0xD6   // period 214
                        data[off + 2] = 0x10; data[off + 3] = 0x00   // instrument 1, no effect
                    }
                }
            }
        }

        for j in 0..<64 { data.append(UInt8(bitPattern: Int8(sinf(Float(j) * .pi / 32.0) * 60.0))) }
        try data.write(to: url)
    }
}
