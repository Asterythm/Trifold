// Concatenate WindowLayout.swift, WorkspaceDividerKeys.swift and this file.
// Every key is passed to the in-process filter. Nothing is posted to macOS.
import AppKit
import Carbon

private extension WorkspaceDividerKeys {
    var nextRepeatDate: Date? { repeatTimer?.fireDate }

    func fireRepeat() {
        let scheduled = repeatTimer
        scheduled?.fire()
        scheduled?.invalidate()
    }

    func setTestTap(_ token: CFMachPort?) { tap = token }

    func changeContext() { contextChanged(Notification(name: NSWorkspace.activeSpaceDidChangeNotification)) }

    func feed(_ type: CGEventType, _ key: Int, _ flags: CGEventFlags = [],
              repeating: Bool = false) -> Bool {
        let event = CGEvent(source: nil)!
        event.type = type
        event.flags = flags
        event.setIntegerValueField(.keyboardEventKeycode, value: Int64(key))
        event.setIntegerValueField(.keyboardEventAutorepeat, value: repeating ? 1 : 0)
        return consume(type, event)
    }
}

private func runQueue(for seconds: TimeInterval) {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
        _ = RunLoop.main.run(mode: .default, before: min(deadline, Date().addingTimeInterval(0.005)))
    }
}

