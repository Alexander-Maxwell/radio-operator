import Foundation
import AppKit
import ApplicationServices

// Call detection by WHICH process holds the microphone. Approach ported from
// Yogurt (FrigadeHQ/yogurt, MIT, © 2026 Frigade; see THIRD_PARTY_NOTICES.md):
// app/src/main/detect.ts (call-app list, helper ownership, WEB_CALL) and
// app/native/yogurt-mac/main.swift (process-object reads, enclosing-app lookup).
//
// The old signal was "the input device is running somewhere", which says
// nothing about who opened it; anything (a website's permission check, Photo
// Booth, our own probe) armed a meeting, so always-on apps like Slack had to be
// excluded. Asking Core Audio which process is on the mic lets Slack, Teams and
// Discord count again: Slack being OPEN is not a call, Slack ON THE MIC is.

/// One process with audio input running, as Core Audio reports it.
struct MicProcess: Equatable, Hashable, Sendable {
    /// `kAudioProcessPropertyBundleID`; empty for command-line tools.
    let bundleID: String
    let pid: pid_t
    /// Bundle ID of the outermost `.app` the process lives inside, when it
    /// differs from its own (Slack Helper → Slack, Arc/Dia mic helper → Dia).
    let enclosingAppID: String?

    init(bundleID: String, pid: pid_t, enclosingAppID: String? = nil) {
        self.bundleID = bundleID
        self.pid = pid
        self.enclosingAppID = enclosingAppID
    }
}

/// An app that places calls. Browsers count only with a sign of a call (a
/// window titled Meet / Teams / Zoom), because a browser on the mic is just as
/// often a dictation site or a permission check.
struct CallApp: Equatable, Sendable {
    let id: String
    let name: String
    var browser: Bool = false
}

/// A call in progress: a call app (or a browser on a call page) is on the mic.
struct DetectedCall: Equatable, Sendable {
    /// The owning app's bundle ID (the browser's, for a web call). This is the
    /// key auto-stop watches: when it leaves the mic, the call may be over.
    let appID: String
    let name: String
    let browser: Bool
}

enum ConferencingApps {
    /// Our own bundle ID. Our process (and an out-of-process `--probe-capture`
    /// of the same app) is never a call.
    static let ownBundleID = "com.warroom.radiooperator"

    /// Apps that make calls. Exact-ID entries win over prefix matches, so the
    /// Meet PWA (`com.google.Chrome.app.…`) is a call app, not "Chrome".
    static let apps: [CallApp] = [
        CallApp(id: "us.zoom.xos", name: "Zoom"),
        CallApp(id: "us.zoom.ZoomClips", name: "Zoom"),
        CallApp(id: "com.microsoft.teams", name: "Teams"),
        CallApp(id: "com.microsoft.teams2", name: "Teams"),          // the new Teams
        CallApp(id: "com.tinyspeck.slackmacgap", name: "Slack"),     // huddles
        CallApp(id: "com.hnc.Discord", name: "Discord"),
        CallApp(id: "com.apple.FaceTime", name: "FaceTime"),
        CallApp(id: "com.cisco.webexmeetingsapp", name: "Webex"),
        CallApp(id: "com.webex.meetingmanager", name: "Webex"),
        CallApp(id: "Cisco-Systems.Spark", name: "Webex"),
        CallApp(id: "com.citrixonline.GoToMeeting", name: "GoToMeeting"),
        CallApp(id: "com.bluejeansnet.BlueJeans", name: "BlueJeans"),
        CallApp(id: "com.ringcentral.RingCentral", name: "RingCentral"),
        // Google Meet installed as a Chrome PWA (id derived from Meet's URL).
        CallApp(id: "com.google.Chrome.app.kjgfgldnnfoeklkmfkjfagphfepbbdan", name: "Google Meet"),
        // Browsers: a call only with a Meet / Teams / Zoom window.
        CallApp(id: "com.google.Chrome", name: "Chrome", browser: true),
        CallApp(id: "company.thebrowser.Browser", name: "Arc", browser: true),
        CallApp(id: "company.thebrowser.dia", name: "Dia", browser: true),
        CallApp(id: "com.ardia.browser", name: "Dia", browser: true),
        CallApp(id: "com.apple.Safari", name: "Safari", browser: true),
        CallApp(id: "com.microsoft.edgemac", name: "Edge", browser: true),
        CallApp(id: "com.brave.Browser", name: "Brave", browser: true),
        CallApp(id: "org.mozilla.firefox", name: "Firefox", browser: true),
    ]

    /// Audio helpers whose bundle ID is not a child of their app's. They count
    /// only while the owning app runs (ownership is checked, never inferred).
    static let helpers: [String: String] = [
        "us.zoom.CptHost": "us.zoom.xos",
        "com.apple.avconferenced": "com.apple.FaceTime",
        "org.mozilla.plugincontainer": "org.mozilla.firefox",
        "com.apple.WebKit.WebContent": "com.apple.Safari",
        "com.apple.WebKit.GPU": "com.apple.Safari",
    ]

    /// Other apps whose running proves a helper belongs to a call app: macOS
    /// can run a FaceTime call from the Phone app without FaceTime.app.
    static let alsoOwnedBy: [String: [String]] = [
        "com.apple.FaceTime": ["com.apple.mobilephone"],
    ]

