import Foundation

/// Echo sweep (EchoSweep, EchoDetector, TranscriptAssembler.finish(sweep:)).
/// Every line of text here is invented; synthetic envelopes follow the shapes
/// Yogurt's own tests use (speech-like bursts, a quieter delayed copy as the leak).

private func seg(_ text: String, _ startMs: Double, _ endMs: Double? = nil) -> EchoSegment {
    EchoSegment(startMs: startMs, endMs: endMs ?? startMs + 2000, text: text)
}

private let proven = EchoEvidence(echo: true)

private func dropped(_ me: [EchoSegment], _ them: [EchoSegment], _ e: EchoEvidence = proven) -> Int {
    EchoSweep.echoIndices(me: me, them: them, evidence: e).count
}

// MARK: - Synthetic audio (16 kHz)

private let rate = 16_000

/// Seeded LCG, the same arithmetic as Yogurt's tests (Math.imul + mask).
private struct LCG {
    var x: Int32
    mutating func next() -> Float {
        x = (x &* 1_103_515_245 &+ 12345) & 0x7fff_ffff
        return Float(x) / Float(0x7fff_ffff)
    }
}

/// Speech-like bursts: 300 ms on, 200 ms off, a tone inside.
private func bursts(_ sec: Double, amp: Float = 0.3, seed: Int32 = 1) -> [Float] {
    var r = LCG(x: seed)
    return (0..<Int(sec * Double(rate))).map { i in
        let t = Double(i) / Double(rate)
        let on: Float = t.truncatingRemainder(dividingBy: 0.5) < 0.3 ? 1 : 0.02
        return amp * on * (Float(sin(Double(i) / 7)) * 0.6 + (r.next() - 0.5) * 0.8)
    }
}

/// Speech with random syllable lengths and pauses: two seeds are two talkers.
private func talk(_ sec: Double, seed: Int32, amp: Float = 0.2) -> [Float] {
    var r = LCG(x: seed)
    var out = [Float](repeating: 0, count: Int(sec * Double(rate)))
    var i = 0
    while i < out.count {
        let on = Int(((0.08 + Double(r.next()) * 0.25) * Double(rate)).rounded())
        let pauseLong = r.next() < 0.15
        let off = Int(((0.03 + Double(r.next()) * (pauseLong ? 0.6 : 0.12)) * Double(rate)).rounded())
        let a = amp * (0.3 + r.next())
        var k = 0
        while k < on && i < out.count {
            out[i] = a * Float(sin(Double.pi * Double(k) / Double(on))) * (r.next() - 0.5) * 2
            k += 1; i += 1
        }
        k = 0
        while k < off && i < out.count { out[i] = 0.001 * (r.next() - 0.5); k += 1; i += 1 }
    }
    return out
}

private func quiet(_ sec: Double) -> [Float] { [Float](repeating: 0, count: Int(sec * Double(rate))) }

/// The other side leaking into the mic: quieter and a little late.
private func leak(_ them: [Float], gain: Float = 0.3, delayMs: Double = 60) -> [Float] {
    let d = Int(delayMs * 16)
    var out = [Float](repeating: 0, count: them.count)
    if d < them.count { for i in d..<them.count { out[i] = gain * them[i - d] } }
    return out
}

/// Feeds both tracks in 100 ms chunks, interleaved, as capture would.
private func feed(_ det: EchoDetector, me: [Float], them: [Float]) {
    var i = 0
    while i < max(me.count, them.count) {
        if i < them.count { det.push(.them, ms: Double(i) / 16, samples: Array(them[i..<min(them.count, i + 1600)])) }
        if i < me.count { det.push(.me, ms: Double(i) / 16, samples: Array(me[i..<min(me.count, i + 1600)])) }
        i += 1600
    }
}

private func detector(me: [Float], them: [Float]) -> EchoDetector {
    let d = EchoDetector()
    feed(d, me: me, them: them)
    return d
}

