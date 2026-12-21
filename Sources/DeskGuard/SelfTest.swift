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
            // Use the same camera as the app (its saved automatic or manual choice).
            let d = UserDefaults.standard
            let manual = d.string(forKey: "cameraID") ?? ""
            self.camera.preferredDeviceID = manual.isEmpty ? d.string(forKey: "autoCameraID") : manual
            self.camera.onSample = { self.samples.append($0) }
            self.camera.onError = { self.log("camera error: \($0)") }
            self.camera.start()
            DispatchQueue.main.asyncAfter(deadline: .now() + self.seconds) { self.analyse() }
        }
    }

    private func analyse() {
        let n = samples.count
        log("camera used: \(camera.deviceName)")
        log("frames analysed: \(n) in \(Int(seconds))s (first 2s skipped for exposure)")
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
#endif
