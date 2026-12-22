#if DESKGUARD_SELFTEST
// Development-only diagnostics. Compiled out of normal builds: it writes camera frames to a
// caller-chosen path, which would let any local program borrow DeskGuard's camera permission.
import AppKit
import AVFoundation

/// `DeskGuard --selftest --out <file> [--topic <ntfy topic>] [--seconds N]`
/// Runs the real camera and detection for N seconds, saves a snapshot, sends one ntfy alert
/// with the photo, and checks the lock and idle APIs without locking the screen.
final class SelfTest {
    private let camera = CameraMonitor()
    private var lines: [String] = []
    private var samples: [FrameSample] = []
    /// Frames with their arrival time, analysed with the app's learned face-size limits (--replay).
    private var timed: [(Date, FrameSample)] = []
    private var scale = FaceScale()
    private var scaleLoaded = false
    private let outPath: String
    private let topic: String?
    private let seconds: Double

    init(args: [String]) {
        func value(_ flag: String) -> String? {
            guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
            return args[i + 1]
        }
        outPath = value("--out") ?? NSTemporaryDirectory() + "deskguard-selftest.txt"
        topic = value("--topic")
        seconds = Double(value("--seconds") ?? "8") ?? 8
    }

    private func log(_ s: String) {
        lines.append(s)
        try? lines.joined(separator: "\n").write(toFile: outPath, atomically: true, encoding: .utf8)
    }

    private let verification = VerificationController()

    func run() {
        if CommandLine.arguments.contains("--verifytest") {
            // Shows the real cover and Touch ID prompt for 10 s. Never locks or sends anything.
            log("verify test: cover + prompt for 10 s")
            verification.log = { self.log($0) }
            verification.onResult = { ok in
                self.log("verify result: \(ok ? "VERIFIED" : "cancelled/failed (would lock)")")
                self.verification.dismiss()
                self.finish()
            }
            verification.start(seconds: 10, withPhoto: false)
            DispatchQueue.main.asyncAfter(deadline: .now() + 10.5) {
                guard self.verification.isActive else { return }
                self.log("verify result: timed out (would lock)")
                self.verification.dismiss()
                self.finish()
            }
            return
        }
        log("idle seconds readable: \(String(format: "%.1f", System.idleSeconds()))")
        let h = dlopen("/System/Library/PrivateFrameworks/login.framework/Versions/Current/login", RTLD_NOW)
        log("lock function found: \(h.flatMap { dlsym($0, "SACLockScreenImmediate") } != nil)")

        CameraMonitor.requestAccess { ok in
            self.log("camera authorized: \(ok)")
            guard ok else { self.finish(); return }
            if CommandLine.arguments.contains("--probe") {
                self.log("cameras: " + Cameras.all().map { "\($0.localizedName)\(Cameras.isPhone($0) ? " (phone, skipped)" : "")" }.joined(separator: ", "))
                Cameras.probe(Cameras.candidates()) { results in
                    for r in results {
                        self.log(String(format: "probe %@: face score %.4f, person in %d/%d frames", r.name, r.score, r.personFrames, r.frames))
                    }
                    self.log("best: \(results.first?.name ?? "none")")
                    self.finish()
                }
                return
            }
            if CommandLine.arguments.contains("--sharetest") { self.shareTest(); return }
            // Use the same camera as the app (its saved automatic or manual choice).
            let d = UserDefaults.standard
            let manual = d.string(forKey: "cameraID") ?? ""
            self.camera.preferredDeviceID = manual.isEmpty ? d.string(forKey: "autoCameraID") : manual
            self.camera.onSample = { s in
                // Same limits as the app: the learned face size for this camera. Frames before
                // they are applied are dropped, so every counted frame used them.
                if !self.scaleLoaded, !self.camera.deviceID.isEmpty {
                    self.scaleLoaded = true
                    let all = UserDefaults.standard.dictionary(forKey: "ownerFaceWidths") as? [String: [Double]] ?? [:]
                    self.scale = FaceScale(ownerWidth: FaceCalibration(widths: all[self.camera.deviceID] ?? []).ownerWidth)
                    self.camera.setFaceScale(self.scale)
                    return
                }
                guard self.scaleLoaded else { return }
                self.samples.append(s)
                self.timed.append((Date(), s))
            }
            self.camera.onError = { self.log("camera error: \($0)") }
            self.camera.start()
            DispatchQueue.main.asyncAfter(deadline: .now() + self.seconds) { self.analyse() }
        }
    }

    // MARK: Sharing the camera with other apps

