import AppKit
import ApplicationServices

/// What fires a warp: a mouse button other than left/right, or a key with optional modifiers.
struct TriggerSpec: Equatable {
    enum Kind: String { case mouse, key }
    var kind: Kind
    /// Quartz button number (zero-based: 2 = middle) or virtual key code.
    var code: Int64
    var modifiers: UInt64
    var label: String

    static let relevantModifiers: CGEventFlags = [.maskCommand, .maskAlternate, .maskControl, .maskShift]

    static func load(defaults d: UserDefaults = .standard) -> TriggerSpec {
        return TriggerSpec(kind: Kind(rawValue: d.string(forKey: "triggerKind") ?? "") ?? .mouse,
                           code: Int64(d.integer(forKey: "triggerButton")),
                           modifiers: UInt64(d.integer(forKey: "triggerModifiers")),
                           label: d.string(forKey: "triggerLabel") ?? "Mouse button \(d.integer(forKey: "triggerButton") + 1)")
    }

    func save() {
        let d = UserDefaults.standard
        d.set(kind.rawValue, forKey: "triggerKind")
        d.set(Int(code), forKey: "triggerButton")
        d.set(Int(modifiers), forKey: "triggerModifiers")
        d.set(label, forKey: "triggerLabel")
    }

    static func keyLabel(_ event: CGEvent) -> String {
        let flags = event.flags
        var s = ""
        if flags.contains(.maskControl) { s += "⌃" }
        if flags.contains(.maskAlternate) { s += "⌥" }
        if flags.contains(.maskShift) { s += "⇧" }
        if flags.contains(.maskCommand) { s += "⌘" }
        let code = event.getIntegerValueField(.keyboardEventKeycode)
        let functionKeys: [Int64: String] = [122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6", 98: "F7", 100: "F8",
                                             101: "F9", 109: "F10", 103: "F11", 111: "F12", 105: "F13", 107: "F14", 113: "F15",
                                             106: "F16", 64: "F17", 79: "F18", 80: "F19", 49: "Space", 36: "Return", 48: "Tab"]
        let name = functionKeys[code]
            ?? NSEvent(cgEvent: event)?.charactersIgnoringModifiers?.uppercased()
            ?? "key \(code)"
        return s + name
    }
}

/// Intercepts the configured trigger with a Quartz event tap.
/// The trigger event is swallowed so apps never see it.
final class MouseTrigger {
    var spec = TriggerSpec.load()
    var isEnabled = true
    var onTrigger: (() -> Void)?
    var isActive: Bool { tap.map { CGEvent.tapIsEnabled(tap: $0) } ?? false }

    private var tap: CFMachPort?
    private var recording: ((TriggerSpec?) -> Void)?
    private var swallowedKeyDown = false

    static func hasAccessibilityPermission(prompt: Bool) -> Bool {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: prompt] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    /// Captures the next non-left/right mouse button or key press as the new trigger. Esc cancels.
    func record(_ completion: @escaping (TriggerSpec?) -> Void) {
        recording = completion
    }

    func cancelRecording() {
        recording = nil
    }

    /// Returns false when macOS refuses the tap, which means Accessibility is not granted yet.
    func start() -> Bool {
        if tap != nil { return true }
        let types: [CGEventType] = [.otherMouseDown, .otherMouseUp, .keyDown, .keyUp]
        let mask = types.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        let callback: CGEventTapCallBack = { _, type, event, refcon in
            guard let refcon else { return Unmanaged.passUnretained(event) }
            let trigger = Unmanaged<MouseTrigger>.fromOpaque(refcon).takeUnretainedValue()
            return trigger.handle(type: type, event: event)
        }
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap,
                                          place: .headInsertEventTap,
                                          options: .defaultTap,
                                          eventsOfInterest: mask,
                                          callback: callback,
                                          userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return false }
        self.tap = tap
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        return true
    }

    private func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        let isDown = type == .otherMouseDown || type == .keyDown
        let isKey = type == .keyDown || type == .keyUp
        let code = event.getIntegerValueField(isKey ? .keyboardEventKeycode : .mouseEventButtonNumber)
        let modifiers = event.flags.intersection(TriggerSpec.relevantModifiers).rawValue

        if let done = recording {
            guard isDown else { return nil }
            if isKey && event.getIntegerValueField(.keyboardEventAutorepeat) != 0 { return nil }
            recording = nil
            let spec: TriggerSpec? = (isKey && code == 53 && modifiers == 0) ? nil
                : isKey ? TriggerSpec(kind: .key, code: code, modifiers: modifiers, label: TriggerSpec.keyLabel(event))
                        : TriggerSpec(kind: .mouse, code: code, modifiers: 0, label: "Mouse button \(code + 1)")
            DispatchQueue.main.async { done(spec) }
            return nil
        }

        var matches = (isKey ? spec.kind == .key : spec.kind == .mouse) && code == spec.code
        if isKey {
            // Only swallow a key-up when its key-down was ours, so other shortcuts on the same key keep working.
            if isDown { matches = matches && modifiers == spec.modifiers; swallowedKeyDown = matches && isEnabled }
            else { matches = matches && swallowedKeyDown; swallowedKeyDown = false }
        }
        guard isEnabled || (isKey && !isDown && matches), matches else { return Unmanaged.passUnretained(event) }
        if isDown && !(isKey && event.getIntegerValueField(.keyboardEventAutorepeat) != 0) {
            DispatchQueue.main.async { [weak self] in self?.onTrigger?() }
        }
        return nil
    }

    /// Moves the cursor without clicking.
    static func warp(to point: CGPoint) {
        CGEventSource(stateID: .combinedSessionState)?.localEventsSuppressionInterval = 0
        CGWarpMouseCursorPosition(point)
        CGAssociateMouseAndMouseCursorPosition(1)
        // A synthetic move event makes apps update hover state at the new position.
        CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left)?
            .post(tap: .cghidEventTap)
    }
}
