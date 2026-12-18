import Foundation
import CoreAudio
import Darwin

/// Watches WHICH processes have audio input running, so a meeting can auto-arm
/// when a call app (not just anything) takes the mic, and auto-stop can see the
/// call app let go. Uses Core Audio process objects (macOS 14.4+):
/// `kAudioHardwarePropertyProcessObjectList` and, per process,
/// `kAudioProcessPropertyIsRunningInput` / `…BundleID` / `…PID`.
///
/// Event-driven, ported from Yogurt's `watchMic` (FrigadeHQ/yogurt, MIT,
/// © 2026 Frigade; see THIRD_PARTY_NOTICES.md): one listener on the process
/// list, one `IsRunningInput` listener per process (the same block, so it can
/// be removed), changes coalesced for 100 ms because a call starting touches
/// several processes at once. A 3 s re-read inside this one client backs up a
/// change Core Audio never reports.
///
/// All mutable state is touched only on `queue` (a serial queue).
final class MicActivityMonitor: @unchecked Sendable {
    /// Invoked (on `queue`) with the processes on the mic, on every change and
    /// on each 3 s re-read while anything is on the mic. Hop to the main actor
    /// inside; the consumer dedupes.
    var onChange: (@Sendable ([MicProcess]) -> Void)?

    private let queue = DispatchQueue(label: "com.warroom.radiooperator.mic-activity")
    private var watched = Set<AudioObjectID>()
    private var inputListener: AudioObjectPropertyListenerBlock?
    private var listListener: AudioObjectPropertyListenerBlock?
    private var pending = false
    private var last: [MicProcess]?
    private var timer: DispatchSourceTimer?
    static let rereadInterval: TimeInterval = 3

    func start() {
        queue.async { [weak self] in self?.setUp() }
    }

    // MARK: - Private (all on `queue`)

    private func setUp() {
        let changed: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.coalesce() }
        inputListener = changed
        let listChanged: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.follow()
            self?.coalesce()
        }
        listListener = listChanged
        var listAddr = Self.address(kAudioHardwarePropertyProcessObjectList)
        AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject), &listAddr, queue, listChanged)
        follow()
        emit(force: true)

        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + Self.rereadInterval, repeating: Self.rereadInterval)
        t.setEventHandler { [weak self] in
            self?.follow()
            self?.emit(force: false)
        }
        t.resume()
        timer = t
    }

    /// Keep one `IsRunningInput` listener on every live process object.
    private func follow() {
        guard let block = inputListener else { return }
        let now = Set(Self.processObjects())
        var addr = Self.address(kAudioProcessPropertyIsRunningInput)
        for gone in watched.subtracting(now) {
            AudioObjectRemovePropertyListenerBlock(gone, &addr, queue, block)
        }
        for new in now.subtracting(watched) {
            AudioObjectAddPropertyListenerBlock(new, &addr, queue, block)
        }
        watched = now
    }

    private func coalesce() {
        guard !pending else { return }
        pending = true
        queue.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            self?.pending = false
            self?.emit(force: true)
        }
    }

    /// `force`: a Core Audio change — always report. Re-reads report when the
    /// set changed, or while something is on the mic (a browser's window title
    /// can change under an unchanged mic, and auto-stop wants a steady clock).
    private func emit(force: Bool) {
        let now = Self.processesOnMic()
        guard force || now != last || !now.isEmpty else { return }
        last = now
        onChange?(now)
    }

    // MARK: - Core Audio reads (thread-safe, nonisolated)

    private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector,
                                   mScope: kAudioObjectPropertyScopeGlobal,
                                   mElement: kAudioObjectPropertyElementMain)
    }

    static func processObjects() -> [AudioObjectID] {
        var addr = address(kAudioHardwarePropertyProcessObjectList)
        let sys = AudioObjectID(kAudioObjectSystemObject)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(sys, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(sys, &addr, 0, nil, &size, &ids) == noErr else { return [] }
        return ids
    }

    private static func uint32(_ obj: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32? {
        var addr = address(selector)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, &value) == noErr else { return nil }
        return value
    }

    private static func bundleID(_ obj: AudioObjectID) -> String {
        var addr = address(kAudioProcessPropertyBundleID)
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var value: Unmanaged<CFString>?
        guard AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, &value) == noErr,
              let s = value else { return "" }
        return s.takeRetainedValue() as String
    }

    /// The bundle ID of the outermost `.app` a process sits inside: Slack's
    /// and Dia's mic helpers live under `<App>.app/Contents/Frameworks/…`.
    static func enclosingAppID(pid: pid_t) -> String? {
        var buf = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 else { return nil }
        let path = String(cString: buf)
        guard let r = path.range(of: ".app/") else { return nil }
        return Bundle(path: String(path[..<r.lowerBound]) + ".app")?.bundleIdentifier
    }

    /// Every process with audio input running right now.
    static func processesOnMic() -> [MicProcess] {
        processObjects().compactMap { obj in
            guard let running = uint32(obj, kAudioProcessPropertyIsRunningInput), running != 0,
                  let rawPID = uint32(obj, kAudioProcessPropertyPID) else { return nil }
            let pid = pid_t(bitPattern: rawPID)
            let id = bundleID(obj)
            let enclosing = enclosingAppID(pid: pid)
            return MicProcess(bundleID: id, pid: pid, enclosingAppID: enclosing == id ? nil : enclosing)
        }
        .sorted { $0.pid < $1.pid }
    }

    /// Pure decision (unit-tested): a call newly on the mic should auto-start a
    /// meeting only when the feature is on, we aren't already capturing (our
    /// own dictation holds MicCapture), no meeting is live, and a call is on the
    /// mic. The call itself is decided by `ConferencingApps.detectCalls`.
    static func shouldAutoStart(settingEnabled: Bool, weAreCapturing: Bool,
                                meetingActive: Bool, callOnMic: Bool) -> Bool {
        settingEnabled && !weAreCapturing && !meetingActive && callOnMic
    }
}
