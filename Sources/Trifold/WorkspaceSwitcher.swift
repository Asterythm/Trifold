import AppKit
import ApplicationServices
import Carbon
import os.log

enum TaskCommand { case close, quit, hide, first, last, expose, restore }

/// WindowServer reserves these chords only while a grouped window has focus.
/// Press/release IDs distinguish queued events from a registration that has since retired.
private final class PaneHotKeys {
    private static let signature: OSType = 0x5452504E // TRPN
    enum Shortcut: CaseIterable {
        case next, previous, swapLeft, swapRight

        var action: BindingAction {
            switch self {
            case .next: return .paneNext
            case .previous: return .panePrevious
            case .swapLeft: return .swapLeft
            case .swapRight: return .swapRight
            }
        }
    }
    private struct Binding {
        let id: UInt32
        let reference: EventHotKeyRef
        let shortcut: Shortcut
    }
    var settings = ShortcutBindings.defaults
    private var bindings: [Binding] = []
    private var handler: EventHandlerRef?
    private var serial: UInt32 = 0
    private var held: Set<UInt32> = []
    var press: (Shortcut) -> Void = { _ in }

    func owns(_ shortcut: Shortcut) -> Bool { bindings.contains { $0.shortcut == shortcut } }

    func setActive(_ active: Bool) {
        guard active else {
            for binding in bindings { UnregisterEventHotKey(binding.reference) }
            bindings.removeAll()
            held.removeAll()
            if let handler { RemoveEventHandler(handler); self.handler = nil }
            return
        }
        let target = GetEventDispatcherTarget()
        if handler == nil {
            let callback: EventHandlerUPP = { _, event, context in
                guard let event, let context else { return OSStatus(eventNotHandledErr) }
                let owner = Unmanaged<PaneHotKeys>.fromOpaque(context).takeUnretainedValue()
                var hotKey = EventHotKeyID()
                guard GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                        nil, MemoryLayout<EventHotKeyID>.size, nil, &hotKey) == noErr,
                      hotKey.signature == PaneHotKeys.signature else { return OSStatus(eventNotHandledErr) }
                guard let binding = owner.bindings.first(where: { $0.id == hotKey.id }) else { return noErr }
                if GetEventKind(event) == UInt32(kEventHotKeyReleased) { owner.held.remove(binding.id) }
                else if owner.held.insert(binding.id).inserted { owner.press(binding.shortcut) }
                return noErr
            }
            var types = [kEventHotKeyPressed, kEventHotKeyReleased].map {
                EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32($0))
            }
            guard InstallEventHandler(target, callback, types.count, &types,
                                      Unmanaged.passUnretained(self).toOpaque(), &handler) == noErr else { return }
        }
        for shortcut in Shortcut.allCases where !owns(shortcut) {
            guard let chord = settings.first(shortcut.action) else { continue }
            serial &+= 1
            let key = EventHotKeyID(signature: Self.signature, id: serial)
            var ref: EventHotKeyRef?
            if RegisterEventHotKey(UInt32(chord.key), chord.carbon, key, target, UInt32(kEventHotKeyExclusive), &ref) == noErr,
               let ref { bindings.append(Binding(id: serial, reference: ref, shortcut: shortcut)) }
        }
    }

    deinit { setActive(false) }
}

/// Owned by the active workspace. Call start/stop and mutate its scope on the main thread.
final class WorkspaceSwitcher {
    private let canCycle: () -> Bool
    private let cycle: (Bool) -> Void
    private let endPresentation: () -> Void
    private let stepTask: (Bool) -> Bool
    var swapPane: (Bool) -> Void = { _ in }
    var taskCommand: (TaskCommand) -> Void = { _ in }
    var pointSelection: (CGPoint) -> Bool = { _ in false }
    private var ownedKeys = Set<Int64>()
    private var ownedClick = false
    private var wheelDelta: Double = 0
    private let finishTasks: (Bool) -> Void
    private enum CommandMode { case idle, choosing, native, cancelled }
    private var commandMode: CommandMode = .idle
    private var taskHold = CGEventFlags.maskCommand
    private var paneHold = CGEventFlags.maskAlternate
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private let paneHotKeys = PaneHotKeys()
    private var paneKeysDown = Set<Int64>()
    private enum Mode { case idle, inside, passthroughUntilOptionUp }
    private var mode: Mode = .idle
    private(set) var settings = ShortcutBindings.defaults
    func configure(_ updated: ShortcutBindings) {
        paneHotKeys.setActive(false)
        reset()
        settings = updated
        paneHotKeys.settings = updated
    }
    private var generation: UInt = 0
    private var queuedCycles = 0
    var isPresenting: Bool { mode == .inside }

