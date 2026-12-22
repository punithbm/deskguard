import Foundation

/// The DeskGuard state machine with no camera, timer or UI attached, so it can be tested
/// by feeding it frames, idle times and lock events. It returns the actions to perform.

struct FrameSample: Equatable {
    /// A face or upper body close enough to be sitting at the laptop.
    var person: Bool
    /// The frame is dark and flat: lens covered or taped.
    var blocked: Bool
    /// Someone sitting at the Mac: a close face, roughly centred, facing the screen.
    /// Stricter than `person`, so people walking past do not lock the Mac.
    var seated: Bool = false
    /// Someone nearby facing the Mac, anywhere in the frame (standing and staring counts).
    /// Looser than `seated`, so it needs much longer before it triggers.
    var looking: Bool = false
    /// Width of the largest face, as a share of the frame (0 if none). Logged to tune thresholds.
    var faceWidth: Double = 0
    /// Someone at desk distance: a close face, or a close body even at low confidence (looking down
    /// at a phone hides the face but not the shoulders). People further back in the room do not
    /// count, or anyone else in the room would keep DeskGuard from ever starting to watch.
    var present: Bool = false
}

/// Face-size limits for one camera, as a share of the frame width. A face's size depends on the
/// lens as much as on distance (0.14-0.18 seated on one camera, smaller on a wider one), so once
/// the owner's own seated face width on this camera is known the limits follow it. They never go
/// below the fixed minimums, so an unknown camera behaves as before.
struct FaceScale: Equatable {
    /// Median face width of the owner sitting at the Mac, nil until learned.
    var ownerWidth: Double?

    static let minSeated = 0.10
    static let minLooking = 0.08
    static let minPresent = 0.10
    /// Someone 1.3x further away than the owner (an arm's length back) still counts as sitting;
    /// someone at the next desk or across the room does not.
    static let seatedShare = 0.75
    static let nearShare = 0.70

    /// Learned widths live in UserDefaults, which other local processes can edit. Capped so a
    /// planted value cannot raise the limits until nobody is ever seen (seated owner: up to ~0.25).
    static let maxOwnerWidth = 0.30
    private var owner: Double { min(Self.maxOwnerWidth, ownerWidth ?? 0) }

    var seated: Double { max(Self.minSeated, owner * Self.seatedShare) }
    var looking: Double { max(Self.minLooking, owner * Self.nearShare) }
    var present: Double { max(Self.minPresent, owner * Self.nearShare) }
}

/// Learns the owner's seated face width on one camera from faces seen while DeskGuard waits for
/// them to leave. The median of many frames: a stranger in a few of them barely moves it, and the
/// limits never drop below the fixed minimums whatever it learns.
struct FaceCalibration: Equatable {
    private(set) var widths: [Double] = []
    static let maxSamples = 300
    static let minSamples = 30

    init(widths: [Double] = []) { for w in widths { add(w) } }

    /// Only faces at least as big as a seated face would be with no calibration.
    mutating func add(_ width: Double) {
        guard width >= FaceScale.minSeated, width <= 0.6 else { return }
        widths.append(width)
        if widths.count > Self.maxSamples { widths.removeFirst(widths.count - Self.maxSamples) }
    }

    var ownerWidth: Double? {
        guard widths.count >= Self.minSamples else { return nil }
        let sorted = widths.sorted()
        return sorted[sorted.count / 2]
    }
}

struct GuardConfig {
    var autoArmOnIdle = true
    var idleSeconds: Double = 60
    var watchWhenLocked = true
    var lockedGraceSeconds: Double = 15
    var inputTriggers = true
    var detectBlockedCamera = true
    var cameraAuthorized = true
    /// Other cameras (not the iPhone) not yet tried in this arming; covering one switches to the next.
    var alternateCameras = 0
    /// Another app (a video call) has the camera, so DeskGuard is keeping its own capture closed:
    /// opening a camera that is already in use freezes the other app's picture for 2-3 s.
    /// Always false while DeskGuard is capturing.
    var cameraInUseElsewhere = false
}

