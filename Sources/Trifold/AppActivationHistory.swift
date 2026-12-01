import AppKit
import ApplicationServices
import os.log

struct AppVisitHistory {
    private(set) var visits: [String] = []

    init(visits: [String] = []) {
        for app in visits { recordVisit(app) }
    }

    var recentAppIDs: [String] {
        var seen = Set<String>()
        return Array(visits.reversed().filter { seen.insert($0).inserted }.prefix(3))
    }

    mutating func recordVisit(_ app: String) {
        guard !app.isEmpty, visits.last != app else { return }
        visits.append(app)
        if visits.count > 4 { visits.removeFirst() }
    }
}

struct DesktopSpace: Equatable {
    let id: UInt64
    let uuid: String
}

struct ActiveWindowContext: Equatable {
    let display: CGDirectDisplayID
    let space: DesktopSpace
}

/// The only source of visits is the actual frontmost application. Keyboard and
/// mouse handlers for the arranged windows are independent of this observer.
final class AppActivationHistory: NSObject {
    private static let preference = "AppActivationHistory.v1"
    private static let previousPreference = "CommandTabVisits.v2"
    private let defaults: UserDefaults
    private let frontmost: () -> NSRunningApplication?
    private let focusedContext: (NSRunningApplication) -> ActiveWindowContext?
    private let currentSpace: (CGDirectDisplayID) -> DesktopSpace?
    private let log = OSLog(subsystem: "org.trifoldapp.Trifold", category: "visits")
    private(set) var activeProcesses: [pid_t] = []
    private var history = AppVisitHistory()
    private var historyDisplay: CGDirectDisplayID?
    private var historySpaceUUID: String?
    private var observing = false
    private var retry: Timer?

    init(defaults: UserDefaults = .standard,
         frontmost: @escaping () -> NSRunningApplication? = { NSWorkspace.shared.frontmostApplication },
         focusedContext: @escaping (NSRunningApplication) -> ActiveWindowContext? = AppActivationHistory.windowContext,
         currentSpace: @escaping (CGDirectDisplayID) -> DesktopSpace? = AppActivationHistory.activeSpace(on:)) {
        self.defaults = defaults
        self.frontmost = frontmost
        self.focusedContext = focusedContext
        self.currentSpace = currentSpace
        super.init()

        let saved = defaults.dictionary(forKey: Self.preference) ?? defaults.dictionary(forKey: Self.previousPreference)
        guard let saved, let raw = saved["visits"] as? [String],
              let display = (saved["display"] as? NSNumber)?.uint32Value, display != 0,
              let uuid = saved["space"] as? String, !uuid.isEmpty,
              currentSpace(display)?.uuid == uuid else { return }
        let stable = raw.filter { !$0.isEmpty && !$0.hasPrefix("pid:") }
        let older = (saved["mostRecent"] as? [String] ?? []).reversed().filter {
            !$0.isEmpty && !$0.hasPrefix("pid:") && !stable.contains($0)
        }
        // Older builds also stored an MRU. Preserve their observed suffix;
        // use an older distinct app only when the saved suffix has room.
        history = AppVisitHistory(visits: stable.count < 4 ? older + stable : stable)
        historyDisplay = display
        historySpaceUUID = uuid
        if defaults.dictionary(forKey: Self.preference) == nil { save() }
    }

    static func appID(_ app: NSRunningApplication) -> String {
        app.bundleIdentifier ?? app.bundleURL?.path ?? "pid:\(app.processIdentifier)"
    }

    var recentDisplayID: CGDirectDisplayID? {
        guard let display = historyDisplay, let uuid = historySpaceUUID,
              currentSpace(display)?.uuid == uuid else { return nil }
        return display
    }

    var recentAppIDs: [String] { recentDisplayID == nil ? [] : history.recentAppIDs }

    var focusedDisplayID: CGDirectDisplayID? {
        guard let app = frontmost(), app.activationPolicy == .regular else { return nil }
        return verifiedContext(of: app)?.display
    }

