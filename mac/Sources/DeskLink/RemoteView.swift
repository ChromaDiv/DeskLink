import AppKit
import Combine

/// The remote screen: draws it, and turns this Mac's mouse, trackpad and keyboard into the remote one's.
/// The pointer is drawn here, by the Mac, so it moves without any network delay.
final class RemoteView: NSView {
    let s: Session
    private var cursor = NSCursor.arrow
    private var pointer = CGPoint(x: 0.5, y: 0.5) // 0…1 in the view; steers a picture larger than the window
    private var scroll = CGPoint.zero
    private var monitor: Any?
    private var tap: CFMachPort?
    private var watching: Set<AnyCancellable> = []
    private var resizeSoon: DispatchWorkItem?
    var onDrop: (([URL]) -> Void)?

    init(_ s: Session) {
        self.s = s
        super.init(frame: .zero)
        layer = s.canvas.layer
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        registerForDraggedTypes([.fileURL])
        s.onCursor = { [weak self] in self?.cursor = $0 ?? .arrow; self?.refreshCursor() }
        s.$size.sink { [weak self] _ in DispatchQueue.main.async { self?.place() } }.store(in: &watching)
        s.$prefs.map { [$0.mode.rawValue, "\($0.retina)"] }.removeDuplicates().sink { [weak self] _ in DispatchQueue.main.async { self?.place(); self?.matchSize() } }.store(in: &watching)
        s.$prefs.map(\.systemShortcuts).removeDuplicates().sink { [weak self] on in DispatchQueue.main.async { self?.captureSystem(on) } }.store(in: &watching)
        // Keys come through here before menus see them, so ⌘ shortcuts can reach the remote computer.
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { [weak self] e in
            guard let self, self.active, self.key(e) else { return e }
            return nil
        }
    }
    required init?(coder: NSCoder) { fatalError() }