enum AlertKind: Equatable {
    case personSat, personLingering, cameraCovered, keyboardUsed, cameraLost
    /// The camera was covered and DeskGuard moved to another one with a clear view.
    case cameraSwitched
    /// No camera picture after arming (permission off, camera busy or broken): keyboard only.
    case cameraUnavailable
    case personAtLockScreen, coveredWhileLocked
    /// Covered while arming: it cannot see you leave, so it cannot protect you. Alert only, no lock.
    case coveredWhileArming
    case unlockedAfterAlert
    /// Follow-ups to an intrusion alert: the owner proved it was them, or nobody did and it locked.
    case verified, notVerified

    /// Fewer loud pushes means the important ones still get noticed.
    var priority: Int {
        switch self {
        case .notVerified: return 5                            // nobody proved it was you
        case .verified, .unlockedAfterAlert: return 1          // not pushed: see AppDelegate.sendAlert
        case .coveredWhileArming, .cameraSwitched, .cameraUnavailable: return 3
        default: return 4                                      // someone is there: check it
        }
    }

    var withPhoto: Bool {
        switch self {
        case .personSat, .personLingering, .keyboardUsed, .personAtLockScreen, .notVerified, .cameraSwitched: return true
        case .cameraCovered, .cameraLost, .coveredWhileLocked, .coveredWhileArming,
             .unlockedAfterAlert, .verified, .cameraUnavailable: return false
        }
    }
}

enum GuardAction: Equatable {
    case startCamera, stopCamera, lockScreen
    case alert(AlertKind)
    /// Restart capture on the next untried camera.
    case switchCamera
    /// Stop and start the current camera (frames stopped arriving).
    case restartCamera
    /// Cover the screens and ask for Touch ID / password; ends with verified() or verificationFailed().
    case startVerification, endVerification
    /// "The owner has been alerted. Verify within N seconds or this Mac will lock."
    case speakVerifyNotice
    /// "Not verified. This Mac is locked."
    case speakLocked
}

struct GuardCore {
    /// verifying: the owner has been alerted and whoever is there must prove they are the owner.
    /// alarm: verification failed, the screen is locked.
    enum Mode: Equatable { case disarmed, waitingForLeave, watching, verifying, alarm }

    private(set) var mode: Mode = .disarmed
    private(set) var armedByIdle = false
    private(set) var screenLocked = false
    private(set) var cameraOn = false
    private(set) var lastSampleBlocked = false

    private var seatedSince: Date?
    private var seatedMisses = 0
    private var lookingSince: Date?
    private var lastLookingAt: Date?
    private var lastSeatedAt: Date?
    private var lookingMisses = 0
    private var lookingHits = 0
    private var lookingFrames = 0
    private var noPersonSince: Date?
    private var blockedSince: Date?
    private var seenClearFrame = false
    private var lockedPersonSince: Date?
    /// Last lock-screen frame with a person in it, so one missed frame does not restart the timer.
    private var lastLockedPersonAt: Date?
    private var lastLockedPersonAlert = Date.distantPast
    private var lastBlockedAlert = Date.distantPast
    private var alertSentThisCycle = false
    private var lastIdle: TimeInterval?
    private var lastTickAt: Date?
    /// When the camera was asked to start, and whether any frame has arrived since.
    private var cameraStartedAt: Date?
    private var frameSinceStart = false
    /// Last analysed frame. Frames that stop after the first one are a stall, not "nobody there".
    private var lastFrameAt: Date?
    /// Analysis runs at least once a second; this long without a frame means the camera stalled.
    static let frameStallSeconds: Double = 20
    /// Watching with keyboard and trackpad only, because the camera gives no picture.
    private(set) var keyboardOnly = false
    /// No picture this long after arming means the camera is unavailable.
    static let noCameraSeconds: Double = 30
    /// When verification started; it fails after the grace period.
    private(set) var verifyStarted: Date?
    /// Set while trying another camera after the current one was covered.
    private(set) var switchingSince: Date?
    /// Input was seen at the lock screen; keeps the person timer running when the camera sees no one.
    private var lockedInputSeen = false
    /// One "covered while arming" alert per arming.
    private var armingCoveredAlerted = false