    func start() {
        guard !observing else { return }
        observing = true
        let rows = CGWindowListCopyWindowInfo(.optionAll, 0) as? [[String: Any]] ?? []
        var seen = Set<pid_t>()
        activeProcesses = rows.compactMap { row in
            guard row[kCGWindowLayer as String] as? Int == 0,
                  let pid = row[kCGWindowOwnerPID as String] as? pid_t, seen.insert(pid).inserted else { return nil }
            return pid
        }
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(self, selector: #selector(activated(_:)), name: NSWorkspace.didActivateApplicationNotification, object: nil)
        center.addObserver(self, selector: #selector(terminated(_:)), name: NSWorkspace.didTerminateApplicationNotification, object: nil)
        center.addObserver(self, selector: #selector(spaceChanged(_:)), name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        refresh()
    }

    func stop() {
        observing = false
        retry?.invalidate()
        retry = nil
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    func refresh() {
        sampleActivation(expected: nil)
    }

    @objc private func activated(_ notification: Notification) {
        let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
        guard app?.activationPolicy != .accessory, app?.activationPolicy != .prohibited else { return }
        sampleActivation(expected: app?.processIdentifier)
    }

    @objc private func terminated(_ notification: Notification) {
        guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
        activeProcesses.removeAll { $0 == app.processIdentifier }
    }

    @objc private func spaceChanged(_ notification: Notification) {
        history = AppVisitHistory()
        historyDisplay = nil
        historySpaceUUID = nil
        defaults.removeObject(forKey: Self.preference)
        defaults.removeObject(forKey: Self.previousPreference)
        refresh()
    }

    private func sampleActivation(expected: pid_t?) {
        retry?.invalidate()
        retry = nil
        guard observing else { return }
        let pid = expected ?? frontmost()?.processIdentifier
        guard let pid else { return }
        if recordFront(pid) { return }
        // Workspace can report activation before AX has published its focused
        // window. Give that one process a short grace period, superseded by the
        // next activation. Neither retries nor layout queries invent a source.
        let deadline = ProcessInfo.processInfo.systemUptime + 0.55
        let timer = Timer(timeInterval: 0.065, repeats: true) { [weak self] timer in
            guard let self, self.observing, ProcessInfo.processInfo.systemUptime < deadline,
                  !self.recordFront(pid) else { timer.invalidate(); return }
        }
        retry = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func verifiedContext(of app: NSRunningApplication) -> ActiveWindowContext? {
        guard let context = focusedContext(app), currentSpace(context.display) == context.space,
              frontmost()?.processIdentifier == app.processIdentifier else { return nil }
        return context
    }

    private func recordFront(_ pid: pid_t) -> Bool {
        guard let app = frontmost(), app.processIdentifier == pid else { return false }
        guard app.activationPolicy == .regular else { return true }
        if activeProcesses.first != pid {
            activeProcesses.removeAll { $0 == pid }
            activeProcesses.insert(pid, at: 0)
        }
        guard let context = verifiedContext(of: app) else { return false }
        let appID = Self.appID(app)
        if historyDisplay != context.display || historySpaceUUID != context.space.uuid {
            history = AppVisitHistory()
            historyDisplay = context.display
            historySpaceUUID = context.space.uuid
        }
        guard history.visits.last != appID else { return true }
        history.recordVisit(appID)
        save()
        os_log("Foreground visit: %{public}@", log: log, type: .default, app.bundleIdentifier ?? "unbundled")
        return true
    }

    private func save() {
        guard let display = historyDisplay, let uuid = historySpaceUUID else { return }
        defaults.set(["display": display, "space": uuid, "visits": history.visits] as [String: Any],
                     forKey: Self.preference)
        if defaults.object(forKey: Self.previousPreference) != nil { defaults.removeObject(forKey: Self.previousPreference) }
    }

    private typealias Connection = @convention(c) () -> Int32
    private typealias CopySpaces = @convention(c) (Int32) -> Unmanaged<CFArray>?
    private typealias CopyWindowSpaces = @convention(c) (Int32, UInt32, CFArray) -> Unmanaged<CFArray>?
    private typealias GetWindowID = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError
    private static let connection = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGSMainConnectionID")
        .map { unsafeBitCast($0, to: Connection.self) }
    private static let copySpaces = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGSCopyManagedDisplaySpaces")
        .map { unsafeBitCast($0, to: CopySpaces.self) }
    private static let copyWindowSpaces = (
        dlsym(UnsafeMutableRawPointer(bitPattern: -2), "SLSCopySpacesForWindows")
        ?? dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGSCopySpacesForWindows")
    ).map { unsafeBitCast($0, to: CopyWindowSpaces.self) }
    private static let getWindowID = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "_AXUIElementGetWindow")
        .map { unsafeBitCast($0, to: GetWindowID.self) }

    static func isEligibleWindowRole(role: String?, subrole: String?) -> Bool {
        if subrole == kAXStandardWindowSubrole { return true }
        guard role == kAXWindowRole else { return false }
        return subrole == nil || subrole == "" || subrole == kAXUnknownSubrole
    }

    static func matchingDisplaySpacesRow(in rows: [[String: Any]], displayUUID: String,
                                         isMainDisplay: Bool) -> [String: Any]? {
        rows.first { row in
            guard let id = row["Display Identifier"] as? String else { return false }
            return id.caseInsensitiveCompare(displayUUID) == .orderedSame ||
                (id == "Main" && (isMainDisplay || rows.count == 1))
        }
    }

    // WindowServer's desktop queries are read-only. Unknown membership is
    // ineligible, including windows attached to all desktops.
    static func activeSpace(on display: CGDirectDisplayID) -> DesktopSpace? {
        guard CGDisplayIsActive(display) != 0, let connection, let copySpaces,
              let identifier = CGDisplayCreateUUIDFromDisplayID(display)?.takeRetainedValue(),
              let rows = copySpaces(connection())?.takeRetainedValue() as? [[String: Any]] else { return nil }
        let uuid = CFUUIDCreateString(nil, identifier) as String
        let matching = matchingDisplaySpacesRow(in: rows, displayUUID: uuid, isMainDisplay: display == CGMainDisplayID())
        guard let space = matching?["Current Space"] as? [String: Any],
              let id = (space["ManagedSpaceID"] as? NSNumber)?.uint64Value, id != 0,
              let token = space["uuid"] as? String, !token.isEmpty else { return nil }
        return DesktopSpace(id: id, uuid: token)
    }

    static func spaceMemberships(of window: CGWindowID) -> [UInt64]? {
        guard let connection, let copyWindowSpaces, let ids = copyWindowSpaces(connection(), 0x7,
            [NSNumber(value: window)] as CFArray)?.takeRetainedValue() as? [NSNumber] else { return nil }
        return ids.map(\.uint64Value)
    }

    private static func windowContext(_ app: NSRunningApplication) -> ActiveWindowContext? {
        guard AXIsProcessTrusted(), let getWindowID else { return nil }
        let element = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(element, 0.15)
        var focused: AXUIElement?
        for name in [kAXFocusedWindowAttribute, kAXMainWindowAttribute] {
            var value: CFTypeRef?
            if AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success,
               let value, CFGetTypeID(value) == AXUIElementGetTypeID() {
                focused = (value as! AXUIElement)
                break
            }
        }
        guard let focused else { return nil }
        AXUIElementSetMessagingTimeout(focused, 0.15)
        var id = CGWindowID(0)
        var role: CFTypeRef?
        var subrole: CFTypeRef?
        _ = AXUIElementCopyAttributeValue(focused, kAXRoleAttribute as CFString, &role)
        _ = AXUIElementCopyAttributeValue(focused, kAXSubroleAttribute as CFString, &subrole)
        guard getWindowID(focused, &id) == .success,
              isEligibleWindowRole(role: role as? String, subrole: subrole as? String),
              let rows = CGWindowListCopyWindowInfo(.optionIncludingWindow, id) as? [[String: Any]],
              let row = rows.first(where: { $0[kCGWindowNumber as String] as? CGWindowID == id }),
              row[kCGWindowIsOnscreen as String] as? Bool == true,
              row[kCGWindowLayer as String] as? Int == 0, row[kCGWindowOwnerPID as String] as? pid_t == app.processIdentifier,
              (row[kCGWindowAlpha as String] as? CGFloat ?? 1) > 0,
              let bounds = row[kCGWindowBounds as String] as? [String: Any],
              let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary), !frame.isEmpty else { return nil }
        let areas = NSScreen.screens.compactMap { screen -> (CGDirectDisplayID, CGFloat)? in
            guard let id = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value else { return nil }
            let overlap = CGDisplayBounds(id).intersection(frame)
            return overlap.isEmpty ? nil : (id, overlap.width * overlap.height)
        }.sorted { $0.1 > $1.1 }
        guard let (display, area) = areas.first, areas.count == 1 || areas[1].1 < area,
              let space = activeSpace(on: display), spaceMemberships(of: id).map({ Set($0) == [space.id] }) == true else { return nil }
        return ActiveWindowContext(display: display, space: space)
    }

    deinit { stop() }
}
