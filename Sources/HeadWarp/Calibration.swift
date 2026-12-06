import AppKit
import AVFoundation

extension NSScreen {
    /// The screen frame in Quartz global coordinates (top-left origin of the primary display).
    var quartzFrame: CGRect {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? frame.height
        return CGRect(x: frame.minX, y: primaryHeight - frame.maxY, width: frame.width, height: frame.height)
    }
}

/// Highlights each zone over the real desktop and records how you naturally look at it.
/// The intro shows a live camera preview, so the right camera can be picked and positioned first.
final class CalibrationController {
    private final class OverlayView: NSView {
        var highlight: CGRect?
        var message = ""
        var collecting = false
        override func draw(_ dirtyRect: NSRect) {
            NSColor(white: 0, alpha: 0.55).setFill()
            bounds.fill()
            if let h = highlight {
                NSColor.clear.setFill()
                h.fill(using: .copy)
                let path = NSBezierPath(rect: h.insetBy(dx: 4, dy: 4))
                path.lineWidth = 8
                (collecting ? NSColor.systemGreen : NSColor.systemOrange).setStroke()
                path.stroke()
            }
            guard !message.isEmpty else { return }
            let style = NSMutableParagraphStyle()
            style.alignment = .center
            let attrs: [NSAttributedString.Key: Any] = [.foregroundColor: NSColor.white, .paragraphStyle: style,
                                                        .font: NSFont.systemFont(ofSize: 22, weight: .medium)]
            let text = NSAttributedString(string: message, attributes: attrs)
            let size = text.size()
            text.draw(in: CGRect(x: 0, y: bounds.height / 2 + 20, width: bounds.width, height: size.height))
        }
    }

    private final class OverlayWindow: NSWindow {
        var onKey: ((NSEvent) -> Void)?
        override var canBecomeKey: Bool { true }
        override func keyDown(with event: NSEvent) { onKey?(event) }
    }

    private let tracker: FaceTracker
    private var windows: [OverlayWindow] = []
    private var views: [(NSScreen, OverlayView)] = []
    private var zones: [(CGRect, String)] = []
    private var sequence: [Int] = []
    private var step = 0
    private var grouped: [[[FaceFeatures]]] = []
    private var running = false
    private var awaitingRound = false
    private var generation = 0
    private var completion: ((ZoneModel?, String) -> Void)?
    private var introTimer: Timer?
    private var cameraPreview: NSView?

    private let distanceInstructions = [
        "Sit at your normal working distance.",
        "Move closer to the screen, while staying comfortable.",
        "Sit farther back than your normal working distance."
    ]
    private let settleSeconds = 1.0
    private let collectSeconds = 2.0

    init(tracker: FaceTracker) { self.tracker = tracker }

    func start(completion: @escaping (ZoneModel?, String) -> Void) {
        zones = ZoneModel.currentZones()
        self.completion = completion
        guard !zones.isEmpty else { return finish(nil, "Calibration failed: no displays found") }
        generation += 1
        grouped = Array(repeating: Array(repeating: [], count: zones.count), count: distanceInstructions.count)
        step = 0; running = false
        // Each round visits every zone, rotated so transitions vary between rounds.
        sequence = distanceInstructions.indices.flatMap { r in (0..<zones.count).map { (($0 * (r % 2 == 0 ? 1 : -1)) + r + zones.count * 2) % zones.count } }

        for screen in NSScreen.screens {
            let window = OverlayWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
            window.setFrame(screen.frame, display: true)
            window.isOpaque = false
            window.backgroundColor = .clear
            window.level = .screenSaver
            let view = OverlayView(frame: CGRect(origin: .zero, size: screen.frame.size))
            window.contentView = view
            window.onKey = { [weak self] in self?.handleKey($0) }
            window.orderFrontRegardless()
            windows.append(window)
            views.append((screen, view))
        }
        showIntro()
        NSApp.activate(ignoringOtherApps: true)
        windows.first?.makeKeyAndOrderFront(nil)
    }

    private func showIntro() {
        endIntro()
        awaitingRound = true
        for (_, view) in views {
            view.highlight = nil
            view.message = ""
            view.needsDisplay = true
        }
        guard let view = views.first?.1 else { return }
        let round = step / zones.count
        let width: CGFloat = 480, height: CGFloat = 270
        let preview = NSView(frame: CGRect(x: (view.bounds.width - width) / 2, y: view.bounds.height / 2 - height - 20,
                                           width: width, height: height))
        let layer = AVCaptureVideoPreviewLayer(session: tracker.session)
        layer.videoGravity = .resizeAspect
        layer.connection?.automaticallyAdjustsVideoMirroring = false
        layer.connection?.isVideoMirrored = true
        preview.layer = layer
        preview.wantsLayer = true
        view.addSubview(preview)
        cameraPreview = preview

        let update = { [weak self] in
            guard let self, let view = self.views.first?.1 else { return }
            let face = self.tracker.isFaceVisible ? "face detected" : "NO FACE DETECTED"
            let cameras = FaceTracker.availableCameras().count
            view.message = "Round \(round + 1) of \(self.distanceInstructions.count): \(self.distanceInstructions[round])\n"
                + (round == 0 ? "Next: closer to the screen, then farther back than normal.\n" : "")
                + "Camera: \(self.tracker.cameraName) (\(face))\(cameras > 1 && !self.running ? "   C: switch camera" : "")\n"
                + "When an area lights up, look at it the way you normally would while working.\nSpace: start   Esc: cancel"
            view.needsDisplay = true
        }
        update()
        introTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { _ in update() }
    }