    static let leaveSeconds: Double = 15   // you have to be out of view this long; looking away is not leaving
    /// Nobody at the desk this long, then typing: someone arrived, not the owner who never left.
    static let arrivedSeconds: Double = 10
    /// Gap in seated frames that restarts the 2 s timer: one missed frame at 3 fps does not, and
    /// CameraMonitor keeps 3 fps for a few seconds after a detection so a miss stays one frame.
    /// Longer would let a face-like false positive in 1 frame of 3 trigger.
    static let seatedGap: Double = 0.8
    /// How long someone must be seated before it locks. Walking past takes less.
    static let seatedSeconds: Double = 2
    /// Standing and staring at the Mac. Walking past takes a second or two.
    static let lingerSeconds: Double = 8
    static let coveredSeconds: Double = 3
    static let lockedCoveredSeconds: Double = 5
    static let armingCoveredSeconds: Double = 10
    /// How long a newly selected camera has to show a clear picture.
    static let switchSettleSeconds: Double = 7
    static let lockedPersonCooldown: Double = 120
    /// A person missing from the lock-screen picture this long means they left.
    static let lockedPersonGap: Double = 2
    /// The tick runs every 0.5 s while the Mac is awake. A longer gap means it slept (lid closed,
    /// or a DarkWake between sleeps): every timer started before the gap is stale.
    static let sleepGapSeconds: Double = 5
    static let lockedCoveredCooldown: Double = 300

    // MARK: Arming

    mutating func arm(byIdle: Bool, config: GuardConfig) -> [GuardAction] {
        // Without camera permission it still arms: the no-picture fallback watches the keyboard.
        guard mode == .disarmed else { return [] }
        armedByIdle = byIdle
        keyboardOnly = false
        alertSentThisCycle = false
        armingCoveredAlerted = false
        mode = .waitingForLeave
        resetDetection()
        return updateCamera(config)
    }

    mutating func disarm(config: GuardConfig) -> [GuardAction] {
        mode = .disarmed
        keyboardOnly = false
        armedByIdle = false
        return updateCamera(config)
    }

    /// Call after a setting that affects the camera changes.
    mutating func settingsChanged(config: GuardConfig) -> [GuardAction] {
        updateCamera(config)
    }

    private mutating func updateCamera(_ config: GuardConfig) -> [GuardAction] {
        let lockWatch = screenLocked && config.watchWhenLocked && config.cameraAuthorized
        let want = mode != .disarmed || lockWatch
        if want && !cameraOn {
            cameraOn = true
            resetDetection()
            cameraStartedAt = lastTickAt
            frameSinceStart = false
            lastFrameAt = nil
            return [.startCamera]
        }
        if !want && cameraOn {
            cameraOn = false
            return [.stopCamera]
        }
        return []
    }

    private mutating func resetSeated() {
        seatedSince = nil
        seatedMisses = 0
        lookingSince = nil
        lastLookingAt = nil
        lastSeatedAt = nil
        lookingMisses = 0
        lookingHits = 0
        lookingFrames = 0
    }

    private mutating func resetDetection() {
        resetSeated()
        switchingSince = nil
        noPersonSince = nil
        blockedSince = nil
        seenClearFrame = false
        lastSampleBlocked = false
        lockedPersonSince = nil
        lastLockedPersonAt = nil
        lockedInputSeen = false
    }

    /// The camera failed or was unplugged. While watching, that is tampering: alert and verify.
    mutating func cameraLost(now: Date) -> [GuardAction] {
        // Already in keyboard-only mode: the camera retrying and failing is expected, not tampering.
        guard mode == .watching, !screenLocked, !keyboardOnly else { return [] }
        return triggerAlarm(.cameraLost, now: now)
    }

    /// The display turned off: a room that goes black now is not a covered lens.
    mutating func lightingChanged() {
        seenClearFrame = false
        blockedSince = nil
    }

    /// The camera was restarted (e.g. after sleep); old timers no longer apply.
    mutating func cameraRestarted() {
        resetDetection()
        if lastFrameAt != nil { lastFrameAt = lastTickAt }   // give the restarted camera a fresh 20 s
    }

    // MARK: Idle and input (call about twice a second)