    init(canCycle: @escaping () -> Bool, cycle: @escaping (_ forward: Bool) -> Void,
         endPresentation: @escaping () -> Void = {},
         stepTask: @escaping (Bool) -> Bool = { _ in false },
         finishTasks: @escaping (Bool) -> Void = { _ in }) {
        self.stepTask = stepTask
        self.finishTasks = finishTasks
        self.canCycle = canCycle
        self.cycle = cycle
        self.endPresentation = endPresentation
        paneHotKeys.press = { [weak self] shortcut in
            switch shortcut {
            case .next, .previous:
                guard let self, let chord = self.settings.first(shortcut.action) else { return }
                self.paneHold = chord.hold
                let held = !chord.hold.isEmpty && CGEventSource.flagsState(.combinedSessionState).contains(chord.hold)
                self.systemPanePressed(forward: shortcut == .next, optionHeld: held)
            case .swapLeft, .swapRight:
                self?.swapPane(shortcut == .swapRight)
            }
        }
    }

    @discardableResult
    func start() -> Bool {
        if let tap, CGEvent.tapIsEnabled(tap: tap) { return true }
        stop()
        guard AXIsProcessTrusted() else { return false }
        let types: [CGEventType] = [.keyDown, .keyUp, .flagsChanged, .mouseMoved, .leftMouseDown, .leftMouseUp, .scrollWheel]
        let mask = types.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        let callback: CGEventTapCallBack = { _, type, event, context in
            guard let context else { return Unmanaged.passUnretained(event) }
            let owner = Unmanaged<WorkspaceSwitcher>.fromOpaque(context).takeUnretainedValue()
            return owner.shouldConsume(type, event) ? nil : Unmanaged.passUnretained(event)
        }
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
                                          options: .defaultTap, eventsOfInterest: mask,
                                          callback: callback, userInfo: Unmanaged.passUnretained(self).toOpaque()),
              let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        else { return false }
        self.tap = tap
        self.source = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        if CGEvent.tapIsEnabled(tap: tap) { return true }
        stop()
        return false
    }

    func refreshPaneHotKeys(active: Bool) {
        let before = PaneHotKeys.Shortcut.allCases.map(paneHotKeys.owns)
        paneHotKeys.setActive(tap != nil && active)
        if before != PaneHotKeys.Shortcut.allCases.map(paneHotKeys.owns) {
            os_log("Pane hotkeys: next %d, previous %d, swap left %d, swap right %d",
                   log: OSLog(subsystem: "org.trifoldapp.Trifold", category: "input"), type: .default,
                   paneHotKeys.owns(.next) ? 1 : 0, paneHotKeys.owns(.previous) ? 1 : 0,
                   paneHotKeys.owns(.swapLeft) ? 1 : 0, paneHotKeys.owns(.swapRight) ? 1 : 0)
        }
    }

    func ownsSwap(right: Bool) -> Bool { paneHotKeys.owns(right ? .swapRight : .swapLeft) }

    private func systemPanePressed(forward: Bool, optionHeld: Bool) {
        guard tap != nil, commandMode == .idle, mode != .passthroughUntilOptionUp else { return }
        if optionHeld { mode = .inside } else { dismiss() }
        // Carbon delivers presses outside the CGEventTap deadline. A quick
        // release still selects its pane, without reopening the overlay.
        cycle(forward)
    }

    func stop() {
        paneHotKeys.setActive(false)
        if let tap { CGEvent.tapEnable(tap: tap, enable: false) }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        if let tap { CFMachPortInvalidate(tap) }
        source = nil
        tap = nil
        reset()
    }

    private func dismiss() {
        let wasPresenting = isPresenting
        mode = .idle
        if wasPresenting { endPresentation() }
    }

    private func reset() {
        if commandMode == .choosing { finishTasks(false) }
        commandMode = .idle
        ownedKeys.removeAll()
        ownedClick = false
        wheelDelta = 0
        paneKeysDown.removeAll()
        generation &+= 1
        dismiss()
    }

    func cancelGesture() {
        if commandMode == .choosing {
            finishTasks(false)
            commandMode = .cancelled
        }
        cancelPaneGesture()
    }

    private func cancelPaneGesture() {
        generation &+= 1
        let wasActive = mode != .idle
        dismiss()
        if wasActive { mode = .passthroughUntilOptionUp }
    }

    /// AppKit translates the Command layer of the current input source, including
    /// layouts that use different letters while Command is held.
    private func shortcutKey(_ event: CGEvent, physical: Int) -> Int {
        guard let text = NSEvent(cgEvent: event)?.characters(byApplyingModifiers: .command)?.lowercased(),
              !text.isEmpty else { return physical }
        switch text {
        case "q": return kVK_ANSI_Q
        case "w": return kVK_ANSI_W
        case "h": return kVK_ANSI_H
        case ".": return kVK_ANSI_Period
        default: return [kVK_ANSI_Q, kVK_ANSI_W, kVK_ANSI_H, kVK_ANSI_Period].contains(physical) ? -1 : physical
        }
    }

    private func shouldConsume(_ type: CGEventType, _ event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            reset()
            if type == .tapDisabledByTimeout, let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return false
        }
        let flags = event.flags
        if type == .leftMouseUp, ownedClick { ownedClick = false; return true }
        if type == .mouseMoved || type == .leftMouseDown {
            guard (commandMode == .choosing && flags.contains(taskHold)) ||
                  (isPresenting && flags.contains(paneHold)) else { return false }
            let hit = pointSelection(event.location)
            if type == .leftMouseDown && hit {
                ownedClick = true
                if commandMode == .choosing { finishTasks(true); commandMode = .cancelled }
                else { dismiss(); mode = .passthroughUntilOptionUp }
                return true
            }
            return false
        }
        if type == .scrollWheel {
            guard commandMode == .choosing, flags.contains(taskHold) else { return false }
            if event.getIntegerValueField(.scrollWheelEventMomentumPhase) != 0 { return true }
            let x = event.getDoubleValueField(.scrollWheelEventPointDeltaAxis2)
            let y = event.getDoubleValueField(.scrollWheelEventPointDeltaAxis1)
            let delta = abs(x) > abs(y) ? x : y
            if event.getIntegerValueField(.scrollWheelEventIsContinuous) == 0 {
                if delta != 0 { _ = stepTask(delta < 0) }
            } else {
                wheelDelta += delta
                if abs(wheelDelta) >= 24 { _ = stepTask(wheelDelta < 0); wheelDelta = 0 }
            }
            return true
        }
        guard type == .keyDown || type == .keyUp || type == .flagsChanged else { return false }
        let key = event.getIntegerValueField(.keyboardEventKeycode)
        if commandMode != .idle && !flags.contains(taskHold) {
            let commit = commandMode == .choosing
            commandMode = .idle
            if commit {
                if !settings.restoreFlags.isEmpty && flags.contains(settings.restoreFlags) { taskCommand(.restore) }
                finishTasks(true)
            }
            wheelDelta = 0
        }
        let taskBinding = direction(.taskNext, .taskPrevious, key: key, flags: flags)
        let paneBinding = direction(.paneNext, .panePrevious, key: key, flags: flags)
        // An outer gesture preempts pending pane activation even when the user
        // lifts Option before pressing the next key. Do not steal its key-up.
        let taskModifier = [BindingAction.taskNext,.taskPrevious].compactMap { settings.first($0)?.hold }
            .contains { !$0.isEmpty && flags.contains($0) && !$0.isSubset(of: paneHold) }
        if (taskBinding != nil || ((type == .flagsChanged || type == .keyDown) && taskModifier)) && paneBinding == nil {
            if isPresenting || queuedCycles != 0 { cancelPaneGesture() }
            paneKeysDown.removeAll()
        }
        if mode != .idle && !flags.contains(paneHold) { dismiss() }
        if type == .keyUp {
            let removedOwned = ownedKeys.remove(key) != nil
            let removedPane = paneKeysDown.remove(key) != nil
            return removedOwned || removedPane
        }
        guard type == .keyDown, let tap else { return false }
        let repeatKey = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        if let (forward, chord) = taskBinding {
            if repeatKey {
                if ownedKeys.contains(key) && commandMode == .choosing { _ = stepTask(forward) }
                return ownedKeys.contains(key)
            }
            ownedKeys.remove(key)
            guard commandMode != .native else { return false }
            taskHold = chord.hold
            if commandMode != .cancelled {
                if commandMode == .idle && CGEventSource.buttonState(.combinedSessionState, button: .left) {
                    commandMode = chord.hold.isEmpty ? .idle : .native
                    return false
                }
                guard stepTask(forward) else {
                    commandMode = chord.hold.isEmpty ? .idle : .native
                    return false
                }
                commandMode = .choosing
                if chord.hold.isEmpty { finishTasks(true); commandMode = .idle }
            }
            ownedKeys.insert(key)
            return true
        }
        if commandMode == .choosing || commandMode == .cancelled {
            let relative = flags.subtracting(taskHold)
            let logical = shortcutKey(event, physical: Int(key))
            let action = BindingAction.allCases.first { action in
                guard action.scope == 2 && action != .taskRestore else { return false }
                // Preserve the system Command-layer mapping for the original
                // letter shortcuts. Explicit replacements use physical keys.
                let native = taskHold == .maskCommand && settings.values[action.rawValue] == action.info.initial
                return settings.match(action, native ? logical : Int(key), relative)
            }
            if let action {
                let appAction = [.taskQuit,.taskHide,.taskClose].contains(action)
                if commandMode == .cancelled && !appAction { return false }
                ownedKeys.insert(key)
                if commandMode == .cancelled || (repeatKey && action != .taskForward && action != .taskBack) { return true }
                switch action {
                case .taskQuit: taskCommand(.quit)
                case .taskHide: taskCommand(.hide)
                case .taskClose: taskCommand(.close)
                case .taskFirst: taskCommand(.first)
                case .taskLast: taskCommand(.last)
                case .taskExpose: taskCommand(.expose)
                case .taskForward, .taskBack: _ = stepTask(action == .taskForward)
                case .taskAccept, .taskCancel: commandMode = .cancelled; finishTasks(action == .taskAccept)
                default: break
                }
                return true
            }
        }
        if isPresenting && settings.match(.paneCancel, Int(key), flags.subtracting(paneHold)) {
            paneKeysDown.insert(key)
            if !repeatKey { cancelGesture() }
            return true
        }
        if repeatKey { return paneKeysDown.contains(key) || ownedKeys.contains(key) }
        guard let (forward, chord) = paneBinding else { return false }
        paneKeysDown.remove(key)
        if paneHotKeys.owns(forward ? .next : .previous) { return false }
        guard mode != .passthroughUntilOptionUp, commandMode == .idle else { return false }
        paneHold = chord.hold
        guard mode == .inside || canCycle() else {
            if !paneHold.isEmpty { mode = .passthroughUntilOptionUp }
            return false
        }
        mode = paneHold.isEmpty ? .idle : .inside
        paneKeysDown.insert(key)
        queueCycle(tap, forward: forward)
        return true
    }

    private func direction(_ next: BindingAction, _ previous: BindingAction, key: Int64, flags: CGEventFlags) -> (Bool, KeyChord)? {
        for action in [next, previous] {
            if let chord = settings.first(action), chord.matches(Int(key), flags) { return (action == next, chord) }
        }
        return nil
    }

    private func queueCycle(_ tap: CFMachPort, forward: Bool) {
        let currentGeneration = generation
        queuedCycles += 1
        // AX window activation can be slow. Return the suppressed event to the
        // WindowServer before running it, and discard work from a retired tap.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.queuedCycles -= 1
            guard self.tap === tap, self.generation == currentGeneration, self.canCycle() else { return }
            self.cycle(forward)
        }
    }

    deinit { stop() }
}
