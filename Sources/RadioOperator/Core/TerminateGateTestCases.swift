import Foundation

/// Tests the quit-while-recording reply invariant (`TerminateOnceGate`): the app
/// must reply to `.terminateLater` EXACTLY once, from whichever of {stop
/// finished, hard deadline} fires first, in any order. This is the core of the
/// fix for the "Stop Meeting & Quit does nothing" hang, where the old fixed-timer
/// path re-entered `applicationShouldTerminate` and re-showed the dialog. Pure —
/// no NSApplication needed.
enum TerminateGateTestCases {
    static func run(_ t: TestContext) {
        t.test("three triggers reply exactly once") { t in
            var n = 0
            let g = TerminateOnceGate { n += 1 }
            g.trigger(); g.trigger(); g.trigger()
            t.expectEqual(n, 1, "idempotent")
        }
        t.test("stop-then-deadline replies once") { t in
            var n = 0
            let g = TerminateOnceGate { n += 1 }
            g.trigger()   // stop path finished (transcript flushed)
            g.trigger()   // hard deadline fires later — must no-op
            t.expectEqual(n, 1, "stop wins, deadline no-ops")
        }
        t.test("deadline-only path replies once") { t in
            var n = 0
            let g = TerminateOnceGate { n += 1 }
            g.trigger()   // teardown wedged, only the deadline fired
            t.expectEqual(n, 1, "quit still guaranteed")
        }
        t.test("no trigger means no reply") { t in
            var n = 0
            _ = TerminateOnceGate { n += 1 }
            t.expectEqual(n, 0, "reply is not fired on its own")
        }

        // MARK: - Teardown watchdog staleness guard
        t.test("watchdog fires when it still owns a wedged teardown") { t in
            t.expect(MeetingController.watchdogShouldReset(
                currentGeneration: 3, watchdogGeneration: 3, stopping: true),
                "same generation + still stopping → force idle")
        }
        t.test("watchdog no-ops once teardown completed") { t in
            t.expect(!MeetingController.watchdogShouldReset(
                currentGeneration: 3, watchdogGeneration: 3, stopping: false),
                "drain finished (stopping cleared) → no-op")
        }
        t.test("stale watchdog never resets a newer meeting") { t in
            // Meeting A armed at gen 3; meeting B stops (gen 4, stopping) before
            // A's watchdog fires. A's stale watchdog must not touch B.
            t.expect(!MeetingController.watchdogShouldReset(
                currentGeneration: 4, watchdogGeneration: 3, stopping: true),
                "superseded generation → no-op even while stopping")
        }

        // MARK: - Engine teardown never blocks the caller (meeting-stop deadlock)
        // MicCapture.stopEngineLocked does the blocking removeTap/stop off-thread
        // so the main actor (MeetingController.stop) can never freeze on the audio
        // realtime mutex. Proves the dispatch is async: a regression to an inline
        // call makes `ranOnCaller` true → clean FAIL, no hang.
        #if DEBUG
        t.test("engine teardown runs off the caller's thread") { t in
            let done = DispatchSemaphore(value: 0)
            let callerThread = Thread.current
            var ranOnCaller = true
            MicCapture.shared._testRunOnTeardownQueue {
                ranOnCaller = (Thread.current == callerThread)
                done.signal()
            }
            t.expect(done.wait(timeout: .now() + 2) == .success, "teardown executed")
            t.expect(!ranOnCaller, "teardown ran on a background thread, not the caller")
        }
        #endif
    }
}
