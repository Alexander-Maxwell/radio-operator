import Foundation

/// Merges two channels of transcript events (mic = `.me`, system audio = `.them`)
/// into a single, ordered meeting transcript.
///
/// This type is deliberately not an actor and not `Sendable`: it holds no locks
/// and performs no async work. The caller is responsible for serializing access.
final class TranscriptAssembler {

    /// Maximum gap (in seconds) between a preceding utterance's end and a new
    /// final's start for the two to be merged into one utterance (same speaker only).
    var mergeWindow: TimeInterval

    /// When enabled, drops `me` finals that look like echoes of nearby `them`
    /// utterances (e.g. the mic picking up meeting audio played through speakers).
    var echoGuard: Bool

    /// The merged transcript so far, kept sorted by `start`.
    private(set) var utterances: [Utterance] = []

    /// Current in-progress hypothesis for the mic channel; "" when none.
    private(set) var volatileMe: String = ""

    /// Current in-progress hypothesis for the system-audio channel; "" when none.
    private(set) var volatileThem: String = ""

    // MARK: Echo sweep state

    /// One final as it arrived, before merging. The echo sweep judges these, not
    /// the merged utterances (a merged Me turn can hold both the person's words
    /// and a copy of theirs).
    struct Segment: Equatable {
        let speaker: Speaker
        let text: String
        let start: Date
        let end: Date
        /// Seconds from the start of this channel's audio stream, when known.
        let audioStart: TimeInterval?
        let audioEnd: TimeInterval?
        /// A Me line the echo sweep found to be a copy of a Them line. Hidden from
        /// the transcript, kept here (and in any retained audio).
        var hidden = false
    }

    /// Every final that entered the transcript, in arrival order (hidden ones included).
    private(set) var segments: [Segment] = []

    /// Live echo evidence from the audio (EchoMonitor). nil: no sweep while live.
    var echoEvidence: (() -> EchoEvidence)?

    /// Maps a channel to the wall-clock moment its audio stream started, so a
    /// final's `audioStart` lands on the same timeline as the loudness envelopes.
    var trackStart: ((Speaker) -> Date?)?

    /// The zero of the echo timeline (ms). Defaults to the Unix epoch.
    var echoOrigin = Date(timeIntervalSince1970: 0)

    /// Me lines hidden as echo by the sweep (live and at finish).
    var echoHiddenCount: Int { segments.filter(\.hidden).count }

    /// Me finals the older text-only echo guard dropped (never kept as segments).
    private(set) var echoGuardDropped = 0

    init(mergeWindow: TimeInterval = 2.0, echoGuard: Bool = false) {
        self.mergeWindow = mergeWindow
        self.echoGuard = echoGuard
    }

    /// Returns whether a final entered the transcript (false for volatiles,
    /// empty finals, and `me` finals dropped as speaker echo).
    @discardableResult
    func ingest(_ event: TranscriptEvent) -> Bool {
        guard event.isFinal else {
            // Volatiles replace, never append. Empty text clears the hypothesis.
            setVolatile(event.text, for: event.channel)
            return false
        }

        // A final always supersedes the channel's in-progress hypothesis.
        setVolatile("", for: event.channel)

        let text = event.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return false }

        let end = event.wallClock
        let start: Date
        if let audioStart = event.audioStart, let audioEnd = event.audioEnd {
            start = end.addingTimeInterval(-(audioEnd - audioStart))
        } else {
            start = end
        }

        if echoGuard, event.channel == .me,
           isLikelyEcho(meText: text, start: start, end: end) {
            echoGuardDropped += 1
            return false
        }

        var segment = Segment(speaker: event.channel, text: text, start: start, end: end,
                              audioStart: event.audioStart, audioEnd: event.audioEnd)

        // Live sweep: a Me final that copies a Them line already in, while the
        // audio has proven echo. The finish sweep re-judges every line.
        if event.channel == .me, let evidence = echoEvidence?(), evidence.echo {
            let them = segments.filter { $0.speaker == .them }.map(echoSegment)
            if EchoSweep.verdict(echoSegment(segment), them: them, evidence: evidence).isEcho {
                segment.hidden = true
                segments.append(segment)
                return false
            }
        }

