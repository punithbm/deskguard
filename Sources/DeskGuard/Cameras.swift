import AVFoundation

/// Camera discovery, fallback order, and the "which camera sees you best" probe.
enum Cameras {
    static func all() -> [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera, .external, .continuityCamera],
            mediaType: .video, position: .unspecified
        ).devices.filter(\.isConnected)
    }

    /// iPhone Continuity Camera: skipped by automatic choice because the phone moves around with you.
    /// macOS can report the iPhone as a plain external camera, so check the flag and the model too.
    static func isPhone(_ d: AVCaptureDevice) -> Bool {
        d.isContinuityCamera || d.deviceType == .continuityCamera
            || d.modelID.localizedCaseInsensitiveContains("iPhone")
            || d.localizedName.localizedCaseInsensitiveContains("iPhone")
    }

    /// Cameras automatic mode may use.
    static func candidates() -> [AVCaptureDevice] { all().filter { !isPhone($0) } }

    /// Sorted IDs of the candidate cameras; a change means the probe should run again.
    static func candidateSetKey() -> String { candidates().map(\.uniqueID).sorted().joined(separator: ",") }

    /// The preferred camera if connected, otherwise built-in, then external, then anything.
    static func resolve(preferredID: String?) -> AVCaptureDevice? {
        let devices = all()
        if let id = preferredID, !id.isEmpty, let d = devices.first(where: { $0.uniqueID == id }) { return d }
        return devices.first { $0.deviceType == .builtInWideAngleCamera }
            ?? devices.first { !isPhone($0) }
            ?? devices.first
    }

    /// Some process is using one of the cameras (any of them, the iPhone included). Only means
    /// "another app" while DeskGuard itself is not capturing.
    static func anyInUse() -> Bool { all().contains { CameraUse.isRunningSomewhere($0.uniqueID) } }

    struct ProbeResult {
        let id: String
        let name: String
        /// Average largest-face share of the frame over the probe; higher is a better view.
        let score: Double
        let personFrames: Int
        let frames: Int
    }

    /// Opens each camera in turn for `seconds`, measuring how well it sees the person at the desk.
    /// Calls back on main with results sorted best first.
    static func probe(_ devices: [AVCaptureDevice], seconds: Double = 3,
                      done: @escaping ([ProbeResult]) -> Void) {
        var remaining = devices
        var results: [ProbeResult] = []
        func next() {
            guard !remaining.isEmpty else {
                // Largest face first; if no camera sees a face, the one that saw a person most often.
                func seen(_ r: ProbeResult) -> Double { r.frames > 0 ? Double(r.personFrames) / Double(r.frames) : 0 }
                done(results.sorted { $0.score != $1.score ? $0.score > $1.score : seen($0) > seen($1) })
                return
            }
            let d = remaining.removeFirst()
            SingleProbe(device: d, seconds: seconds).run { r in
                if let r { results.append(r) }
                next()
            }
        }
        next()
    }
}

/// One camera, one short session.
private final class SingleProbe: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    private let device: AVCaptureDevice
    private let seconds: Double
    private let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "deskguard.probe")
    private var started = Date()
    private var lastFrame = Date.distantPast
    private var areaSum = 0.0, personFrames = 0, frames = 0
    private var keepAlive: SingleProbe?

    init(device: AVCaptureDevice, seconds: Double) {
        self.device = device
        self.seconds = seconds
    }

    func run(_ done: @escaping (Cameras.ProbeResult?) -> Void) {
        keepAlive = self
        queue.async { [self] in
            guard let input = try? AVCaptureDeviceInput(device: device), session.canAddInput(input) else {
                finish(nil, done); return
            }
            session.beginConfiguration()
            session.sessionPreset = session.canSetSessionPreset(.vga640x480) ? .vga640x480 : .medium
            session.addInput(input)
            let out = AVCaptureVideoDataOutput()
            out.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange]
            out.alwaysDiscardsLateVideoFrames = true
            out.setSampleBufferDelegate(self, queue: queue)
            if session.canAddOutput(out) { session.addOutput(out) }
            session.commitConfiguration()
            started = Date()
            session.startRunning()
            queue.asyncAfter(deadline: .now() + seconds) { [self] in
                session.stopRunning()
                let r = Cameras.ProbeResult(
                    id: device.uniqueID, name: device.localizedName,
                    score: frames > 0 ? areaSum / Double(frames) : 0,
                    personFrames: personFrames, frames: frames)
                finish(r, done)
            }
        }
    }

    private func finish(_ r: Cameras.ProbeResult?, _ done: @escaping (Cameras.ProbeResult?) -> Void) {
        DispatchQueue.main.async {
            done(r)
            self.keepAlive = nil
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        let now = Date()
        // Skip the first second while exposure settles; analyse ~5 frames a second.
        guard now.timeIntervalSince(started) > 1, now.timeIntervalSince(lastFrame) >= 0.2,
              let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        lastFrame = now
        let a = CameraMonitor.analyse(pb)
        frames += 1
        areaSum += a.faceArea
        if a.sample.person { personFrames += 1 }
    }
}
