import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let tracker = FaceTracker()
    private lazy var trigger = MouseTrigger()
    private lazy var calibration = CalibrationController(tracker: tracker)
    private let preview = ZonePreview()
    private var model: ZoneModel?

    private var statusItem: NSStatusItem!
    private var cameraError: String?
    private var lastMessage = ""
    private var permissionTimer: Timer?

    /// How much recent tracking to aggregate when the trigger fires.
    private let triggerWindowSeconds = 0.3

    func applicationDidFinishLaunching(_ notification: Notification) {
        Self.migrateGazeWarpSettings()
        model = ZoneModel.load()
        UserDefaults.standard.register(defaults: ["triggerButton": 2, "enabled": true])
        trigger.isEnabled = UserDefaults.standard.bool(forKey: "enabled")
        trigger.onTrigger = { [weak self] in self?.focusZone() }

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "person.fill.viewfinder", accessibilityDescription: "HeadWarp")
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu

        tracker.start { [weak self] error in self?.cameraError = error }

        if !trigger.start() {
            _ = MouseTrigger.hasAccessibilityPermission(prompt: true)
            permissionTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] timer in
                if self?.trigger.start() == true { timer.invalidate() }
            }
        }

        if model == nil {
            lastMessage = "Not calibrated yet"
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.calibrate() }
        }
    }

    /// The app used to be GazeWarp under another bundle ID. Copy its settings once so the trigger,
    /// camera choice, calibration, and sensitivity survive the rename.
    static func migrateGazeWarpSettings(
        defaults: UserDefaults = .standard,
        legacyDomain: String = "com.victorp13.GazeWarp",
        destinationDomain: String = "com.victorp13.HeadWarp"
    ) {
        guard !defaults.bool(forKey: "migratedFromGazeWarp") else { return }
        let keys: Set<String> = [
            "cameraID", "enabled", "triggerKind", "triggerButton", "triggerModifiers",
            "triggerLabel", "zoneModel", "gazeModel"
        ]
        let existing = defaults.persistentDomain(forName: destinationDomain) ?? [:]
        for (key, value) in defaults.persistentDomain(forName: legacyDomain) ?? [:]
        where (keys.contains(key) || key.hasPrefix("zoneFavor.")) && existing[key] == nil {
            defaults.set(value, forKey: key)
        }
        defaults.set(true, forKey: "migratedFromGazeWarp")
    }

    // MARK: - Trigger

    private func focusZone() {
        guard let model else { lastMessage = "Press ignored: not calibrated"; NSSound.beep(); return }
        guard model.cameraID == nil || model.cameraID == tracker.cameraID else {
            lastMessage = "Press ignored: calibrated with another camera"
            NSSound.beep()
            return
        }
        guard let zone = currentZone(model) else {
            lastMessage = "Press ignored: no face in the last frames"
            NSSound.beep()
            return
        }
        MouseTrigger.warp(to: WindowFocus.focus(in: model.rects[zone]))
        lastMessage = "Last zone: \(model.names[zone])"
    }

    private func currentZone(_ model: ZoneModel) -> Int? {
        model.classify(tracker.recentSamples(within: triggerWindowSeconds), favor: favorLevels(model))
    }

    // MARK: - Menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        menu.addItem(info("Camera: \(cameraError ?? tracker.cameraName)"))
        menu.addItem(info("Face: \(tracker.isFaceVisible ? "detected" : "not detected")"))
        menu.addItem(info("Accessibility: \(MouseTrigger.hasAccessibilityPermission(prompt: false) ? "granted" : "NOT granted")"))
        menu.addItem(info("Trigger hook: \(trigger.isActive ? "active" : "inactive (grant Accessibility, then relaunch)")"))
        if let model {
            var warnings: [String] = []
            if model.cameraID != nil && model.cameraID != tracker.cameraID { warnings.append("other camera") }
            if !model.matchesCurrentDisplays { warnings.append("displays changed") }
            menu.addItem(info("Zones: \(model.names.joined(separator: ", "))"))
            menu.addItem(info(model.distanceCentroids == nil
                              ? "Seating distance: recalibrate to adapt"
                              : "Seating distance: calibrated"))
            if !warnings.isEmpty { menu.addItem(info("Recalibrate: \(warnings.joined(separator: ", "))")) }
        } else {
            menu.addItem(info("Not calibrated"))
        }
        if !lastMessage.isEmpty { menu.addItem(info(lastMessage)) }
        menu.addItem(.separator())

        let enabled = NSMenuItem(title: "Enabled (trigger: \(trigger.spec.label))", action: #selector(toggleEnabled), keyEquivalent: "")
        enabled.state = trigger.isEnabled ? .on : .off
        enabled.target = self
        menu.addItem(enabled)

        let setTrigger = NSMenuItem(title: "Set trigger…", action: #selector(recordTrigger), keyEquivalent: "")
        setTrigger.target = self
        menu.addItem(setTrigger)
        menu.addItem(.separator())

        let cameraMenu = NSMenu()
        for device in FaceTracker.availableCameras() {
            let item = NSMenuItem(title: device.localizedName, action: #selector(selectCamera(_:)), keyEquivalent: "")
            item.representedObject = device.uniqueID
            item.state = device.uniqueID == tracker.cameraID ? .on : .off
            item.target = self
            cameraMenu.addItem(item)
        }
        let cameraItem = NSMenuItem(title: "Camera", action: nil, keyEquivalent: "")
        cameraItem.submenu = cameraMenu
        menu.addItem(cameraItem)

        let calibrate = NSMenuItem(title: "Calibrate (3 distances)", action: #selector(calibrate), keyEquivalent: "")
        calibrate.target = self
        menu.addItem(calibrate)

        if let model {
            let sensitivityMenu = NSMenu()
            for (i, name) in model.names.enumerated() {
                let levels = NSMenu()
                let current = favorLevels(model)[i]
                for (level, title) in ZoneModel.favorTitles.enumerated() {
                    let item = NSMenuItem(title: title, action: #selector(setFavor(_:)), keyEquivalent: "")
                    item.representedObject = [name, level] as [Any]
                    item.state = level == current ? .on : .off
                    item.target = self
                    levels.addItem(item)
                }
                let zoneItem = NSMenuItem(title: name, action: nil, keyEquivalent: "")
                zoneItem.submenu = levels
                sensitivityMenu.addItem(zoneItem)
            }
            let sensitivityItem = NSMenuItem(title: "Zone sensitivity", action: nil, keyEquivalent: "")
            sensitivityItem.submenu = sensitivityMenu
            menu.addItem(sensitivityItem)
        }

        let previewItem = NSMenuItem(title: "Show zone preview", action: #selector(togglePreview), keyEquivalent: "")
        previewItem.state = preview.isVisible ? .on : .off
        previewItem.target = self
        previewItem.isEnabled = model != nil
        menu.addItem(previewItem)

        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit HeadWarp", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    }

    private func info(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    @objc private func toggleEnabled() {
        trigger.isEnabled.toggle()
        UserDefaults.standard.set(trigger.isEnabled, forKey: "enabled")
    }

    @objc private func selectCamera(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String, id != tracker.cameraID else { return }
        tracker.selectCamera(uniqueID: id) { [weak self] error in
            guard let self else { return }
            self.cameraError = error
            if error == nil, let model = self.model, model.cameraID != id {
                self.lastMessage = "Camera changed: recalibrate"
            }
        }
    }

    private func favorLevels(_ model: ZoneModel) -> [Int] {
        model.names.map { UserDefaults.standard.integer(forKey: "zoneFavor.\($0)") }
    }

    @objc private func setFavor(_ sender: NSMenuItem) {
        guard let pair = sender.representedObject as? [Any], let name = pair[0] as? String, let level = pair[1] as? Int else { return }
        UserDefaults.standard.set(level, forKey: "zoneFavor.\(name)")
    }

    @objc private func calibrate() {
        preview.hide()
        trigger.isEnabled = false
        calibration.start { [weak self] newModel, message in
            guard let self else { return }
            if let newModel {
                self.model = newModel
                newModel.save()
            }
            self.lastMessage = message
            self.trigger.isEnabled = UserDefaults.standard.bool(forKey: "enabled")
        }
    }

    @objc private func togglePreview() {
        if preview.isVisible { return preview.hide() }
        preview.show { [weak self] in
            guard let self, let model = self.model else { return nil }
            return self.currentZone(model).map { model.rects[$0] }
        }
    }

    private var recordPanel: NSPanel?

    @objc private func recordTrigger() {
        guard trigger.isActive else {
            lastMessage = "Grant Accessibility first; the trigger hook is not active"
            _ = MouseTrigger.hasAccessibilityPermission(prompt: true)
            return
        }
        let label = NSTextField(labelWithString: "Press the mouse button or key combination to use as trigger.\nLeft and right click are ignored. Esc cancels.")
        label.alignment = .center
        label.font = .systemFont(ofSize: 15, weight: .medium)
        label.sizeToFit()
        let size = CGSize(width: label.frame.width + 60, height: label.frame.height + 50)
        let panel = NSPanel(contentRect: CGRect(origin: .zero, size: size), styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.title = "HeadWarp trigger"
        panel.level = .floating
        label.frame.origin = CGPoint(x: 30, y: 25)
        panel.contentView?.addSubview(label)
        panel.center()
        panel.orderFrontRegardless()
        recordPanel = panel

        trigger.record { [weak self] spec in
            guard let self else { return }
            self.recordPanel?.orderOut(nil)
            self.recordPanel = nil
            guard let spec else { self.lastMessage = "Trigger unchanged"; return }
            self.trigger.spec = spec
            spec.save()
            self.lastMessage = "Trigger set to \(spec.label)"
        }
    }
}
