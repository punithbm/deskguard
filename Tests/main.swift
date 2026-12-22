import Foundation

// Scenario tests for GuardCore. Build and run: ./test.sh

var failures = 0
var passed = 0

func check(_ cond: Bool, _ msg: String, line: Int = #line) {
    if cond { passed += 1 } else { failures += 1; print("  FAIL (line \(line)): \(msg)") }
}

func scenario(_ name: String, _ body: () -> Void) {
    let before = failures
    body()
    print(failures == before ? "ok    \(name)" : "FAIL  \(name)")
}

let empty = FrameSample(person: false, blocked: false)
let person = FrameSample(person: true, blocked: false, seated: true)
/// Visible but not seated: walking past, side-on or at the edge of the frame.
let passer = FrameSample(person: true, blocked: false, seated: false)
/// Standing nearby facing the Mac, but not seated (off-centre or a bit farther away).
let starer = FrameSample(person: true, blocked: false, seated: false, looking: true)
let dark = FrameSample(person: false, blocked: true)
let t0 = Date(timeIntervalSince1970: 1_000_000)

/// Fixed timings for the scenarios, independent of the app's defaults.
func testConfig() -> GuardConfig {
    var c = GuardConfig()
    c.idleSeconds = 120
    c.lockedGraceSeconds = 10
    return c
}

/// What an intrusion produces: alert the owner now, ask for verification, say so out loud.
func started(_ k: AlertKind) -> [GuardAction] { [.alert(k), .startVerification, .speakVerifyNotice] }
/// Verification cancelled, failed or timed out.
let failed: [GuardAction] = [.endVerification, .lockScreen, .alert(.notVerified), .speakLocked]

/// Feeds the same frame `count` times at 3 fps starting at `from`; returns all actions and the end time.
@discardableResult
func feed(_ g: inout GuardCore, _ s: FrameSample, count: Int, from: Date, config: GuardConfig = testConfig()) -> ([GuardAction], Date) {
    var out: [GuardAction] = []
    var t = from
    for _ in 0..<count {
        out += g.sample(s, now: t, config: config)
        t = t.addingTimeInterval(0.33)
    }
    return (out, t)
}

/// Arms manually and walks away: returns a core in `.watching`.
func watchingCore(config: GuardConfig = testConfig()) -> (GuardCore, Date) {
    var g = GuardCore()
    _ = g.tick(idle: 0, now: t0, config: config)
    _ = g.arm(byIdle: false, config: config)
    let (_, t) = feed(&g, empty, count: 48, from: t0, config: config)   // ~16 s with nobody there
    return (g, t)
}

scenario("manual arm starts camera and waits for owner to leave") {
    var g = GuardCore()
    let a = g.arm(byIdle: false, config: testConfig())
    check(a == [.startCamera], "arm should start camera, got \(a)")
    check(g.mode == .waitingForLeave, "mode \(g.mode)")
    // Owner still sitting: never moves to watching, never alarms.
    let (acts, t) = feed(&g, person, count: 30, from: t0)
    check(acts.isEmpty, "owner present while waiting must not alarm: \(acts)")
    check(g.mode == .waitingForLeave, "still waiting")
    // Owner looks away: 10 s without a face is not leaving.
    let (_, t2) = feed(&g, empty, count: 30, from: t)
    check(g.mode == .waitingForLeave, "10 s out of view must not count as gone, is \(g.mode)")
    // Owner leaves: after 15 s empty, watching.
    feed(&g, empty, count: 20, from: t2)
    check(g.mode == .watching, "should be watching after 15 s empty, is \(g.mode)")
}

scenario("person sits down: alert owner at once, ask to verify, lock after 10 s without it") {
    var (g, t) = watchingCore()
    let (a1, t1) = feed(&g, person, count: 7, from: t)        // 0 .. 1.98 s
    check(a1.isEmpty, "under 2 s seated: \(a1)")
    let (a2, t2) = feed(&g, person, count: 1, from: t1)
    check(a2 == started(.personSat) && g.mode == .verifying, "got \(a2)")
    check(g.tick(idle: 50, now: t2.addingTimeInterval(9), config: testConfig()).isEmpty, "still time to verify")
    let a4 = g.tick(idle: 50, now: t2.addingTimeInterval(10.5), config: testConfig())
    check(a4 == failed && g.mode == .alarm, "timeout locks: \(a4)")
    let (a3, _) = feed(&g, person, count: 10, from: t2)
    check(a3.isEmpty, "no repeat alarm: \(a3)")
}

scenario("someone walking past (visible, not seated) never locks") {
    var (g, t) = watchingCore()
    let (a, _) = feed(&g, passer, count: 60, from: t)          // 20 s of a passer-by in frame
    check(a.isEmpty && g.mode == .watching, "got \(a)")
}

scenario("brief seated glimpse while walking past (1 s) does not lock") {
    var (g, t) = watchingCore()
    (_, t) = feed(&g, passer, count: 3, from: t)
    (_, t) = feed(&g, person, count: 3, from: t)                // ~1 s facing the screen
    let (a, _) = feed(&g, passer, count: 10, from: t)
    check(a.isEmpty && g.mode == .watching, "got \(a)")
}

