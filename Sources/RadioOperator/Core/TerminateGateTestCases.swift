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

        // MARK: - Engine teardown hard timeout (field hang 2026-10-05)
        // removeTap/stop can wedge forever on a VPIO lock-order inversion. The
        // bounded path must return either way so the caller — and the UI — is
        // never frozen: a prompt teardown completes; a wedged one is abandoned.
        t.test("bounded teardown completes when removeTap returns") { t in
            let out = MicCapture.runBoundedTeardown(timeout: .seconds(2)) { /* returns at once */ }
            t.expectEqual(out, .completed, "fast teardown reports completed")
        }
        t.test("bounded teardown abandons a wedged removeTap") { t in
            let wedged = DispatchSemaphore(value: 0)  // never signaled = the lock-order hang
            let start = Date()
            let out = MicCapture.runBoundedTeardown(timeout: .milliseconds(100)) { wedged.wait() }
            t.expectEqual(out, .abandoned, "wedged teardown is abandoned, not awaited forever")
            t.expect(Date().timeIntervalSince(start) < 2.0, "caller returned at the timeout, never blocked")
            wedged.signal()  // release the orphaned worker so the test leaves no stuck thread
        }
    }
}
