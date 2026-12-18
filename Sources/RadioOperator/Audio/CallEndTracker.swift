import Foundation

// End-of-call rule ported from Yogurt (FrigadeHQ/yogurt, MIT, © 2026 Frigade;
// see THIRD_PARTY_NOTICES.md), app/src/main/detect.ts `ended` / CALL_SILENCE_MS:
// a call app can let go of the mic mid-conversation (a headset swap, a mute),
// so leaving the mic alone is not the end. Both must hold: the call app off the
// mic for 30 s AND both tracks quiet for a full minute.

enum CallEndPolicy {
    /// How long the bound call app must be off the mic.
    static let offMicGrace: TimeInterval = 30
    /// How long both tracks (Me + Them) must be quiet.
    static let quietWindow: TimeInterval = 60
    /// Meter level (rms × 12, the HUD scale) at or above which a track counts
    /// as sound. ≈ -40 dBFS: above room hum, below any voice.
    static let soundLevel: Float = 0.12

    static func ended(offMic: TimeInterval, quiet: TimeInterval) -> Bool {
        offMic >= offMicGrace && quiet >= quietWindow
    }
}

enum CallEndVerdict: Equatable {
    case none
    /// Auto-started meeting: stop it.
    case stop
    /// Manually started meeting: ask the user (notification), never stop.
    case ask
}

/// Per-meeting state for auto-stop. Pure and clock-injected, so the rule is
/// tested without audio or Core Audio.
///
/// The meeting binds to one call app: the one that auto-started it, or for a
/// manual meeting the first call app seen on the mic while it runs. A meeting
/// that never saw its call app on the mic never ends by itself.
struct CallEndTracker {
    let autoStarted: Bool
    private(set) var boundApp: String?
    private(set) var seenOnMic: Bool
    private(set) var offMicSince: Date?
    private(set) var lastSoundAt: Date
    /// Set once a verdict fires for the current off-mic stretch, so a manual
    /// meeting is asked once, not every tick. Cleared if the app comes back.
    private var fired = false

    init(autoStarted: Bool, boundApp: String?, start: Date) {
        self.autoStarted = autoStarted
        self.boundApp = boundApp
        self.seenOnMic = boundApp != nil
        self.lastSoundAt = start
    }

    /// The call apps (`DetectedCall.appID`) on the mic right now.
    mutating func observeCalls(_ onMic: Set<String>, at now: Date) {
        if boundApp == nil, let first = onMic.sorted().first { boundApp = first }
        guard let app = boundApp else { return }
        if onMic.contains(app) {
            seenOnMic = true
            offMicSince = nil
            fired = false
        } else if seenOnMic, offMicSince == nil {
            offMicSince = now
        }
    }

    /// Either track had sound (speech transcribed, or level ≥ soundLevel).
    mutating func observeSound(at t: Date) {
        if t > lastSoundAt { lastSoundAt = t }
    }

    mutating func evaluate(now: Date) -> CallEndVerdict {
        guard !fired, seenOnMic, let off = offMicSince,
              CallEndPolicy.ended(offMic: now.timeIntervalSince(off),
                                  quiet: now.timeIntervalSince(lastSoundAt)) else { return .none }
        fired = true
        return autoStarted ? .stop : .ask
    }
}

/// Lock-guarded "last time either track was loud", written from audio threads
/// and read on the main actor's 1 s tick.
final class SoundClock: @unchecked Sendable {
    private let lock = NSLock()
    private var last: Date?

    func mark(_ level: Float) {
        guard level >= CallEndPolicy.soundLevel else { return }
        let now = Date()
        lock.lock(); last = now; lock.unlock()
    }

    var lastSound: Date? {
        lock.lock(); defer { lock.unlock() }
        return last
    }

    func reset() { lock.lock(); last = nil; lock.unlock() }
}