scenario("one missed frame while seated does not restart the 2 s timer") {
    var (g, t) = watchingCore()
    var acts: [GuardAction] = []
    (acts, t) = feed(&g, person, count: 4, from: t)
    let (m, t2) = feed(&g, passer, count: 1, from: t)          // blink or head turn
    acts += m
    let (b, _) = feed(&g, person, count: 3, from: t2)
    acts += b
    check(acts == started(.personSat), "should trigger about 2.3 s after sitting: \(acts)")
}

scenario("single false-positive frame does not trigger") {
    var (g, t) = watchingCore()
    var acts: [GuardAction] = []
    for i in 0..<30 {
        acts += g.sample(i % 3 == 0 ? person : empty, now: t, config: testConfig())
        t = t.addingTimeInterval(0.33)
    }
    check(acts.isEmpty, "1 in 3 frames should not trigger: \(acts)")
    check(g.mode == .watching, "still watching")
}

scenario("camera covered while watching: alarm after 3 s") {
    var (g, t) = watchingCore()
    let (a1, t1) = feed(&g, dark, count: 9, from: t)   // 0 .. 2.64 s
    check(a1.isEmpty, "not yet: \(a1)")
    let (a2, _) = feed(&g, dark, count: 2, from: t1)
    check(a2 == started(.cameraCovered), "got \(a2)")
}

scenario("covered detection can be turned off") {
    var cfg = testConfig(); cfg.detectBlockedCamera = false
    var (g, t) = watchingCore(config: cfg)
    let (a, _) = feed(&g, dark, count: 30, from: t, config: cfg)
    check(a.isEmpty, "got \(a)")
}

scenario("dark room from the start is not 'covered'") {
    var g = GuardCore()
    _ = g.screenDidLock(config: testConfig())
    let (a, _) = feed(&g, dark, count: 60, from: t0)
    check(a.isEmpty, "never saw a clear frame, should not alert: \(a)")
}

scenario("keyboard use while watching triggers alarm") {
    var (g, _) = watchingCore()
    _ = g.tick(idle: 30, now: t0, config: testConfig())
    _ = g.tick(idle: 30.5, now: t0, config: testConfig())
    let a = g.tick(idle: 0.2, now: t0, config: testConfig())
    check(a == started(.keyboardUsed), "got \(a)")
}

scenario("keyboard trigger can be turned off") {
    var cfg = testConfig(); cfg.inputTriggers = false
    var (g, _) = watchingCore(config: cfg)
    _ = g.tick(idle: 30, now: t0, config: cfg)
    let a = g.tick(idle: 0.2, now: t0, config: cfg)
    check(a.isEmpty && g.mode == .watching, "got \(a)")
}

scenario("auto-arm after idle; owner input cancels it") {
    var g = GuardCore()
    let cfg = testConfig()
    check(g.tick(idle: 60, now: t0, config: cfg).isEmpty, "not idle long enough")
    let a = g.tick(idle: 120, now: t0, config: cfg)
    check(a == [.startCamera] && g.mode == .waitingForLeave && g.armedByIdle, "should auto-arm: \(a)")
    let b = g.tick(idle: 0.1, now: t0, config: cfg)
    check(b == [.stopCamera] && g.mode == .disarmed, "input should disarm idle-arm: \(b)")
}

scenario("auto-arm off: never arms") {
    var g = GuardCore()
    var cfg = testConfig(); cfg.autoArmOnIdle = false
    check(g.tick(idle: 9999, now: t0, config: cfg).isEmpty && g.mode == .disarmed, "should stay disarmed")
}

scenario("no camera permission: still arms, falls back to keyboard-only after 30 s") {
    var g = GuardCore()
    var cfg = testConfig(); cfg.cameraAuthorized = false
    check(g.arm(byIdle: false, config: cfg) == [.startCamera] && g.mode == .waitingForLeave, "arms")
    _ = g.tick(idle: 0, now: t0, config: cfg)
    let a = g.tick(idle: 31, now: t0.addingTimeInterval(31), config: cfg)
    check(a == [.alert(.cameraUnavailable)] && g.keyboardOnly, "fallback: \(a)")
    var g2 = GuardCore()
    _ = g2.tick(idle: 0, now: t0, config: cfg)
    check(g2.screenDidLock(config: cfg).isEmpty, "lock screen watching still needs permission")
}

scenario("manual arm is not cancelled by input before watching") {
    var g = GuardCore()
    _ = g.tick(idle: 5, now: t0, config: testConfig())
    _ = g.arm(byIdle: false, config: testConfig())
    let a = g.tick(idle: 0.1, now: t0, config: testConfig())
    check(a.isEmpty && g.mode == .waitingForLeave, "got \(a) mode \(g.mode)")
}

scenario("owner comes back: alerted, verifies with Touch ID, no lock, all-clear sent") {
    var (g, t) = watchingCore()
    (_, t) = feed(&g, person, count: 8, from: t)
    check(g.mode == .verifying, "verifying")
    let v = g.verified(config: testConfig())
    check(v == [.endVerification, .alert(.verified), .stopCamera] && g.mode == .disarmed, "got \(v)")
    check(g.tick(idle: 1, now: t.addingTimeInterval(60), config: testConfig()).isEmpty, "nothing later")
    check(g.verificationFailed().isEmpty, "a late failure after verifying does nothing")
}

