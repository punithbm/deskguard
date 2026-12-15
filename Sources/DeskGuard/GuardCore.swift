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
}

struct GuardConfig {
    var autoArmOnIdle = true
    var idleSeconds: Double = 120
    var watchWhenLocked = true
    var lockedGraceSeconds: Double = 10
    var inputTriggers = true
    var detectBlockedCamera = true
    var cameraAuthorized = true
}

enum AlertKind: Equatable {
    case personSat, cameraCovered, keyboardUsed, cameraLost
    case personAtLockScreen, coveredWhileLocked
    /// Covered while arming: it cannot see you leave, so it cannot protect you. Alert only, no lock.
    case coveredWhileArming
    case unlockedAfterAlert

    var withPhoto: Bool {
        switch self {
        case .personSat, .keyboardUsed, .personAtLockScreen: return true
        case .cameraCovered, .cameraLost, .coveredWhileLocked, .coveredWhileArming, .unlockedAfterAlert: return false
        }
    }
}

enum GuardAction: Equatable {
    case startCamera, stopCamera, lockScreen, speakWarning
    /// Spoken right after the lock: tells whoever is there to unlock within the grace period.
    case speakLockNotice
    /// Take the photo now; it is sent with the alert that follows.
    case capturePhoto
    case alert(AlertKind)
}

struct GuardCore {
    enum Mode: Equatable { case disarmed, waitingForLeave, watching, alarm }

    private(set) var mode: Mode = .disarmed
    private(set) var armedByIdle = false
    private(set) var screenLocked = false
    private(set) var cameraOn = false
    private(set) var lastSampleBlocked = false

    private var seatedSince: Date?
    private var seatedMisses = 0
    private var noPersonSince: Date?
    private var blockedSince: Date?
    private var seenClearFrame = false
    private var lockedPersonSince: Date?
    private var lastLockedPersonAlert = Date.distantPast
    private var lastBlockedAlert = Date.distantPast
    private var alertSentThisCycle = false
    private var lastIdle: TimeInterval?
    /// An alarm that locked the screen; sent if nobody unlocks within the grace period.
    private(set) var pendingAlert: (kind: AlertKind, at: Date)?
    /// Input was seen at the lock screen; keeps the person timer running when the camera sees no one.
    private var lockedInputSeen = false
    /// One "covered while arming" alert per arming.
    private var armingCoveredAlerted = false

    static let leaveSeconds: Double = 3
    /// How long someone must be seated before it locks. Walking past takes less.
    static let seatedSeconds: Double = 2
    static let coveredSeconds: Double = 3
    static let lockedCoveredSeconds: Double = 5
    static let armingCoveredSeconds: Double = 10
    static let lockedPersonCooldown: Double = 120
    static let lockedCoveredCooldown: Double = 300

    // MARK: Arming

    mutating func arm(byIdle: Bool, config: GuardConfig) -> [GuardAction] {
        guard mode == .disarmed, config.cameraAuthorized else { return [] }
        armedByIdle = byIdle
        alertSentThisCycle = false
        armingCoveredAlerted = false
        mode = .waitingForLeave
        resetDetection()
        return updateCamera(config)
    }

    mutating func disarm(config: GuardConfig) -> [GuardAction] {
        mode = .disarmed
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
    }

    private mutating func resetDetection() {
        resetSeated()
        noPersonSince = nil
        blockedSince = nil
        seenClearFrame = false
        lastSampleBlocked = false
        lockedPersonSince = nil
        lockedInputSeen = false
    }

    /// The camera failed or was unplugged. While watching, that is tampering: lock and alert.
    mutating func cameraLost(now: Date) -> [GuardAction] {
        guard mode == .watching, !screenLocked else { return [] }
        return triggerAlarm(.cameraLost, now: now)
    }

    /// The camera was restarted (e.g. after sleep); old timers no longer apply.
    mutating func cameraRestarted() { resetDetection() }

    // MARK: Idle and input (call about twice a second)