    mutating func tick(idle: TimeInterval, now: Date, config: GuardConfig) -> [GuardAction] {
        // Woke from sleep (a DarkWake does not post didWakeNotification): timers that ran across the
        // sleep would fire at once, and waking resets the idle counter, which is not someone typing.
        // Verification still times out (and locks) across a sleep.
        let slept = lastTickAt.map { now.timeIntervalSince($0) > Self.sleepGapSeconds } ?? false
        if slept {
            // Presence and covered-lens timers only. A pending camera switch keeps its deadline,
            // or a covered camera plus a closed lid would never alert.
            let switching = switchingSince
            resetDetection()
            switchingSince = switching
            if lastFrameAt != nil { lastFrameAt = now }   // no frames while asleep is not a stall
        }
        let inputHappened = !slept && (lastIdle.map { idle + 0.3 < $0 } ?? false)   // idle counter went back down
        lastIdle = idle
        lastTickAt = now
        if cameraOn, cameraStartedAt == nil { cameraStartedAt = now }
        // Armed during a call: wait for the camera instead of reporting it unavailable and asking
        // the owner to verify in the middle of the call. Not while watching: there a camera taken
        // by another app must still end in the keyboard-only fallback below.
        if mode == .waitingForLeave, !screenLocked, config.cameraInUseElsewhere {
            cameraStartedAt = now
            if lastFrameAt != nil { lastFrameAt = now }
            noPersonSince = nil
        }

        // No camera picture long after arming: don't sit waiting for a picture that never comes.
        if mode == .waitingForLeave, !screenLocked, !frameSinceStart, let started = cameraStartedAt,
           now.timeIntervalSince(started) >= Self.noCameraSeconds {
            mode = .watching
            keyboardOnly = true
            alertSentThisCycle = true
            return [.alert(.cameraUnavailable)]
        }

        // Frames stopped after arriving (no error, no disconnect): without this the camera
        // could watch nothing until the owner comes back. Same fallback as no picture at all.
        if mode == .watching || mode == .waitingForLeave, cameraOn, !screenLocked, !keyboardOnly,
           frameSinceStart, switchingSince == nil, let last = lastFrameAt,
           now.timeIntervalSince(last) >= Self.frameStallSeconds {
            mode = .watching
            keyboardOnly = true
            alertSentThisCycle = true
            return [.alert(.cameraUnavailable), .restartCamera]
        }

        if mode == .verifying, let started = verifyStarted,
           now.timeIntervalSince(started) >= config.lockedGraceSeconds {
            return verificationFailed()   // nobody proved it was them in time
        }
        if mode == .watching, !screenLocked, let since = switchingSince,
           now.timeIntervalSince(since) >= Self.switchSettleSeconds {
            return nextCameraOrAlarm(now: now, config: config)   // new camera never showed a clear view
        }
        if screenLocked {
            // Someone typing a password or moving the mouse at the lock screen counts as a
            // person being there, even if the camera cannot see them. The owner unlocks within grace.
            if inputHappened && cameraOn && mode != .alarm && lockedPersonSince == nil {
                lockedPersonSince = now
                lockedInputSeen = true
            }
            // Input started the timer, but it only counts while someone is still there: recent
            // input, or a person in the picture. One stray event (closing the lid) is not a person.
            if lockedInputSeen, idle >= config.lockedGraceSeconds, !lockedPersonRecent(now) {
                lockedPersonSince = nil
                lockedInputSeen = false
            }
            if lockedInputSeen, let since = lockedPersonSince,
               now.timeIntervalSince(since) >= config.lockedGraceSeconds,
               now.timeIntervalSince(lastLockedPersonAlert) >= Self.lockedPersonCooldown {
                lastLockedPersonAlert = now
                alertSentThisCycle = true
                return [.alert(.personAtLockScreen)]
            }
            return []
        }

        switch mode {
        case .disarmed:
            // On a video call the owner is there without typing: wait until the call ends.
            if config.autoArmOnIdle && idle >= config.idleSeconds && !config.cameraInUseElsewhere { return arm(byIdle: true, config: config) }
        case .waitingForLeave:
            // The desk has been empty a while and someone types: they sat down after the owner
            // left, before the 15 s were up. Treat it like typing while watching.
            if inputHappened, config.inputTriggers, let gone = noPersonSince,
               now.timeIntervalSince(gone) >= Self.arrivedSeconds {
                mode = .watching
                return triggerAlarm(.keyboardUsed, now: now)
            }
            // Auto-armed while you were reading: any input means you are still here.
            if armedByIdle && inputHappened { return disarm(config: config) }
        case .watching:
            if config.inputTriggers && inputHappened { return triggerAlarm(.keyboardUsed, now: now) }
        case .verifying, .alarm:
            break   // typing a password while verifying is expected
        }
        return []
    }

    // MARK: Camera frames