scenario("intruder stays: locks on timeout, no duplicate lock-screen alert, follow-up on unlock") {
    var (g, t) = watchingCore()
    (_, t) = feed(&g, person, count: 8, from: t)
    let fire = g.tick(idle: 50, now: t.addingTimeInterval(11), config: testConfig())
    check(fire == failed, "got \(fire)")
    check(g.screenDidLock(config: testConfig()).isEmpty, "camera already on")
    let (a2, _) = feed(&g, person, count: 300, from: t.addingTimeInterval(11))   // ~99 s more
    check(a2.isEmpty, "no repeat lock-screen alert: \(a2)")
    let u = g.screenDidUnlock(idle: 0, config: testConfig())
    check(u == [.alert(.unlockedAfterAlert), .stopCamera], "follow-up: \(u)")
}

scenario("'Lock now' or failed Touch ID locks at once, before the timeout") {
    var (g, t) = watchingCore()
    (_, t) = feed(&g, person, count: 8, from: t)
    check(g.verificationFailed() == failed && g.mode == .alarm, "locks")
    check(g.tick(idle: 50, now: t.addingTimeInterval(11), config: testConfig()).isEmpty, "timeout does not fire again")
}

scenario("typing a password while verifying does not re-trigger") {
    var (g, _) = watchingCore()
    _ = g.tick(idle: 30, now: t0, config: testConfig())
    _ = g.tick(idle: 0.1, now: t0, config: testConfig())        // keyboard -> verifying
    check(g.mode == .verifying, "verifying")
    _ = g.tick(idle: 1, now: t0.addingTimeInterval(1), config: testConfig())
    let a = g.tick(idle: 0.1, now: t0.addingTimeInterval(2), config: testConfig())
    check(a.isEmpty && g.mode == .verifying, "got \(a)")
}

scenario("screen locked during verification (Ctrl+Cmd+Q): stop asking, stay alarmed") {
    var (g, t) = watchingCore()
    (_, t) = feed(&g, person, count: 8, from: t)
    let a = g.screenDidLock(config: testConfig())
    check(a == [.endVerification] && g.mode == .alarm, "got \(a)")
    check(g.tick(idle: 50, now: t.addingTimeInterval(20), config: testConfig()).isEmpty, "no timeout lock after")
}

scenario("locked by user, someone sits at lock screen: alert after grace, then cooldown") {
    var g = GuardCore()
    _ = g.screenDidLock(config: testConfig())
    let (a1, t1) = feed(&g, person, count: 29, from: t0)       // < 10 s
    check(a1.isEmpty, "inside grace: \(a1)")
    let (a2, t2) = feed(&g, person, count: 3, from: t1)
    check(a2 == [.alert(.personAtLockScreen)], "got \(a2)")
    let (a3, _) = feed(&g, person, count: 300, from: t2)      // ~99 s more, cooldown 120 s
    check(a3.isEmpty, "cooldown: \(a3)")
}

scenario("owner returns and unlocks inside grace: no alert, disarmed") {
    var g = GuardCore()
    _ = g.arm(byIdle: false, config: testConfig())
    _ = g.screenDidLock(config: testConfig())
    let (a, _) = feed(&g, person, count: 15, from: t0)        // 5 s at lock screen
    check(a.isEmpty, "got \(a)")
    let u = g.screenDidUnlock(idle: 0, config: testConfig())
    check(u == [.stopCamera] && g.mode == .disarmed && !g.cameraOn, "got \(u)")
}

scenario("unlock after an alert sends follow-up") {
    var (g, t) = watchingCore()
    feed(&g, person, count: 8, from: t)                         // alarm at ~2.3 s
    _ = g.screenDidLock(config: testConfig())
    _ = g.tick(idle: 50, now: t.addingTimeInterval(13), config: testConfig())   // grace over
    let u = g.screenDidUnlock(idle: 0, config: testConfig())
    check(u == [.alert(.unlockedAfterAlert), .stopCamera], "got \(u)")
    let u2 = g.screenDidUnlock(idle: 0, config: testConfig())
    check(!u2.contains(.alert(.unlockedAfterAlert)), "follow-up only once")
    t = t0
}

scenario("lock screen watch: Ctrl-Cmd-Q while disarmed starts camera") {
    var g = GuardCore()
    let a = g.screenDidLock(config: testConfig())
    check(a == [.startCamera] && g.mode == .disarmed, "got \(a)")
    var cfg = testConfig(); cfg.watchWhenLocked = false
    var g2 = GuardCore()
    check(g2.screenDidLock(config: cfg).isEmpty, "off: no camera")
}

scenario("lock screen watch: turning setting off stops camera") {
    var g = GuardCore()
    _ = g.screenDidLock(config: testConfig())
    var cfg = testConfig(); cfg.watchWhenLocked = false
    check(g.settingsChanged(config: cfg) == [.stopCamera], "should stop")
}

scenario("covered while locked: alert after 5 s, 5 min cooldown") {
    var g = GuardCore()
    _ = g.screenDidLock(config: testConfig())
    var (_, t) = feed(&g, empty, count: 3, from: t0)
    let (a1, t1) = feed(&g, dark, count: 15, from: t)
    check(a1.isEmpty, "under 5 s: \(a1)")
    let (a2, t2) = feed(&g, dark, count: 2, from: t1)
    check(a2 == [.alert(.coveredWhileLocked)], "got \(a2)")
    let (a3, _) = feed(&g, dark, count: 600, from: t2)
    check(a3.isEmpty, "cooldown: \(a3)")
    t = t2
}

scenario("idle ticks are ignored while locked") {
    var g = GuardCore()
    _ = g.screenDidLock(config: testConfig())
    check(g.tick(idle: 9999, now: t0, config: testConfig()).isEmpty && g.mode == .disarmed, "no arm while locked")
}