    mutating func tick(idle: TimeInterval, now: Date, config: GuardConfig) -> [GuardAction] {
        let inputHappened = lastIdle.map { idle + 0.3 < $0 } ?? false   // idle counter went back down
        lastIdle = idle

        if let p = pendingAlert, now.timeIntervalSince(p.at) >= config.lockedGraceSeconds {
            // Nobody unlocked in time: it was not the owner.
            pendingAlert = nil
            alertSentThisCycle = true
            lastLockedPersonAlert = now   // this alert already covers the lock-screen alerts
            lastBlockedAlert = now
            return [.alert(p.kind), .speakWarning]
        }
        if screenLocked {
            // Someone typing a password or moving the mouse at the lock screen counts as a
            // person being there, even if the camera cannot see them. The owner unlocks within grace.
            if inputHappened && cameraOn && pendingAlert == nil && lockedPersonSince == nil {
                lockedPersonSince = now
                lockedInputSeen = true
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
            if config.autoArmOnIdle && idle >= config.idleSeconds { return arm(byIdle: true, config: config) }
        case .waitingForLeave:
            // Auto-armed while you were reading: any input means you are still here.
            if armedByIdle && inputHappened { return disarm(config: config) }
        case .watching:
            if config.inputTriggers && inputHappened { return triggerAlarm(.keyboardUsed, now: now) }
        case .alarm:
            break
        }
        return []
    }

    // MARK: Camera frames

    mutating func sample(_ s: FrameSample, now: Date, config: GuardConfig) -> [GuardAction] {
        guard cameraOn else { return [] }
        lastSampleBlocked = s.blocked
        if !s.blocked { seenClearFrame = true }
        // A room that was dark from the start is not "covered"; only a change from a clear picture is.
        let covered = config.detectBlockedCamera && s.blocked && seenClearFrame

        if screenLocked {
            if pendingAlert != nil { return [] }   // decided by the grace timer in tick()
            return sampleWhileLocked(s, covered: covered, now: now, config: config)
        }

        switch mode {
        case .waitingForLeave:
            if s.blocked && config.detectBlockedCamera {
                if blockedSince == nil { blockedSince = now }
                if !armingCoveredAlerted, now.timeIntervalSince(blockedSince!) >= Self.armingCoveredSeconds {
                    armingCoveredAlerted = true
                    return [.alert(.coveredWhileArming)]
                }
            } else {
                blockedSince = nil
            }
            if s.person || s.blocked {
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
            if s.seated {
                if seatedSince == nil { seatedSince = now }
                seatedMisses = 0
                if now.timeIntervalSince(seatedSince!) >= Self.seatedSeconds {
                    return triggerAlarm(.personSat, now: now)
                }
            } else {
                // One missed frame (a blink, a head turn) does not restart the timer; two do.
                seatedMisses += 1
                if seatedMisses >= 2 { seatedSince = nil }
            }
            if covered {
                if blockedSince == nil { blockedSince = now }
                if now.timeIntervalSince(blockedSince!) >= Self.coveredSeconds {
                    return triggerAlarm(.cameraCovered, now: now)
                }
            } else {
                blockedSince = nil
            }
        case .disarmed, .alarm:
            break
        }
        return []
    }

    private mutating func sampleWhileLocked(_ s: FrameSample, covered: Bool, now: Date, config: GuardConfig) -> [GuardAction] {
        var out: [GuardAction] = []
        if s.person {
            if lockedPersonSince == nil { lockedPersonSince = now }
            if now.timeIntervalSince(lockedPersonSince!) >= config.lockedGraceSeconds,
               now.timeIntervalSince(lastLockedPersonAlert) >= Self.lockedPersonCooldown {
                lastLockedPersonAlert = now
                alertSentThisCycle = true
                out.append(.alert(.personAtLockScreen))
            }
        } else if !lockedInputSeen {
            lockedPersonSince = nil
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

    /// Locks at once and takes the photo. The phone alert and spoken warning wait for the
    /// grace period, so the owner coming back and unlocking does not cause a false alert.
    private mutating func triggerAlarm(_ kind: AlertKind, now: Date) -> [GuardAction] {
        guard mode != .alarm else { return [] }
        mode = .alarm
        pendingAlert = (kind, now)
        return kind.withPhoto ? [.capturePhoto, .lockScreen, .speakLockNotice] : [.lockScreen, .speakLockNotice]
    }

    // MARK: Screen lock

    mutating func screenDidLock(config: GuardConfig) -> [GuardAction] {
        screenLocked = true
        lockedPersonSince = nil
        lockedInputSeen = false
        blockedSince = nil
        return updateCamera(config)
    }

    /// Unlocking (password, Touch ID or Apple Watch) proves the owner is back, so it disarms.
    mutating func screenDidUnlock(idle: TimeInterval, config: GuardConfig) -> [GuardAction] {
        screenLocked = false
        var out: [GuardAction] = []
        if alertSentThisCycle { out.append(.alert(.unlockedAfterAlert)) }
        alertSentThisCycle = false
        pendingAlert = nil   // unlocked within the grace period: it was the owner
        lastIdle = idle
        return out + disarm(config: config)
    }
}
