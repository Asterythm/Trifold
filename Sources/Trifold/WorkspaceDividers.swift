import AppKit
import ApplicationServices

/// Hit testing uses WindowServer coordinates. The guide is the only AppKit window
/// and ignores mouse events, so dragging never takes focus from either app.
final class WorkspaceDividers: NSObject {
    private struct Drag {
        let index: Int
        let left: CGRect
        let right: CGRect
        let down: CGPoint
        var cancelled = false

        func seam(at mouseX: CGFloat) -> CGFloat {
            let desired = (left.maxX + mouseX - down.x).rounded()
            let range = WindowLayout.dividerRange(left: left, right: right)
            return max(range.lowerBound, min(desired, range.upperBound))
        }
    }

    private let frames: () -> [CGRect]
    private let canDrag: (Int, CGPoint) -> Bool
    private let move: (Int, CGFloat) -> Void
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var cachedFrames: [CGRect] = []
    private var drag: Drag?
    private var guide: NSPanel?
    private var lastHoverCheck: TimeInterval = 0

    init(frames: @escaping () -> [CGRect], canDrag: @escaping (Int, CGPoint) -> Bool,
         move: @escaping (Int, CGFloat) -> Void) {
        self.frames = frames
        self.canDrag = canDrag
        self.move = move
        super.init()
    }

    @discardableResult
    func start() -> Bool {
        if let tap, CGEvent.tapIsEnabled(tap: tap) { return true }
        stop()
        let types: [CGEventType] = [.mouseMoved, .leftMouseDown, .leftMouseDragged, .leftMouseUp]
        let mask = types.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        let callback: CGEventTapCallBack = { _, type, event, context in
            guard let context else { return Unmanaged.passUnretained(event) }
            let owner = Unmanaged<WorkspaceDividers>.fromOpaque(context).takeUnretainedValue()
            return owner.consume(type, event) ? nil : Unmanaged.passUnretained(event)
        }
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
                                          options: .defaultTap, eventsOfInterest: mask, callback: callback,
                                          userInfo: Unmanaged.passUnretained(self).toOpaque()),
              let source = CFMachPortCreateRunLoopSource(nil, tap, 0) else { return false }
        self.tap = tap
        self.source = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        guard CGEvent.tapIsEnabled(tap: tap) else { stop(); return false }

        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didActivateApplicationNotification, NSWorkspace.activeSpaceDidChangeNotification] {
            workspace.addObserver(self, selector: #selector(contextChanged(_:)), name: name, object: nil)
        }
        NotificationCenter.default.addObserver(self, selector: #selector(contextChanged(_:)),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
        cachedFrames = frames()
        return true
    }

    func stop() {
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        NotificationCenter.default.removeObserver(self)
        if let tap { CGEvent.tapEnable(tap: tap, enable: false) }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        if let tap { CFMachPortInvalidate(tap) }
        tap = nil
        source = nil
        drag = nil
        cachedFrames = []
        guide?.orderOut(nil)
    }

    @objc private func contextChanged(_ notification: Notification) {
        refreshFrames()
    }

    func refreshFrames() {
        drag?.cancelled = true
        guide?.orderOut(nil)
        cachedFrames = frames()
        lastHoverCheck = 0
    }

    private func hit(_ point: CGPoint, in columns: [CGRect]) -> Drag? {
        for (i, pair) in zip(columns, columns.dropFirst()).enumerated() {
            let (left, right) = pair
            guard abs(left.maxX - right.minX) <= 2, abs(point.x - left.maxX) <= 5,
                  point.y > max(left.minY, right.minY) + 4,
                  point.y < min(left.maxY, right.maxY) - 4 else { continue }
            return Drag(index: i, left: left, right: right, down: point)
        }
        return nil
    }

    private func consume(_ type: CGEventType, _ event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            drag = nil
            guide?.orderOut(nil)
            if type == .tapDisabledByTimeout, let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return false
        }
        let point = event.location
        switch type {
        case .mouseMoved:
            guard let candidate = hit(point, in: cachedFrames), unmodified(event) else {
                if guide?.isVisible == true { guide?.orderOut(nil) }
                lastHoverCheck = 0
                return false
            }
            // Most pointer motion only checks two cached rectangles. Recheck
            // actual window coverage when hovering over a seam and on every down.
            let now = ProcessInfo.processInfo.systemUptime
            guard now - lastHoverCheck >= 0.12 else { return false }
            lastHoverCheck = now
            if canDrag(candidate.index, point) {
                showGuide(candidate, at: candidate.left.maxX, hovering: true)
            } else { guide?.orderOut(nil) }
            return false
        case .leftMouseDown:
            guide?.orderOut(nil)
            guard unmodified(event) else { return false }
            cachedFrames = frames()
            guard let candidate = hit(point, in: cachedFrames),
                  canDrag(candidate.index, point) else { return false }
            drag = candidate
            showGuide(candidate, at: candidate.left.maxX, hovering: false)
            return true
        case .leftMouseDragged:
            guard let drag else { return false }
            if !drag.cancelled { showGuide(drag, at: drag.seam(at: point.x), hovering: false) }
            return true
        case .leftMouseUp:
            guard let drag else { return false }
            self.drag = nil
            guide?.orderOut(nil)
            let x = drag.seam(at: point.x)
            if !drag.cancelled, abs(x - drag.left.maxX) >= 2, let tap {
                // AX resizing can take several frames. Return the mouse-up before
                // committing, and discard gestures from a retired arrangement.
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.tap === tap, self.canDrag(drag.index, drag.down) else { return }
                    self.move(drag.index, x)
                    self.cachedFrames = self.frames()
                }
            }
            return true
        default:
            return false
        }
    }

    private func unmodified(_ event: CGEvent) -> Bool {
        event.flags.intersection([.maskCommand, .maskControl, .maskAlternate, .maskShift]).isEmpty
    }

    private func showGuide(_ drag: Drag, at x: CGFloat, hovering: Bool) {
        guard let top = NSScreen.screens.first?.frame.maxY else { return }
        let panel: NSPanel
        if let guide { panel = guide }
        else {
            panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
            panel.isOpaque = false
            panel.hasShadow = true
            panel.ignoresMouseEvents = true
            panel.hidesOnDeactivate = false
            panel.collectionBehavior = [.transient, .ignoresCycle]
            panel.level = .floating
            panel.animationBehavior = .none
            panel.backgroundColor = .clear
            let pill = NSView()
            pill.wantsLayer = true
            pill.layer?.cornerCurve = .continuous
            panel.contentView = pill
            guide = panel
        }
        let minY = max(drag.left.minY, drag.right.minY)
        let maxY = min(drag.left.maxY, drag.right.maxY)
        let width: CGFloat = hovering ? 5 : 3
        let height = hovering ? min(48, maxY - minY) : maxY - minY
        let y = hovering ? min(maxY - height, max(minY, drag.down.y - height / 2)) : minY
        panel.setFrame(CGRect(x: x - width / 2, y: top - y - height, width: width, height: height), display: true)
        if let bar = panel.contentView {
            bar.wantsLayer = true
            bar.layer?.cornerRadius = width / 2
            bar.layer?.cornerCurve = .continuous
            bar.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(hovering ? 0.88 : 1.0).cgColor
            bar.layer?.borderWidth = hovering ? 0.5 : 0
            bar.layer?.borderColor = hovering ? NSColor.white.withAlphaComponent(0.45).cgColor : nil
        }
        if !panel.isVisible { panel.orderFrontRegardless() }
    }

    deinit { stop() }
}