    private let callSession = AVCaptureSession()
    private let callFrames = FrameCounter()

    /// `--sharetest` logs once a second who uses the camera. Run two copies with separate --out:
    /// one adding `--ascall` (30 fps like a video call), one adding `--guard` (DeskGuard's own
    /// capture), and compare the call's fps with and without the guard. Saves no frames.
    private func shareTest() {
        let d = UserDefaults.standard
        let manual = d.string(forKey: "cameraID") ?? ""
        camera.preferredDeviceID = manual.isEmpty ? d.string(forKey: "autoCameraID") : manual
        // `--camera <part of the name>` tests another camera than the saved one.
        if let i = CommandLine.arguments.firstIndex(of: "--camera"), i + 1 < CommandLine.arguments.count,
           let c = Cameras.all().first(where: { $0.localizedName.contains(CommandLine.arguments[i + 1]) }) {
            camera.preferredDeviceID = c.uniqueID
        }
        guard let device = Cameras.resolve(preferredID: camera.preferredDeviceID) else { log("no camera"); finish(); return }
        log("camera: \(device.localizedName)")
        var guardFrames = 0
        if CommandLine.arguments.contains("--guard") {
            camera.onSample = { _ in guardFrames += 1 }
            camera.onError = { self.log("camera error: \($0)") }
            camera.start()
        }
        if CommandLine.arguments.contains("--ascall"), let input = try? AVCaptureDeviceInput(device: device) {
            callSession.sessionPreset = .high
            callSession.addInput(input)
            let out = AVCaptureVideoDataOutput()
            out.setSampleBufferDelegate(callFrames, queue: .main)
            callSession.addOutput(out)
            callSession.startRunning()
        }
        let end = Date().addingTimeInterval(seconds)
        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm:ss"
        Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { t in
            self.log("\(fmt.string(from: Date())) call fps \(self.callFrames.count) \(self.callFrames.size), guard samples \(guardFrames), other app \(device.isInUseByAnotherApplication), running somewhere \(CameraUse.isRunningSomewhere(device.uniqueID))")
            self.callFrames.count = 0
            guardFrames = 0
            guard Date() >= end else { return }
            t.invalidate()
            self.callSession.stopRunning()
            self.camera.stop()
            self.finish()
        }
    }

    private func analyse() {
        let n = samples.count
        log("camera used: \(camera.deviceName)")
        log("frames analysed: \(n) in \(Int(seconds))s (first 2s skipped for exposure)")
        log(String(format: "limits: seated > %.3f, staring > %.3f, at desk > %.3f (%@)", scale.seated, scale.looking, scale.present,
                   scale.ownerWidth.map { String(format: "learned owner face %.3f", $0) } ?? "nothing learned, fixed minimums"))
        if CommandLine.arguments.contains("--replay") { replay() }
        log("frames with a person: \(samples.filter(\.person).count)/\(n)")
        log("frames flagged covered: \(samples.filter(\.blocked).count)/\(n)")
        log("display asleep: \(System.displayAsleep())")
        log("frames counted as 'still here': \(samples.filter(\.present).count)/\(n), seated \(samples.filter(\.seated).count), looking \(samples.filter(\.looking).count)")
        log("  reasons: \(CameraMonitor.debugPresentReasons.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", "))")
        let widths = CameraMonitor.debugFaceWidths
        if !widths.isEmpty {
            log(String(format: "largest face width per frame: %.3f-%.3f, median %.3f (uncalibrated limits: seated > 0.10, staring > 0.08; calibrated: 0.75x and 0.70x the owner median)",
                       widths.min()!, widths.max()!, widths.sorted()[widths.count / 2]))
        } else { log("no faces seen") }
        let st = CameraMonitor.debugStats
        if !st.isEmpty {
            log(String(format: "brightness %.0f-%.0f, region spread %.1f-%.1f (covered if spread < 4 when dark, < 2 always)",
                       st.map(\.0).min()!, st.map(\.0).max()!, st.map(\.1).min()!, st.map(\.1).max()!))
        }
        camera.snapshot { jpeg in
            self.camera.stop()
            if CommandLine.arguments.contains("--nosnap") { self.finish(); return }
            let snapPath = (self.outPath as NSString).deletingLastPathComponent + "/deskguard-snapshot.jpg"
            if let jpeg {
                try? jpeg.write(to: URL(fileURLWithPath: snapPath))
                self.log("snapshot: \(jpeg.count) bytes -> \(snapPath)")
            } else {
                self.log("snapshot: FAILED")
            }
            guard let topic = self.topic else { self.finish(); return }
            let s = Settings.shared
            s.ntfyTopic = topic          // in memory only, not saved to Keychain
            s.slackWebhook = ""
            // Upload a generated image, not the webcam frame: the test should not send your face anywhere.
            Notifier.send(title: "DeskGuard self-test", message: "Self-test alert with a placeholder photo.",
                          image: SelfTest.placeholderJPEG()) { status in
                self.log("notify: \(status)")
                self.finish()
            }
        }
    }