    mutating func sample(_ s: FrameSample, now: Date, config: GuardConfig) -> [GuardAction] {
        guard cameraOn else { return [] }
        frameSinceStart = true
        lastFrameAt = now
        if keyboardOnly { keyboardOnly = false }   // the camera is back: watch normally again
        lastSampleBlocked = s.blocked
        if !s.blocked { seenClearFrame = true }
        // A room that was dark from the start is not "covered"; only a change from a clear picture is.
        let covered = config.detectBlockedCamera && s.blocked && seenClearFrame

        if screenLocked {
            if mode == .alarm { return [] }   // already alerted for this intrusion
            return sampleWhileLocked(s, covered: covered, now: now, config: config)
        }

        switch mode {
        case .waitingForLeave:
            // Dark from the moment of arming is a half-closed lid (the camera sees the keyboard) or
            // a dark room, like `covered` while watching: no warning, and it does not hold off
            // watching. Only a clear view that then goes dark is someone covering the camera.
            if covered {
                if blockedSince == nil { blockedSince = now }
                if !armingCoveredAlerted, now.timeIntervalSince(blockedSince!) >= Self.armingCoveredSeconds {
                    armingCoveredAlerted = true
                    return [.alert(.coveredWhileArming)]
                }
            } else {
                blockedSince = nil
            }
            // Anyone who could trigger the staring rule counts as still here: otherwise you, sitting
            // across the room facing the Mac, look "gone" and then set off the alarm yourself.
            if s.present || s.person || s.looking || s.seated || covered {
                noPersonSince = nil
            } else {
                if noPersonSince == nil { noPersonSince = now }
                if now.timeIntervalSince(noPersonSince!) >= Self.leaveSeconds {
                    mode = .watching
                    resetSeated()
                    blockedSince = nil
                }
            }
        case .watching:
            if switchingSince != nil {
                // Trying another camera: a clear picture means it can watch; covered too means move on.
                if !s.blocked {
                    switchingSince = nil
                    blockedSince = nil
                    return [.alert(.cameraSwitched)]
                }
                if blockedSince == nil { blockedSince = now }
                if now.timeIntervalSince(blockedSince!) >= Self.coveredSeconds {
                    return nextCameraOrAlarm(now: now, config: config)
                }
                return []
            }
            // Gaps are measured in time, not frames: analysis slows to 1 frame a second when the
            // scene empties, so "4 missed frames" could mean 4 seconds gone.
            if s.seated {
                if let last = lastSeatedAt, now.timeIntervalSince(last) > Self.seatedGap { seatedSince = nil }
                if seatedSince == nil { seatedSince = now }
                lastSeatedAt = now
                seatedMisses = 0
                if now.timeIntervalSince(seatedSince!) >= Self.seatedSeconds {
                    return triggerAlarm(.personSat, now: now)
                }
            } else {
                // One missed frame (a blink, a head turn) does not restart the timer; a longer gap does.
                seatedMisses += 1
                if let last = lastSeatedAt, now.timeIntervalSince(last) > Self.seatedGap { seatedSince = nil }
            }
            // Standing and staring: 8 s with the face toward the Mac in at least 70% of frames.
            // Short glances away are fine; a flickering one-frame detection is not.
            if s.looking || s.seated {
                if let last = lastLookingAt, now.timeIntervalSince(last) > 1.5 { lookingSince = nil }
                if lookingSince == nil { lookingSince = now; lookingHits = 0; lookingFrames = 0 }
                lastLookingAt = now
                lookingMisses = 0
                lookingHits += 1
            } else if let last = lastLookingAt, lookingSince != nil, now.timeIntervalSince(last) > 1.5 {
                lookingSince = nil   // gone for over 1.5 s
            }
            if let since = lookingSince {
                lookingFrames += 1
                if now.timeIntervalSince(since) >= Self.lingerSeconds,
                   Double(lookingHits) >= 0.7 * Double(lookingFrames) {
                    return triggerAlarm(.personLingering, now: now)
                }
            }
            if covered {
                if blockedSince == nil { blockedSince = now }
                if now.timeIntervalSince(blockedSince!) >= Self.coveredSeconds {
                    return nextCameraOrAlarm(now: now, config: config)
                }
            } else {
                blockedSince = nil
            }
        case .disarmed, .verifying, .alarm:
            break
        }
        return []
    }

