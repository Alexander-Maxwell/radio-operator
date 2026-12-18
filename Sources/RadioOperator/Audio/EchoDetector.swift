import AVFoundation
import Foundation

// Is the other side's voice reaching the mic (no headphones)? Decided from the
// audio, not the words: the mic's loudness envelope is compared with the system
// track's over 2 s windows while both carry sound; their voice from the speakers
// makes the two move together, a little late, at the same lag every time. Two
// people talking over each other correlate now and then, at random lags; so echo
// is a rate (a good share of the active windows) at a steady lag, never a count.
// Without this evidence no line is ever hidden as an echo.
//
// Once the room's lag is known, each mic line is also judged on its own span
// (`over`). The two tracks can also sit apart on the timeline by a steady offset
// (up to 2 s); windows the room's lags do not explain are searched again out to
// 2 s, and an offset is believed only when a good share of windows agree on it.
//
// Ported from Yogurt (FrigadeHQ/yogurt, MIT), app/src/main/asr/echoDetect.ts.
// See THIRD_PARTY_NOTICES.md. Constants kept as Yogurt tuned them.
//
// Not thread safe: EchoMonitor serializes access.
final class EchoDetector {

    static let blockMs: Double = 10
    static let windowBlocks = 200
    static let windowMs: Double = Double(windowBlocks) * blockMs
    static let maxLagBlocks = 30
    /// The far search, for tracks that sit apart: 310 ms to 2 s.
    static let farMaxLagBlocks = 200
    /// Two hours of envelope (2.9 MB a track).
    static let ringBlocks = 2 * 3600 * 100
    /// Them is talking in a window from this mean level up; the mic shows something from this up.
    static let themLoud: Float = 0.004
    static let meSome: Float = 0.0006
    static let correlatedMin = 0.6
    static let minActive = 10
    static let minRate = 0.4
    static let minSteady = 0.7
    static let strongRate = 0.55
    static let farMinActive = 15
    static let farStrong = 0.7
    /// A line is judged on its own audio only with this much of their speech inside it (blocks).
    static let lineMinSpeaking = 20
    static let knownLagShare = 0.2
    static let lagSlack = 2
    static let loudRatio = 2.0
    static let pureCorr = 0.8
    static let pureRatio = 1.5
    static let pureCover = 0.4

    private struct Ring {
        var env = [Float](repeating: 0, count: EchoDetector.ringBlocks)
        var latest = -1
    }

    private var me = Ring()
    private var them = Ring()
    private var nextCheck = EchoDetector.windowBlocks

    /// Windows where both sides carried sound.
    private(set) var active = 0
    /// Of those, the windows where the mic followed the system track: lag (blocks) and mic/them level ratio.
    private var lags: [Int] = []
    private var ratios: [Double] = []
    private var correlated = Set<Int>()
    private struct SpanKey: Hashable { let shift: Int; let start: Double; let end: Double }
    private var verdicts: [SpanKey: EchoMoment] = [:]
    private var farPending: [Int] = []
    private var farActive = 0
    private struct Far { let lag: Int; let corr: Double; let ratio: Double; let win: Int }
    private var far: [Far] = []

    var windows: Int { lags.count }

    // MARK: - Feeding

    /// Samples starting at `ms` on the meeting timeline, block-aligned (tests and
    /// probes). Each 10 ms block becomes one RMS level.
    func push(_ track: Speaker, ms: Double, samples: [Float], sampleRate: Double = 16_000) {
        let per = max(1, Int((sampleRate * Self.blockMs / 1000).rounded()))
        var levels: [Float] = []
        levels.reserveCapacity(samples.count / per + 1)
        var from = 0
        while from < samples.count {
            let to = min(samples.count, from + per)
            var s: Float = 0
            for i in from..<to { s += samples[i] * samples[i] }
            levels.append((s / Float(max(1, to - from))).squareRoot())
            from = to
        }
        pushLevels(track, firstBlock: Int((ms / Self.blockMs).rounded(.down)), levels: levels)
    }