scenario("frames after camera stop are ignored") {
    var g = GuardCore()
    _ = g.arm(byIdle: false, config: testConfig())
    _ = g.disarm(config: testConfig())
    let (a, _) = feed(&g, person, count: 10, from: t0)
    check(a.isEmpty, "got \(a)")
}

scenario("covered camera: verification, then locked; no duplicate 'covered while locked' alert") {
    var (g, t) = watchingCore()
    (_, t) = feed(&g, dark, count: 11, from: t)
    check(g.mode == .verifying, "verifying")
    let fire = g.tick(idle: 50, now: t.addingTimeInterval(11), config: testConfig())
    check(fire == failed, "got \(fire)")
    _ = g.screenDidLock(config: testConfig())
    let (a, _) = feed(&g, dark, count: 60, from: t.addingTimeInterval(11))
    check(a.isEmpty, "no duplicate: \(a)")
}

scenario("typing at the lock screen with no face visible: alert after grace") {
    var g = GuardCore()
    _ = g.screenDidLock(config: testConfig())
    var t = t0
    _ = g.tick(idle: 60, now: t, config: testConfig())
    t = t.addingTimeInterval(0.5)
    check(g.tick(idle: 0.1, now: t, config: testConfig()).isEmpty, "input starts the timer")
    let (a1, _) = feed(&g, empty, count: 20, from: t)   // camera sees nobody
    check(a1.isEmpty, "inside grace: \(a1)")
    // Ticks every 0.5 s (a longer gap means the Mac slept). Last key 3 s after the first one.
    var fire: [GuardAction] = []
    for i in 1...21 {
        let at = t.addingTimeInterval(Double(i) * 0.5)
        fire += g.tick(idle: max(0, Double(i) * 0.5 - 3), now: at, config: testConfig())
    }
    check(fire == [.alert(.personAtLockScreen)], "got \(fire)")
}

/// Ticks every 0.5 s from `from` for `seconds`, with the idle counter starting at `idle`.
@discardableResult
func ticks(_ g: inout GuardCore, from: Date, seconds: Double, idle: Double, config: GuardConfig = testConfig()) -> ([GuardAction], Date) {
    var out: [GuardAction] = []
    var t = from
    var i = idle
    while t < from.addingTimeInterval(seconds) {
        out += g.tick(idle: i, now: t, config: config)
        t = t.addingTimeInterval(0.5); i += 0.5
    }
    return (out, t)
}

scenario("lid closed while locked: no lock-screen alerts on DarkWakes overnight") {
    // 21 Dec: lid closed at the lock screen, then a personAtLockScreen push at every DarkWake.
    var g = GuardCore()
    _ = g.screenDidLock(config: testConfig())
    var (out, t) = ticks(&g, from: t0, seconds: 2, idle: 600)
    out += g.tick(idle: 0, now: t, config: testConfig())             // closing the lid: one HID event
    t = t.addingTimeInterval(0.5)
    out += g.tick(idle: 0.5, now: t, config: testConfig())
    for _ in 0..<30 {                                                 // asleep 3-20 min, awake ~10 s
        t = t.addingTimeInterval(Double.random(in: 180...1200))
        let (a, end) = ticks(&g, from: t, seconds: 10, idle: Double.random(in: 0...2))
        out += a; t = end
    }
    check(out.isEmpty, "no alerts while the lid is closed: \(out)")
}

scenario("lock screen: one stray input with nobody there does not alert") {
    var g = GuardCore()
    _ = g.screenDidLock(config: testConfig())
    var (out, t) = ticks(&g, from: t0, seconds: 2, idle: 600)
    out += g.tick(idle: 0, now: t, config: testConfig())
    let (a, _) = ticks(&g, from: t.addingTimeInterval(0.5), seconds: 60, idle: 0.5)
    out += a
    check(out.isEmpty, "a single event then silence: \(out)")
}

scenario("lock screen: a missed frame or two does not restart the person timer") {
    var g = GuardCore()
    _ = g.screenDidLock(config: testConfig())
    var out: [GuardAction] = []
    var t = t0
    for i in 0..<36 {                                                 // ~12 s, every 4th frame missed
        out += g.sample(i % 4 == 3 ? empty : person, now: t, config: testConfig())
        t = t.addingTimeInterval(0.33)
    }
    check(out == [.alert(.personAtLockScreen)], "flickering detection still alerts: \(out)")
}

scenario("lock screen: someone who leaves for a few seconds starts the grace again") {
    var g = GuardCore()
    _ = g.screenDidLock(config: testConfig())
    let (a1, t1) = feed(&g, person, count: 24, from: t0)              // 8 s
    let (a2, t2) = feed(&g, empty, count: 10, from: t1)               // 3.3 s gone
    let (a3, _) = feed(&g, person, count: 24, from: t2)               // 8 s
    check((a1 + a2 + a3).isEmpty, "two short visits under grace: \(a1 + a2 + a3)")
}

scenario("lid closed while verifying: still locks on timeout after waking") {
    var (g, t) = watchingCore()
    (_, t) = feed(&g, person, count: 8, from: t)
    check(g.mode == .verifying, "verifying")
    let a = g.tick(idle: 0, now: t.addingTimeInterval(600), config: testConfig())
    check(a == failed, "got \(a)")
}

