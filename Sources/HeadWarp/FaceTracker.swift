import AVFoundation
import Vision

/// Raw per-frame measurements derived from Apple Vision face landmarks.
struct FaceFeatures {
    /// Pupil offset from the eye center, averaged over both eyes, in units of eye width.
    var pupilX: Double
    var pupilY: Double
    var yaw: Double
    var pitch: Double
    /// Face bounding box center and width in normalized image coordinates.
    var faceX: Double
    var faceY: Double
    var faceWidth: Double
}

struct FaceSample {
    let features: FaceFeatures
    let time: TimeInterval
}

/// Captures camera frames, runs Vision face landmark detection, and keeps a short
/// rolling buffer of face features. It never moves the cursor itself.
final class FaceTracker: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "headwarp.camera")
    private let lock = NSLock()
    private var buffer: [FaceSample] = []
    private let bufferSeconds: TimeInterval = 3

    private(set) var cameraName: String = "none"
    private var lastFaceTime: TimeInterval = 0

    var isFaceVisible: Bool {
        lock.lock(); defer { lock.unlock() }
        return ProcessInfo.processInfo.systemUptime - lastFaceTime < 0.5
    }

    func start(completion: @escaping (String?) -> Void) {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            configureAndRun(completion)
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { granted in
                DispatchQueue.main.async {
                    if granted { self.configureAndRun(completion) } else { completion("Camera access denied") }
                }
            }
        default:
            completion("Camera access denied. Enable HeadWarp in System Settings > Privacy & Security > Camera.")
        }
    }

    static func availableCameras() -> [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(deviceTypes: [.builtInWideAngleCamera, .external, .continuityCamera],
                                         mediaType: .video, position: .unspecified).devices
    }

    /// Saved choice first, then any external camera (it keeps working with the lid closed), then the built-in one.
    private static func preferredCamera() -> AVCaptureDevice? {
        let cameras = availableCameras()
        if let id = UserDefaults.standard.string(forKey: "cameraID"), let saved = cameras.first(where: { $0.uniqueID == id }) {
            return saved
        }
        return cameras.first { $0.deviceType == .external } ?? cameras.first
    }

    private(set) var cameraID: String?

    func selectCamera(uniqueID: String, completion: @escaping (String?) -> Void) {
        UserDefaults.standard.set(uniqueID, forKey: "cameraID")
        configureAndRun(completion)
    }

    private func configureAndRun(_ completion: @escaping (String?) -> Void) {
        queue.async {
            guard let device = Self.preferredCamera(), let input = try? AVCaptureDeviceInput(device: device) else {
                DispatchQueue.main.async { completion("No camera found") }
                return
            }
            self.session.beginConfiguration()
            self.session.inputs.forEach { self.session.removeInput($0) }
            if self.session.canSetSessionPreset(.hd1280x720) { self.session.sessionPreset = .hd1280x720 }
            if self.session.canAddInput(input) { self.session.addInput(input) }

            if self.session.outputs.isEmpty {
                let output = AVCaptureVideoDataOutput()
                output.alwaysDiscardsLateVideoFrames = true
                output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange]
                output.setSampleBufferDelegate(self, queue: self.queue)
                if self.session.canAddOutput(output) { self.session.addOutput(output) }
            }
            self.session.commitConfiguration()
            if !self.session.isRunning { self.session.startRunning() }

            self.lock.lock(); self.buffer.removeAll(); self.lock.unlock()
            self.cameraName = device.localizedName
            self.cameraID = device.uniqueID
            DispatchQueue.main.async { completion(nil) }
        }
    }

    func samples(from start: TimeInterval, to end: TimeInterval) -> [FaceSample] {
        lock.lock(); defer { lock.unlock() }
        return buffer.filter { $0.time >= start && $0.time <= end }
    }

    func recentSamples(within seconds: TimeInterval) -> [FaceSample] {
        let now = ProcessInfo.processInfo.systemUptime
        return samples(from: now - seconds, to: now)
    }

    // MARK: - Frame processing

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let request = VNDetectFaceLandmarksRequest()
        request.revision = VNDetectFaceLandmarksRequestRevision3
        let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, orientation: .up, options: [:])
        try? handler.perform([request])

        // Use the largest face, which is almost always the person at the desk.
        guard let face = request.results?.max(by: { area($0.boundingBox) < area($1.boundingBox) }),
              let features = Self.extractFeatures(face) else { return }

        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        lastFaceTime = now
        buffer.append(FaceSample(features: features, time: now))
        buffer.removeAll { now - $0.time > bufferSeconds }
        lock.unlock()
    }

    private func area(_ r: CGRect) -> CGFloat { r.width * r.height }

    private static func extractFeatures(_ face: VNFaceObservation) -> FaceFeatures? {
        guard let lm = face.landmarks,
              let leftEye = lm.leftEye, let rightEye = lm.rightEye,
              let leftPupil = lm.leftPupil, let rightPupil = lm.rightPupil,
              let l = pupilOffset(pupil: leftPupil, eye: leftEye),
              let r = pupilOffset(pupil: rightPupil, eye: rightEye) else { return nil }
        let box = face.boundingBox
        return FaceFeatures(
            pupilX: (l.x + r.x) / 2,
            pupilY: (l.y + r.y) / 2,
            yaw: face.yaw?.doubleValue ?? 0,
            pitch: face.pitch?.doubleValue ?? 0,
            faceX: Double(box.midX),
            faceY: Double(box.midY),
            faceWidth: Double(box.width)
        )
    }

    /// Pupil position relative to the eye outline center, scaled by eye width.
    /// Returns nil during blinks, when the eye outline collapses.
    private static func pupilOffset(pupil: VNFaceLandmarkRegion2D, eye: VNFaceLandmarkRegion2D) -> (x: Double, y: Double)? {
        let pts = eye.normalizedPoints
        guard let p = pupil.normalizedPoints.first, pts.count >= 4 else { return nil }
        let xs = pts.map { Double($0.x) }, ys = pts.map { Double($0.y) }
        let minX = xs.min()!, maxX = xs.max()!, minY = ys.min()!, maxY = ys.max()!
        let width = maxX - minX
        guard width > 0.001, (maxY - minY) / width > 0.15 else { return nil }
        return ((Double(p.x) - (minX + maxX) / 2) / width, (Double(p.y) - (minY + maxY) / 2) / width)
    }
}
