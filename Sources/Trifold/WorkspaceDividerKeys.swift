import AppKit
import ApplicationServices
import Carbon

final class WorkspaceDividerKeys: NSObject {
    private static let tapStep: CGFloat = 8
    private static let maximumStep: CGFloat = 48
    private static let repeatDelay: TimeInterval = 0.30
    private static let rampDuration: TimeInterval = 1.20
    private let target: (CGFloat) -> Int?
    private let nudge: (Int, CGFloat) -> Void
    var systemOwnsSwap: (Bool) -> Bool = { _ in false }
    private let swapSource: () -> CGWindowID?
    private let swap: (CGWindowID, Bool) -> Void
    private let physicallyHeld: ((CGKeyCode) -> Bool)?
    private var settings = ShortcutBindings.defaults
    private var repeatingChord: KeyChord?
    private let now: () -> TimeInterval
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var consumed = Set<CGKeyCode>()
    private var repeatTimer: Timer?
    private var repeatingKey: CGKeyCode?
    private var contextGeneration = 0

    init(target: @escaping (CGFloat) -> Int?, nudge: @escaping (Int, CGFloat) -> Void,
         swapSource: @escaping () -> CGWindowID? = { nil }, swap: @escaping (CGWindowID, Bool) -> Void = { _, _ in },
         physicallyHeld: ((CGKeyCode) -> Bool)? = nil, now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.target = target
        self.nudge = nudge
        self.swapSource = swapSource
        self.swap = swap
        self.physicallyHeld = physicallyHeld
        self.now = now
        super.init()
    }

    @discardableResult
    func start() -> Bool {
        if let tap, CGEvent.tapIsEnabled(tap: tap) { return true }
        stop()
        let types: [CGEventType] = [.keyDown, .keyUp, .flagsChanged]
        let mask = types.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        let callback: CGEventTapCallBack = { _, type, event, context in
            guard let context else { return Unmanaged.passUnretained(event) }
            let owner = Unmanaged<WorkspaceDividerKeys>.fromOpaque(context).takeUnretainedValue()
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
        for name in [NSWorkspace.didActivateApplicationNotification, NSWorkspace.activeSpaceDidChangeNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(contextChanged(_:)),
                                                             name: name, object: nil)
        }
        return true
    }

    func stop() {
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        contextGeneration &+= 1
        cancelRepeat()
        consumed.removeAll()
        if let tap { CGEvent.tapEnable(tap: tap, enable: false) }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        if let tap { CFMachPortInvalidate(tap) }
        source = nil
        tap = nil
    }

    @objc private func contextChanged(_ notification: Notification) {
        contextGeneration &+= 1
        cancelRepeat()
    }

    func configure(_ updated: ShortcutBindings) {
        contextGeneration &+= 1
        cancelRepeat()
        settings = updated
    }

    private func consume(_ type: CGEventType, _ event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            contextGeneration &+= 1
            cancelRepeat()
            consumed.removeAll()
            if type == .tapDisabledByTimeout, let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return false
        }
        if type == .flagsChanged {
            if let chord = repeatingChord, !chord.matches(chord.key, event.flags) { cancelRepeat() }
            return false
        }
        guard type == .keyDown || type == .keyUp else { return false }
        let raw = event.getIntegerValueField(.keyboardEventKeycode)
        guard let key = CGKeyCode(exactly: raw) else { return false }
        if type == .keyUp {
            if repeatingKey == key { cancelRepeat() }
            return consumed.remove(key) != nil
        }
        if event.getIntegerValueField(.keyboardEventAutorepeat) != 0 { return consumed.contains(key) }
        if repeatingKey == key { cancelRepeat() }
        consumed.remove(key)
        let code = Int(key)
        let swapsRight = settings.match(.swapRight, code, event.flags)
        if swapsRight || settings.match(.swapLeft, code, event.flags) {
            guard !systemOwnsSwap(swapsRight), let tap, let id = swapSource() else { return false }
            cancelRepeat()
            consumed.insert(key)
            let generation = contextGeneration
            DispatchQueue.main.async { [weak self] in
                guard let self, self.tap === tap, self.contextGeneration == generation else { return }
                self.swap(id, swapsRight)
            }
            return true
        }
        let resize: BindingAction = settings.match(.resizeRight, code, event.flags) ? .resizeRight : .resizeLeft
        guard let chord = settings.first(resize), chord.matches(code, event.flags) else { return false }
        let delta = resize == .resizeRight ? Self.tapStep : -Self.tapStep
        guard let tap, let index = target(delta) else { return false }
        consumed.insert(key)
        let generation = contextGeneration
        // A quick tap still moves once even when key-up arrives before the AX write.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.tap === tap, self.contextGeneration == generation,
                  self.target(delta) == index else { return }
            self.nudge(index, delta)
        }
        cancelRepeat()
        repeatingKey = key
        repeatingChord = chord
        let rampStart = now() + Self.repeatDelay
        scheduleRepeat(key, index: index, delta: delta, rampStart: rampStart, after: Self.repeatDelay)
        return true
    }

    private func cancelRepeat() {
        repeatTimer?.invalidate()
        repeatTimer = nil
        repeatingKey = nil
        repeatingChord = nil
    }

    private func scheduleRepeat(_ key: CGKeyCode, index: Int, delta: CGFloat,
                                rampStart: TimeInterval, after delay: TimeInterval) {
        let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
            guard let self, self.repeatingKey == key else { return }
            let held = self.physicallyHeld?(key) ?? [CGEventSourceStateID.hidSystemState, .combinedSessionState].contains { state in
                CGEventSource.keyState(state, key: key) && self.repeatingChord?.matches(Int(key), CGEventSource.flagsState(state)) == true
            }
            guard held, self.target(delta) == index else { self.cancelRepeat(); return }
            let progress = CGFloat(min(1, max(0, (self.now() - rampStart) / Self.rampDuration)))
            let step = (Self.tapStep + progress * (Self.maximumStep - Self.tapStep)).rounded()
            self.nudge(index, delta < 0 ? -step : step)
            // A slow app may hold the main loop during its AX write. Schedule
            // the next step only after it returns; no repeat work accumulates.
            if self.repeatingKey == key {
                self.scheduleRepeat(key, index: index, delta: delta, rampStart: rampStart, after: 0.06)
            }
        }
        repeatTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    deinit { stop() }
}
