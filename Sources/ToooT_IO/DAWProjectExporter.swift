/*
 *  PROJECT ToooT (ToooT_IO)
 *  DAW-Project XML exporter.
 *
 *  DAW-Project is the open interchange format originally proposed by
 *  Bitwig (https://github.com/bitwig/dawproject) — MIT-licensed,
 *  human-readable XML, supported by Bitwig / Cubase / Studio One. It's
 *  the right open answer to Avid's AAF (proprietary) and OMF (legacy).
 *
 *  This module is export-only for v1: serialize a `ToooT.Arrangement`
 *  to a `.dawproject` bundle (zip archive containing `project.xml` +
 *  `metadata.xml` + media references). Round-trip import is a follow-up.
 *
 *  Output layout:
 *    Project.dawproject/                 (actually a zipped bundle on disk)
 *      project.xml
 *      metadata.xml
 *      audio/                             (referenced WAV stems)
 *
 *  For v1 we emit `project.xml` as a plain file — zipping into a single
 *  `.dawproject` archive is the obvious next step (vendoring `ZIPFoundation`
 *  or using `NSFileCoordinator`'s archive features).
 */

import Foundation
import ToooT_Core

public struct DAWProjectExporter: Sendable {

    public init() {}

    /// Serialize an arrangement to a project.xml string.
    public func exportXML(_ arrangement: Arrangement, projectName: String = "ToooT Project") -> String {
        var lines: [String] = []
        lines.append("<?xml version=\"1.0\" encoding=\"UTF-8\"?>")
        lines.append("<Project version=\"1.0\">")

        // Application metadata
        lines.append("  <Application name=\"ToooT\" version=\"2.0\"/>")

        // Transport — BPM + signature.
        lines.append("  <Transport>")
        lines.append("    <Tempo value=\"\(arrangement.bpm)\" unit=\"bpm\"/>")
        let (n, d) = arrangement.timeSignature
        lines.append("    <TimeSignature numerator=\"\(n)\" denominator=\"\(d)\"/>")
        lines.append("  </Transport>")

        // Structure: a <Track> per arrangement track, each with <Clips> children.
        lines.append("  <Structure>")
        for track in arrangement.tracks {
            let trackName = escape(track.name)
            lines.append("    <Track id=\"track-\(track.id.uuidString)\" name=\"\(trackName)\" contentType=\"audio\">")
            lines.append("      <Channel solo=\"\(track.soloed)\" mute=\"\(track.muted)\"/>")
            lines.append("      <Clips>")
            for clip in track.clips {
                emitClip(clip, into: &lines, indent: "        ")
            }
            lines.append("      </Clips>")
            lines.append("    </Track>")
        }
        lines.append("  </Structure>")

        // Loop region — DAW-Project supports an "Arrangement" wrapper with loop.
        if let lo = arrangement.loopStart, let hi = arrangement.loopEnd {
            lines.append("  <Loop start=\"\(lo.value)\" end=\"\(hi.value)\" unit=\"beats\"/>")
        }

        lines.append("</Project>")
        return lines.joined(separator: "\n") + "\n"
    }

    /// Convenience — write the XML and a tiny metadata file beside it.
    public func write(_ arrangement: Arrangement, to directory: URL,
                      projectName: String = "ToooT Project") throws {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let xml = exportXML(arrangement, projectName: projectName)
        let xmlURL = directory.appendingPathComponent("project.xml")
        try xml.write(to: xmlURL, atomically: true, encoding: .utf8)

        let meta = """
        <?xml version="1.0" encoding="UTF-8"?>
        <MetaData>
          <Title>\(escape(projectName))</Title>
          <Application>ToooT</Application>
          <CreatedAt>\(ISO8601DateFormatter().string(from: Date()))</CreatedAt>
        </MetaData>
        """
        try meta.write(to: directory.appendingPathComponent("metadata.xml"),
                       atomically: true, encoding: .utf8)
    }

    // MARK: - Internals

    private func emitClip(_ clip: Clip, into lines: inout [String], indent: String) {
        let typeAttr: String
        switch clip.kind {
        case .pattern: typeAttr = "midi"   // DAW-Project has no first-class "pattern" — closest is MIDI
        case .audio:   typeAttr = "audio"
        case .midi:    typeAttr = "midi"
        }
        let name = escape(clip.name.isEmpty ? clip.kind.rawValue : clip.name)
        lines.append("\(indent)<Clip id=\"clip-\(clip.id.uuidString)\" name=\"\(name)\" type=\"\(typeAttr)\" time=\"\(clip.start.value)\" duration=\"\(clip.duration.value)\" unit=\"beats\">")
        lines.append("\(indent)  <Gain value=\"\(clip.gainLinear)\"/>")
        if clip.fadeInBeats.value > 0 {
            lines.append("\(indent)  <FadeIn duration=\"\(clip.fadeInBeats.value)\" unit=\"beats\"/>")
        }
        if clip.fadeOutBeats.value > 0 {
            lines.append("\(indent)  <FadeOut duration=\"\(clip.fadeOutBeats.value)\" unit=\"beats\"/>")
        }
        if clip.kind == .midi && !clip.midiEvents.isEmpty {
            lines.append("\(indent)  <Notes>")
            for ev in clip.midiEvents where ev.kind == .noteOn {
                // Pair noteOn with the next noteOff at the same MIDI note.
                let dur = clip.midiEvents
                    .first { $0.kind == .noteOff && $0.note == ev.note && $0.beatOffset > ev.beatOffset }
                    .map { $0.beatOffset - ev.beatOffset } ?? 0.25
                lines.append("\(indent)    <Note time=\"\(ev.beatOffset)\" duration=\"\(dur)\" key=\"\(ev.note)\" velocity=\"\(ev.velocity)\" channel=\"0\"/>")
            }
            lines.append("\(indent)  </Notes>")
        }
        if clip.kind == .audio {
            lines.append("\(indent)  <SourceRef offset=\"\(clip.sourceIndex)\" length=\"\(clip.sourceLength)\"/>")
        }
        if clip.kind == .pattern {
            lines.append("\(indent)  <PatternRef index=\"\(clip.sourceIndex)\"/>")
        }
        lines.append("\(indent)</Clip>")
    }

    private func escape(_ s: String) -> String {
        var out = s
        out = out.replacingOccurrences(of: "&", with: "&amp;")
        out = out.replacingOccurrences(of: "<", with: "&lt;")
        out = out.replacingOccurrences(of: ">", with: "&gt;")
        out = out.replacingOccurrences(of: "\"", with: "&quot;")
        return out
    }
}
