// Concatenate after WorkspaceSwitcher.swift for same-file access to the private
// filter. This test never calls start(), posts an event or enables a global tap.
import Foundation

private extension WorkspaceSwitcher {
    // An ordinary local Mach port is only an identity token for queued callbacks.
    // Never pass this test port to CGEvent.tapEnable.
    func useTestToken(_ token: CFMachPort?) { tap = token }

    func feed(_ type: CGEventType, key: Int = kVK_Tab, flags: CGEventFlags = [],
              repeating: Bool = false) -> Bool {
        let event = CGEvent(source: nil)!
        event.type = type
        event.flags = flags
        event.setIntegerValueField(.keyboardEventKeycode, value: Int64(key))
        event.setIntegerValueField(.keyboardEventAutorepeat, value: repeating ? 1 : 0)
        return shouldConsume(type, event)
    }
}

private func drainMainQueue() {
    var done = false
    DispatchQueue.main.async { done = true }
    let deadline = Date().addingTimeInterval(2)
    while !done && Date() < deadline {
        _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.005))
    }
    precondition(done, "Callback queue did not drain")
}

private func runChecks() {
    var inGroup = true
    var paneCount = 3
    var pane = 0
    var actions: [Bool] = []
    var eligibilityChecks = 0
    var dismissals = 0
    var checked = 0
    let switcher = WorkspaceSwitcher(canCycle: {
        eligibilityChecks += 1
        return inGroup
    }, cycle: { forward in
        actions.append(forward)
        pane = (pane + (forward ? 1 : paneCount - 1)) % paneCount
    }, endPresentation: { dismissals += 1 })
    let token = CFMachPortCreate(nil, { _, _, _, _ in }, nil, nil)!
    switcher.useTestToken(token)
    defer {
        switcher.useTestToken(nil)
        CFMachPortInvalidate(token)
    }

    func check(_ value: Bool, _ message: String) {
        precondition(value, message)
        checked += 1
    }
    let option = CGEventFlags.maskAlternate
    let reverse: CGEventFlags = [.maskAlternate, .maskShift]
    let command = CGEventFlags.maskCommand
    func releaseOption() {
        check(!switcher.feed(.flagsChanged, key: kVK_Option), "Option release always passes through")
    }
    func stroke(_ flags: CGEventFlags) {
        check(switcher.feed(.keyDown, flags: flags), "group owns Tab down")
        check(switcher.feed(.keyUp, flags: flags), "group owns paired Tab up")
    }

    for count in [2, 3] {
        paneCount = count
        pane = 0
        let start = actions.count, closed = dismissals
        stroke(reverse)
        check(pane == 0 && actions.count == start, "focus changes are deferred outside the event callback")
        drainMainQueue()
        check(pane == count - 1 && actions.suffix(1) == [false], "shifted stroke reaches previous pane with wrap-around")
        check(switcher.isPresenting && dismissals == closed, "pane HUD stays visible while Option is down")
        stroke(option)
        drainMainQueue()
        check(pane == 0 && actions.suffix(2) == [false, true], "plain stroke wraps forward inside the same group")
        stroke(option)
        stroke(option)
        stroke(reverse)
        drainMainQueue()
        check(pane == 1 && actions.suffix(3) == [true, true, false], "rapid forward/reverse strokes keep their original directions")
        releaseOption()
        releaseOption()
        check(!switcher.isPresenting && dismissals == closed + 1, "Option release dismisses once and does not move focus")
    }

    for (flags, forward) in [(option, true), (reverse, false)] {
        let before = actions.count
        check(switcher.feed(.keyDown, flags: flags), "quick tap begins")
        check(switcher.feed(.keyDown, flags: forward ? reverse : option, repeating: true), "owned autorepeat remains paired")
        check(switcher.feed(.keyUp), "paired Tab up after Option release")
        check(!switcher.feed(.keyUp), "stray Tab up passes")
        drainMainQueue()
        check(actions.count == before + 1 && actions.last == forward && !switcher.isPresenting,
              "fast tap honors direction once after modifiers lift, without reopening HUD")
    }

    for chord in [option, reverse] {
        inGroup = false
        let before = actions.count, closed = dismissals
        check(!switcher.feed(.keyDown, flags: chord), "both shortcuts pass through outside groups")
        check(!switcher.feed(.keyDown, flags: chord, repeating: true), "outside repeat passes")
        check(!switcher.feed(.keyUp, flags: chord), "outside paired release passes")
        inGroup = true
        check(!switcher.feed(.keyDown, flags: chord), "focus returning mid-native Option hold does not seize native gesture")
        check(!switcher.feed(.keyUp, flags: chord), "continued native release passes")
        releaseOption()
        drainMainQueue()
        check(actions.count == before && dismissals == closed && !switcher.isPresenting, "outside gesture has no HUD or action")
    }

    let commandVariants: [CGEventFlags] = [command, [command, .maskShift], [command, option], [command, option, .maskShift],
        [command, .maskControl], [command, .maskSecondaryFn], [command, .maskHelp], [command, option, .maskControl]]
    let beforeNative = actions, beforeHUD = dismissals
    for groupFocused in [true, false] {
        inGroup = groupFocused
        for flags in commandVariants {
            let beforeQueries = eligibilityChecks
            check(!switcher.feed(.flagsChanged, key: kVK_Command, flags: flags), "native Command down passes")
            check(!switcher.feed(.keyDown, flags: flags), "native Cmd Tab down passes")
            check(!switcher.feed(.keyDown, flags: flags, repeating: true), "native Cmd Tab repeat passes")
            check(!switcher.feed(.keyDown, key: kVK_Escape, flags: flags), "native task switcher Escape down passes")
            check(!switcher.feed(.keyUp, key: kVK_Escape, flags: flags), "native Escape release passes")
            check(!switcher.feed(.keyUp, flags: option), "native Tab release after Command-up passes")
            check(!switcher.feed(.flagsChanged, key: kVK_Command), "native Command-up passes")
            check(eligibilityChecks == beforeQueries, "native Command never queries window eligibility")
        }
    }
    check(actions == beforeNative && dismissals == beforeHUD, "native shortcuts have no pane or HUD effects")

    inGroup = true
    for pending in [option, reverse] {
        for native in [command, [command, option]] {
            let start = actions.count, closed = dismissals
            check(switcher.feed(.keyDown, flags: pending), "start Option gesture and leave Tab physically down")
            let beforeQueries = eligibilityChecks
            check(!switcher.feed(.flagsChanged, key: kVK_Command, flags: native), "Command preempts active Option gesture")
            check(!switcher.feed(.keyDown, flags: native, repeating: true), "native repeat never inherits Option ownership")
            check(!switcher.feed(.keyUp, flags: option), "native Tab release remains unowned after modifier changes")
            releaseOption()
            drainMainQueue()
            check(actions.count == start && dismissals == closed + 1 && eligibilityChecks == beforeQueries,
                  "Command dismisses and cancels pending pane focus without extra queries")
            stroke(pending)
            releaseOption()
            let afterQuick = eligibilityChecks
            check(!switcher.feed(.keyDown, flags: native), "native Cmd Tab can follow an already released Option stroke")
            check(!switcher.feed(.keyUp), "native release after fast Option stroke")
            drainMainQueue()
            check(actions.count == start && eligibilityChecks == afterQuick, "queued focus cannot steal the native Cmd switcher")
        }
    }

    let beforeMask = actions.count
    for flags: CGEventFlags in [[], .maskShift, .maskControl, [option, .maskControl], [option, .maskSecondaryFn],
                                [option, .maskHelp], [option, .maskShift, .maskControl]] {
        check(!switcher.feed(.keyDown, flags: flags), "unrelated modifier combination")
        check(!switcher.feed(.keyDown, flags: flags, repeating: true), "unrelated repeat")
        check(!switcher.feed(.keyUp, flags: flags), "unrelated release")
    }
    check(!switcher.feed(.keyDown, key: kVK_ANSI_W, flags: option), "unrelated Option shortcut")
    check(!switcher.feed(.keyUp, key: kVK_ANSI_W, flags: option), "unrelated Option shortcut release")
    check(!switcher.feed(.keyDown, flags: reverse, repeating: true), "unpaired repeat passes")
    drainMainQueue()
    check(actions.count == beforeMask, "unrelated keys do not move focus")

    for flags in [option, reverse] {
        let before = actions.count
        stroke(flags)
        check(switcher.feed(.keyDown, key: kVK_Escape, flags: option), "Escape cancels managed HUD")
        check(switcher.feed(.keyDown, key: kVK_Escape, flags: option, repeating: true), "managed Escape repeat is paired")
        check(switcher.feed(.keyUp, key: kVK_Escape, flags: option), "managed Escape release is paired")
        check(!switcher.feed(.keyUp, key: kVK_Escape), "extra Escape release passes")
        releaseOption()
        drainMainQueue()
        check(actions.count == before && !switcher.isPresenting, "cancelled HUD does not run stale focus")
        stroke(flags)
        inGroup = false
        drainMainQueue()
        check(actions.count == before, "no pending action after group lost focus")
        releaseOption()
        inGroup = true
        stroke(flags)
        switcher.cancelGesture()
        check(!switcher.feed(.keyDown, flags: flags), "gesture stays native after scope change")
        check(!switcher.feed(.keyUp, flags: flags), "cancelled gesture's fresh Tab-up passes")
        releaseOption()
        drainMainQueue()
        check(actions.count == before, "new Space/group cannot receive an old queued cycle")
    }
    stroke(option)
    drainMainQueue()
    let countBeforeLag = actions.count
    inGroup = false
    stroke(reverse)
    drainMainQueue()
    check(actions.count == countBeforeLag, "An owned gesture cannot leak Tab or focus an unrelated window during a focus transition")
    inGroup = true
    stroke(option)
    drainMainQueue()
    check(actions.count == countBeforeLag + 1, "An owned gesture resumes after focus settles")
    releaseOption()
    var managed = true
    var steps: [Bool] = []
    var commits: [Bool] = []
    let outer = WorkspaceSwitcher(canCycle: { false }, cycle: { _ in }, stepTask: { forward in
        guard managed else { return false }
        steps.append(forward)
        return true
    }, finishTasks: { commits.append($0) })
    outer.useTestToken(token)
    check(outer.feed(.keyDown, flags: command), "managed Command Tab begins")
    check(outer.feed(.keyUp, flags: command), "managed keyup")
    check(outer.feed(.keyDown, flags: [command,.maskShift]), "reverse while holding Command")
    check(!outer.feed(.flagsChanged), "release commits once")
    check(outer.feed(.keyUp), "late Tab up still belongs to the gesture")
    check(steps == [true,false] && commits == [true], "steps preview until release")
    check(outer.feed(.keyDown, flags: command), "new session")
    check(outer.feed(.keyDown, key: kVK_Escape, flags: command), "escape cancels")
    check(outer.feed(.keyUp, key: kVK_Escape, flags: command), "paired Escape up")
    check(outer.feed(.keyUp, flags: command), "cancelled Tab up")
    check(!outer.feed(.flagsChanged) && commits == [true,false], "no commit after cancellation")
    managed = false
    check(!outer.feed(.keyDown, flags: command), "unmanaged desktop passes to macOS")
    managed = true
    check(!outer.feed(.keyDown, flags: command), "native gesture stays native until release")
    check(!outer.feed(.flagsChanged), "native release")
    var highlighted = 0
    var executed: [(Int, TaskCommand)] = []
    var clicks = 0
    let keyboard = WorkspaceSwitcher(canCycle: { false }, cycle: { _ in }, stepTask: { forward in
        highlighted = (highlighted + (forward ? 1 : 3)) % 4
        return true
    }, finishTasks: { if $0 { clicks += 1 } })
    keyboard.useTestToken(token)
    keyboard.pointSelection = { _ in highlighted = 3; return true }
    keyboard.taskCommand = { executed.append((highlighted, $0)) }
    for (key, action) in [(kVK_ANSI_Q, TaskCommand.quit), (kVK_ANSI_W, .close), (kVK_ANSI_H, .hide)] {
        check(!keyboard.feed(.keyDown, key: key, flags: command), "app shortcuts stay native before a switch")
        check(keyboard.feed(.keyDown, flags: command), "enter switcher")
        check(!keyboard.feed(.mouseMoved, flags: command), "hover does not consume motion")
        let old = executed.count
        check(keyboard.feed(.keyDown, key: key, flags: command), "selected target owns action")
        check(keyboard.feed(.keyDown, key: key, flags: command, repeating: true), "repeat swallowed")
        check(keyboard.feed(.keyUp, key: key, flags: command), "action key up is paired")
        check(executed.count == old + 1 && executed.last?.0 == 3 && executed.last?.1 == action, "action follows hovered app exactly once")
        check(keyboard.feed(.keyDown, key: kVK_LeftArrow, flags: command) && highlighted == 2, "arrow continues from pointer selection")
        check(keyboard.feed(.keyUp, key: kVK_LeftArrow, flags: command), "arrow release")
        check(keyboard.feed(.keyDown, key: kVK_ANSI_Period, flags: command), "period cancels")
        check(keyboard.feed(.keyUp, key: kVK_ANSI_Period, flags: command), "period release")
        check(!keyboard.feed(.flagsChanged) && clicks == 0, "release after cancellation does not commit")
    }
    check(keyboard.feed(.keyDown, flags: command), "start pointer commit")
    check(keyboard.feed(.leftMouseDown, flags: command) && keyboard.feed(.leftMouseUp), "icon click stays out of the front app")
    check(!keyboard.feed(.flagsChanged) && clicks == 1, "click commits exactly once")
    check(keyboard.feed(.keyDown, flags: command), "start held-key navigation")
    let previous = highlighted
    check(keyboard.feed(.keyDown, flags: command, repeating: true) && highlighted == (previous + 1) % 4, "held Tab advances")
    check(keyboard.feed(.keyDown, flags: [command,.maskShift], repeating: true) && highlighted == previous, "reverse while still holding Tab")
    let priorCommands = executed.count
    check(keyboard.feed(.keyDown, key: kVK_ANSI_W, flags: command, repeating: true) &&
          executed.count == priorCommands, "holding W before opening the switcher cannot close anything")
    for (key, action) in [(kVK_Home, TaskCommand.first), (kVK_End, .last), (kVK_UpArrow, .expose), (kVK_DownArrow, .expose)] {
        check(keyboard.feed(.keyDown, key: key, flags: command) && executed.last?.1 == action, "navigation command")
        check(keyboard.feed(.keyUp, key: key, flags: command), "navigation release")
    }
    check(!keyboard.feed(.flagsChanged, flags: option) && executed.last?.1 == .restore && clicks == 2, "release Command while holding Option")
    for key in [kVK_Space, kVK_Return] {
        let before = clicks
        check(keyboard.feed(.keyDown, flags: command) && keyboard.feed(.keyDown, key: key, flags: command), "explicit commit")
        check(keyboard.feed(.keyUp, key: key, flags: command) && !keyboard.feed(.flagsChanged) && clicks == before + 1, "commit exactly once")
    }
    keyboard.useTestToken(nil)
    outer.useTestToken(nil)
    let beforeStop = actions.count
    stroke(reverse)
    switcher.useTestToken(nil)
    releaseOption()
    drainMainQueue()
    check(actions.count == beforeStop, "queued action cannot outlive the tap")
    check(!switcher.feed(.keyDown, flags: option), "absent tap cannot consume Tab")
    switcher.useTestToken(token)
    stroke(option)
    check(!switcher.feed(.tapDisabledByUserInput), "tap disable notification passes through")
    drainMainQueue()
    check(actions.count == beforeStop && !switcher.isPresenting, "disabling tap dismisses HUD and pending focus")
    stroke(reverse)
    switcher.useTestToken(nil)
    switcher.stop()
    drainMainQueue()
    check(actions.count == beforeStop && !switcher.isPresenting, "stop dismisses HUD and pending focus")
    print("\(checked) bidirectional in-group Option-Tab and native passthrough checks passed.")
}

runChecks()