    private mutating func sampleWhileLocked(_ s: FrameSample, covered: Bool, now: Date, config: GuardConfig) -> [GuardAction] {
        var out: [GuardAction] = []
        if s.person {
            // Back after a gap (left, or no frames while asleep): start the grace period again.
            if !lockedInputSeen, !lockedPersonRecent(now) { lockedPersonSince = nil }
            lastLockedPersonAt = now
            if lockedPersonSince == nil { lockedPersonSince = now }
            if now.timeIntervalSince(lockedPersonSince!) >= config.lockedGraceSeconds,
               now.timeIntervalSince(lastLockedPersonAlert) >= Self.lockedPersonCooldown {
                lastLockedPersonAlert = now
                alertSentThisCycle = true
                out.append(.alert(.personAtLockScreen))
            }
        } else if !lockedInputSeen, !lockedPersonRecent(now) {
            lockedPersonSince = nil   // gone for a while, not one missed frame
        }

        if covered {
            if blockedSince == nil { blockedSince = now }
            if now.timeIntervalSince(blockedSince!) >= Self.lockedCoveredSeconds,
               now.timeIntervalSince(lastBlockedAlert) >= Self.lockedCoveredCooldown {
                lastBlockedAlert = now
                alertSentThisCycle = true
                out.append(.alert(.coveredWhileLocked))
            }
        } else {
            blockedSince = nil
        }
        return out
    }

    private func lockedPersonRecent(_ now: Date) -> Bool {
        guard let last = lastLockedPersonAt else { return false }
        return now.timeIntervalSince(last) <= Self.lockedPersonGap
    }

    /// Alerts the owner at once (with a photo where useful), then asks whoever is at the Mac to
    /// verify with Touch ID or the password. Locks if that fails or times out.
    private mutating func triggerAlarm(_ kind: AlertKind, now: Date) -> [GuardAction] {
        guard mode == .watching else { return [] }
        mode = .verifying
        verifyStarted = now
        alertSentThisCycle = true
        lastLockedPersonAlert = now   // the lock-screen alerts would repeat this one
        lastBlockedAlert = now
        return [.alert(kind), .startVerification, .speakVerifyNotice]
    }

    /// Covered camera: switch to another one if any is left, otherwise alert and verify.
    private mutating func nextCameraOrAlarm(now: Date, config: GuardConfig) -> [GuardAction] {
        guard config.alternateCameras > 0 else {
            switchingSince = nil
            return triggerAlarm(.cameraCovered, now: now)
        }
        blockedSince = nil
        seenClearFrame = false
        resetSeated()
        switchingSince = now
        return [.switchCamera]
    }

    // MARK: Verification

    /// Touch ID, password or Apple Watch confirmed the owner: stand down.
    mutating func verified(config: GuardConfig) -> [GuardAction] {
        guard mode == .verifying else { return [] }
        verifyStarted = nil
        alertSentThisCycle = false
        return [.endVerification, .alert(.verified)] + disarm(config: config)
    }

    /// Cancelled, failed or timed out: lock.
    mutating func verificationFailed() -> [GuardAction] {
        guard mode == .verifying else { return [] }
        mode = .alarm
        verifyStarted = nil
        return [.endVerification, .lockScreen, .alert(.notVerified), .speakLocked]
    }

    // MARK: Screen lock

    mutating func screenDidLock(config: GuardConfig) -> [GuardAction] {
        var out: [GuardAction] = []
        if mode == .verifying {
            // Locked before verifying (e.g. Ctrl+Cmd+Q): safe state reached, stop asking.
            mode = .alarm
            verifyStarted = nil
            out.append(.endVerification)
        }
        screenLocked = true
        lockedPersonSince = nil
        lockedInputSeen = false
        blockedSince = nil
        return out + updateCamera(config)
    }

    /// Unlocking (password, Touch ID or Apple Watch) proves the owner is back, so it disarms.
    mutating func screenDidUnlock(idle: TimeInterval, config: GuardConfig) -> [GuardAction] {
        screenLocked = false
        var out: [GuardAction] = []
        if alertSentThisCycle { out.append(.alert(.unlockedAfterAlert)) }
        alertSentThisCycle = false
        verifyStarted = nil
        lastIdle = idle
        return out + disarm(config: config)
    }
}