    /// A browser window whose title names a call product (Yogurt's WEB_CALL).
    static func isWebCallTitle(_ title: String) -> Bool {
        title.range(of: #"\b(meet|teams|zoom)\b"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// The call app an ID belongs to: an exact match first, else the longest
    /// `app.id + "."` prefix (Slack's `com.tinyspeck.slackmacgap.helper`).
    static func app(forID id: String) -> CallApp? {
        guard !id.isEmpty else { return nil }
        if let exact = apps.first(where: { $0.id == id }) { return exact }
        return apps
            .filter { id.hasPrefix($0.id + ".") }
            .max { $0.id.count < $1.id.count }
    }

    /// Our own process, or another copy of this app (the install gate's probe).
    static func isOwn(_ p: MicProcess, ownPID: pid_t, ownBundleID: String = ownBundleID) -> Bool {
        p.pid == ownPID
            || p.bundleID == ownBundleID
            || p.bundleID.hasPrefix(ownBundleID + ".")
            || p.enclosingAppID == ownBundleID
    }

    /// Resolve the call app a mic process belongs to, or nil if it is not one.
    /// A process whose own ID is unknown counts as the app it sits inside
    /// (Yogurt's ownerOf, for Arc/Dia helpers). The app itself on the mic
    /// proves its own presence; a helper counts only while its owner runs.
    static func owner(of p: MicProcess, running: Set<String>) -> CallApp? {
        var id = p.bundleID
        if helperTarget(id) == nil, app(forID: id) == nil,
           let enclosing = p.enclosingAppID, app(forID: enclosing) != nil {
            id = enclosing
        }
        let mapped = helperTarget(id) ?? id
        guard let app = app(forID: mapped) else { return nil }
        if id == app.id { return app }
        let owners = [app.id] + (alsoOwnedBy[app.id] ?? [])
        return owners.contains(where: running.contains) ? app : nil
    }

    /// The calls on the mic right now. Pure: every input is injected.
    /// - Parameters:
    ///   - onMic: processes with input running.
    ///   - running: bundle IDs of running apps (helper ownership checks).
    ///   - ownPID: this process; never a call.
    ///   - broad: the "any mic activity" setting — any other process counts.
    ///   - windowTitles: a browser's window titles, asked only for a browser
    ///     that is on the mic.
    static func detectCalls(onMic: [MicProcess], running: Set<String>, ownPID: pid_t,
                            ownBundleID: String = ownBundleID, broad: Bool = false,
                            windowTitles: (String) -> [String]) -> [DetectedCall] {
        var out: [DetectedCall] = []
        func add(_ c: DetectedCall) {
            if !out.contains(where: { $0.appID == c.appID }) { out.append(c) }
        }
        for p in onMic where !isOwn(p, ownPID: ownPID, ownBundleID: ownBundleID) {
            if let app = owner(of: p, running: running) {
                if !app.browser || broad || windowTitles(app.id).contains(where: isWebCallTitle) {
                    add(DetectedCall(appID: app.id, name: app.name, browser: app.browser))
                }
            } else if broad {
                let id = p.enclosingAppID ?? (p.bundleID.isEmpty ? "pid:\(p.pid)" : p.bundleID)
                add(DetectedCall(appID: id, name: id, browser: false))
            }
        }
        return out
    }

    private static func helperTarget(_ id: String) -> String? {
        helpers.first { id == $0.key || id.hasPrefix($0.key + ".") }?.value
    }

    // MARK: - Live reads (main actor)

    @MainActor
    static func runningBundleIDs() -> Set<String> {
        Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
    }

    /// Titles of a browser's windows via Accessibility (Chromium's window title
    /// is its active tab's). Empty without the Accessibility grant, which
    /// Radio Operator already holds for paste. Titles are only matched, never
    /// logged or stored.
    @MainActor
    static func windowTitles(bundleID: String) -> [String] {
        guard AXIsProcessTrusted() else { return [] }
        var titles: [String] = []
        for app in NSRunningApplication.runningApplications(withBundleIdentifier: bundleID) {
            let root = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetMessagingTimeout(root, 0.25)
            var windows: CFTypeRef?
            guard AXUIElementCopyAttributeValue(root, kAXWindowsAttribute as CFString, &windows) == .success,
                  let list = windows as? [AXUIElement] else { continue }
            for w in list {
                var title: CFTypeRef?
                if AXUIElementCopyAttributeValue(w, kAXTitleAttribute as CFString, &title) == .success,
                   let s = title as? String, !s.isEmpty {
                    titles.append(s)
                }
            }
        }
        return titles
    }
}

/// Decides whether an auto-started meeting is a phantom — the mic opened (a
/// call app was up) but no conversation followed within the grace window — and
/// should be discarded rather than left as an empty "Meeting in progress" note.
/// Manual meetings are never auto-discarded; the user chose to start them.
enum MeetingAutoCancel {
    /// Grace period before a silent auto-start is judged a phantom.
    static let graceWindow: TimeInterval = 15

    static func shouldDiscard(autoStarted: Bool, elapsed: TimeInterval,
                              sawSpeech: Bool, graceWindow: TimeInterval = graceWindow) -> Bool {
        autoStarted && !sawSpeech && elapsed >= graceWindow
    }
}