    func tearDown() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        captureSystem(false)
    }

    private var active: Bool { NSApp.isActive && window?.isKeyWindow == true && window?.firstResponder === self && window?.attachedSheet == nil }

    // MARK: Picture

    private(set) var picture = CGRect.zero // in view points, top-left origin

    override var isFlipped: Bool { true }
    override func setFrameSize(_ n: NSSize) { super.setFrameSize(n); place(); matchSize() }
    override func viewDidChangeBackingProperties() { super.viewDidChangeBackingProperties(); place(); matchSize() }

    func place() {
        guard bounds.width > 1, bounds.height > 1 else { return }
        let scale = window?.backingScaleFactor ?? 2, r = s.size
        let k = s.prefs.mode == .actual ? 1 : min(bounds.width / r.width, bounds.height / r.height)
        let w = r.width * k, h = r.height * k
        func at(_ view: CGFloat, _ pic: CGFloat, _ p: CGFloat) -> CGFloat { // centred, or following the pointer when larger
            (((view - pic) * (pic > view ? min(max(p, 0), 1) : 0.5)) * scale).rounded() / scale
        }
        picture = CGRect(x: at(bounds.width, w, pointer.x), y: at(bounds.height, h, pointer.y), width: w, height: h)
        s.pictureScale = k
        s.canvas.layout(view: bounds.size, scale: scale, picture: picture)
    }

    /// In "match window" mode the remote desktop takes the window's size, once it stops changing.
    func matchSize() {
        guard s.prefs.mode == .match, s.hello?.anySize == true, s.state == .live, bounds.width >= 320 else { return }
        let k = s.prefs.retina ? window?.backingScaleFactor ?? 2 : 1
        let w = Int(bounds.width * k), h = Int(bounds.height * k)
        guard CGSize(width: w, height: h) != s.size else { return }
        resizeSoon?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.s.requestSize(w, h) }
        resizeSoon = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: work)
    }

    // MARK: Pointer

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func updateTrackingAreas() {
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .cursorUpdate, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
        super.updateTrackingAreas()
    }
    override func cursorUpdate(with e: NSEvent) { (s.prefs.viewOnly || s.state != .live ? NSCursor.arrow : cursor).set() }
    private func refreshCursor() {
        guard let w = window, w.isKeyWindow, !s.prefs.viewOnly,
              hitTest(superview?.convert(w.mouseLocationOutsideOfEventStream, from: nil) ?? .zero) === self else { return }
        cursor.set()
    }

    private func move(_ e: NSEvent) {
        let p = convert(e.locationInWindow, from: nil)
        pointer = CGPoint(x: p.x / bounds.width, y: p.y / bounds.height)
        if s.prefs.mode == .actual, picture.width > bounds.width || picture.height > bounds.height { place() }
        guard !s.prefs.viewOnly else { return }
        func at(_ v: CGFloat, _ o: CGFloat, _ len: CGFloat, _ n: CGFloat) -> Int { Int(min(max((v - o) / len * n, 0), n - 1)) }
        s.send(packet("m", be16(at(p.x, picture.minX, picture.width, s.size.width)) + be16(at(p.y, picture.minY, picture.height, s.size.height))))
    }
    private func press(_ b: UInt8, _ on: Bool, _ e: NSEvent) {
        if on { window?.makeFirstResponder(self) }
        move(e)
        if !s.prefs.viewOnly { s.send(packet("b", [b, on ? 1 : 0])) }
    }
    private func other(_ e: NSEvent) -> UInt8 { [2: 2, 3: 8, 4: 9][e.buttonNumber] ?? 2 }

    override func mouseMoved(with e: NSEvent) { move(e) }
    override func mouseDragged(with e: NSEvent) { move(e) }
    override func rightMouseDragged(with e: NSEvent) { move(e) }
    override func otherMouseDragged(with e: NSEvent) { move(e) }
    override func mouseDown(with e: NSEvent) { press(1, true, e) }
    override func mouseUp(with e: NSEvent) { press(1, false, e) }
    override func rightMouseDown(with e: NSEvent) { press(3, true, e) }
    override func rightMouseUp(with e: NSEvent) { press(3, false, e) }
    override func otherMouseDown(with e: NSEvent) { press(other(e), true, e) }
    override func otherMouseUp(with e: NSEvent) { press(other(e), false, e) }

    override func scrollWheel(with e: NSEvent) {
        guard !s.prefs.viewOnly else { return }
        let k: CGFloat = e.hasPreciseScrollingDeltas ? 1.0 / 16 : 1 // a trackpad reports points, a wheel clicks
        scroll.x += e.scrollingDeltaX * k; scroll.y += e.scrollingDeltaY * k
        let dx = Int(scroll.x), dy = Int(scroll.y)
        guard dx != 0 || dy != 0 else { return }
        scroll.x -= CGFloat(dx); scroll.y -= CGFloat(dy)
        s.send(packet("w", be16(dx) + be16(dy)))
    }

    // MARK: Keyboard

    /// True when the event was for the remote computer. ⌃⌥ combinations stay here: they are DeskLink's own.
    func key(_ e: NSEvent) -> Bool {
        guard s.state == .live, !s.prefs.viewOnly else { return false }
        let mods = e.modifierFlags
        if e.type != .flagsChanged, mods.contains([.control, .option]), !mods.contains(.command) { return false }
        if e.type == .keyDown, mods.contains(.command), !s.prefs.sendShortcuts { return false }
        guard var code = xKeycode[e.keyCode] else { return true }
        if s.prefs.commandIsControl { if e.keyCode == 55 { code = 37 } else if e.keyCode == 54 { code = 105 } }
        switch e.type {
        case .keyDown:
            if e.isARepeat { return true } // the remote keyboard repeats by itself
            if mods.contains(.command) { s.syncClipboard() } // so ⌘V pastes what was just copied
            s.send(packet("k", be16(code) + [1]))
        case .keyUp: s.send(packet("k", be16(code) + [0]))
        case .flagsChanged:
            if e.keyCode == 57 { s.press([code]); return true } // caps lock reports once per toggle
            let bit: [UInt16: UInt] = [59: 0x1, 56: 0x2, 60: 0x4, 55: 0x8, 54: 0x10, 58: 0x20, 61: 0x40, 62: 0x2000]
            guard let b = bit[e.keyCode] else { return true }
            s.send(packet("k", be16(code) + [mods.rawValue & b != 0 ? 1 : 0]))
        default: return false
        }
        return true
    }

    /// ⌘Tab, ⌘Space and the like go to the remote computer too. macOS requires Accessibility access for this.
    private func captureSystem(_ on: Bool) {
        if let tap { CGEvent.tapEnable(tap: tap, enable: false); CFMachPortInvalidate(tap); self.tap = nil }
        guard on else { return }
        guard AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary) else {
            s.prefs.systemShortcuts = false; s.say("Allow DeskLink under Accessibility, then turn this on again."); return
        }
        let mask: CGEventMask = 1 << CGEventType.keyDown.rawValue | 1 << CGEventType.keyUp.rawValue | 1 << CGEventType.flagsChanged.rawValue
        tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap, eventsOfInterest: mask, callback: { _, type, event, me in
            let v = Unmanaged<RemoteView>.fromOpaque(me!).takeUnretainedValue()
            if type == .tapDisabledByTimeout, let t = v.tap { CGEvent.tapEnable(tap: t, enable: true); return nil }
            guard type != .tapDisabledByUserInput, v.active, let e = NSEvent(cgEvent: event), v.key(e) else { return Unmanaged.passUnretained(event) }
            return nil
        }, userInfo: Unmanaged.passUnretained(self).toOpaque())
        if let tap { CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, tap, 0), .commonModes) }
    }

    // MARK: Files

    override func draggingEntered(_ i: NSDraggingInfo) -> NSDragOperation { .copy }
    override func performDragOperation(_ i: NSDraggingInfo) -> Bool {
        guard let u = i.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !u.isEmpty else { return false }
        onDrop?(u)
        return true
    }
}