    /// 10 ms RMS levels starting at block `firstBlock` on the meeting timeline.
    func pushLevels(_ track: Speaker, firstBlock first: Int, levels: [Float]) {
        withRing(track) { ring in
            // A jump forward (a pause, a restart) leaves old blocks in the ring: they are silence now.
            if first > ring.latest + 1 {
                var i = max(ring.latest + 1, first - Self.ringBlocks)
                while i < first { ring.env[Self.slot(i)] = 0; i += 1 }
            }
            for (b, level) in levels.enumerated() {
                let idx = first + b
                if idx < 0 { continue }
                ring.env[Self.slot(idx)] = level
                if idx > ring.latest { ring.latest = idx }
            }
        }
        // A window is looked at once both tracks have reached past it (the mic's
        // lagged blocks included); a gap in either lets the window go unchecked.
        while true {
            let ready = them.latest >= nextCheck - 1 && me.latest >= nextCheck + Self.maxLagBlocks - 1
            if ready {
                check(from: nextCheck - Self.windowBlocks, to: nextCheck)
                nextCheck += Self.windowBlocks
                continue
            }
            if them.latest > nextCheck + 2 * Self.windowBlocks { nextCheck += Self.windowBlocks; continue }
            break
        }
        while let f = farPending.first, me.latest >= f + Self.windowBlocks + Self.farMaxLagBlocks - 1 {
            farPending.removeFirst()
            checkFar(from: f)
        }
        // A mic that stopped: an hour of windows at most waits for it.
        if farPending.count > 1800 { farPending.removeFirst() }
    }

    private func withRing(_ track: Speaker, _ body: (inout Ring) -> Void) {
        switch track {
        case .me: body(&me)
        case .them: body(&them)
        }
    }

    private static func slot(_ idx: Int) -> Int { idx % ringBlocks }

    /// Still in the ring: recorded, and within the last two hours.
    private func inRing(_ track: Speaker, _ idx: Int) -> Bool {
        let latest = track == .me ? me.latest : them.latest
        return idx >= 0 && idx <= latest && idx > latest - Self.ringBlocks
    }

    /// A block nobody recorded is silence.
    private func at(_ track: Speaker, _ idx: Int) -> Float {
        guard inRing(track, idx) else { return 0 }
        return track == .me ? me.env[Self.slot(idx)] : them.env[Self.slot(idx)]
    }

    // MARK: - Windows

    /// One 2 s window of their track against the mic's, at lags of 0 to 300 ms.
    private func check(from: Int, to: Int) {
        var t: [Double] = []
        var m: [[Double]] = Array(repeating: [], count: Self.maxLagBlocks + 1)
        for i in from..<to {
            t.append(Double(at(.them, i)))
            for lag in 0...Self.maxLagBlocks { m[lag].append(Double(at(.me, i + lag))) }
        }
        if mean(t) < Double(Self.themLoud) || mean(m[0]) < Double(Self.meSome) { return }
        active += 1
        // Only the moments they are speaking count: the person's own words in the
        // same window would drown a faint leak.
        let speaking = t.map { $0 >= Double(Self.themLoud) }
        func pick(_ xs: [Double]) -> [Double] { zip(xs, speaking).compactMap { $1 ? $0 : nil } }
        let tp = pick(t)
        if tp.count < 20 { return }
        var best = 0.0, bestLag = 0
        for lag in 0...Self.maxLagBlocks {
            let c = pearson(tp, pick(m[lag]))
            if c > best { best = c; bestLag = lag }
        }
        if best >= Self.correlatedMin {
            lags.append(bestLag)
            ratios.append(mean(pick(m[bestLag])) / mean(tp))
            correlated.insert(from / Self.windowBlocks)
        } else {
            farPending.append(from)
        }
    }

