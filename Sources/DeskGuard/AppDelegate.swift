import AppKit
import AVFoundation
import Combine
import ServiceManagement
import SwiftUI

/// Wires GuardCore to the real camera, idle timer, lock notifications and menu bar.
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let settings = Settings.shared
    private let camera = CameraMonitor()
    private var core = GuardCore() {
        didSet {
            if oldValue.mode != core.mode { EventLog.write("mode: \(oldValue.mode) -> \(core.mode)\(core.armedByIdle ? " (idle)" : "")") }
            refreshIcon()
        }
    }
    private var statusItem: NSStatusItem!
    private var settingsWindow: NSWindow?
    private var timer: Timer?
    private var lastAlertStatus = "No alerts sent yet"
    private let verification = VerificationController()
    /// Cameras used or tried since arming; covering one moves to a camera not in this set.
    private var displayWasAsleep = false
    private var waitingSince: Date?
    private var lastWaitingLog = Date.distantPast
    /// The spoken warning, scheduled a few seconds after a trigger.
    private var pendingWarning: DispatchWorkItem?
    private static let warningDelay = 5
    private var triedCameraIDs: Set<String> = [] { didSet { refreshSpareCameras() } }
    /// Cached: the config is read on every frame and tick, and camera discovery is not free.
    private var spareCameraCount = 0
    private func refreshSpareCameras() { spareCameraCount = untriedCameras().count }
    private var cancellables: Set<AnyCancellable> = []
    private var lastCameraRestart = Date.distantPast
    private var choosingCamera = false
    /// The owner's face size on the camera in use, learned while waiting for them to leave.
    private var calibration = FaceCalibration()
    private var calibrationCameraID = ""
    private var lastCalibrationSample = Date.distantPast
    private var unsavedCalibration = 0
    private static let calibrationKey = "ownerFaceWidths"

    private var config: GuardConfig {
        GuardConfig(
            autoArmOnIdle: settings.autoArmOnIdle,
            idleSeconds: Double(settings.idleMinutes * 60),
            watchWhenLocked: settings.watchWhenLocked,
            lockedGraceSeconds: Double(settings.lockedGraceSeconds),
            inputTriggers: settings.inputTriggers,
            detectBlockedCamera: settings.detectBlockedCamera,
            cameraAuthorized: CameraMonitor.authorized,
            alternateCameras: spareCameraCount,
            cameraInUseElsewhere: cameraDeferred || callHoldsArming)
    }

    // MARK: Sharing the camera with other apps

    /// DeskGuard has asked for the camera (main thread).
    private var capturing = false
    /// DeskGuard wants the camera but another app is using it; it opens once that app is done.
    private var cameraDeferred = false
    /// Idle long enough to arm, but another app is using a camera: a call, not an empty desk.
    private var callHoldsArming = false {
        didSet {
            guard oldValue != callHoldsArming else { return }
            EventLog.write(callHoldsArming ? "not arming: another app is using a camera" : "arming no longer held by a camera in use")
            refreshIcon()
        }
    }
    private var lastCameraUseCheck = Date.distantPast

    /// Every capture goes through here: opening a camera another app is using freezes that app's
    /// picture for 2-3 s, so wait for it instead. Sharing is harmless the other way round, so a
    /// call that starts while DeskGuard is capturing needs nothing.
    private func startCapture() {
        if !capturing, let cam = Cameras.resolve(preferredID: camera.preferredDeviceID),
           CameraUse.isRunningSomewhere(cam.uniqueID) {
            if !cameraDeferred { EventLog.write("\(cam.localizedName) is in use by another app; waiting for it") }
            cameraDeferred = true
            return
        }
        if cameraDeferred { EventLog.write("camera is free; starting it") }
        cameraDeferred = false
        capturing = true
        camera.start()
    }

    private func stopCapture() {
        cameraDeferred = false
        capturing = false
        camera.stop()
    }

    /// Asks who uses the cameras only when the answer matters, at most every 2 s.
    private func checkCameraUse(idle: TimeInterval) {
        let aboutToArm = core.mode == .disarmed && !capturing && !choosingCamera
            && settings.autoArmOnIdle && idle >= Double(settings.idleMinutes * 60)
        if !aboutToArm { callHoldsArming = false }
        guard aboutToArm || cameraDeferred else {
            lastCameraUseCheck = .distantPast   // the first check before arming is never skipped
            return
        }
        guard Date().timeIntervalSince(lastCameraUseCheck) >= 2 else { return }
        lastCameraUseCheck = Date()
        if cameraDeferred { startCapture() }
        if aboutToArm { callHoldsArming = Cameras.anyInUse() }
    }

    // MARK: Lifecycle

    func applicationDidFinishLaunching(_ notification: Notification) {
        EventLog.write("started; camera access \(CameraMonitor.authorized ? "granted" : "NOT granted"), auto-arm \(settings.autoArmOnIdle ? "after \(settings.idleMinutes) min idle" : "off")")
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        refreshIcon()

        camera.onSample = { [weak self] s in
            guard let self else { return }
            // The display turning off can plunge a dark room into black, which looks like a covered
            // lens. Treat that moment as a fresh start: only a clear picture seen with the display
            // off, then going black, counts as covered.
            let asleep = System.displayAsleep()
            if asleep && !self.displayWasAsleep { self.core.lightingChanged() }
            self.displayWasAsleep = asleep
            self.learnFaceSize(s)
            let actions = self.core.sample(s, now: Date(), config: self.config)
            if self.core.mode == .waitingForLeave {
                if self.waitingSince == nil { self.waitingSince = Date() }
                if Date().timeIntervalSince(self.waitingSince!) > 120,
                   Date().timeIntervalSince(self.lastWaitingLog) > 60, s.present || s.person || s.looking {
                    self.lastWaitingLog = Date()
                    EventLog.write(String(format: "still waiting for you to leave: face width %.3f, person %@, looking %@, close body %@",
                                          s.faceWidth, "\(s.person)", "\(s.looking)", "\(s.present)"))
                }
            } else {
                self.waitingSince = nil
            }
            if actions.contains(.startVerification) {
                let scale = FaceScale(ownerWidth: self.calibration.ownerWidth)
                EventLog.write(String(format: "trigger frame: face width %.3f, seated %@, looking %@, person %@ (limits: seated %.3f, looking %.3f)",
                                      s.faceWidth, "\(s.seated)", "\(s.looking)", "\(s.person)", scale.seated, scale.looking))
            }
            self.perform(actions)
        }
        camera.onError = { [weak self] msg in self?.cameraFailed(msg) }
        verification.log = { EventLog.write($0) }
        verification.onResult = { [weak self] ok in
            guard let self else { return }
            EventLog.write(ok ? "verification passed" : "verification cancelled or failed")
            self.perform(ok ? self.core.verified(config: self.config) : self.core.verificationFailed())
        }

        let dnc = DistributedNotificationCenter.default()
        dnc.addObserver(self, selector: #selector(screenDidLock), name: .init("com.apple.screenIsLocked"), object: nil)
        dnc.addObserver(self, selector: #selector(screenDidUnlock), name: .init("com.apple.screenIsUnlocked"), object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(systemDidWake), name: NSWorkspace.didWakeNotification, object: nil)

        for name in [AVCaptureDevice.wasConnectedNotification, AVCaptureDevice.wasDisconnectedNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.refreshSpareCameras()
                // A camera was plugged in or removed: re-pick the best one while you are still here.
                DispatchQueue.main.asyncAfter(deadline: .now() + 5) { self?.probeIfCamerasChanged(requireActive: true) }
            }
        }
        refreshSpareCameras()
        // Cameras may have changed while DeskGuard was not running.
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in self?.probeIfCamerasChanged(requireActive: true) }
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self else { return }
            let idle = System.idleSeconds()
            self.checkCameraUse(idle: idle)
            // About to auto-arm with a changed set of cameras: pick the best one first.
            if self.core.mode == .disarmed, self.settings.autoArmOnIdle,
               idle >= self.config.idleSeconds, self.probeIfCamerasChanged(requireActive: false) { return }
            if self.choosingCamera && self.core.mode == .disarmed { return }
            self.perform(self.core.tick(idle: idle, now: Date(), config: self.config))
        }
        timer?.tolerance = 0.1   // lets macOS batch wake-ups

        // Settings window toggles must reach the core too, not only the menu items.
        settings.$watchWhenLocked.dropFirst().receive(on: RunLoop.main).sink { [weak self] _ in
            guard let self else { return }
            self.perform(self.core.settingsChanged(config: self.config))
        }.store(in: &cancellables)

        if settings.ntfyTopic.isEmpty && settings.slackWebhook.isEmpty { openSettings() }
    }

    private func perform(_ actions: [GuardAction]) {
        for a in actions {
            EventLog.write("action: \(a)")
            switch a {
            case .startCamera:
                camera.preferredDeviceID = effectiveCameraID()
                triedCameraIDs = []
                if let id = Cameras.resolve(preferredID: camera.preferredDeviceID)?.uniqueID { triedCameraIDs.insert(id) }
                startCapture()
                SleepGuard.hold()      // stay awake (network up) while watching
            case .stopCamera:
                stopCapture()
                SleepGuard.release()
                saveCalibration()
            case .lockScreen:
                System.lockScreen()
                verifyLocked()
            case .switchCamera:
                if let next = untriedCameras().first {
                    EventLog.write("camera covered; switching to \(next.localizedName)")
                    triedCameraIDs.insert(next.uniqueID)
                    stopCapture()
                    camera.preferredDeviceID = next.uniqueID
                    startCapture()
                }
            case .restartCamera:
                EventLog.write("camera stopped sending frames; restarting it")
                stopCapture()
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                    guard let self, self.core.cameraOn else { return }
                    self.startCapture()
                }
            case .startVerification:
                let photo = settings.sendPhotos && actions.contains { if case .alert(let k) = $0 { return k.withPhoto } else { return false } }
                verification.start(seconds: settings.lockedGraceSeconds, withPhoto: photo)
            case .endVerification:
                // Failed or timed out: the cover stays up until the lock is confirmed, so a lock
                // call that does not take never leaves the Mac open (see verifyLocked).
                if !actions.contains(.lockScreen) { verification.dismiss() }
                pendingWarning?.cancel()   // verified within 5 s: never spoken
                pendingWarning = nil
                System.stopSpeaking()      // verified (or locked): stop the warning mid-sentence
            case .speakVerifyNotice:
                // Wait 5 s: the owner usually verifies within that, so coming back to your own desk
                // stays quiet. Anyone else hears it with the time actually left.
                guard settings.speakWarning else { break }
                let left = max(1, settings.lockedGraceSeconds - Self.warningDelay)
                let work = DispatchWorkItem {
                    System.speak("The owner has been alerted. Verify with Touch ID within \(left) seconds, or this Mac will lock.")
                }
                pendingWarning = work
                DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(Self.warningDelay), execute: work)
            case .speakLocked:
                if settings.speakWarning { System.speak("Not verified. This Mac is locked.") }
            case .alert(let kind): sendAlert(kind)
            }
        }
        refreshIcon()
    }

    // MARK: Alerts

    private func sendAlert(_ kind: AlertKind) {
        // "It was you" is not pushed: the ntfy iPhone app shows even the lowest priority, and a
        // second notification every time you come back teaches you to ignore them. A failed check
        // still sends an urgent "not verified".
        // Unlocking after an alert proves the same thing (someone knows the password), so it is
        // treated the same way: almost always it is the owner coming back.
        if kind == .verified || kind == .unlockedAfterAlert {
            let time = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .short)
            EventLog.write("\(kind == .verified ? "verified by Touch ID or password" : "unlocked after an alert") (no push sent)")
            lastAlertStatus = kind == .verified ? "Verified it was you at \(time)" : "Unlocked at \(time)"
            return
        }
        let host = System.hostName
        let (title, message): (String, String)
        switch kind {
        case .personSat: (title, message) = ("Someone sat down at your Mac", "\(host): asking them to verify. It locks if they can't.")
        case .personLingering:
            (title, message) = ("Someone has been standing at your Mac", "\(host): asking them to verify. It locks if they can't.")
        case .cameraCovered: (title, message) = ("Camera was covered", "\(host): asking for verification. It locks if it fails.")
        case .keyboardUsed: (title, message) = ("Keyboard or trackpad used at your Mac", "\(host): asking them to verify. It locks if they can't.")
        case .verified: (title, message) = ("Verified: it was you", "\(host): Touch ID or password confirmed. All clear.")
        case .cameraUnavailable:
            (title, message) = ("Camera unavailable",
                                "\(host) is armed but gets no camera picture (permission off, or the camera is busy). Watching the keyboard and trackpad only.")
        case .cameraSwitched:
            (title, message) = ("Camera was covered", "\(host) switched to \(camera.deviceName.isEmpty ? "another camera" : camera.deviceName) and is still watching.")
        case .notVerified: (title, message) = ("Not verified: Mac locked", "\(host) was locked because nobody verified as the owner.")
        case .coveredWhileArming:
            (title, message) = ("DeskGuard cannot see",
                                "The camera on \(host) has been covered since it armed, so it cannot watch. Uncover it or check the camera.")
        case .cameraLost:
            (title, message) = ("Camera unplugged or failed", "The camera on \(host) stopped while watching. Asking for verification.")
        case .personAtLockScreen:
            (title, message) = ("Someone is at your locked Mac",
                                "A person has been at the lock screen of \(host) for \(settings.lockedGraceSeconds)s.")
        case .coveredWhileLocked:
            (title, message) = ("Camera covered on your locked Mac", "The camera on \(host) went dark while it was locked.")
        case .unlockedAfterAlert:
            (title, message) = ("Mac unlocked after an alert",
                                "\(host) was unlocked after a DeskGuard alert. If this was not you, act now.")
        }
        let send: (Data?) -> Void = { [weak self] jpeg in
            let jpeg = self?.settings.sendPhotos == true ? jpeg : nil   // consent checked at send time
            Notifier.send(title: title, message: message, image: jpeg, priority: kind.priority) { status in
                self?.lastAlertStatus = status
                EventLog.write("alert \(kind) photo=\(jpeg != nil): \(status)")
            }
        }
        if kind.withPhoto && settings.sendPhotos {
            camera.snapshot(send)
        } else {
            send(nil)
        }
    }

    private func cameraFailed(_ message: String) {
        EventLog.write("camera problem: \(message)")
        lastAlertStatus = message
        // Try to get the camera back, at most once every 10 s.
        if core.cameraOn, Date().timeIntervalSince(lastCameraRestart) > 10 {
            lastCameraRestart = Date()
            stopCapture()
            core.cameraRestarted()
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                guard let self, self.core.cameraOn else { return }
                self.startCapture()
            }
        }
        if core.mode == .watching {
            perform(core.cameraLost(now: Date()))   // tampering while watching: lock and alert
            return
        }
        guard core.screenLocked else { return }
        Notifier.send(title: "DeskGuard lost the camera", message: "\(message) on \(System.hostName).",
                      image: nil) { [weak self] status in self?.lastAlertStatus = status }
    }

    // MARK: Events

    @objc private func armNow() {
        guard !choosingCamera else { return }
        CameraMonitor.requestAccess { [weak self] ok in
            guard let self else { return }
            guard ok else { self.showCameraDenied(); return }
            // You just clicked, so you are at the desk: the right moment to pick the best camera.
            if self.needsCameraProbe(), !Cameras.anyInUse() {
                self.chooseBestCamera { _ in self.perform(self.core.arm(byIdle: false, config: self.config)) }
            } else {
                self.perform(self.core.arm(byIdle: false, config: self.config))
            }
        }
    }

    // MARK: Camera choice

    /// Camera sets already probed automatically this session, so a probe that sees nobody is not
    /// repeated every tick.
    private var autoProbedKeys: Set<String> = []

    /// Starts a best-camera probe if the connected cameras changed since the last choice.
    /// `requireActive`: only if you used the Mac in the last minute (so you are in view).
    /// Returns true while a probe is running.
    @discardableResult
    private func probeIfCamerasChanged(requireActive: Bool) -> Bool {
        if choosingCamera { return true }
        guard core.mode == .disarmed, CameraMonitor.authorized, needsCameraProbe() else { return false }
        if requireActive && System.idleSeconds() > 60 { return false }
        guard !Cameras.anyInUse() else { return false }   // on a call: probe later, before arming
        let key = Cameras.candidateSetKey()
        guard !autoProbedKeys.contains(key) else { return false }
        autoProbedKeys.insert(key)
        EventLog.write("cameras changed; finding the best one")
        chooseBestCamera { _ in }
        return true
    }

    /// Connected cameras (never the iPhone) not yet used since arming.
    private func untriedCameras() -> [AVCaptureDevice] {
        Cameras.candidates().filter { !triedCameraIDs.contains($0.uniqueID) }
    }

    /// Picked camera, else the probe's choice, else nil (built-in, then external).
    private func effectiveCameraID() -> String? {
        if !settings.cameraID.isEmpty { return settings.cameraID }
        return settings.autoCameraID.isEmpty ? nil : settings.autoCameraID
    }

    private func needsCameraProbe() -> Bool {
        guard settings.cameraID.isEmpty else { return false }
        let key = Cameras.candidateSetKey()
        if Cameras.candidates().count <= 1 { return false }
        return settings.autoCameraID.isEmpty || settings.autoCameraSetKey != key
    }

    /// Tests each camera for a few seconds and keeps the one with the best view of your face.
    private func chooseBestCamera(_ done: @escaping (String) -> Void) {
        choosingCamera = true
        refreshIcon()
        let key = Cameras.candidateSetKey()
        Cameras.probe(Cameras.candidates()) { [weak self] results in
            guard let self else { return }
            self.choosingCamera = false
            let summary: String
            if let best = results.first, best.personFrames > 0 {
                self.settings.autoCameraID = best.id
                self.settings.autoCameraSetKey = key
                summary = "Best: \(best.name). " + results.map {
                    "\($0.name) \($0.frames > 0 ? Int(100 * Double($0.personFrames) / Double($0.frames)) : 0)% seen"
                }.joined(separator: ", ")
            } else {
                summary = "No camera could see you; using \(Cameras.resolve(preferredID: nil)?.localizedName ?? "default")."
            }
            self.lastAlertStatus = summary
            EventLog.write("camera probe: \(summary)")
            self.refreshIcon()
            done(summary)
        }
    }

    /// Not available while verifying: the menu bar is hidden then, and only Touch ID/password may end it.
    @objc private func disarm() {
        guard core.mode != .verifying else { return }
        perform(core.disarm(config: config))
    }

    /// Like unlock, the lock notification can be posted by any local process. Trusting it during
    /// verification would remove the cover without locking, so confirm with the window server.
    @objc private func screenDidLock() {
        confirmLock(attempt: 0)
    }

    private func confirmLock(attempt: Int) {
        guard !core.screenLocked else { return }
        if !System.isScreenLocked() {
            if attempt < 4 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.confirmLock(attempt: attempt + 1) }
            } else {
                EventLog.write("ignored a lock notification: the screen is not locked")
            }
            return
        }
        EventLog.write("screen locked")
        perform(core.screenDidLock(config: config))
    }

    /// The unlock notification can be posted by any local process, so it is only trusted
    /// once the window server agrees the session is unlocked.
    @objc private func screenDidUnlock() {
        confirmUnlock(attempt: 0)
    }

    private func confirmUnlock(attempt: Int) {
        guard core.screenLocked else { return }
        if System.isScreenLocked() {
            if attempt < 4 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.confirmUnlock(attempt: attempt + 1) }
            } else {
                EventLog.write("ignored an unlock notification: the screen is still locked")
            }
            return
        }
        EventLog.write("screen unlocked")
        // "Not verified. This Mac is locked." may still be playing: you just unlocked it.
        pendingWarning?.cancel()
        pendingWarning = nil
        System.stopSpeaking()
        perform(core.screenDidUnlock(idle: System.idleSeconds(), config: config))
    }

    /// Keeps the verification cover up until the window server confirms the lock. Tries the
    /// fallback after 2 s. If neither works within 6 s the owner gets an urgent push and the
    /// cover goes, so the owner is not trapped behind it either.
    private func verifyLocked(elapsed: Double = 0) {
        if System.isScreenLocked() {
            verification.dismiss()
            return
        }
        if elapsed >= 6 {
            EventLog.write("screen did not lock after the fallback either")
            Notifier.send(title: "Your Mac did not lock",
                          message: "\(System.hostName): verification failed but locking did not work. Check it now.",
                          image: nil, priority: 5) { status in EventLog.write("lock failure alert: \(status)") }
            verification.dismiss()
            return
        }
        if elapsed == 2 {
            EventLog.write("screen did not lock; trying fallback")
            System.lockFallback()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.verifyLocked(elapsed: elapsed + 0.5)
        }
    }

    /// Quitting while armed is reported, and a pending alert is sent first.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard [.watching, .verifying, .alarm].contains(core.mode) else { return .terminateNow }
        EventLog.write("quit while \(core.mode)")
        // Quitting must never remove the cover and leave the Mac unlocked: lock first.
        if core.mode == .verifying { perform(core.verificationFailed()) }
        let title = core.mode == .watching ? "DeskGuard was quit while armed" : "DeskGuard was quit during an alarm"
        Notifier.send(title: title, message: "\(System.hostName) is no longer protected.",
                      image: nil, priority: 5) { status in
            EventLog.write("quit alert: \(status)")
            sender.reply(toApplicationShouldTerminate: true)
        }
        // Do not hang forever if the network is down.
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { sender.reply(toApplicationShouldTerminate: true) }
        return .terminateLater
    }

    // MARK: Face size per camera

    /// While DeskGuard waits for the owner to leave, the face in front of the camera is theirs.
    /// One sample every 2 s, so the learned size spans many sittings, not one.
    private func learnFaceSize(_ s: FrameSample) {
        let id = camera.deviceID
        guard !id.isEmpty else { return }
        if id != calibrationCameraID { loadCalibration(for: id) }
        guard core.mode == .waitingForLeave, !core.screenLocked, s.faceWidth > 0,
              Date().timeIntervalSince(lastCalibrationSample) >= 2 else { return }
        lastCalibrationSample = Date()
        let before = calibration.ownerWidth
        calibration.add(s.faceWidth)
        unsavedCalibration += 1
        if unsavedCalibration >= 15 { saveCalibration() }
        if calibration.ownerWidth != before { applyFaceScale(changedFrom: before) }
    }

    private func loadCalibration(for id: String) {
        saveCalibration()
        calibrationCameraID = id
        let all = UserDefaults.standard.dictionary(forKey: Self.calibrationKey) as? [String: [Double]] ?? [:]
        calibration = FaceCalibration(widths: all[id] ?? [])
        applyFaceScale(changedFrom: nil)
    }

    private func saveCalibration() {
        guard !calibrationCameraID.isEmpty, unsavedCalibration > 0 else { return }
        var all = UserDefaults.standard.dictionary(forKey: Self.calibrationKey) as? [String: [Double]] ?? [:]
        all[calibrationCameraID] = calibration.widths
        UserDefaults.standard.set(all, forKey: Self.calibrationKey)
        unsavedCalibration = 0
    }

    private func applyFaceScale(changedFrom old: Double?) {
        let scale = FaceScale(ownerWidth: calibration.ownerWidth)
        camera.setFaceScale(scale)
        // Log when it is first learned or moves noticeably, not on every sample.
        if let w = calibration.ownerWidth, old == nil || abs(w - old!) >= 0.01 {
            EventLog.write(String(format: "face size on %@: owner %.3f, limits seated %.3f, looking %.3f, at desk %.3f",
                                  camera.deviceName, w, scale.seated, scale.looking, scale.present))
        }
    }

    @objc private func systemDidWake() {
        guard core.cameraOn else { return }
        stopCapture()
        core.cameraRestarted()
        // Let DeskGuard's own capture end first, or it looks like another app using the camera.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self, self.core.cameraOn else { return }
            self.startCapture()
        }
    }

    // MARK: Menu bar

    private var statusText: String {
        let auth = AVCaptureDevice.authorizationStatus(for: .video)
        if auth == .denied || auth == .restricted { return "Camera access denied" }
        if choosingCamera { return "Choosing the best camera…" }
        if cameraDeferred { return "Waiting: another app is using the camera" }
        if callHoldsArming { return "Not arming: another app is using a camera" }
        switch core.mode {
        case .disarmed: return core.cameraOn ? "Watching the lock screen" : "Disarmed"
        case .waitingForLeave:
            return core.lastSampleBlocked ? "Armed: camera looks covered" : "Armed: waiting for you to leave"
        case .watching: return "Watching"
        case .verifying: return "Alert sent: waiting for Touch ID or password"
        case .alarm: return "Not verified, screen locked"
        }
    }

    private func refreshIcon() {
        guard let button = statusItem?.button else { return }
        let symbol: String
        switch core.mode {
        case .disarmed: symbol = core.cameraOn ? "eye" : "eye.slash"
        case .waitingForLeave: symbol = "hourglass"
        case .watching: symbol = "eye.fill"
        case .verifying, .alarm: symbol = "exclamationmark.triangle.fill"
        }
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: "DeskGuard")
        image?.isTemplate = true
        button.image = image
        button.toolTip = "DeskGuard: \(statusText)"
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        menu.addItem(label(statusText))
        menu.addItem(label(lastAlertStatus))
        let cam = Cameras.resolve(preferredID: effectiveCameraID())?.localizedName ?? "none"
        menu.addItem(label("Camera: \(cam)" + (settings.cameraID.isEmpty ? " (automatic)" : "")))
        menu.addItem(.separator())

        if core.mode == .disarmed {
            menu.addItem(item("Arm now", #selector(armNow), key: "a"))
        } else {
            menu.addItem(item("Disarm", #selector(disarm), key: "d"))
        }
        let auto = item("Arm after \(settings.idleMinutes) min idle", #selector(toggleAutoArm))
        auto.state = settings.autoArmOnIdle ? .on : .off
        menu.addItem(auto)
        let lockWatch = item("Watch the lock screen", #selector(toggleWatchLocked))
        lockWatch.state = settings.watchWhenLocked ? .on : .off
        menu.addItem(lockWatch)
        let photos = item("Attach photo to alerts", #selector(togglePhotos))
        photos.state = settings.sendPhotos ? .on : .off
        photos.toolTip = "Off by default: alerts are not end-to-end encrypted; ntfy.sh keeps photos about 12 hours."
        menu.addItem(photos)

        menu.addItem(.separator())
        menu.addItem(item("Send test alert", #selector(testAlert)))
        menu.addItem(item("Settings…", #selector(openSettings), key: ","))
        let login = item("Open at login", #selector(toggleLogin))
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)
        menu.addItem(.separator())
        menu.addItem(item("Quit DeskGuard", #selector(quit), key: "q"))
    }

    private func label(_ title: String) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        i.isEnabled = false
        return i
    }

    private func item(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
        let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
        i.target = self
        return i
    }

    @objc private func toggleAutoArm() { settings.autoArmOnIdle.toggle() }
    @objc private func togglePhotos() {
        settings.sendPhotos.toggle()
        EventLog.write("photos in alerts \(settings.sendPhotos ? "on" : "off")")
    }

    @objc private func toggleWatchLocked() {
        settings.watchWhenLocked.toggle()   // the Combine sink applies it
    }

    /// Sends a test alert with a live camera photo, so it looks like a real one.
    @objc private func testAlert() {
        lastAlertStatus = "Sending test alert…"
        let title = "DeskGuard test"
        let message = "This is how an alert from \(System.hostName) looks. The photo is from the camera."
        CameraMonitor.requestAccess { [weak self] ok in
            guard let self else { return }
            guard ok, self.settings.sendPhotos else {
                let note = ok ? " (photos are off: Settings > Privacy)" : " (no camera access)"
                Notifier.send(title: title, message: message + note, image: nil) { [weak self] s in
                    self?.lastAlertStatus = s
                }
                return
            }
            let wasOn = self.core.cameraOn
            if !wasOn {
                self.camera.preferredDeviceID = self.effectiveCameraID()
                self.startCapture()
                if self.cameraDeferred {
                    self.stopCapture()
                    Notifier.send(title: title, message: message + " (no photo: another app is using the camera)", image: nil) { [weak self] s in
                        self?.lastAlertStatus = s
                    }
                    return
                }
            }
            // Give auto-exposure time to settle when the camera was off.
            DispatchQueue.main.asyncAfter(deadline: .now() + (wasOn ? 0 : 2.5)) {
                self.camera.snapshot { jpeg in
                    if !wasOn && !self.core.cameraOn { self.stopCapture() }
                    let jpeg = self.settings.sendPhotos ? jpeg : nil   // turned off while warming up
                    Notifier.send(title: title, message: message, image: jpeg) { [weak self] s in
                        self?.lastAlertStatus = s
                    }
                }
            }
        }
    }

    @objc private func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            lastAlertStatus = "Open at login failed: \(error.localizedDescription)"
        }
    }

    @objc private func openSettings() {
        if settingsWindow == nil {
            let view = SettingsView(
                onTest: { [weak self] in self?.testAlert() },
                onFindCamera: { [weak self] done in
                    guard let self else { return }
                    CameraMonitor.requestAccess { ok in
                        guard ok else { done("No camera access"); return }
                        guard self.capturing || !Cameras.anyInUse() else {
                            done("Another app is using a camera. Try again when it is done.")
                            return
                        }
                        self.chooseBestCamera(done)
                    }
                })
            let window = NSWindow(contentViewController: NSHostingController(rootView: view))
            window.title = "DeskGuard Settings"
            window.styleMask = [.titled, .closable]
            window.isReleasedWhenClosed = false
            settingsWindow = window
        }
        settingsWindow?.center()
        NSApp.activate()
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    @objc private func quit() { NSApp.terminate(nil) }

    private func showCameraDenied() {
        let alert = NSAlert()
        alert.messageText = "DeskGuard needs camera access"
        alert.informativeText = "Allow it in System Settings > Privacy & Security > Camera, then arm again."
        alert.addButton(withTitle: "Open Settings")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate()
        if alert.runModal() == .alertFirstButtonReturn,
           let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera") {
            NSWorkspace.shared.open(url)
        }
    }
}