private func event(_ channel: Speaker, _ text: String, at seconds: TimeInterval,
                   audio: (TimeInterval, TimeInterval)? = nil) -> TranscriptEvent {
    TranscriptEvent(channel: channel, text: text, isFinal: true,
                    audioStart: audio?.0, audioEnd: audio?.1,
                    wallClock: Date(timeIntervalSince1970: 1000 + seconds))
}

enum EchoSweepTestCases {
    static func run(_ t: TestContext) {
        words(t)
        judgment(t)
        detectorCases(t)
        assembler(t)
    }

    // MARK: - Words

    private static func words(_ t: TestContext) {
        t.test("tokens lowercase, drop punctuation, split CJK by character") { t in
            t.expectEqual(EchoSweep.tokens("Okay, the Q3 plan's DONE!"), ["okay", "the", "q3", "plan", "s", "done"])
            t.expectEqual(EchoSweep.tokens("会議は十時"), ["会", "議", "は", "十", "時"])
            t.expectEqual(EchoSweep.tokens("  ...  "), [])
        }
        t.test("token overlap is the share of the shorter text found in the other") { t in
            t.expectEqual(EchoSweep.tokenOverlap("a b c d", "a b c d e f"), 1.0)
            t.expectEqual(EchoSweep.tokenOverlap("a b c d", "a b x y"), 0.5)
            t.expectEqual(EchoSweep.tokenOverlap("", "a"), 0.0)
            t.expectEqual(EchoSweep.sharedTokens("a a b", "a b b"), 2)
        }
    }

    // MARK: - Judgment by words

