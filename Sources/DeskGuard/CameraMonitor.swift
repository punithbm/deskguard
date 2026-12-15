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
    private(set) var deviceName = ""
    private(set) var deviceID = ""
    /// Unique ID of the camera to use; nil picks the fallback order in `Cameras.resolve`.
    var preferredDeviceID: String?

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
        let wanted = preferredDeviceID
        queue.async { [self] in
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
        let name = device.localizedName, id = device.uniqueID
        DispatchQueue.main.async { self.deviceName = name; self.deviceID = id }
        return currentInput != nil
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        let now = Date()
        guard now.timeIntervalSince(lastProcessed) >= 0.33,
              let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        lastProcessed = now
        latestBuffer = pb

        // Ignore the first 2 s while auto-exposure settles.
        guard now.timeIntervalSince(startedAt) > 2 else { return }

        let sample = Self.analyse(pb).sample
        DispatchQueue.main.async { self.onSample?(sample) }
    }

    /// Person and covered-lens detection for one frame. `faceArea` is the largest face's share
    /// of the frame (0 if none), used to rank cameras.
    static func analyse(_ pb: CVPixelBuffer) -> (sample: FrameSample, faceArea: Double) {
        let (mean, sd) = lumaStats(pb)
        let blocked = (mean < 25 && sd < 12) || sd < 4

        let faces = VNDetectFaceRectanglesRequest()
        faces.revision = VNDetectFaceRectanglesRequestRevision3   // reports head yaw
        let bodies = VNDetectHumanRectanglesRequest()
        bodies.upperBodyOnly = true
        try? VNImageRequestHandler(cvPixelBuffer: pb, orientation: .up).perform([faces, bodies])

        // Size filters keep people walking past in the background from counting.
        let faceBoxes = (faces.results ?? []).map(\.boundingBox)
        let closeFace = faceBoxes.contains { $0.width > 0.10 }
        let closeBody = (bodies.results ?? []).contains { $0.confidence > 0.6 && $0.boundingBox.height > 0.35 }
        let faceArea = faceBoxes.map { Double($0.width * $0.height) }.max() ?? 0
        // Seated: close, roughly centred, and facing the screen (a 3/4 view counts, a profile
        // does not). Someone walking past is usually at the edge, side-on, or too brief.
        func facing(_ f: VNFaceObservation) -> Bool { abs(f.yaw?.doubleValue ?? 0) <= 0.8 }   // about 45 degrees
        let seated = (faces.results ?? []).contains { f in
            let b = f.boundingBox
            return b.width > 0.10 && b.midX > 0.12 && b.midX < 0.88 && facing(f)
        }
        // Standing nearby and facing the Mac, anywhere in the frame. People across the room
        // (smaller faces) do not count.
        let looking = (faces.results ?? []).contains { $0.boundingBox.width > 0.06 && facing($0) }
        return (FrameSample(person: closeFace || closeBody, blocked: blocked, seated: seated, looking: looking), faceArea)
    }

    /// Mean and standard deviation of the luma plane, sampled on an 8 px grid.
    private static func lumaStats(_ pb: CVPixelBuffer) -> (Double, Double) {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(pb, 0) else { return (128, 50) }
        let w = CVPixelBufferGetWidthOfPlane(pb, 0)
        let h = CVPixelBufferGetHeightOfPlane(pb, 0)
        let stride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
        let px = base.assumingMemoryBound(to: UInt8.self)
        var sum = 0.0, sumSq = 0.0, n = 0.0
        for y in Swift.stride(from: 0, to: h, by: 8) {
            for x in Swift.stride(from: 0, to: w, by: 8) {
                let v = Double(px[y * stride + x])
                sum += v; sumSq += v * v; n += 1
            }
        }
        guard n > 0 else { return (128, 50) }
        let mean = sum / n
        return (mean, (max(0, sumSq / n - mean * mean)).squareRoot())
    }
}