    /// An active window the room's lags did not explain, against the mic 310 ms to 2 s later.
    private func checkFar(from: Int) {
        var t: [Double] = [], idx: [Int] = []
        for i in from..<(from + Self.windowBlocks) {
            let v = at(.them, i)
            if v >= Self.themLoud { t.append(Double(v)); idx.append(i) }
        }
        if t.count < 20 { return }
        farActive += 1
        var best = 0.0, bestLag = 0, bestMe: [Double] = []
        for lag in (Self.maxLagBlocks + 1)...Self.farMaxLagBlocks {
            let m = idx.map { Double(at(.me, $0 + lag)) }
            let c = pearson(t, m)
            if c > best { best = c; bestLag = lag; bestMe = m }
        }
        if best >= Self.correlatedMin {
            far.append(Far(lag: bestLag, corr: best, ratio: mean(bestMe) / mean(t), win: from / Self.windowBlocks))
        }
    }

    // MARK: - Offset between the tracks

    private var steadyAt = ""
    private var steadyMemo: [Far] = []
    private var offsetMemo = 0

    private func steadyFar() -> [Far] {
        let key = "\(farActive):\(far.count):\(lags.count)"
        if steadyAt != key {
            steadyAt = key
            steadyMemo = findSteadyFar()
            var count: [Int: Int] = [:]
            for f in steadyMemo { count[f.lag, default: 0] += 1 }
            offsetMemo = count.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.first?.key ?? 0
        }
        return steadyMemo
    }

    private func findSteadyFar() -> [Far] {
        if farActive < Self.farMinActive || Double(far.count) / Double(farActive) < Self.minRate { return [] }
        var count: [Int: Int] = [:]
        for f in far { count[f.lag, default: 0] += 1 }
        // The lag with most windows within a block of it.
        var mode = 0, most = 0
        for l in count.keys.sorted() {
            let n = (count[l - 1] ?? 0) + count[l]! + (count[l + 1] ?? 0)
            if n > most { most = n; mode = l }
        }
        let steady = far.filter { abs($0.lag - mode) <= 1 }
        if Double(steady.count) / Double(farActive) < Self.minRate
            || Double(steady.count) / Double(far.count) < Self.minSteady { return [] }
        if mean(steady.map(\.corr)) < Self.farStrong { return [] }
        // The room's own lags explain more of the meeting: no offset.
        if lags.count >= steady.count { return [] }
        return steady
    }

    /// The tracks' offset (blocks), the mic behind theirs; 0 when together.
    private func offset() -> Int { _ = steadyFar(); return offsetMemo }

    /// How far the mic track sits behind theirs past the room's own lags (ms); nil: together.
    func offsetMs() -> Double? {
        let o = offset()
        return o == 0 ? nil : Double(o) * Self.blockMs
    }

    // MARK: - Verdicts

    /// Echo has been heard in this meeting: a steady share of the active windows, at one lag.
    func present() -> Bool {
        if offset() != 0 { return true }
        if active < Self.minActive || Double(lags.count) / Double(active) < Self.minRate { return false }
        if Double(lags.count) / Double(active) >= Self.strongRate { return true }
        var count: [Int: Int] = [:]
        for l in lags { count[l, default: 0] += 1 }
        guard let mode = count.max(by: { $0.value < $1.value })?.key else { return false }
        let steady = lags.filter { abs($0 - mode) <= 1 }.count
        return Double(steady) / Double(lags.count) >= Self.minSteady
    }

    /// The mic followed the system track in the window holding this moment (ms).
    func correlatedAt(_ ms: Double) -> Bool {
        let steady = steadyFar()
        if !steady.isEmpty {
            let w = Int(((ms - Double(offset()) * Self.blockMs) / Self.windowMs).rounded(.down))
            return steady.contains { $0.win == w }
        }
        return correlated.contains(Int((ms / Self.windowMs).rounded(.down)))
    }

    /// The lags the room has shown (blocks), or the tracks' offset.
    private func knownLags() -> [Int] {
        let o = offset()
        if o != 0 { return [o] }
        var count: [Int: Int] = [:]
        for l in lags { count[l, default: 0] += 1 }
        return count.filter { Double($0.value) / Double(lags.count) >= Self.knownLagShare }.keys.sorted()
    }

    /// The leak's usual level on the mic, as a share of their track's.
    private func gain() -> Double {
        let steady = steadyFar()
        let r = (steady.isEmpty ? ratios : steady.map(\.ratio)).sorted()
        return r.isEmpty ? 0 : r[r.count / 2]
    }