    private static func judgment(_ t: TestContext) {
        t.test("a copy of their line a moment later is hidden; different words are kept") { t in
            let them = [seg("the pilot kitchen opens on the north side in march", 10_000)]
            t.expectEqual(dropped([seg("the pilot kitchen opens on the north side in march", 10_200)], them), 1, "copy")
            t.expectEqual(dropped([seg("I will pull the staffing plan together tonight", 10_200)], them), 0, "own words")
        }
        t.test("the same words said far away in time are kept") { t in
            let them = [seg("the pilot kitchen opens on the north side in march", 10_000)]
            t.expectEqual(dropped([seg("the pilot kitchen opens on the north side in march", 60_000)], them), 0)
        }
        t.test("case, punctuation and a few missing words do not hide a copy") { t in
            let them = [seg("Right, so the pilot kitchen opens in March.", 9_500)]
            t.expectEqual(dropped([seg("The pilot kitchen... opens!", 10_000)], them), 1)
        }
        t.test("a copy must begin before their line and the speakers' tail end; a read-back after is kept") { t in
            let them = [seg("the pilot kitchen opens in march", 10_000, 12_000)]
            t.expectEqual(dropped([seg("the pilot kitchen opens in march", 12_400, 14_000)], them), 1, "inside tail")
            t.expectEqual(dropped([seg("the pilot kitchen opens in march", 12_600, 14_000)], them), 0, "read-back")
        }
        t.test("one and two word replies are never judged by words") { t in
            let them = [seg("okay", 10_000)]
            t.expectEqual(dropped([seg("okay", 10_000)], them), 0, "okay")
            let long = [seg("we could test the blue labels with the store team next week", 10_000, 14_000)]
            t.expectEqual(dropped([seg("Yeah, sure.", 11_000, 11_500)], long), 0, "ack")
        }
        t.test("a two word scrap of their line said at that moment is hidden; at another moment kept") { t in
            let long = [seg("we could test the blue labels with the store team next week", 10_000, 14_000)]
            t.expectEqual(dropped([seg("blue labels", 11_000, 11_500)], long), 1, "scrap")
            t.expectEqual(dropped([seg("blue labels", 30_000, 30_500)], long), 0, "later")
        }
        t.test("filler on the mic while they talk is hidden; alone it stays") { t in
            let them = [seg("that is roughly the whole brief for today", 9_000, 12_000)]
            t.expectEqual(dropped([seg("Um...", 10_000, 10_500)], them), 1)
            t.expectEqual(dropped([seg("Um...", 50_000, 50_500)], them), 0)
        }
        t.test("6-7 words need 80 percent; a short real reply sharing a few words is kept") { t in
            let them = [seg("so I think we should book it now", 9_000, 11_000),
                        seg("and yes I can share the deck so you have it", 11_200, 14_000)]
            t.expectEqual(dropped([seg("Sounds fine, I can share it today.", 11_000, 12_500)], them), 0, "7 words, own")
            t.expectEqual(dropped([seg("I can do that.", 11_000, 12_500)], them), 0, "short own reply")
            t.expectEqual(dropped([seg("yes I can share the deck so", 11_300, 13_000)], them), 1, "7 word copy")
        }
        t.test("under 6 words: hidden only while the mic echoed at that moment") { t in
            let them = [seg("so I think we should book it now", 9_000, 11_000)]
            let me = [seg("we should book it now", 9_500, 11_000)]
            t.expectEqual(dropped(me, them, EchoEvidence(echo: true, correlatedAt: { _ in true })), 1, "echoing")
            t.expectEqual(dropped(me, them, EchoEvidence(echo: true, correlatedAt: { _ in false })), 0, "not echoing")
        }
        t.test("a long line straddling two of their lines is hidden; one sharing a few words is kept") { t in
            let them = [seg("right so I think we will probably move the", 9_000, 11_000),
                        seg("tasting event to next thursday if the room is free", 11_000, 13_500)]
            t.expectEqual(dropped([seg("I think we will move the tasting event to next thursday", 10_100, 12_600)], them), 1)
            t.expectEqual(dropped([seg("I think we should wait for the sales numbers first", 10_100, 12_600)], them), 0)
        }
        t.test("headphones: with no echo heard nothing is hidden, not even a verbatim copy") { t in
            let them = [seg("the pilot kitchen opens on the north side in march", 10_000)]
            t.expectEqual(dropped([seg("the pilot kitchen opens on the north side in march", 10_300)], them, .none), 0)
            t.expectEqual(dropped([seg("Um.", 10_300, 10_600)], them, .none), 0)
        }
        t.test("the line's own audio: a loud mic (the person's voice) keeps it") { t in
            let them = [seg("the pilot kitchen opens on the north side in march", 10_000)]
            let me = [seg("the pilot kitchen opens on the north side in march", 10_300)]
            let loud = EchoEvidence(echo: true, over: { _, _ in EchoMoment(correlated: true, loud: false, pure: false) })
            t.expectEqual(dropped(me, them, loud), 0)
            let leak = EchoEvidence(echo: true, over: { _, _ in EchoMoment(correlated: true, loud: true, pure: false) })
            t.expectEqual(dropped(me, them, leak), 1)
        }
        t.test("a steady track offset moves their lines onto the mic's time") { t in
            let them = [seg("the pilot kitchen opens in march", 10_000, 11_000)]
            let me = [seg("the pilot kitchen opens in march", 12_800, 13_800)]
            t.expectEqual(dropped(me, them), 0, "no offset: too late, a read-back")
            t.expectEqual(dropped(me, them, EchoEvidence(echo: true, offsetMs: 2000)), 1, "2 s offset")
        }
        t.test("CJK text is compared by character") { t in
            t.expectEqual(dropped([seg("明日の会議は十時からです", 5_000)], [seg("明日の会議は十時からです", 4_800)]), 1)
        }
    }

    // MARK: - Evidence from the audio

