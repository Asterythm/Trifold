// Run after concatenating ShortcutBindings, ShortcutAPI, WorkspaceSwitcher,
// WindowLayout and WorkspaceDividerKeys for access to the in-process filters.
import AppKit
import Carbon

private extension WorkspaceSwitcher {
    func bindingTestTap(_ source: CFMachPort?) { tap = source }
    func bindingTestEvent(_ type: CGEventType, _ event: CGEvent) -> Bool { shouldConsume(type,event) }
}
private extension WorkspaceDividerKeys {
    func bindingTestTap(_ source: CFMachPort?) { tap = source }
    func bindingTestEvent(_ type: CGEventType, _ event: CGEvent) -> Bool { consume(type,event) }
    var hasRepeat: Bool { repeatTimer != nil }
}
private func testCustomBindings() throws {
    let defaults = ShortcutBindings.defaults
    var current = defaults
    func request(_ args: [String]) throws -> [String:String] {
        try ShortcutAPI.dispatch(args, current: current) { changes in
            let updated = try ShortcutBindings(current.values.merging(changes) { _, new in new })
            current = updated
            return updated
        }
    }
    let all = try request(["list"])
    precondition(all.count == BindingAction.allCases.count)
    for action in BindingAction.allCases {
        _ = try request(["set",action.rawValue,"off"])
        precondition(current.first(action) == nil)
        _ = try request(["reset",action.rawValue])
        precondition(current.values == all)
    }
    for args in [["list","extra"], ["set","swapLeft","ctrl+opt+right"], ["set","missing","opt+s"],
                 ["set","swapLeft","ctrl+ctrl+h"], ["set","swapLeft","bad"], ["set","swapLeft","opt+h","swapRight","opt+h"],
                 ["set","toggleGroup","a"], ["set","swapLeft","space"]] {
        do { _ = try request(args); fatalError("Accepted invalid request") } catch is BindingError { }
        precondition(current.values == all)
    }
    _ = try request(["set","toggleGroup","f1"])
    precondition(current.first(.toggleGroup)?.key == KeyChord.keys["f1"])
    _ = try request(["reset","toggleGroup"])
    precondition(current.values == all)

    let recovered = ShortcutBindings.loadPersisted([
        "legacyRemovedAction": "ctrl+opt+x",
        "swapLeft": "a",
        "swapRight": "ctrl+opt+l",
    ])
    precondition(recovered.bindings.values["swapRight"] == "ctrl+opt+l")
    precondition(recovered.bindings.values["swapLeft"] == BindingAction.swapLeft.info.initial)
    precondition(Set(recovered.dropped) == ["legacyRemovedAction", "swapLeft"])

    _ = try request(["set","paneNext","ctrl+j","panePrevious","ctrl+k","taskNext","opt+x","taskPrevious","opt+y",
                     "taskClose","a","taskRestore","shift","paneCancel","z","resizeLeft","ctrl+h","swapRight","ctrl+l"])
    let source = CFMachPortCreate(nil, { _,_,_,_ in }, nil, nil)!
    var panes: [Bool] = [], tasks: [Bool] = [], commits: [Bool] = [], commands: [TaskCommand] = []
    let switcher = WorkspaceSwitcher(canCycle: {true}, cycle: {panes.append($0)}, stepTask: { tasks.append($0); return true },
                                     finishTasks: { commits.append($0) })
    switcher.taskCommand = { commands.append($0) }
    switcher.configure(current)
    switcher.bindingTestTap(source)
    func event(_ type: CGEventType, _ key: Int, _ flags: CGEventFlags) -> CGEvent {
        let e = CGEvent(source:nil)!
        e.type = type
        e.flags = flags
        e.setIntegerValueField(.keyboardEventKeycode,value:Int64(key))
        return e
    }
    func feed(_ type: CGEventType, _ key: Int, _ flags: CGEventFlags) -> Bool {
        switcher.bindingTestEvent(type,event(type,key,flags))
    }
    func drain() { RunLoop.main.run(until:Date().addingTimeInterval(0.03)) }
    precondition(!feed(.keyDown,kVK_Tab,.maskAlternate))
    precondition(feed(.keyDown,kVK_ANSI_J,.maskControl)); drain()
    precondition(panes == [true] && switcher.isPresenting)
    precondition(feed(.keyDown,kVK_ANSI_K,.maskControl)); drain()
    precondition(panes == [true,false])
    precondition(feed(.keyDown,kVK_ANSI_Z,.maskControl) && !switcher.isPresenting)
    _ = feed(.flagsChanged,0,[])
    precondition(!feed(.keyDown,kVK_Tab,.maskCommand))
    precondition(feed(.keyDown,kVK_ANSI_X,.maskAlternate))
    precondition(feed(.keyDown,kVK_ANSI_Y,.maskAlternate) && tasks == [true,false])
    precondition(!feed(.keyDown,kVK_ANSI_W,.maskAlternate))
    precondition(feed(.keyDown,kVK_ANSI_A,.maskAlternate) && commands == [.close])
    _ = feed(.flagsChanged,0,.maskShift)
    precondition(commits == [true] && commands == [.close,.restore])
    var deltas: [CGFloat] = [], swaps: [Bool] = []
    let keys = WorkspaceDividerKeys(target: { _ in 0 }, nudge: { _, d in deltas.append(d) },
                                    swapSource: { 42 }, swap: { _, r in swaps.append(r) }, physicallyHeld: { _ in true })
    keys.configure(current)
    keys.bindingTestTap(source)
    precondition(!keys.bindingTestEvent(.keyDown,event(.keyDown,kVK_LeftArrow,[.maskControl,.maskAlternate])))
    precondition(keys.bindingTestEvent(.keyDown,event(.keyDown,kVK_ANSI_H,.maskControl)))
    drain()
    precondition(deltas == [-8] && keys.hasRepeat)
    _ = keys.bindingTestEvent(.flagsChanged,event(.flagsChanged,0,[]))
    precondition(!keys.hasRepeat)
    precondition(keys.bindingTestEvent(.keyDown,event(.keyDown,kVK_ANSI_L,.maskControl)))
    drain()
    precondition(swaps == [true])
    keys.bindingTestTap(nil)
    switcher.bindingTestTap(nil)
    CFMachPortInvalidate(source)
    print("Custom shortcuts, live filters, all resets and atomic API validation passed")
}

try testCustomBindings()