scenario("owner types password at lock screen and unlocks in grace: no alert") {
    var g = GuardCore()
    _ = g.screenDidLock(config: testConfig())
    _ = g.tick(idle: 60, now: t0, config: testConfig())
    _ = g.tick(idle: 0.1, now: t0.addingTimeInterval(0.5), config: testConfig())
    let u = g.screenDidUnlock(idle: 0, config: testConfig())
    check(u == [.stopCamera], "got \(u)")
    check(g.tick(idle: 20, now: t0.addingTimeInterval(30), config: testConfig()).isEmpty, "nothing later")
}

scenario("camera unplugged while watching: alert and verify, lock on timeout") {
    var (g, t) = watchingCore()
    let a = g.cameraLost(now: t)
    check(a == started(.cameraLost), "got \(a)")
    let fire = g.tick(idle: 50, now: t.addingTimeInterval(11), config: testConfig())
    check(fire == failed, "got \(fire)")
    t = t0
}

scenario("camera lost while disarmed or waiting: no alarm") {
    var g = GuardCore()
    check(g.cameraLost(now: t0).isEmpty, "disarmed")
    _ = g.arm(byIdle: false, config: testConfig())
    check(g.cameraLost(now: t0).isEmpty && g.mode == .waitingForLeave, "waiting")
}

scenario("lid half closed, then you leave: dark from arming, no alert, still starts watching") {
    var g = GuardCore()
    _ = g.arm(byIdle: true, config: testConfig())
    let (a, t) = feed(&g, dark, count: 60, from: t0)        // 20 s of keyboard deck
    check(a.isEmpty && g.mode == .watching, "no alert, watching: \(a), \(g.mode)")
    let (b, t2) = feed(&g, dark, count: 300, from: t)       // stays half closed
    check(b.isEmpty, "never 'covered': \(b)")
    // Someone opens the lid and sits down: seen as usual.
    let (c, _) = feed(&g, person, count: 8, from: t2)
    check(c == started(.personSat), "lid opened, someone sits: \(c)")
}

scenario("camera covered while arming, after a clear view: one warning alert, no lock") {
    var g = GuardCore()
    _ = g.arm(byIdle: true, config: testConfig())
    let (_, t) = feed(&g, person, count: 3, from: t0)       // clear view of you first
    let (a1, t1) = feed(&g, dark, count: 30, from: t)       // ~9.9 s
    check(a1.isEmpty, "under 10 s: \(a1)")
    let (a2, t2) = feed(&g, dark, count: 2, from: t1)
    check(a2 == [.alert(.coveredWhileArming)], "got \(a2)")
    let (a3, _) = feed(&g, dark, count: 100, from: t2)
    check(a3.isEmpty && g.mode == .waitingForLeave, "only once, no lock: \(a3)")
}

scenario("walking across facing the camera for 2 s: no trigger") {
    var (g, t) = watchingCore()
    (_, t) = feed(&g, passer, count: 2, from: t)
    (_, t) = feed(&g, starer, count: 6, from: t)                // ~2 s facing while crossing
    let (a, _) = feed(&g, passer, count: 3, from: t)
    let (b, _) = feed(&g, empty, count: 30, from: t)
    check(a.isEmpty && b.isEmpty && g.mode == .watching, "got \(a) \(b)")
}

scenario("standing and staring: triggers after 8 s, not before") {
    var (g, t) = watchingCore()
    let (a1, t1) = feed(&g, starer, count: 24, from: t)         // 0 .. 7.6 s
    check(a1.isEmpty, "under 8 s: \(a1)")
    let (a2, _) = feed(&g, starer, count: 2, from: t1)
    check(a2 == started(.personLingering) && g.mode == .verifying, "got \(a2)")
}

scenario("standing, glancing away for under 1.5 s, still counts as staring") {
    var (g, t) = watchingCore()
    var acts: [GuardAction] = []
    var a: [GuardAction] = []
    (a, t) = feed(&g, starer, count: 12, from: t); acts += a     // 4 s
    (a, t) = feed(&g, passer, count: 3, from: t); acts += a      // glance away 1 s
    (a, t) = feed(&g, starer, count: 12, from: t); acts += a     // 4 s more
    check(acts == started(.personLingering), "got \(acts)")
}

scenario("staring, then leaving for 2 s, restarts the 8 s timer") {
    var (g, t) = watchingCore()
    var acts: [GuardAction] = []
    var a: [GuardAction] = []
    (a, t) = feed(&g, starer, count: 18, from: t); acts += a     // 6 s
    (a, t) = feed(&g, empty, count: 6, from: t); acts += a       // gone 2 s
    (a, t) = feed(&g, starer, count: 18, from: t); acts += a     // 6 s again
    check(acts.isEmpty && g.mode == .watching, "got \(acts)")
}

scenario("alert priorities: verified is silent, not verified is urgent, intrusion is high") {
    check(AlertKind.verified.priority == 1, "verified silent")
    check(AlertKind.notVerified.priority == 5 && AlertKind.unlockedAfterAlert.priority == 1, "urgent / quiet")
    check(AlertKind.personSat.priority == 4 && AlertKind.personLingering.priority == 4, "high")
}

scenario("app defaults: 15 s to verify, arm after 1 min idle") {
    check(GuardConfig().lockedGraceSeconds == 15 && GuardConfig().idleSeconds == 60, "defaults")
}

func withAlternates(_ n: Int) -> GuardConfig { var c = testConfig(); c.alternateCameras = n; return c }

