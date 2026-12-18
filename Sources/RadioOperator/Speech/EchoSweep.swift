import Foundation

// Echo sweep: drops "Me" lines that are the far side's voice heard back through
// the speakers. Without headphones the mic hears the other side, so the same
// words land on both tracks; the system track is the clean copy, so the copy on
// the mic track is the one hidden.
//
// Ported from Yogurt (FrigadeHQ/yogurt, MIT), app/src/main/asr/echo.ts. See
// THIRD_PARTY_NOTICES.md. Thresholds and rules are kept as Yogurt tuned them.

/// One final line of transcript on the meeting's audio timeline (ms).
struct EchoSegment: Equatable, Sendable {
    var startMs: Double
    var endMs: Double
    var text: String
}

/// What a mic line's own audio says (EchoDetector.over): the mic followed their
/// track over it (correlated); it was no louder than the leak usually is
/// (loud: little on it beyond their voice); it was nothing but their voice from
/// the speakers (pure).
struct EchoMoment: Equatable, Sendable {
    var correlated: Bool
    var loud: Bool
    var pure: Bool
}

/// Echo evidence for this meeting. `echo`: heard in the audio (EchoDetector.present).
/// Without it nothing is ever hidden: with headphones a short reply that repeats
/// their words is the person's own.
struct EchoEvidence {
    var echo: Bool
    /// Whether the mic echoed in the 2 s window holding a moment (ms). nil: always.
    var correlatedAt: ((Double) -> Bool)?
    /// A line's own span judged on the audio; nil before the room's lag is known.
    var over: ((Double, Double) -> EchoMoment?)?
    /// The mic track sits this far behind theirs (ms): their lines are moved that much later.
    var offsetMs: Double?

    static let none = EchoEvidence(echo: false)
}

enum EchoVerdict: Equatable, Sendable {
    case keep
    case high
    case uncertain

    var isEcho: Bool { self != .keep }
}

enum EchoSweep {

    /// Window around their line inside which a mic line may be its copy.
    static let windowMs: Double = 1500
    /// A long line (8+ words) is an echo at this share of its words found in theirs.
    static let threshold = 0.6
    static let longTokens = 8
    /// 6 or 7 words: a few shared words come easily, so a stricter share.
    static let midThreshold = 0.8
    static let midTokens = 6
    /// Under 6 words: nearly whole, and only while the mic really echoed then.
    static let shortThreshold = 0.95
    /// Against several of their lines at once, more of the words must be there.
    static let joinedThreshold = 0.75
    /// A one or two word reply is too short to compare by words.
    static let minTokens = 3
    /// The speakers' tail: a mic line starting later than this after their line ended is the person's own (a read-back).
    static let tailMs: Double = 500
    /// A line the audio calls pure still needs this many of its words in their line.
    static let pureShared = 3

    /// Sounds that are not words.
    private static let filler = try! Regex("^(um+|uh+|hm+|mm+|mhm|erm|ah|oh|eh|huh)$")
    /// The person's own short replies: never hidden, however their words fit in theirs.
    static let ack: Set<String> = [
        "yeah", "yes", "yep", "yup", "no", "nope", "right", "okay", "ok", "sure", "exactly", "true",
        "agreed", "fine", "great", "good", "thanks", "thank", "you", "please", "sorry", "absolutely",
        "definitely", "indeed", "correct", "cool", "perfect", "hi", "hello", "bye", "alright", "well",
        "so", "and", "but", "i", "me", "too", "also",
    ]

    static func isFiller(_ word: String) -> Bool { (try? filler.wholeMatch(in: word)) != nil }

    // MARK: - Words

    /// Words, lowercased, without punctuation. Text without spaces (Japanese,
    /// Chinese) is compared by character.
    static func tokens(_ text: String) -> [String] {
        var out: [String] = []
        var current = String.UnicodeScalarView()
        func flush() {
            guard !current.isEmpty else { return }
            let word = String(current)
            if word.unicodeScalars.contains(where: isCJK) {
                out.append(contentsOf: word.map(String.init))
            } else {
                out.append(word)
            }
            current = String.UnicodeScalarView()
        }
        for scalar in text.lowercased().unicodeScalars {
            if isWordScalar(scalar) { current.append(scalar) } else { flush() }
        }
        flush()
        return out
    }