    private static func detectorCases(_ t: TestContext) {
        t.test("headphones: a quiet mic, or the person's own rhythm, is no echo") { t in
            let them = bursts(12)
            t.expect(!detector(me: quiet(12), them: them).present(), "quiet mic")
            var own = bursts(12, amp: 0.3, seed: 7)
            for i in own.indices where (Double(i) / Double(rate)).truncatingRemainder(dividingBy: 0.7) >= 0.35 { own[i] *= 0.01 }
            t.expect(!detector(me: own, them: them).present(), "own talk")
        }
        t.test("speakers: their voice on the mic, quieter and 60 ms late, is echo") { t in
            let them = bursts(24)
            let d = detector(me: leak(them), them: them)
            t.expect(d.active >= 10, "active windows \(d.active)")
            t.expect(d.present(), "present")
            t.expect(d.correlatedAt(5_000), "window at 5 s")
            t.expect(!d.correlatedAt(60_000), "no window after the talk")
        }
        t.test("nine active windows are not yet evidence") { t in
            let them = bursts(16)
            let d = detector(me: leak(them), them: them)
            t.expect(d.active < 10, "active \(d.active)")
            t.expect(!d.present(), "not yet")
        }
        t.test("two talkers over each other never count as echo; nor a quiet mic") { t in
            var flagged = 0
            for amp: Float in [0.2, 0.002] {
                for s: Int32 in 1...4 {
                    if detector(me: talk(120, seed: s &* 104_729 &+ 3, amp: amp), them: talk(120, seed: s &* 7919)).present() { flagged += 1 }
                }
            }
            t.expectEqual(flagged, 0)
        }
        t.test("a leaked line is correlated, at the leak's level, and pure; before any lag nothing is known") { t in
            let them = bursts(24)
            let d = detector(me: leak(them), them: them)
            t.expectEqual(d.over(10_000, 12_000), EchoMoment(correlated: true, loud: true, pure: true))
            t.expect(detector(me: quiet(10), them: bursts(10)).over(2_000, 4_000) == nil, "unknown lag")
        }
        t.test("the person's own loud line over a faint copy on their track is not the leak") { t in
            let them = bursts(24)
            let own = bursts(6, amp: 0.3, seed: 7)
            let d = detector(me: leak(them) + own, them: them + own.map { 0.2 * $0 })
            let m = d.over(26_000, 29_000)
            t.expect(m?.loud == false, "not leak-quiet")
            t.expect(m?.pure == false, "not pure")
        }
        t.test("an echo 830 ms behind is found as a track offset") { t in
            let them = talk(90, seed: 7919)
            let d = detector(me: leak(them, delayMs: 830), them: them)
            t.expect(d.present(), "present")
            let o = d.offsetMs() ?? 0
            t.expect(o >= 820 && o <= 840, "offset \(o)")
            t.expect(d.correlatedAt(40_830), "window at the offset")
        }
    }

    // MARK: - Assembler: live and at finish