scenario("camera covered, another camera sees clearly: switch and keep watching") {
    var (g, t) = watchingCore()
    let (a1, t1) = feed(&g, dark, count: 11, from: t, config: withAlternates(1))
    check(a1 == [.switchCamera] && g.mode == .watching, "switch: \(a1)")
    let (a2, t2) = feed(&g, empty, count: 1, from: t1, config: withAlternates(0))
    check(a2 == [.alert(.cameraSwitched)] && g.switchingSince == nil, "clear view: \(a2)")
    let (a3, _) = feed(&g, person, count: 8, from: t2, config: withAlternates(0))
    check(a3 == started(.personSat), "new camera still catches someone sitting: \(a3)")
}

scenario("camera covered, the other camera is covered too: alert, verify, lock") {
    var (g, t) = watchingCore()
    (_, t) = feed(&g, dark, count: 11, from: t, config: withAlternates(1))
    let (a, _) = feed(&g, dark, count: 11, from: t, config: withAlternates(0))
    check(a == started(.cameraCovered), "got \(a)")
}

scenario("camera covered, the other camera shows nothing within 7 s: alert") {
    var (g, t) = watchingCore()
    (_, t) = feed(&g, dark, count: 11, from: t, config: withAlternates(1))
    check(g.tick(idle: 50, now: t.addingTimeInterval(5), config: withAlternates(0)).isEmpty, "still waiting")
    let a = g.tick(idle: 50, now: t.addingTimeInterval(7.5), config: withAlternates(0))
    check(a == started(.cameraCovered), "got \(a)")
}

scenario("covered with two spare cameras: tries both before alerting") {
    var (g, t) = watchingCore()
    var a: [GuardAction] = []
    (a, t) = feed(&g, dark, count: 11, from: t, config: withAlternates(2))
    check(a == [.switchCamera], "first switch: \(a)")
    (a, t) = feed(&g, dark, count: 11, from: t, config: withAlternates(1))
    check(a == [.switchCamera], "second switch: \(a)")
    (a, t) = feed(&g, dark, count: 11, from: t, config: withAlternates(0))
    check(a == started(.cameraCovered), "then alert: \(a)")
}

scenario("no spare camera: covered alerts as before") {
    var (g, t) = watchingCore()
    let (a, _) = feed(&g, dark, count: 11, from: t, config: withAlternates(0))
    check(a == started(.cameraCovered), "got \(a)")
}

scenario("owner sitting across the room facing the Mac: never counts as left, never triggers") {
    var g = GuardCore()
    var t = t0
    _ = g.tick(idle: 130, now: t, config: testConfig())          // auto-arm
    check(g.mode == .waitingForLeave, "armed, waiting")
    var acts: [GuardAction] = []
    var a: [GuardAction] = []
    (a, t) = feed(&g, starer, count: 120, from: t); acts += a    // 40 s facing it from the sofa
    check(g.mode == .waitingForLeave && acts.isEmpty, "still waiting, no alert: \(acts)")
}

scenario("owner sitting, looking down at a phone (no face, shoulders visible): never arms, never alerts") {
    var g = GuardCore()
    _ = g.tick(idle: 130, now: t0, config: testConfig())
    let headDown = FrameSample(person: false, blocked: false, present: true)
    var acts: [GuardAction] = []
    var (a, t) = feed(&g, headDown, count: 180, from: t0); acts += a    // 60 s looking at the phone
    (a, t) = feed(&g, person, count: 15, from: t); acts += a             // looks back up
    check(acts.isEmpty && g.mode == .waitingForLeave, "got \(acts), mode \(g.mode)")
}

func feedEvery(_ g: inout GuardCore, _ s: FrameSample, count: Int, from: Date, step: Double) -> ([GuardAction], Date) {
    var out: [GuardAction] = []
    var t = from
    for _ in 0..<count { t = t.addingTimeInterval(step); out += g.sample(s, now: t, config: testConfig()) }
    return (out, t)
}

scenario("staring 6 s then leaving, with analysis slowed to 1 frame a second: no trigger") {
    var (g, t) = watchingCore()
    var acts: [GuardAction] = []
    var a: [GuardAction] = []
    (a, t) = feedEvery(&g, starer, count: 18, from: t, step: 1.0 / 3); acts += a   // 6 s
    (a, t) = feedEvery(&g, empty, count: 5, from: t, step: 1.0); acts += a          // gone, 1 fps
    check(acts.isEmpty && g.mode == .watching, "got \(acts)")
}

scenario("seated, gone 1 s at slow analysis, seated again: 2 s timer restarts") {
    var (g, t) = watchingCore()
    var acts: [GuardAction] = []
    var a: [GuardAction] = []
    (a, t) = feedEvery(&g, person, count: 4, from: t, step: 1.0 / 3); acts += a     // 1.3 s
    (a, t) = feedEvery(&g, empty, count: 1, from: t, step: 1.0); acts += a          // 1 s gap
    (a, t) = feedEvery(&g, person, count: 4, from: t, step: 1.0 / 3); acts += a     // 1.3 s
    check(acts.isEmpty, "got \(acts)")
}