    /// A mic line judged by its own audio. nil before the room's lag is known,
    /// and for audio older than two hours that was never asked about.
    func over(_ startMs: Double, _ endMs: Double) -> EchoMoment? {
        let shift = offset()
        let key = SpanKey(shift: shift, start: startMs, end: endMs)
        if let known = verdicts[key] { return known }
        let lagsKnown = knownLags()
        guard let firstLag = lagsKnown.first else { return nil }
        let a = Int((startMs / Self.blockMs).rounded(.down)) - shift
        let b = Int((endMs / Self.blockMs).rounded(.up)) - shift
        guard inRing(.them, a), inRing(.me, a + shift), b > a else { return nil }
        func remember(_ m: EchoMoment) -> EchoMoment { verdicts[key] = m; return m }
        var speaking = 0
        var t: [Double] = []
        for i in a..<b {
            let v = at(.them, i)
            if v >= Self.themLoud { speaking += 1 }
            t.append(Double(v))
        }
        if speaking < Self.lineMinSpeaking { return remember(EchoMoment(correlated: false, loud: false, pure: false)) }
        let lagCap = shift != 0 ? Self.farMaxLagBlocks : Self.maxLagBlocks
        var best = 0.0, bestLag = firstLag
        for known in lagsKnown {
            let lo = max(0, known - Self.lagSlack), hi = min(lagCap, known + Self.lagSlack)
            guard lo <= hi else { continue }
            for lag in lo...hi {
                let m = (a..<b).map { Double(at(.me, $0 + lag)) }
                let c = pearson(t, m)
                if c > best { best = c; bestLag = lag }
            }
        }
        let m = (a..<b).map { Double(at(.me, $0 + bestLag)) }
        let ratio = mean(m) / max(1e-12, mean(t))
        let g = gain()
        let cover = Double(speaking) / Double(max(1, b - a))
        return remember(EchoMoment(
            correlated: best >= Self.correlatedMin,
            loud: ratio <= Self.loudRatio * g,
            pure: best >= Self.pureCorr && ratio <= Self.pureRatio * g && cover >= Self.pureCover))
    }

    /// The evidence handed to EchoSweep (closures read this detector directly;
    /// callers that share it across threads go through EchoMonitor).
    func evidence() -> EchoEvidence {
        EchoEvidence(echo: present(),
                     correlatedAt: { [unowned self] in self.correlatedAt($0) },
                     over: { [unowned self] in self.over($0, $1) },
                     offsetMs: offsetMs())
    }
}

private func mean(_ xs: [Double]) -> Double {
    xs.isEmpty ? 0 : xs.reduce(0, +) / Double(xs.count)
}

private func pearson(_ a: [Double], _ b: [Double]) -> Double {
    let n = min(a.count, b.count)
    guard n > 0 else { return 0 }
    var sa = 0.0, sb = 0.0
    for i in 0..<n { sa += a[i]; sb += b[i] }
    let ma = sa / Double(n), mb = sb / Double(n)
    var cov = 0.0, va = 0.0, vb = 0.0
    for i in 0..<n {
        let x = a[i] - ma, y = b[i] - mb
        cov += x * y; va += x * x; vb += y * y
    }
    return va > 0 && vb > 0 ? cov / (va * vb).squareRoot() : 0
}

// MARK: - Live feed from the capture callbacks

