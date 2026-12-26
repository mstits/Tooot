# `.mad` file format

Native ToooT project file. All multi-byte values are little-endian.

## Top-level layout

```mermaid
flowchart TD
    Header["Fixed header and order list"] --> Cells["Pattern cells"]
    Cells --> Headers["Instrument headers"]
    Headers --> Samples["Int16 PCM samples"]
    Samples -.-> Trailer["Optional TOOO state"]
```

Offsets are decimal. Read the version before combining split counts.

| Bytes | Field |
|---|---|
| 0–3 | `MADK`, `MADG` or `Tooo` signature |
| 4–35 | Zero-padded title |
| 36–289 | Reserved |
| 290 | Order count high byte from v2 |
| 291 | Channel count high byte from v3 |
| 292 | Pattern count |
| 293 | Channel count low byte |
| 294 | Format version |
| 295 | Instrument count |
| 296 | Order count low byte from v2 |
| 297–1295 | Up to 999 pattern indices |
| 1296 onward (`0x510`) | `patterns × 64 × channels × 5` bytes of cells, then one 232-byte header per instrument |

**Format versions (byte 294).** `0`/`1` are legacy (ASCII text, byte-sized
channel count, semitone-only notes), `2` added the order-list count and the
`transport` trailer key, `3` adds the 16-bit channel count and the fine-pitch
cent encoding, and `4` (current) adds the natural sample rate in the
instrument header's spare bytes 48..51. Readers tolerate any value and parse
with the current layout, applying each feature only at its version gate.

**Channel count (bytes 293 + 291, version 3).** The engine world holds 256
channels, which does not fit one byte — a byte clamp saturates at 255 and
silently drops the channel-256 column on save. Writers from version 3 onward store the
count as a 16-bit little-endian value: the low 8 bits in byte 293 and the
high bits in byte 291, one of the reserved header bytes —
`count = byte293 | (byte291 << 8)`. Version 0–2 files store the count in
byte 293 alone (they never declared more than 255). Readers reject a count
outside `1…256` as malformed.

**Order-list count (bytes 296 + 290, version 2).** A single byte cannot
express every legal count (the order list holds up to 999 positions), so
writers from version 2 onward store the live order-list length as a 16-bit little-endian
value: the low 8 bits in byte 296 and the high bits in byte 290, one of the
reserved header bytes — `count = byte296 | (byte290 << 8)`, valid up to 999.
The list itself holds UInt8 pattern indices. Both loaders clamp every
entry to 0...99 at parse — `MADParser` for `.mad` files and
`FormatTranspiler` for MOD imports — because the event slab and the
engine's row map hold only 100 patterns, and an unclamped byte would
flow through `EngineSharedState.currentPattern` into out-of-bounds slab
indexing. Values ≥ 100 in the file never reach the engine. Legacy files
(versions 0/1) left both bytes zero (the reserved region was always zero);
readers detect that and derive the count as *last-nonzero-entry + 1*
(minimum 1), matching how those files always played back.