    /// Runs the recorded frames through GuardCore, as if they had happened while armed, at the
    /// lock screen, and while waiting for the owner to leave, and reports what would have fired.
    private func replay() {
        guard let first = timed.first?.0 else { log("replay: no frames"); return }
        var cfg = GuardConfig()
        cfg.lockedGraceSeconds = Double(Settings.shared.lockedGraceSeconds)
        cfg.alternateCameras = 0
        let base = Date()
        func at(_ d: Date) -> Date { base.addingTimeInterval(30 + d.timeIntervalSince(first)) }
        func names(_ a: [GuardAction]) -> String { a.isEmpty ? "nothing" : a.map { "\($0)" }.joined(separator: ", ") }

        // Armed, owner gone: 16 s of empty frames, then the recording.
        var w = GuardCore()
        _ = w.arm(byIdle: false, config: cfg)
        for i in 0..<48 { _ = w.sample(FrameSample(person: false, blocked: false), now: base.addingTimeInterval(Double(i) / 3), config: cfg) }
        var wa: [GuardAction] = []
        var firedAt: Double?
        for (d, s) in timed {
            let a = w.sample(s, now: at(d), config: cfg)
            if !a.isEmpty, firedAt == nil { firedAt = d.timeIntervalSince(first) }
            wa += a
        }
        log("replay while armed: \(names(wa))\(firedAt.map { String(format: " (after %.1f s)", $0) } ?? "")")

        // At the lock screen.
        var l = GuardCore()
        _ = l.screenDidLock(config: cfg)
        var la: [GuardAction] = []
        for (d, s) in timed { la += l.sample(s, now: at(d), config: cfg) }
        log("replay at lock screen (grace \(Int(cfg.lockedGraceSeconds)) s): \(names(la))")

        // Waiting for the owner to leave: do these frames hold it off?
        var g = GuardCore()
        _ = g.arm(byIdle: false, config: cfg)
        var longestHold = 0.0, holdStart: Date?
        for (d, s) in timed {
            _ = g.sample(s, now: at(d), config: cfg)
            let holds = s.present || s.person || s.looking || s.seated
            if holds { holdStart = holdStart ?? d; longestHold = max(longestHold, d.timeIntervalSince(holdStart!)) } else { holdStart = nil }
        }
        log(String(format: "replay while waiting to arm: %@ (longest stretch counted as 'someone at the desk': %.1f s)",
                   g.mode == .watching ? "started watching" : "still waiting", longestHold))
        let faces = timed.map(\.1.faceWidth).filter { $0 > 0 }.sorted()
        if !faces.isEmpty {
            log(String(format: "faces: %d/%d frames, width %.3f-%.3f, median %.3f; seated %d, staring %d, at desk %d, body only %d",
                       faces.count, timed.count, faces.first!, faces.last!, faces[faces.count / 2],
                       timed.filter(\.1.seated).count, timed.filter(\.1.looking).count,
                       timed.filter(\.1.present).count, timed.filter { $0.1.present && $0.1.faceWidth == 0 }.count))
        }
    }

    static func placeholderJPEG() -> Data? {
        let image = NSImage(size: NSSize(width: 320, height: 240), flipped: false) { rect in
            NSColor.systemRed.setFill()
            rect.fill()
            ("DeskGuard test" as NSString).draw(at: NSPoint(x: 90, y: 110), withAttributes: [
                .font: NSFont.boldSystemFont(ofSize: 22), .foregroundColor: NSColor.white])
            return true
        }
        guard let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) else { return nil }
        return rep.representation(using: .jpeg, properties: [.compressionFactor: 0.8])
    }

    private func finish() {
        log("DONE")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { NSApp.terminate(nil) }
    }
}

private final class FrameCounter: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    var count = 0
    var size = ""
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        count += 1
        if let pb = CMSampleBufferGetImageBuffer(sampleBuffer) { size = "\(CVPixelBufferGetWidth(pb))x\(CVPixelBufferGetHeight(pb))" }
    }
}
#endif