scenario("face size: limits follow the owner's face on this camera, never below the minimums") {
    let none = FaceScale()
    check(none.seated == 0.10 && none.looking == 0.08 && none.present == 0.10, "unknown camera: fixed limits")
    var c = FaceCalibration()
    for _ in 0..<29 { c.add(0.16) }
    check(c.ownerWidth == nil, "needs 30 samples first")
    c.add(0.16)
    check(c.ownerWidth == 0.16, "median \(String(describing: c.ownerWidth))")
    let s = FaceScale(ownerWidth: c.ownerWidth)
    // 21 Dec log: alarms at 0.093 (staring) and 0.105-0.109 (seated) ended unverified on a camera
    // where the owner measures 0.15-0.18. Those are now too small; the owner leaning back is not.
    check(0.109 < s.seated && 0.093 < s.looking, "people further back no longer count")
    check(0.14 > s.seated && 0.14 > s.present, "owner leaning back still counts")
    let wide = FaceScale(ownerWidth: 0.11)
    check(wide.seated == 0.10 && wide.looking == 0.08, "wide-angle camera: never below the minimums")
}

scenario("face size: a few strangers barely move it; junk and planted values are bounded") {
    var c = FaceCalibration()
    for _ in 0..<60 { c.add(0.16) }
    for _ in 0..<20 { c.add(0.105) }
    check(c.ownerWidth == 0.16, "median holds: \(String(describing: c.ownerWidth))")
    var j = FaceCalibration()
    for _ in 0..<40 { j.add(0.05); j.add(0.9) }
    check(j.ownerWidth == nil, "too small or impossible widths ignored")
    let planted = FaceCalibration(widths: Array(repeating: 0.6, count: 300))
    check(FaceScale(ownerWidth: planted.ownerWidth).seated <= 0.30 * 0.75 + 1e-9, "capped")
    check(FaceCalibration(widths: Array(repeating: 0.15, count: 1000)).widths.count == 300, "bounded")
}

scenario("someone sits down and types after the owner left, before it starts watching: alert") {
    var g = GuardCore()
    let cfg = testConfig()
    var t = t0
    _ = g.tick(idle: 130, now: t, config: cfg)                     // auto-armed
    var acts: [GuardAction] = []
    for i in 1...22 {                                               // desk empty 11 s, ticks every 0.5 s
        t = t.addingTimeInterval(0.5)
        acts += g.sample(empty, now: t, config: cfg)
        acts += g.tick(idle: 130 + Double(i) * 0.5, now: t, config: cfg)
    }
    acts += g.tick(idle: 0.1, now: t.addingTimeInterval(0.5), config: cfg)
    check(acts == started(.keyboardUsed) && g.mode == .verifying, "got \(acts), mode \(g.mode)")
}

scenario("owner looks away briefly after auto-arm, then types: disarms quietly as before") {
    var g = GuardCore()
    let cfg = testConfig()
    var t = t0
    _ = g.tick(idle: 130, now: t, config: cfg)
    for i in 1...14 {                                               // 2 s seated, then out of view 5 s
        t = t.addingTimeInterval(0.5)
        _ = g.sample(i <= 4 ? person : empty, now: t, config: cfg)
        _ = g.tick(idle: 130 + Double(i) * 0.5, now: t, config: cfg)
    }
    let a = g.tick(idle: 0.1, now: t.addingTimeInterval(0.5), config: cfg)
    check(a == [.stopCamera] && g.mode == .disarmed, "got \(a)")
}

scenario("camera stalls after working: one alert, keyboard-only, restart; frames back resume") {
    var (g, t) = watchingCore()
    var out: [GuardAction] = []
    for _ in 0..<38 { out += g.tick(idle: 200, now: t, config: testConfig()); t = t.addingTimeInterval(0.5) }   // 19 s
    check(out.isEmpty, "under 20 s: \(out)")
    for _ in 0..<4 { out += g.tick(idle: 200, now: t, config: testConfig()); t = t.addingTimeInterval(0.5) }
    check(out == [.alert(.cameraUnavailable), .restartCamera] && g.keyboardOnly, "got \(out)")
    let k = g.tick(idle: 0.1, now: t, config: testConfig())
    check(k == started(.keyboardUsed), "keyboard still watched: \(k)")
    var (h, t2) = watchingCore()
    for _ in 0..<60 { _ = h.tick(idle: 200, now: t2, config: testConfig()); t2 = t2.addingTimeInterval(0.5) }
    (_, t2) = feed(&h, empty, count: 3, from: t2)
    check(!h.keyboardOnly && h.mode == .watching, "frames back: normal watching")
}

scenario("camera stall: not while locked, not across sleep") {
    var (g, t) = watchingCore()
    _ = g.screenDidLock(config: testConfig())
    var out: [GuardAction] = []
    for _ in 0..<80 { out += g.tick(idle: 200, now: t, config: testConfig()); t = t.addingTimeInterval(0.5) }
    check(out.isEmpty, "locked: lock-screen rules only: \(out)")
    var (h, t2) = watchingCore()
    out = h.tick(idle: 200, now: t2.addingTimeInterval(600), config: testConfig())   // woke after 10 min
    out += h.tick(idle: 200, now: t2.addingTimeInterval(601), config: testConfig())
    check(out.isEmpty, "woke from sleep: fresh 20 s: \(out)")
}

scenario("display turns off and a dark room goes black: not 'covered'; covering afterwards still is") {
    var (g, t) = watchingCore()
    g.lightingChanged()
    var (a, t2) = feed(&g, dark, count: 30, from: t)
    check(a.isEmpty, "dark room after display off: \(a)")
    (_, t2) = feed(&g, empty, count: 3, from: t2)          // clear picture seen with the display off
    (a, _) = feed(&g, dark, count: 11, from: t2)
    check(a == started(.cameraCovered), "covered later: \(a)")
    _ = t
}