Pattern count is capped at 100 (`MADParser.kMaxStoredPatterns`, matching the
engine's row-map capacity): `MADWriter` clamps the declared `numPatterns` and
truncates the pattern block to match before writing, and `MADParser` also
skips rows beyond that capacity defensively when reading an untrusted file.

**Strict section lengths.** The pattern-data block (`numPatterns × 64 ×
numChannels × 5` bytes) and the instrument-header table
(`numInstruments × 232` bytes) are structural: a section cut short by EOF is
a corrupt file and the loader throws `MADParseError.malformed` naming the
section and offset — it never silently loads a truncated song. Two aux
sections stay tolerant by design: sample PCM is clamped to EOF and the parser’s available bank capacity, and the optional TOOO trailer is simply absent
if the file ends early (the song still loads without plugin states).

## Pattern cell

| Byte | Meaning |
|---|---|
| 0 | Note: `0` = empty, `1..127` = MIDI note, `0xFE` = note off, `0x80..0xFD` = invalid (no note decoded) |
| 1 | Instrument (1-indexed) |
| 2 | Volume: `0..64` → velocity, `0xFF` = no change |
| 3 | Effect command |
| 4 | Effect parameter |

Notes are encoded as MIDI numbers (A4 = 69). On load, frequency is derived
as `440 * 2 ^ ((note - 69) / 12)`.

**Note byte range.** Only `1..127` (`0x01..0x7F`) and `0xFE` are defined. A
cell from a corrupt or hand-edited file whose note byte falls in
`0x80..0xFD` decodes as no note at all — the volume and effect columns
still apply, but no garbage frequency is produced.

**Fine pitch (version 3).** A note cell whose effect command is the
dedicated fine-pitch marker `0xF0` stores the sub-semitone remainder of the
note's frequency in the parameter byte as signed cents (Int8 two's
complement, `-127…+127`; a value of 0 means "no cents"). On load the
frequency is `440 * 2 ^ ((note - 69) / 12) * 2 ^ (cents / 1200)`, which
restores the saved frequency to well under a cent of error — odd-rate and
microtonal notes are no longer quantized onto the A440 semitone grid on
every save. The marker must live on its own command byte: command `0x00`
with a nonzero parameter is a real arpeggio that the engine plays on the
note, so encoding cents there corrupted every fine-pitched note on reload
and made imported arpeggios indistinguishable from cents. Two documented
losses remain: a note that also carries a real effect command (or a
leftover parameter) has no free slot for the marker and quantizes to the
nearest semitone, and frequencies outside note bytes `1..127` cannot be
encoded at all (the writer clamps, dropping the marker with the note).
Pre-version-3 files never carry the marker, so their cells are never
reinterpreted.

**Volume on a note-off row.** A note-off cell may carry a volume level —
via the volume column (`0..64`) or a `0x0C` set-volume command. The level
rides the event's velocity slot (`value2`) so it survives save/load; the
volume column wins when it holds a real value, otherwise the `0x0C`
parameter fills in.

**Effect command `0x0C` (set volume).** The level is `parameter / 64`,
clamped to `0..64` before the division — a corrupt parameter byte can never
decode as a velocity above 1. On a note row the level rides the velocity
slot; on an effect-only row the cell decodes as a set-volume event whose
level rides `value1`.

**Effect command `0x0B` / `0x0D` (order control).** `0x0B` is a pattern
jump: the parameter byte is the target order index as a plain binary
value. `0x0D` is a pattern break to a row inside the next order position:
the parameter byte is stored on disk in BCD — high nibble = tens, low
nibble = units — so `0x12` means row 12, not 18. The byte is stored
unconverted (`MADWriter` serializes `effectParam` verbatim); both the
loaders' decode and the engine's note-row fallback BCD-decode it
(`(param >> 4) * 10 + (param & 0x0F)`).

## Instrument header (232 bytes)

