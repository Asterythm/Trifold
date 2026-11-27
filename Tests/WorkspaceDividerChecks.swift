// Run after concatenating with WorkspaceDividers.swift to access the private
// event filter. No test posts events, installs taps or places any real windows.
import AppKit

private final class DividerGuideSpy: NSPanel {
    var shown = false
    var lastFrame = CGRect.zero
    override var isVisible: Bool { shown }
    override func setFrame(_ frameRect: NSRect, display flag: Bool) { lastFrame = frameRect }
    override func orderFrontRegardless() { shown = true }
    override func orderOut(_ sender: Any?) { shown = false }
}

private extension WorkspaceDividers {
    func setTestTap(_ token: CFMachPort?) { tap = token }

    func installTestGuide() -> DividerGuideSpy {
        let panel = DividerGuideSpy(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                                    backing: .buffered, defer: true)
        guide = panel
        return panel
    }

    func simulate(_ type: CGEventType, x: CGFloat, y: CGFloat, flags: CGEventFlags = []) -> Bool {
        let event = CGEvent(source: nil)!
        event.type = type
        event.location = CGPoint(x: x, y: y)
        event.flags = flags
        return consume(type, event)
    }

    func contextChangeForTest() { contextChanged(Notification(name: NSWorkspace.activeSpaceDidChangeNotification)) }
}

private func drainDividerQueue() {
    var done = false
    DispatchQueue.main.async { done = true }
    let deadline = Date().addingTimeInterval(2)
    while !done && Date() < deadline {
        _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.005))
    }
    precondition(done)
}
private func checkDividerInteraction() {
    var accepted = true
    var placements: [(index: Int, x: CGFloat)] = []
    // Synthetic workspace outside the user's screens.
    let screen = CGRect(x: -8000, y: -4000, width: 1500, height: 900)
    var group: [CGRect] = []
    func installColumns(_ count: Int) {
        let width = screen.width / CGFloat(count)
        group = (0..<count).map {
            CGRect(x: screen.minX + CGFloat($0) * width, y: screen.minY, width: width, height: screen.height)
        }
    }

    let dividers = WorkspaceDividers(frames: { group }, canDrag: { _, _ in accepted },
                                    move: { placements.append(($0, $1)) })
    let token = CFMachPortCreate(nil, { _, _, _, _ in }, nil, nil)!
    dividers.setTestTap(token)
    let guide = dividers.installTestGuide()
    defer {
        dividers.setTestTap(nil)
        CFMachPortInvalidate(token)
    }
    var count = 0
    func check(_ value: Bool, _ message: String) {
        precondition(value, message)
        count += 1
    }

    installColumns(2)
    var seam = group[0].maxX
    let y = screen.midY
    check(!dividers.simulate(.leftMouseDown, x: seam - 30, y: y), "leave app interiors alone")
    check(!dividers.simulate(.leftMouseDown, x: seam, y: screen.maxY + 30), "leave clicks beyond seam alone")
    accepted = false
    check(!dividers.simulate(.leftMouseDown, x: seam, y: y), "covered seam passes through")
    accepted = true
    check(!dividers.simulate(.leftMouseDown, x: seam, y: y, flags: .maskControl), "modified click passes through")
    check(!dividers.simulate(.leftMouseUp, x: seam, y: y), "unpaired release passes through")
    check(!dividers.simulate(.mouseMoved, x: seam, y: y), "hover passes through")
    check(guide.shown && abs(guide.lastFrame.midX - seam) < 0.01, "advertise a draggable seam on hover")
    check(dividers.simulate(.leftMouseDown, x: seam, y: y), "two-column handle can start drag")
    check(dividers.simulate(.leftMouseDragged, x: seam + 25, y: y), "first move consumed")
    check(dividers.simulate(.leftMouseDragged, x: seam + 120, y: y), "second move consumed")
    check(placements.isEmpty, "motions are previews")
    check(guide.shown && abs(guide.lastFrame.midX - seam - 120) < 0.01, "preview follows the mouse")
    check(dividers.simulate(.leftMouseUp, x: seam + 120, y: y), "release consumed")
    check(!guide.shown, "preview clears on release")
    check(!dividers.simulate(.leftMouseUp, x: seam + 120, y: y), "no duplicate release")
    drainDividerQueue()
    check(placements.count == 1 && placements[0].index == 0 && placements[0].x == seam + 120,
          "one commit at released boundary")

    installColumns(3)
    seam = group[1].maxX
    check(dividers.simulate(.leftMouseDown, x: seam, y: y), "three-column second divider")
    check(dividers.simulate(.leftMouseDragged, x: seam - 150, y: y), "reverse drag")
    check(dividers.simulate(.leftMouseUp, x: seam - 150, y: y), "three-column release")
    drainDividerQueue()
    check(placements.count == 2 && placements[1].index == 1 && placements[1].x == seam - 150,
          "three-column correct adjacent pair")

    check(dividers.simulate(.leftMouseDown, x: seam, y: y), "begin context-switch cancellation")
    check(dividers.simulate(.leftMouseDragged, x: seam + 100, y: y), "context-switch motion")
    dividers.contextChangeForTest()
    check(!guide.shown, "context change hides preview")
    check(dividers.simulate(.leftMouseUp, x: seam + 100, y: y), "paired release after cancellation")
    drainDividerQueue()
    check(placements.count == 2, "cancelled drag never commits")
    check(dividers.simulate(.leftMouseDown, x: seam, y: y), "begin stop")
    check(dividers.simulate(.leftMouseDragged, x: seam + 75, y: y), "cancelled motion preview")
    // A normal local Mach port is only an identity token for queued callbacks.
    // Never pass it to CGEvent.tapEnable.
    dividers.setTestTap(nil)
    dividers.stop()
    check(!guide.shown, "stop hides preview")
    _ = dividers.simulate(.leftMouseUp, x: seam + 75, y: y)
    drainDividerQueue()
    check(placements.count == 2, "stopped gesture never commits")
    print("\(count) divider input checks passed.")
}

_ = NSApplication.shared.setActivationPolicy(.prohibited)
checkDividerInteraction()