        segments.append(segment)
        insert(Utterance(speaker: event.channel, text: text, start: start, end: end))
        return true
    }

    /// Clears volatiles and returns the final utterance list.
    ///
    /// With `sweep` evidence, every Me final is judged again against every Them
    /// final (Them lines can arrive after the Me copy), and the transcript is
    /// rebuilt without the echoes. Without echo heard in the audio nothing is hidden.
    func finish(sweep evidence: EchoEvidence? = nil) -> [Utterance] {
        volatileMe = ""
        volatileThem = ""
        if let evidence {
            applySweep(evidence)
        }
        return utterances
    }

    func reset() {
        utterances = []
        segments = []
        echoGuardDropped = 0
        volatileMe = ""
        volatileThem = ""
    }

    // MARK: - Echo sweep

    /// A segment on the echo timeline (ms from `echoOrigin`). With the track's
    /// start and the analyzer's audio times, the span is where the words sit in
    /// the audio; otherwise the wall-clock span is the best there is.
    func echoSegment(_ s: Segment) -> EchoSegment {
        if let a = s.audioStart, let b = s.audioEnd, b >= a,
           let track = trackStart?(s.speaker) {
            let base = track.timeIntervalSince(echoOrigin)
            return EchoSegment(startMs: (base + a) * 1000, endMs: (base + b) * 1000, text: s.text)
        }
        return EchoSegment(startMs: s.start.timeIntervalSince(echoOrigin) * 1000,
                           endMs: s.end.timeIntervalSince(echoOrigin) * 1000, text: s.text)
    }

    private func applySweep(_ evidence: EchoEvidence) {
        let meIdx = segments.indices.filter { segments[$0].speaker == .me }
        let them = segments.filter { $0.speaker == .them }.map(echoSegment)
        let hits = Set(EchoSweep.echoIndices(me: meIdx.map { echoSegment(segments[$0]) },
                                              them: them, evidence: evidence))
        var changed = false
        for (k, i) in meIdx.enumerated() {
            let hide = hits.contains(k)
            if segments[i].hidden != hide { segments[i].hidden = hide; changed = true }
        }
        guard changed else { return }
        // Rebuild in arrival order: the same merges as live, minus the hidden lines.
        utterances = []
        for s in segments where !s.hidden {
            insert(Utterance(speaker: s.speaker, text: s.text, start: s.start, end: s.end))
        }
    }

    // MARK: - Private

    private func setVolatile(_ text: String, for channel: Speaker) {
        switch channel {
        case .me:
            volatileMe = text
        case .them:
            volatileThem = text
        }
    }

    private func insert(_ new: Utterance) {
        // Stable start-order: land after every existing utterance whose start is
        // <= the new start, so equal starts keep arrival order.
        let index = utterances.firstIndex { $0.start > new.start } ?? utterances.count

        // Merge with the utterance that precedes the insertion point when it has
        // the same speaker and the gap is within the merge window. Overlapping
        // ranges (negative gap) merge as well.
        if index > 0 {
            let previous = utterances[index - 1]
            if previous.speaker == new.speaker,
               new.start.timeIntervalSince(previous.end) <= mergeWindow {
                utterances[index - 1].text += " " + new.text
                utterances[index - 1].end = max(previous.end, new.end)
                return
            }
        }

        utterances.insert(new, at: index)
    }

    // MARK: - Echo guard

    /// How far (seconds) a `them` utterance's time range may sit from the `me`
    /// final's range and still be considered for echo comparison.
    private static let echoOverlapSlack: TimeInterval = 3.0

    /// Minimum normalized length (of the shorter, i.e. matched, text) for a
    /// substring match to count as an echo.
    private static let echoMinimumLength = 12

    private func isLikelyEcho(meText: String, start: Date, end: Date) -> Bool {
        let me = Self.normalizeForEchoComparison(meText)
        guard !me.isEmpty else { return false }

        let windowStart = start.addingTimeInterval(-Self.echoOverlapSlack)
        let windowEnd = end.addingTimeInterval(Self.echoOverlapSlack)

        for utterance in utterances where utterance.speaker == .them {
            guard utterance.start <= windowEnd, utterance.end >= windowStart else {
                continue
            }
            let them = Self.normalizeForEchoComparison(utterance.text)
            guard min(me.count, them.count) >= Self.echoMinimumLength else {
                continue
            }
            if them.contains(me) || me.contains(them) {
                return true
            }
        }
        return false
    }

    /// Lowercases, strips punctuation, and collapses whitespace runs to single spaces.
    private static func normalizeForEchoComparison(_ text: String) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in text.lowercased().unicodeScalars
        where !CharacterSet.punctuationCharacters.contains(scalar) {
            scalars.append(scalar)
        }
        return String(scalars)
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }
}
