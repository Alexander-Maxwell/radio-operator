import Foundation

/// `RadioOperator --probe-echo-note <note.md>`: how many Me lines of a saved
/// note the echo sweep would hide, judged by words alone. A note keeps no audio
/// envelopes, so this assumes echo was proven at every moment: an upper bound on
/// what the live sweep hides (with headphones, or where the audio never shows the
/// leak, it hides fewer, down to none). Prints counts only, never transcript text.
enum EchoNoteProbe {

    /// Speaking rate used to give each line an end time (a note keeps only starts).
    static let wordsPerSecond = 2.6

    static func report(_ content: String) -> String {
        let turns = MeetingNoteParser.parse(content).turns
        var me: [EchoSegment] = [], them: [EchoSegment] = []
        for turn in turns {
            guard let sec = clockSeconds(turn.time) else { continue }
            let words = Double(EchoSweep.tokens(turn.text).count)
            let start = Double(sec) * 1000
            let s = EchoSegment(startMs: start, endMs: start + max(1, words / wordsPerSecond) * 1000, text: turn.text)
            if turn.speaker == .me { me.append(s) } else { them.append(s) }
        }
        let proven = EchoSweep.echoIndices(me: me, them: them, evidence: EchoEvidence(echo: true))
        let none = EchoSweep.echoIndices(me: me, them: them, evidence: .none)
        var bands: [String: (all: Int, hidden: Int)] = [:]
        let hiddenSet = Set(proven)
        for (k, m) in me.enumerated() {
            let n = EchoSweep.tokens(m.text).count
            let band = n < 3 ? "1-2 words" : n < 6 ? "3-5 words" : n < 8 ? "6-7 words" : "8+ words"
            bands[band, default: (0, 0)].all += 1
            if hiddenSet.contains(k) { bands[band, default: (0, 0)].hidden += 1 }
        }
        var out = [
            "lines: \(turns.count) (me \(me.count), them \(them.count))",
            "hidden if echo proven throughout: \(proven.count) of \(me.count) me lines (\(pct(proven.count, me.count)))",
            "hidden with no echo heard (headphones): \(none.count)",
        ]
        for band in ["1-2 words", "3-5 words", "6-7 words", "8+ words"] {
            let b = bands[band] ?? (0, 0)
            out.append("  \(band): \(b.hidden) of \(b.all)")
        }
        return out.joined(separator: "\n")
    }

    private static func pct(_ a: Int, _ b: Int) -> String {
        b == 0 ? "-" : String(format: "%.0f%%", Double(a) * 100 / Double(b))
    }

    private static func clockSeconds(_ s: String) -> Int? {
        let p = s.split(separator: ":").compactMap { Int($0) }
        guard p.count == 3 else { return nil }
        return p[0] * 3600 + p[1] * 60 + p[2]
    }
}