private func testDividerKeys() {
    var checked = 0
    func check(_ value: Bool, _ name: String) {
        precondition(value, name)
        checked += 1
    }

    let display = CGRect(x: -1500, y: 30, width: 1500, height: 900)
    var columns = WindowLayout.columns(in: display, count: 2)
    var focusedColumn: Int? = 0
    var physicalDown = false
    var uptime: TimeInterval = 100
    var calls: [(index: Int, delta: CGFloat)] = []
    var afterNudge: (() -> Void)?
    let keys = WorkspaceDividerKeys(target: { delta in
        focusedColumn.flatMap { WindowLayout.dividerIndex(focusedColumn: $0, count: columns.count, delta: delta) }
    }, nudge: { index, delta in
        calls.append((index, delta))
        let edge = columns[index].maxX + delta
        _ = WindowLayout.resizeDivider(left: columns[index], right: columns[index + 1], to: edge) { side, frame in
            columns[index + side] = frame
            return frame
        }
        afterNudge?()
    }, physicallyHeld: { _ in physicalDown }, now: { uptime })
    let token = CFMachPortCreate(nil, { _, _, _, _ in }, nil, nil)!
    keys.setTestTap(token)
    defer {
        keys.setTestTap(nil)
        CFMachPortInvalidate(token)
    }

    let chord: CGEventFlags = [.maskControl, .maskAlternate]
    let left = kVK_LeftArrow, right = kVK_RightArrow
    for flags: CGEventFlags in [[], .maskAlternate, .maskControl, [.maskControl, .maskAlternate, .maskCommand],
                                [.maskControl, .maskAlternate, .maskShift]] {
        check(!keys.feed(.keyDown, right, flags), "unrelated modifier combination")
        check(!keys.feed(.keyUp, right, flags), "unrelated key-up")
    }
    check(!keys.feed(.keyDown, kVK_DownArrow, chord), "vertical arrows stay with app")
    focusedColumn = nil
    check(!keys.feed(.keyDown, left, chord), "pass through outside the group")
    check(!keys.feed(.keyUp, left), "outside-group release")
    focusedColumn = 0

    var swapID: CGWindowID? = 9
    var swaps: [Bool] = []
    let swapKeys = WorkspaceDividerKeys(target: { _ in nil }, nudge: { _, _ in preconditionFailure("unexpected resize") },
        swapSource: { swapID }, swap: { id, right in precondition(id == 9); swaps.append(right) })
    swapKeys.setTestTap(token)
    let swapChord = chord.union(.maskShift)
    swapKeys.systemOwnsSwap = { _ in true }
    check(!swapKeys.feed(.keyDown, left, swapChord) && !swapKeys.feed(.keyUp, left),
          "OS-registered swap reaches Carbon and is not handled twice")
    swapKeys.systemOwnsSwap = { _ in false }
    for (key, direction) in [(left,false), (right,true)] {
        check(swapKeys.feed(.keyDown, key, swapChord.union(.maskSecondaryFn)), "Shift Control Option arrow captured")
        check(swapKeys.feed(.keyDown, key, swapChord, repeating: true), "physical repeat remains paired")
        check(swapKeys.feed(.keyUp, key), "late release consumed")
        runQueue(for: 0.01)
        check(swaps.last == direction, "captured arrow swaps in its own direction")
    }
    check(swaps.count == 2, "exactly one swap per press")
    check(swapKeys.feed(.keyDown, right, swapChord), "capture before context change")
    swapKeys.changeContext()
    runQueue(for: 0.01)
    check(swaps.count == 2, "stale swap cancels on desktop or app change")
    swapID = nil
    check(!swapKeys.feed(.keyDown, left, swapChord), "unmanaged window keeps its chord")
    swapKeys.setTestTap(nil)

    let equalPair = columns
    check(keys.feed(.keyDown, right, chord.union(.maskSecondaryFn)), "physical laptop arrow")
    check(keys.feed(.keyUp, right), "paired release before queued action")
    check(calls.isEmpty, "geometry writes are deferred")
    runQueue(for: 0.025)
    check(calls.count == 1 && calls[0].delta == 8, "one tap nudges exactly once")
    check(columns[0].maxX == equalPair[0].maxX + 8 && columns[0].maxX == columns[1].minX,
          "both adjacent windows share the moved seam")
    check(!keys.feed(.keyUp, right), "unpaired extra key-up passes through")
    check(keys.feed(.keyDown, left, chord), "tap other direction")
    check(keys.feed(.keyUp, left), "release left")
    runQueue(for: 0.025)
    check(columns == equalPair && calls.last?.delta == -8, "left tap moves exactly eight points back")

    columns = WindowLayout.columns(in: display, count: 3)
    let equalTriple = columns
    focusedColumn = 2
    physicalDown = true
    let downAt = Date()
    check(keys.feed(.keyDown, right, chord), "starting second seam in three panes")
    let downHandled = Date()
    guard let firstRepeatDate = keys.nextRepeatDate else { fatalError("No first repeat scheduled") }
    check(firstRepeatDate >= downAt.addingTimeInterval(0.285) &&
          firstRepeatDate <= downHandled.addingTimeInterval(0.315),
          "hold starts with a 0.30-second delay")
    for _ in 0..<25 { check(keys.feed(.keyDown, right, chord, repeating: true), "system repeats consumed") }
    runQueue(for: 0.035)
    check(calls.count == 3, "system autorepeats did not queue writes")
    let holdStart = uptime
    var speeds: [CGFloat] = []
    for timeSinceDown in [0.30, 0.60, 0.90, 1.40, 2.00, 4.00, 20.00] {
        let before = calls.count
        uptime = holdStart + timeSinceDown
        keys.fireRepeat()
        check(calls.count == before + 1, "each elapsed-time sample produces one write")
        speeds.append(calls.last!.delta)
    }
    let firstRepeat = speeds[0]
    check(firstRepeat >= 8 && firstRepeat < 16, "hold starts gently")
    check(zip(speeds, speeds.dropFirst()).allSatisfy { $0.0 <= $0.1 } &&
          Set(speeds).count >= 4, "repeat speed ramps through intermediate values based on elapsed time")
    check(speeds.allSatisfy { $0 <= 48 } && speeds.suffix(2).allSatisfy { $0 == 48 },
          "long holds stay capped at 48 points even after a long gap")
    check(calls.dropFirst(2).allSatisfy { $0.index == 1 && $0.delta >= 8 && $0.delta <= 48 } &&
          columns[0] == equalTriple[0] && columns[1].maxX == columns[2].minX,
          "second divider moves only adjacent panes")
    // Reverse direction while the first (already accelerated) arrow is held.
    check(keys.feed(.keyDown, left, chord), "reverse while accelerated")
    runQueue(for: 0.015)
    check(calls.last?.delta == -8, "reversal immediately starts with a fine step")
    uptime += 0.30
    keys.fireRepeat()
    check(calls.last?.delta == -firstRepeat, "reversal restarts the ramp at its gentle first step")
    uptime += 20
    keys.fireRepeat()
    check(calls.last?.delta == -48, "left repeats accelerate and cap symmetrically")
    check(keys.feed(.keyUp, right), "formerly repeating arrow has a paired release")
    physicalDown = false
    check(keys.feed(.keyUp, left), "hold release paired")
    check(keys.nextRepeatDate == nil, "release cancels the one-shot timer")
    let afterRelease = calls.count
    runQueue(for: 0.16)
    check(calls.count == afterRelease, "release cancels all further steps")

    physicalDown = true
    check(keys.feed(.keyDown, left, chord), "begin chord for modifier-release test")
    runQueue(for: 0.025)
    check(calls.last?.delta == -8, "re-press starts at tap size after a capped hold")
    uptime += 0.30
    keys.fireRepeat()
    check(calls.last?.delta == -firstRepeat, "re-press repeats from the gentle initial speed")
    _ = keys.feed(.flagsChanged, kVK_Option, .maskControl)
    physicalDown = false
    check(keys.feed(.keyUp, left, .maskControl), "modifier-first release still paired")
    let afterModifiers = calls.count
    runQueue(for: 0.36)
    check(calls.count == afterModifiers, "modifier release prevents repeat")
    check(!keys.feed(.keyDown, right, chord, repeating: true), "stray repeat passes through")

    check(keys.feed(.keyDown, left, chord), "tap before context change")
    keys.changeContext()
    check(keys.feed(.keyUp, left), "retired tap key-up remains paired")
    runQueue(for: 0.025)
    check(calls.count == afterModifiers, "focus change cancels pending action")

    check(keys.feed(.keyDown, right, chord), "tap before leaving workspace")
    focusedColumn = nil
    check(keys.feed(.keyUp, right), "leaving workspace keeps paired release")
    runQueue(for: 0.025)
    check(calls.count == afterModifiers, "lost target never moves windows")

    focusedColumn = 1
    physicalDown = true
    check(keys.feed(.keyDown, left, chord), "first overlapping key")
    check(keys.feed(.keyDown, right, chord), "other physical key")
    check(keys.feed(.keyUp, left), "release of older physical key")
    runQueue(for: 0.025)
    uptime += 0.30
    keys.fireRepeat()
    check(calls.count == afterModifiers + 3 && calls[afterModifiers].index == 0 &&
          calls.dropFirst(afterModifiers + 1).allSatisfy { $0.index == 1 && $0.delta > 0 },
          "latest key owns repeats while both presses register")
    check(keys.feed(.keyUp, right), "release of current repeat key")
    physicalDown = false
    let beforeSlowCall = calls.count
    afterNudge = {
        Thread.sleep(forTimeInterval: 0.4)
        uptime += 0.4
        physicalDown = false
    }
    physicalDown = true
    check(keys.feed(.keyDown, right, chord), "tap with slow AX-equivalent operation")
    runQueue(for: 0.05)
    afterNudge = nil
    runQueue(for: 0.08)
    check(calls.count == beforeSlowCall + 1, "release while AX blocks does not cause repeat backlog")
    check(keys.feed(.keyUp, right), "slow-call release consumed")

    let beforeStop = calls.count
    check(keys.feed(.keyDown, left, chord), "accepted before stop")
    keys.setTestTap(nil)
    keys.stop()
    runQueue(for: 0.025)
    check(calls.count == beforeStop, "retired arrangement cannot move a window")
    keys.setTestTap(token)
    for paneCount in [2, 3] {
        for focus in 0..<paneCount {
            focusedColumn = focus
            for key in [left, right] {
                columns = WindowLayout.columns(in: display, count: paneCount)
                let original = columns
                let before = calls.count
                let expectedDivider = key == left ? max(0, focus - 1) : min(paneCount - 2, focus)
                let expectedDelta: CGFloat = key == left ? -8 : 8
                check(keys.feed(.keyDown, key, chord), "focused arrow accepted")
                check(keys.feed(.keyUp, key), "focused arrow key-up consumed")
                runQueue(for: 0.02)
                check(calls.count == before + 1 && calls.last?.index == expectedDivider &&
                      calls.last?.delta == expectedDelta, "focused column routes the correct directional seam")
                let edge = original[expectedDivider].maxX + expectedDelta
                check(columns[expectedDivider].maxX == edge && columns[expectedDivider + 1].minX == edge,
                      "left and right are physical directions")
                for index in columns.indices where index != expectedDivider && index != expectedDivider + 1 {
                    check(columns[index] == original[index], "farther pane preserved")
                }
            }
        }
    }
    print("\(checked) key-event and geometry checks passed.")
}

testDividerKeys()