    private func endIntro() {
        introTimer?.invalidate(); introTimer = nil
        cameraPreview?.removeFromSuperview(); cameraPreview = nil
        views.first?.1.message = ""
    }

    private func switchCamera() {
        let cameras = FaceTracker.availableCameras()
        guard cameras.count > 1 else { return }
        let current = cameras.firstIndex { $0.uniqueID == tracker.cameraID } ?? -1
        tracker.selectCamera(uniqueID: cameras[(current + 1) % cameras.count].uniqueID) { _ in }
    }

    private func handleKey(_ event: NSEvent) {
        switch event.keyCode {
        case 53: finish(nil, "Calibration cancelled")
        case 8 where !running: switchCamera()
        case 49 where awaitingRound:
            guard tracker.isFaceVisible else { NSSound.beep(); return }
            running = true
            awaitingRound = false
            endIntro()
            showStep()
        default: break
        }
    }

    private func showStep() {
        guard !windows.isEmpty else { return }
        guard step < sequence.count else {
            do {
                var model = try ZoneModel.fit(rounds: grouped, zones: zones)
                model.cameraID = tracker.cameraID
                return finish(model, "Calibrated at three seating distances")
            } catch {
                return finish(nil, "Calibration failed: \(error.localizedDescription)")
            }
        }
        let zone = sequence[step], current = step
        let generation = self.generation
        highlight(zone, collecting: false)
        DispatchQueue.main.asyncAfter(deadline: .now() + settleSeconds) { [weak self] in
            guard let self, self.generation == generation, self.step == current, !self.windows.isEmpty else { return }
            let start = ProcessInfo.processInfo.systemUptime
            self.highlight(zone, collecting: true)
            DispatchQueue.main.asyncAfter(deadline: .now() + self.collectSeconds) { [weak self] in
                guard let self, self.generation == generation, self.step == current, !self.windows.isEmpty else { return }
                let samples = self.tracker.samples(from: start, to: ProcessInfo.processInfo.systemUptime).map(\.features)
                guard samples.count >= 10 else {
                    return self.finish(nil, "Calibration failed: face/eyes not detected often enough for \(self.zones[zone].1)")
                }
                self.grouped[current / self.zones.count][zone] = samples
                self.step += 1
                if self.step < self.sequence.count && self.step.isMultiple(of: self.zones.count) {
                    self.showIntro()
                } else {
                    self.showStep()
                }
            }
        }
    }

    private func highlight(_ zone: Int, collecting: Bool) {
        let rect = zones[zone].0
        for (screen, view) in views {
            let q = screen.quartzFrame
            let local = rect.intersection(q)
            view.highlight = local.isNull ? nil
                : CGRect(x: local.minX - q.minX, y: screen.frame.height - (local.maxY - q.minY), width: local.width, height: local.height)
            view.collecting = collecting
            view.needsDisplay = true
        }
    }

    private func finish(_ model: ZoneModel?, _ message: String) {
        generation += 1
        awaitingRound = false
        running = false
        endIntro()
        windows.forEach { $0.orderOut(nil) }
        windows = []; views = []
        completion?(model, message)
        completion = nil
    }
}

/// Click-through outline around the zone you're currently facing. Only for checking the
/// classifier; it never moves the cursor or focuses anything.
final class ZonePreview {
    private var window: NSWindow?
    private var timer: Timer?

    var isVisible: Bool { window != nil }

    func show(zone: @escaping () -> CGRect?) {
        hide()
        let window = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.level = .statusBar
        window.collectionBehavior = [.canJoinAllSpaces, .stationary]
        let outline = NSView()
        outline.wantsLayer = true
        outline.layer?.borderWidth = 6
        outline.layer?.borderColor = NSColor.systemOrange.cgColor
        window.contentView = outline
        self.window = window

        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 15, repeats: true) { [weak self] _ in
            guard let window = self?.window else { return }
            guard let r = zone() else { window.orderOut(nil); return }
            let frame = CGRect(x: r.minX, y: primaryHeight - r.maxY, width: r.width, height: r.height)
            if window.frame != frame { window.setFrame(frame, display: true) }
            window.orderFrontRegardless()
        }
    }

    func hide() {
        timer?.invalidate(); timer = nil
        window?.orderOut(nil); window = nil
    }
}