    private static func assembler(_ t: TestContext) {
        t.test("finish sweep hides the mic copy, keeps their line, and counts it") { t in
            let a = TranscriptAssembler()
            a.ingest(event(.them, "the pilot kitchen opens on the north side in march", at: 0))
            a.ingest(event(.me, "the pilot kitchen opens on the north side in march", at: 0.4))
            a.ingest(event(.me, "great, I will tell the store team", at: 8))
            let out = a.finish(sweep: proven)
            t.expectEqual(out.map(\.speaker), [.them, .me])
            t.expectEqual(out.last?.text, "great, I will tell the store team")
            t.expectEqual(a.echoHiddenCount, 1, "counted")
            t.expectEqual(a.segments.count, 3, "hidden line kept as a segment")
        }
        t.test("finish sweep without echo heard hides nothing (headphones)") { t in
            let a = TranscriptAssembler()
            a.ingest(event(.them, "the pilot kitchen opens on the north side in march", at: 0))
            a.ingest(event(.me, "the pilot kitchen opens on the north side in march", at: 0.4))
            t.expectEqual(a.finish(sweep: .none).count, 2)
            t.expectEqual(a.echoHiddenCount, 0)
        }
        t.test("a their line arriving after the mic copy is still caught at finish") { t in
            let a = TranscriptAssembler()
            a.echoEvidence = { proven }
            a.ingest(event(.me, "we can move the tasting event to next thursday", at: 1))
            t.expectEqual(a.utterances.count, 1, "live: nothing to compare yet")
            a.ingest(event(.them, "we can move the tasting event to next thursday", at: 0.8))
            t.expectEqual(a.finish(sweep: proven).map(\.speaker), [.them])
        }
        t.test("live sweep hides a copy as it arrives; a short real reply stays") { t in
            let a = TranscriptAssembler()
            a.echoEvidence = { proven }
            t.expect(a.ingest(event(.them, "and yes I can share the deck so you have it", at: 0)), "them kept")
            t.expect(!a.ingest(event(.me, "and yes I can share the deck so you have it", at: 0.3)), "copy hidden")
            t.expect(a.ingest(event(.me, "I can do that.", at: 4)), "reply kept")
            t.expectEqual(a.echoHiddenCount, 1)
        }
        t.test("hiding a copy re-merges the person's own lines around it") { t in
            let a = TranscriptAssembler()
            a.ingest(event(.me, "first point from me", at: 0))
            a.ingest(event(.them, "the pilot kitchen opens on the north side in march", at: 1))
            a.ingest(event(.me, "the pilot kitchen opens on the north side in march", at: 1.3))
            a.ingest(event(.me, "second point from me", at: 4))
            let out = a.finish(sweep: proven)
            t.expectEqual(out.filter { $0.speaker == .me }.map(\.text), ["first point from me", "second point from me"])
            t.expectEqual(out.count, 3)
        }
        t.test("segments land on the audio timeline when the track start is known") { t in
            let a = TranscriptAssembler()
            let origin = Date(timeIntervalSince1970: 1000)
            a.echoOrigin = origin
            a.trackStart = { $0 == .me ? origin.addingTimeInterval(0.5) : origin }
            a.ingest(event(.me, "hello there", at: 9, audio: (2.0, 3.0)))
            let s = a.echoSegment(a.segments[0])
            t.expectEqual(s.startMs, 2500)
            t.expectEqual(s.endMs, 3500)
        }
        t.test("end to end: envelope proof hides the copy; headphone envelopes hide nothing") { t in
            let themAudio = bursts(24)
            func run(_ me: [Float]) -> (count: Int, hidden: Int) {
                let d = detector(me: me, them: themAudio)
                let a = TranscriptAssembler()
                let origin = Date(timeIntervalSince1970: 1000)
                a.echoOrigin = origin
                a.trackStart = { _ in origin }
                a.ingest(event(.them, "the pilot kitchen opens on the north side in march", at: 15, audio: (12, 14.5)))
                a.ingest(event(.me, "the pilot kitchen opens on the north side in march", at: 15.5, audio: (12.2, 14.7)))
                a.ingest(event(.me, "I can do that", at: 22, audio: (20, 21)))
                let out = a.finish(sweep: d.evidence())
                return (out.count, a.echoHiddenCount)
            }
            let speakers = run(leak(themAudio))
            t.expectEqual(speakers.hidden, 1, "speakers: copy hidden")
            t.expectEqual(speakers.count, 2, "speakers: their line and the reply")
            let headphones = run(quiet(24))
            t.expectEqual(headphones.hidden, 0, "headphones: nothing hidden")
            t.expectEqual(headphones.count, 3)
        }
        t.test("the note carries the sweep's count in its frontmatter, and keeps it through the summary") { t in
            let note = NotesStore.renderNote(
                title: "Meeting", start: Date(timeIntervalSince1970: 0), durationSeconds: 60,
                summaryMarkdown: NotesStore.summaryPendingMarker, utterances: [], degradedMicOnly: false,
                diagnostics: [("echo_audio", "heard"), ("echo_hidden_me_lines", "4")])
            t.expectEqual(NotesStore.parseFrontmatter(note)["echo_hidden_me_lines"], "4")
            let summarized = NotesStore.replacedSummary(in: note, with: "## Summary\n\nDone.")
            t.expectEqual(NotesStore.parseFrontmatter(summarized)["echo_audio"], "heard")
        }
    }
}
