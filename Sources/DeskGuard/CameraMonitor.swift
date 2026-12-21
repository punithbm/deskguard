import AVFoundation
import CoreImage
import Vision

/// Runs the camera at low resolution and analyses ~3 frames a second.
/// All capture state lives on `queue`; callbacks are delivered on the main queue.
final class CameraMonitor: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    var onSample: ((FrameSample) -> Void)?
    var onError: ((String) -> Void)?

    private let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "deskguard.camera")
    private let ciContext = CIContext()
    private var output: AVCaptureVideoDataOutput?
    private var currentInput: AVCaptureDeviceInput?
    private var startedAt = Date()
    private var lastProcessed = Date.distantPast
    private var latestBuffer: CVPixelBuffer?
    /// Bumped on every start (main thread); frames from an earlier start are dropped, so a late
    /// frame from the old camera can't be taken as the new camera's view after a switch.
    private var generation = 0
    private var queueGeneration = 0
    private(set) var deviceName = ""
    private(set) var deviceID = ""
    /// Unique ID of the camera to use; nil picks the fallback order in `Cameras.resolve`.
    var preferredDeviceID: String?

    #if DESKGUARD_SELFTEST
    /// Brightness and region spread of each analysed frame, for threshold checks.
    static var debugStats: [(Double, Double)] = []
    static var debugFaceWidths: [Double] = []
    static var debugPresentReasons: [String: Int] = [:]
    #endif

    static var authorized: Bool {
        AVCaptureDevice.authorizationStatus(for: .video) == .authorized
    }

    static func requestAccess(_ done: @escaping (Bool) -> Void) {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: done(true)
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { ok in DispatchQueue.main.async { done(ok) } }
        default: done(false)
        }
    }

    override init() {
        super.init()
        NotificationCenter.default.addObserver(
            forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: .main
        ) { [weak self] note in
            let err = note.userInfo?[AVCaptureSessionErrorKey] as? Error
            self?.onError?("Camera error: \(err?.localizedDescription ?? "unknown")")
        }
        NotificationCenter.default.addObserver(
            forName: AVCaptureDevice.wasDisconnectedNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let self, let dev = note.object as? AVCaptureDevice,
                  dev.uniqueID == self.deviceID else { return }
            self.onError?("Camera \(dev.localizedName) was disconnected")
        }
    }

    func start() {
        generation += 1
        let gen = generation
        let wanted = preferredDeviceID
        queue.async { [self] in
            queueGeneration = gen
            if !configure(wanted) { return }
            startedAt = Date()
            if !session.isRunning { session.startRunning() }
        }
    }

    func stop() {
        queue.async { [self] in
            if session.isRunning { session.stopRunning() }
            latestBuffer = nil
        }
    }

    /// JPEG of the most recent analysed frame.
    func snapshot(_ done: @escaping (Data?) -> Void) {
        queue.async { [self] in
            var data: Data?
            if let pb = latestBuffer {
                let image = CIImage(cvPixelBuffer: pb)
                data = ciContext.jpegRepresentation(
                    of: image, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
                    options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.7])
            }
            DispatchQueue.main.async { done(data) }
        }
    }

    /// Attaches the wanted camera (or the best fallback), swapping inputs if it changed.
    private func configure(_ wantedID: String?) -> Bool {
        guard let device = Cameras.resolve(preferredID: wantedID) else {
            DispatchQueue.main.async { self.onError?("No camera available") }
            return false
        }
        if currentInput?.device.uniqueID == device.uniqueID && currentInput?.device.isConnected == true {
            return true
        }
        guard let input = try? AVCaptureDeviceInput(device: device) else {
            DispatchQueue.main.async { self.onError?("Could not open camera \(device.localizedName)") }
            return false
        }
        session.beginConfiguration()
        if let old = currentInput { session.removeInput(old) }
        session.sessionPreset = session.canSetSessionPreset(.vga640x480) ? .vga640x480 : .medium
        if session.canAddInput(input) { session.addInput(input); currentInput = input }
        if output == nil {
            let out = AVCaptureVideoDataOutput()
            out.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange]
            out.alwaysDiscardsLateVideoFrames = true
            out.setSampleBufferDelegate(self, queue: queue)
            if session.canAddOutput(out) { session.addOutput(out); output = out }
        }
        session.commitConfiguration()
        Self.limitFrameRate(device)
        let name = device.localizedName, id = device.uniqueID
        DispatchQueue.main.async { self.deviceName = name; self.deviceID = id }
        return currentInput != nil
    }

    /// Set on the capture queue: when an analysed frame last showed anything.
    private var lastActiveAt = Date()
    /// Keep 3 fps this long after the last detection. Dropping to 1 fps on one missed frame made
    /// the next frame arrive 1.3 s later, which restarted the seated timer (it allows 0.8 s).
    private static let activeHoldSeconds: Double = 3
    /// Face-size limits for the current camera; read and written on `queue`.
    private var faceScale = FaceScale()

    /// Limits learned for the camera in use (see `FaceCalibration`).
    func setFaceScale(_ scale: FaceScale) {
        queue.async { [self] in faceScale = scale }
    }

    /// Run the sensor at about 5 fps instead of 30: fewer frames to capture, convert and drop.
    private static func limitFrameRate(_ device: AVCaptureDevice) {
        let want = CMTime(value: 1, timescale: 5)
        guard let range = device.activeFormat.videoSupportedFrameRateRanges
                .first(where: { $0.minFrameRate <= 5 && $0.maxFrameRate >= 5 }),
              range.minFrameDuration <= want, (try? device.lockForConfiguration()) != nil else { return }
        device.activeVideoMinFrameDuration = want
        device.activeVideoMaxFrameDuration = want
        device.unlockForConfiguration()
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        let now = Date()
        // 3 frames a second while something is in view, 1 a second when the scene is empty:
        // most of the time away nothing is there, and Vision is the main CPU cost.
        let sceneActive = now.timeIntervalSince(lastActiveAt) < Self.activeHoldSeconds
        guard now.timeIntervalSince(lastProcessed) >= (sceneActive ? 0.33 : 1.0),
              let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        lastProcessed = now
        latestBuffer = pb

        // Ignore the first 2 s while auto-exposure settles.
        guard now.timeIntervalSince(startedAt) > 2 else { return }

        #if DESKGUARD_SELFTEST
        let st = Self.lumaStats(pb)
        DispatchQueue.main.async { CameraMonitor.debugStats.append((st.mean, st.regionSpread)) }
        #endif
        let sample = Self.analyse(pb, scale: faceScale).sample
        if sample.person || sample.looking || sample.seated || sample.blocked || sample.present || sample.faceWidth > 0 {
            lastActiveAt = now
        }
        let gen = queueGeneration
        DispatchQueue.main.async {
            guard gen == self.generation else { return }   // from a camera we have since replaced
            self.onSample?(sample)
        }
    }

    /// Person and covered-lens detection for one frame. `faceArea` is the largest face's share
    /// of the frame (0 if none), used to rank cameras.
    static func analyse(_ pb: CVPixelBuffer, scale: FaceScale = FaceScale()) -> (sample: FrameSample, faceArea: Double) {
        let (mean, regionSpread) = lumaStats(pb)
        // Covered lens: every region of the image is about the same (nothing reaches the sensor).
        // A dark room still has structure (screen glow, windows, edges), so regions differ.
        let blocked = (mean < 45 && regionSpread < 4) || regionSpread < 2

        let faces = VNDetectFaceRectanglesRequest()
        faces.revision = VNDetectFaceRectanglesRequestRevision3   // reports head yaw
        let handler = VNImageRequestHandler(cvPixelBuffer: pb, orientation: .up)
        try? handler.perform([faces])

        // Size filters keep people walking past in the background from counting.
        let faceBoxes = (faces.results ?? []).map(\.boundingBox)
        let closeFace = faceBoxes.contains { $0.width > scale.present }
        // Body detection (someone with their face hidden) only when no close face was found.
        var closeBody = false
        var someBody = false
        if !closeFace {
            let bodies = VNDetectHumanRectanglesRequest()
            bodies.upperBodyOnly = true
            try? handler.perform([bodies])
            closeBody = (bodies.results ?? []).contains { $0.confidence > 0.6 && $0.boundingBox.height > 0.35 }
            // Close but low confidence: your shoulders while you look down at your phone. Must be big
            // in the frame: someone sitting further back in the room does not keep it from arming.
            someBody = (bodies.results ?? []).contains { $0.confidence > 0.3 && $0.boundingBox.height > 0.35 }
        }
        let faceArea = faceBoxes.map { Double($0.width * $0.height) }.max() ?? 0
        #if DESKGUARD_SELFTEST
        if let w = faceBoxes.map({ Double($0.width) }).max() {
            DispatchQueue.main.async { CameraMonitor.debugFaceWidths.append(w) }
        }
        #endif
        // Seated: close, roughly centred, and facing the screen (a 3/4 view counts, a profile
        // does not). Someone walking past is usually at the edge, side-on, or too brief.
        func facing(_ f: VNFaceObservation) -> Bool { abs(f.yaw?.doubleValue ?? 0) <= 0.8 }   // about 45 degrees
        let seated = (faces.results ?? []).contains { f in
            let b = f.boundingBox
            return b.width > scale.seated && b.midX > 0.12 && b.midX < 0.88 && facing(f)
        }
        // Standing nearby and facing the Mac, anywhere in the frame. People across the room
        // (smaller faces) do not count: one sitting about 2 m away set this off at 0.06, and
        // someone at about 1.5 m at 0.093 on a camera where the owner measures 0.15-0.18.
        // Without calibration: standing at the desk is about 0.08-0.12, seated 0.10-0.15.
        let looking = (faces.results ?? []).contains { $0.boundingBox.width > scale.looking && facing($0) }
        let faceWidth = faceBoxes.map { Double($0.width) }.max() ?? 0
        let present = closeFace || closeBody || someBody
        #if DESKGUARD_SELFTEST
        var reasons: [String] = []
        if closeFace { reasons.append("close face") }
        if closeBody { reasons.append("close body") }
        if someBody && !closeBody { reasons.append("weak body") }
        DispatchQueue.main.async { for r in reasons { CameraMonitor.debugPresentReasons[r, default: 0] += 1 } }
        #endif
        return (FrameSample(person: closeFace || closeBody, blocked: blocked, seated: seated, looking: looking,
                            faceWidth: faceWidth, present: present), faceArea)
    }

    /// Mean luma, and the spread (standard deviation) of the average brightness of a 16 x 12 grid
    /// of regions. Averaging each region removes sensor noise, which auto-exposure amplifies in
    /// the dark, so the spread measures real scene structure rather than grain.
    static func lumaStats(_ pb: CVPixelBuffer) -> (mean: Double, regionSpread: Double) {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(pb, 0) else { return (128, 50) }
        let w = CVPixelBufferGetWidthOfPlane(pb, 0)
        let h = CVPixelBufferGetHeightOfPlane(pb, 0)
        let stride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
        let px = base.assumingMemoryBound(to: UInt8.self)
        let cols = 16, rows = 12
        var regionSum = [Double](repeating: 0, count: cols * rows)
        var regionN = [Double](repeating: 0, count: cols * rows)
        for y in Swift.stride(from: 0, to: h, by: 8) {
            let r = min(rows - 1, y * rows / h)
            for x in Swift.stride(from: 0, to: w, by: 8) {
                let c = min(cols - 1, x * cols / w)
                regionSum[r * cols + c] += Double(px[y * stride + x])
                regionN[r * cols + c] += 1
            }
        }
        let means = zip(regionSum, regionN).compactMap { $1 > 0 ? $0 / $1 : nil }
        guard !means.isEmpty else { return (128, 50) }
        let mean = means.reduce(0, +) / Double(means.count)
        let variance = means.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(means.count)
        return (mean, variance.squareRoot())
    }
}