scenario("no camera picture 30 s after arming: one alert, then keyboard-only watching") {
    var g = GuardCore()
    var acts: [GuardAction] = []
    var t = t0
    for i in 0..<60 { t = t0.addingTimeInterval(Double(i) * 0.5); acts += g.tick(idle: 130 + Double(i) * 0.5, now: t, config: testConfig()) }
    check(acts == [.startCamera], "armed, no alert before 30 s: \(acts)")
    acts = []
    for i in 60..<64 { t = t0.addingTimeInterval(Double(i) * 0.5); acts += g.tick(idle: 130 + Double(i) * 0.5, now: t, config: testConfig()) }
    check(acts == [.alert(.cameraUnavailable)] && g.mode == .watching && g.keyboardOnly, "fallback: \(acts)")
    check(g.cameraLost(now: t).isEmpty, "camera retries failing is not tampering in keyboard-only mode")
    let a = g.tick(idle: 0, now: t.addingTimeInterval(0.5), config: testConfig())
    check(a == started(.keyboardUsed), "keyboard use asks to verify: \(a)")
}

scenario("camera comes back during keyboard-only watching: normal detection resumes") {
    var g = GuardCore()
    var t = t0
    for i in 0..<64 { t = t0.addingTimeInterval(Double(i) * 0.5); _ = g.tick(idle: 130 + Double(i) * 0.5, now: t, config: testConfig()) }
    check(g.keyboardOnly, "keyboard only")
    let (a, _) = feed(&g, person, count: 8, from: t)
    check(!g.keyboardOnly && a == started(.personSat), "camera back, catches someone sitting: \(a)")
}

scenario("camera working: no 'unavailable' alert") {
    var g = GuardCore()
    _ = g.tick(idle: 130, now: t0, config: testConfig())
    var acts: [GuardAction] = []
    var t = t0
    for i in 1..<120 {
        t = t0.addingTimeInterval(Double(i) * 0.5)
        acts += g.sample(person, now: t, config: testConfig())
        acts += g.tick(idle: 130 + Double(i) * 0.5, now: t, config: testConfig())
    }
    check(acts.isEmpty && g.mode == .waitingForLeave && !g.keyboardOnly, "got \(acts)")
}

func busyConfig() -> GuardConfig { var c = testConfig(); c.cameraInUseElsewhere = true; return c }

scenario("on a call: idle does not arm; it arms once the call ends") {
    var g = GuardCore()
    var acts: [GuardAction] = []
    for i in 0..<600 { acts += g.tick(idle: 130 + Double(i) * 0.5, now: t0.addingTimeInterval(Double(i) * 0.5), config: busyConfig()) }
    check(acts.isEmpty && g.mode == .disarmed, "got \(acts)")
    let a = g.tick(idle: 431, now: t0.addingTimeInterval(300.5), config: testConfig())
    check(a == [.startCamera] && g.mode == .waitingForLeave, "after the call: \(a)")
}

scenario("armed by hand on a call: no 'unavailable' alert, no check when typing, watches after it") {
    var g = GuardCore()
    _ = g.tick(idle: 5, now: t0, config: busyConfig())
    var acts = g.arm(byIdle: false, config: busyConfig())
    check(acts == [.startCamera], "armed: \(acts)")
    acts = []
    var t = t0
    for i in 1..<240 {
        t = t0.addingTimeInterval(Double(i) * 0.5)
        acts += g.tick(idle: Double(i % 20), now: t, config: busyConfig())   // typing now and then
    }
    check(acts.isEmpty && g.mode == .waitingForLeave && !g.keyboardOnly, "during the call: \(acts)")
    let (b, t2) = feed(&g, empty, count: 48, from: t)
    check(b.isEmpty && g.mode == .watching, "watching after the call: \(b)")
    let (c, _) = feed(&g, person, count: 8, from: t2)
    check(c == started(.personSat), "still catches someone sitting: \(c)")
}

scenario("camera taken by another app while watching: keyboard-only fallback, not a way to switch it off") {
    var (g, t) = watchingCore()
    var acts: [GuardAction] = []
    for i in 0..<50 { t = t.addingTimeInterval(0.5); acts += g.tick(idle: 100 + Double(i) * 0.5, now: t, config: busyConfig()) }
    check(acts == [.alert(.cameraUnavailable), .restartCamera] && g.keyboardOnly, "got \(acts)")
    let a = g.tick(idle: 0, now: t.addingTimeInterval(0.5), config: busyConfig())
    check(a == started(.keyboardUsed), "typing asks to verify: \(a)")
}

scenario("locked during a call: typing at the lock screen still alerts") {
    var g = GuardCore()
    _ = g.tick(idle: 50, now: t0, config: busyConfig())
    check(g.screenDidLock(config: busyConfig()) == [.startCamera], "lock watch starts")
    var acts: [GuardAction] = []
    for i in 1..<30 { acts += g.tick(idle: Double(i % 2), now: t0.addingTimeInterval(Double(i) * 0.5), config: busyConfig()) }
    check(acts == [.alert(.personAtLockScreen)], "got \(acts)")
}

print("\n\(passed) checks passed, \(failures) failed")
exit(failures == 0 ? 0 : 1)