| Offset | Size | Content |
|---|---|---|
| 0 | 32 | Name (UTF-8, zero-padded; ASCII in versions 0/1) |
| 32 | 4 | Sample length in frames (UInt32 LE) |
| 36 | 4 | Loop start (UInt32 LE) |
| 40 | 4 | Loop length (UInt32 LE) |
| 44 | 1 | Finetune nibble (MAD extended — two's complement `-8..+7` in low nibble) |
| 46 | 1 | Stereo flag (`0` mono, `1` stereo interleaved) |
| 47 | 1 | Loop type (`0` none, `1` classic, `2` ping-pong) |
| 48 | 4 | Natural sample rate (Float32 LE, version 4; `0` = unknown) |

Offset 44 is the **only** finetune location in a MAD header. MAD has no
ProTracker-compatible byte 24: in the 232-byte MAD header that offset sits
inside the 32-byte name field, so the MOD-style duplicate write this format
once carried truncated names ≥ 25 characters, appended a garbage character
to shorter ones, and made negative finetunes (bytes `0x80..0xF0`) fail the
UTF-8 name decode. (Real ProTracker MOD files keep the D-69 high-nibble
byte 24 in their own 30-byte sample headers, where it does not overlap a
name; the MOD loader reads it there.)

Names and the song title are UTF-8 in version ≥ 2 files (ASCII is valid
UTF-8, so legacy titles and names read unchanged) and truncated on a
Character boundary at the 32-byte edge so no multi-byte sequence is split.

**Natural sample rate (bytes 48..51, version 4).** The first region's
content rate in Hz — the rate the audio was rendered, imported or resampled
AT when it was written into the sample bank — as a Float32 LE value.
Dispatch divides it by the live session rate on every render, so a project
moved between session rates keeps playing at the correct speed without
rewriting the stored value. Zero, negative or non-finite means "unknown":
dispatch falls back to the legacy raw-step read. Pre-version-4 files always
decode as unknown (every writer zeroed the header), which restores the
legacy speed — and unfreezes a low-engine-rate freeze — on reload. Only the
first region carries the field, matching the rest of the MAD header, which
round-trips region 0's length, loop, finetune and stereo flag only.

## Sample data

Samples are packed back-to-back in the order their instruments are written. For each instrument with `sampleLength > 0`:
- mono: `sampleLength * 2` bytes (Int16 PCM)
- stereo: `sampleLength * 4` bytes (interleaved L/R Int16 PCM)

Conversion to the engine's `Float32` representation uses `vDSP_vflt16` + `vDSP_vsmul(scale=1/32767)` on load and the inverse on write.

## Optional plugin-state trailer

After the last sample, an optional chunk may appear:

```mermaid
flowchart TD
    Tag["Offset 0, TOOO signature"] --> Len["Offset 4, UInt32 LE body length"]
    Len --> Body["Offset 8, JSON string dictionary"]
    Body --> Transport["transport as JSON text"]
    Body --> Data["Other keys as base64 data"]
```

The outer JSON maps string keys to string values. `MADParser` extracts `transport` separately and passes the remaining decoded data to the app. See [project state keys](#project-state-keys) for consumers.

The trailer is decoded **per key**: a single malformed entry (a non-string
value from a corrupt or hand-edited file) is dropped individually while the
rest of the trailer — all other plugin states and the transport metadata —
still loads. Keys whose value is not a JSON string never survive; a key
whose base64 payload does not decode is dropped the same way.

Version 2 adds one reserved key, `transport`: its value is a JSON-encoded
`{"bpm": Double, "ticksPerRow": Int}` string (a string, because the container
is a flat `[String: String]`). Both fields are optional — a partial transport
leaves that side of the tempo untouched on load. `MADParser` extracts the key
before the base64 plugin-state mapping; legacy files simply lack the key and
the loader keeps its current tempo.

## Project state keys

| Key | Representation and origin |
|---|---|
| `transport` | JSON text, handled separately by the parser |
| `pluginManifest` | JSON array of AU and CLAP slot descriptors. See [plugin persistence](PLUGINS.md#saving-and-reopening) |
| `3_inst`, `3_2`, `bus0_1`, `StereoWide`, `ProReverb` | Examples of property list data captured from Audio Units |
| `arrangement`, `session` | Layouts submitted by the two toolbar editors |
| `scene.<index>` | One mixer scene per occupied slot |
| `automation`, `ccLanes` | Automation bank and per-pattern controller dictionaries |
| `timingMap` | Marker and time signature data when provided by the producer |

`Timeline.buildStateBag` merges the host capture, retained keys, scenes and current nonempty lanes. Retaining a key through save and reload does not guarantee that its editor has applied it. The host consumes `pluginManifest` separately. See the [save diagram](ARCHITECTURE.md#file-format).

## Round-trip limits

- Version 4 preserves order count, channel count, optional transport and the natural rate of the first sample region. Additional regions are outside the instrument record.
- Names truncate at field boundaries. PCM conversion quantizes floating-point samples to signed 16-bit values. The volume column uses 64 steps per unit.
- The fine-pitch marker stores rounded whole cents, giving up to half a cent of rounding error in range. A competing effect uses the same bytes and leaves semitone precision. Note numbers outside 1–127 cannot round-trip reliably.
- Plugin recall also depends on the component being installed and exposing document state.

Check [MADWriter](../Sources/ToooT_IO/MADWriter.swift) and [MADParser](../Sources/ToooT_IO/MADParser.swift) together. UAT §18 covers the binary round trip, §71 checks merged state and `MIDIFileImportTests` covers a saved import.