    private static func isWordScalar(_ s: Unicode.Scalar) -> Bool {
        switch s.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
             .decimalNumber, .letterNumber, .otherNumber:
            return true
        default:
            return false
        }
    }

    private static func isCJK(_ s: Unicode.Scalar) -> Bool {
        switch s.value {
        case 0x3040...0x309F, 0x30A0...0x30FF, 0x31F0...0x31FF,   // Hiragana, Katakana
             0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF,   // Han
             0x20000...0x2FA1F:
            return true
        default:
            return false
        }
    }

    /// How many of a's words b has too (each counted as often as it appears in both).
    static func sharedCount(_ a: [String], _ b: [String]) -> Int {
        var left: [String: Int] = [:]
        for w in b { left[w, default: 0] += 1 }
        var shared = 0
        for w in a {
            if let n = left[w], n > 0 { shared += 1; left[w] = n - 1 }
        }
        return shared
    }

    static func sharedTokens(_ a: String, _ b: String) -> Int { sharedCount(tokens(a), tokens(b)) }

    /// Share of the shorter text's words that the other has too.
    static func tokenOverlap(_ a: String, _ b: String) -> Double {
        let ta = tokens(a), tb = tokens(b)
        guard !ta.isEmpty, !tb.isEmpty else { return 0 }
        return Double(sharedCount(ta, tb)) / Double(min(ta.count, tb.count))
    }

    // MARK: - The judgment

    /// Is this mic line a copy of what they said around the same time? Their
    /// lines must already be on the mic's time (see `onMicTime`).
    static func match(_ m: EchoSegment, them: [EchoSegment],
                      correlatedAt at: (Double) -> Bool,
                      over: ((Double, Double) -> EchoMoment?)?) -> EchoVerdict {
        // An echo is their voice on the mic while the line was said. The line's own
        // audio decides where it can: the mic followed their track over the line, or
        // in the window holding it; and never when the mic was far louder than the leak.
        let span = over?(m.startMs, m.endMs)
        let inWindow = at(m.startMs) || at((m.startMs + m.endMs) / 2) || at(m.endMs)
        if let span {
            if !(span.correlated || inWindow) || !span.loud { return .keep }
        } else if !inWindow {
            return .keep
        }
        let mine = tokens(m.text)

        // Nothing on the mic but their voice, and their line at that moment has most
        // of its words: an echo at a lower word bar. Never on the audio alone.
        if let span, span.pure, mine.count >= minTokens, !mine.allSatisfy(ack.contains),
           them.contains(where: { o in
               o.startMs < m.endMs && o.endMs > m.startMs
                   && sharedCount(mine, tokens(o.text)) >= pureShared
                   && tokenOverlap(m.text, o.text) >= threshold
           }) {
            return .high
        }

        // Their lines this one could be a copy of: near in time, and begun before
        // their line (and the speakers' tail) ended.
        let near = them.filter { o in
            m.startMs <= o.endMs + windowMs && m.endMs >= o.startMs - windowMs
                && m.startMs < o.endMs + tailMs
        }

        if mine.count < minTokens {
            // Too short to compare by words: only filler, or a scrap of a line of
            // theirs said at the same moment. A short reply ("yeah", "right") stays.
            if !mine.isEmpty, mine.allSatisfy(isFiller) { return near.isEmpty ? .keep : .uncertain }
            if mine.isEmpty || mine.allSatisfy(ack.contains) { return .keep }
            let overlapping = them.filter { o in m.startMs < o.endMs + 300 && m.endMs > o.startMs - 300 }
            let scrap = overlapping.contains { o in
                let t = Set(tokens(o.text)); return mine.allSatisfy(t.contains)
            }
            return scrap ? .uncertain : .keep
        }

        let comparable = near.filter { tokens($0.text).count >= minTokens }
        if mine.count < midTokens {
            return comparable.contains { tokenOverlap(m.text, $0.text) >= shortThreshold } ? .high : .keep
        }
        let needed = mine.count < longTokens ? midThreshold : threshold
        let overlap = comparable.map { tokenOverlap(m.text, $0.text) }.max() ?? 0
        if overlap >= needed { return overlap >= midThreshold ? .high : .uncertain }
        // A long line judged against their lines together: the two tracks are cut at
        // different pauses, so the echo of one sentence can straddle two lines.
        guard mine.count >= longTokens, near.count > 1 else { return .keep }
        let joined = tokenOverlap(m.text, near.map(\.text).joined(separator: " "))
        guard joined >= joinedThreshold else { return .keep }
        return joined >= shortThreshold ? .high : .uncertain
    }

    /// Their lines on the mic's time: where their copy lands on it.
    static func onMicTime(_ them: [EchoSegment], _ evidence: EchoEvidence) -> [EchoSegment] {
        guard let o = evidence.offsetMs, o != 0 else { return them }
        return them.map { EchoSegment(startMs: $0.startMs + o, endMs: $0.endMs + o, text: $0.text) }
    }

    /// One mic line against their lines. Without echo heard in the audio: never.
    static func verdict(_ m: EchoSegment, them: [EchoSegment], evidence: EchoEvidence) -> EchoVerdict {
        guard evidence.echo else { return .keep }
        return match(m, them: onMicTime(them, evidence),
                     correlatedAt: evidence.correlatedAt ?? { _ in true },
                     over: evidence.over)
    }

    /// Indices of the mic lines that are echoes of their lines. Only with echo
    /// heard in the audio; lines found are hidden from the transcript, never deleted
    /// from audio.
    static func echoIndices(me: [EchoSegment], them: [EchoSegment], evidence: EchoEvidence) -> [Int] {
        guard evidence.echo, !them.isEmpty else { return [] }
        let theirs = onMicTime(them, evidence)
        let at = evidence.correlatedAt ?? { _ in true }
        return me.indices.filter { match(me[$0], them: theirs, correlatedAt: at, over: evidence.over).isEcho }
    }
}