/// Thread-safe front for EchoDetector during a meeting. The capture callbacks
/// (mic and system tap, each on its own audio thread) hand buffers in; the
/// envelope work runs on a private serial queue. Each track's timeline starts
/// at the wall-clock moment of its first buffer and advances by sample count,
/// the same clock the speech analyzer's `audioStart` uses, so a line's span
/// maps onto the envelope.
final class EchoMonitor: @unchecked Sendable {
    let origin: Date
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "radio-operator.echo-monitor", qos: .utility)
    private let detector = EchoDetector()
    private var trackStart: [Speaker: Date] = [:]
    private var accumulators: [Speaker: Accumulator] = [:]

    init(origin: Date) { self.origin = origin }

    /// Wall-clock moment of a track's first sample, once audio arrived.
    func start(of track: Speaker) -> Date? {
        lock.lock(); defer { lock.unlock() }
        return trackStart[track]
    }

    /// Called from a capture callback. Copies channel 0 and returns at once.
    func feed(_ track: Speaker, buffer: AVAudioPCMBuffer) {
        let now = Date()
        let rate = buffer.format.sampleRate
        guard rate > 0, let samples = Self.channel0(buffer), !samples.isEmpty else { return }
        queue.async { [self] in
            lock.lock(); defer { lock.unlock() }
            if accumulators[track] == nil {
                let first = now.addingTimeInterval(-Double(samples.count) / rate)
                trackStart[track] = first
                accumulators[track] = Accumulator(originMs: first.timeIntervalSince(origin) * 1000, sampleRate: rate)
            }
            let (firstBlock, levels) = accumulators[track]!.add(samples)
            if !levels.isEmpty { detector.pushLevels(track, firstBlock: firstBlock, levels: levels) }
        }
    }

    /// Waits for queued buffers to land (call once capture has stopped).
    func drain() { queue.sync {} }

    /// Evidence whose closures lock the detector on each call.
    func evidence() -> EchoEvidence {
        lock.lock()
        let echo = detector.present()
        let offset = detector.offsetMs()
        lock.unlock()
        return EchoEvidence(
            echo: echo,
            correlatedAt: { [self] ms in lock.lock(); defer { lock.unlock() }; return detector.correlatedAt(ms) },
            over: { [self] a, b in lock.lock(); defer { lock.unlock() }; return detector.over(a, b) },
            offsetMs: offset)
    }

    /// For the note's diagnostics.
    func summary() -> (heard: Bool, activeWindows: Int, echoWindows: Int, offsetMs: Double?) {
        lock.lock(); defer { lock.unlock() }
        return (detector.present(), detector.active, detector.windows, detector.offsetMs())
    }

    /// Channel 0 as Float, whatever the buffer's sample format (same guards as
    /// MicCapture.amplitude: bound by frameCapacity, step by stride).
    static func channel0(_ buffer: AVAudioPCMBuffer) -> [Float]? {
        let n = min(Int(buffer.frameLength), Int(buffer.frameCapacity))
        guard n > 0 else { return [] }
        let stride = max(1, buffer.stride)
        if let ch = buffer.floatChannelData?.pointee {
            return (0..<n).map { ch[$0 * stride] }
        } else if let ch = buffer.int16ChannelData?.pointee {
            return (0..<n).map { Float(ch[$0 * stride]) / 32768 }
        } else if let ch = buffer.int32ChannelData?.pointee {
            return (0..<n).map { Float(Double(ch[$0 * stride]) / 2_147_483_648) }
        }
        return nil
    }

    /// Turns a continuous sample stream into 10 ms RMS blocks on the meeting
    /// timeline, whatever the buffer sizes.
    struct Accumulator {
        let originMs: Double
        let sampleRate: Double
        private(set) var samplesSeen = 0
        private var block: Int?
        private var sumSq: Float = 0
        private var count = 0

        init(originMs: Double, sampleRate: Double) {
            self.originMs = originMs
            self.sampleRate = sampleRate
        }

        /// Returns the blocks completed by these samples: the first block's index and their levels.
        mutating func add(_ samples: [Float]) -> (Int, [Float]) {
            var levels: [Float] = []
            var firstDone: Int?
            for s in samples {
                let ms = originMs + Double(samplesSeen) * 1000 / sampleRate
                let b = Int((ms / EchoDetector.blockMs).rounded(.down))
                samplesSeen += 1
                if let current = block, b != current {
                    if firstDone == nil { firstDone = current }
                    levels.append((sumSq / Float(max(1, count))).squareRoot())
                    sumSq = 0; count = 0
                }
                block = b
                sumSq += s * s
                count += 1
            }
            return (firstDone ?? 0, levels)
        }
    }
}
