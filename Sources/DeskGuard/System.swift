import AppKit
import CoreGraphics
import IOKit.pwr_mgt

enum System {
    /// Seconds since the last keyboard, mouse or trackpad event in this login session.
    static func idleSeconds() -> TimeInterval {
        CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
    }

    /// Locks the screen immediately. Uses the same private call as the Lock Screen menu item,
    /// falls back to sleeping the display (locks if "require password immediately" is set).
    static func lockScreen() {
        let path = "/System/Library/PrivateFrameworks/login.framework/Versions/Current/login"
        if let handle = dlopen(path, RTLD_NOW), let sym = dlsym(handle, "SACLockScreenImmediate") {
            typealias LockFn = @convention(c) () -> Int32
            _ = unsafeBitCast(sym, to: LockFn.self)()
            return
        }
        run("/usr/bin/pmset", ["displaysleepnow"])
    }

    /// The real lock state from the window server. Unlike the lock/unlock distributed
    /// notifications, other processes cannot fake it.
    static func isScreenLocked() -> Bool {
        guard let dict = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return (dict["CGSSessionScreenIsLocked"] as? Bool) ?? false
    }

    /// Second attempt when the first lock did not take: sleeping the display locks the
    /// session when "require password immediately" is on.
    static func lockFallback() {
        run("/usr/bin/pmset", ["displaysleepnow"])
    }

    /// True when the main display is off (display sleep). In a dark room the camera then sees
    /// black with no light source, which must not be mistaken for a covered lens.
    static func displayAsleep() -> Bool {
        CGDisplayIsAsleep(CGMainDisplayID()) != 0
    }

    /// The warning being spoken, so it can be cut off (for example the moment Touch ID succeeds).
    private static var speech: Process?

    static func speak(_ text: String) {
        stopSpeaking()
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        p.arguments = [text]
        if (try? p.run()) != nil { speech = p }
    }

    static func stopSpeaking() {
        if let p = speech, p.isRunning { p.terminate() }
        speech = nil
    }

    /// Cached: Host.current() can block for seconds on some networks.
    static let hostName: String = Host.current().localizedName ?? "Mac"

    private static func run(_ tool: String, _ args: [String]) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        try? p.run()
    }
}

/// Stops idle system sleep (display may still sleep) while anything holds it:
/// the camera is watching, or an alert is still being sent. Thread-safe counter.
enum SleepGuard {
    private static let lock = NSLock()
    private static var count = 0
    private static var assertion: IOPMAssertionID = 0

    static func hold() {
        lock.lock(); defer { lock.unlock() }
        count += 1
        if count == 1 {
            IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                                        IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                        "DeskGuard is watching or sending an alert" as CFString, &assertion)
        }
    }

    static func release() {
        lock.lock(); defer { lock.unlock() }
        guard count > 0 else { return }
        count -= 1
        if count == 0 { IOPMAssertionRelease(assertion); assertion = 0 }
    }
}
