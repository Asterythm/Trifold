import AppKit
import ApplicationServices
import Darwin
import os.log

final class WindowManager {
    private struct Window {
        let id: CGWindowID
        let element: AXUIElement
        let frame: CGRect
        let serverBounds: CGRect
        let app: NSRunningApplication

        var name: String { app.localizedName ?? L10n.t("Window", zh: "窗口") }
    }

    private struct Display {
        let id: CGDirectDisplayID
        let frame: CGRect
        let usable: CGRect
    }

    private let activationHistory: AppActivationHistory
    private let log = OSLog(subsystem: "org.trifoldapp.Trifold", category: "windows")
    private var ring: [Window] = []
    private var originals: [Window] = [] // front-to-back order before the operation
    private var originalDisplay: Display?
    private var originalSpace: UInt64?
    var onSpaceExit: (() -> Void)?
    var onWindowFocusChange: (() -> Void)?
    private var changing = false
    private var fallbackGuest: Window?
    private(set) var isArranged = false
    private var focusObservers: [pid_t: AXObserver] = [:]
    private var focusEventPIDs: Set<pid_t> = []
    private var focusedIDs: [pid_t: CGWindowID] = [:]
    private var visibilityObservers: [NSObjectProtocol] = []
    private var visibleMemberIDs: [CGWindowID] = []
    private var membershipCheck: DispatchWorkItem?
    private var lastGroupedFocus: CGWindowID?
    private var appActivationObserver: NSObjectProtocol?
    private var screenObserver: NSObjectProtocol?
    private var spaceObserver: NSObjectProtocol?
    private var terminationObserver: NSObjectProtocol?
    private var limitedNudge: (index: Int, rightward: Bool, edge: CGFloat, time: TimeInterval)?

    // WindowServer IDs distinguish equal titles and equal frames across Spaces.
    private typealias GetWindowID = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError
    private static let getWindowID: GetWindowID? = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "_AXUIElementGetWindow").map {
        unsafeBitCast($0, to: GetWindowID.self)
    }

    init(activationHistory: AppActivationHistory = AppActivationHistory()) {
        self.activationHistory = activationHistory
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.75)
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self, !self.changing else { return }
            guard self.originalDisplay != nil else { return }
            _ = self.releaseDisconnectedDisplay()
            self.onSpaceExit?()
            self.scheduleMembershipCheck()
        }
        spaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self, self.originalDisplay != nil else { return }
            self.onSpaceExit?() // Hide transient controls; retain the original desktop's layout.
            self.scheduleMembershipCheck()
            if self.originalSpaceIsCurrent(), let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
               self.focusObservers[pid] != nil { self.recordFocus(pid) }
        }
        terminationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let self, let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            self.removeClosed { $0.app.processIdentifier == app.processIdentifier }
        }
    }

    deinit {
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        if let spaceObserver { NSWorkspace.shared.notificationCenter.removeObserver(spaceObserver) }
        if let terminationObserver { NSWorkspace.shared.notificationCenter.removeObserver(terminationObserver) }
        stopObservingFocus()
    }


    /// Input is front-to-back on the active Space. Each recently active app
    /// contributes its first eligible window.
    static func recentWindowIndices(appIDs: [String], recentAppIDs: [String]) -> [Int] {
        var frontIndex: [String: Int] = [:]
        for (i, id) in appIDs.enumerated() where frontIndex[id] == nil { frontIndex[id] = i }
        var result: [Int] = []
        for id in recentAppIDs.prefix(3) {
            if let i = frontIndex.removeValue(forKey: id) { result.append(i) }
            if result.count == 3 { break }
        }
        return result
    }

    static func availableRepresentatives(order: [String], representatives: [String: CGWindowID],
                                         local: Set<CGWindowID>, reserved: Set<CGWindowID>) -> [CGWindowID] {
        var seen = Set<CGWindowID>()
        return order.prefix(3).compactMap { app in
            guard let id = representatives[app], local.contains(id), !reserved.contains(id),
                  seen.insert(id).inserted else { return nil }
            return id
        }
    }

    static func joinReservedCandidates(recentRepresentatives: [CGWindowID], local: Set<CGWindowID>,
                                       reserved: Set<CGWindowID>) -> Set<CGWindowID> {
        let recentReserved = Set(recentRepresentatives).intersection(reserved).intersection(local)
        return recentReserved.isEmpty ? local.intersection(reserved) : recentReserved
    }

    private func representativeWindow(of app: NSRunningApplication) -> CGWindowID? {
        let pid = app.processIdentifier
        if let focused = readFocusedWindow(pid) { return focused }
        guard let getWindowID = Self.getWindowID else { return nil }
        let element = AXUIElementCreateApplication(pid)
        if let value = attribute(element, kAXMainWindowAttribute), CFGetTypeID(value) == AXUIElementGetTypeID() {
            var id = CGWindowID(0)
            if getWindowID(value as! AXUIElement, &id) == .success { return id }
        }
        guard let all = attribute(element, kAXWindowsAttribute) as? [AXUIElement], all.count == 1 else { return nil }
        var id = CGWindowID(0)
        return getWindowID(all[0], &id) == .success ? id : nil
    }

    enum ArrangeResult: Equatable {
        case arranged(Int), unavailable, pendingRestore
    }

    static func pairTargets(in bounds: CGRect, minimumWidths: [CGFloat]) -> [CGRect]? {
        let equal = WindowLayout.columns(in: bounds, count: 2)
        guard equal.count == 2, minimumWidths.count == 2,
              minimumWidths.allSatisfy({ $0.isFinite && $0 >= 0 }) else { return nil }
        let leftMin = max(1, ceil(minimumWidths[0]))
        let rightMin = max(1, ceil(minimumWidths[1]))
        guard leftMin + rightMin <= bounds.width else { return nil }
        let leftWidth = max(leftMin, min(equal[0].width, bounds.width - rightMin))
        let rightWidth = max(rightMin, bounds.width - leftWidth)
        return [CGRect(x: bounds.minX, y: bounds.minY, width: leftWidth, height: bounds.height),
                CGRect(x: bounds.maxX - rightWidth, y: bounds.minY, width: rightWidth, height: bounds.height)]
    }

    private static func columnTargets(in bounds: CGRect, minimumWidths: [CGFloat]) -> [CGRect]? {
        if minimumWidths.count == 2 { return pairTargets(in: bounds, minimumWidths: minimumWidths) }
        let equal = WindowLayout.columns(in: bounds, count: minimumWidths.count)
        guard (1...3).contains(minimumWidths.count), equal.count == minimumWidths.count,
              minimumWidths.allSatisfy({ $0.isFinite && $0 >= 0 && ceil($0) <= bounds.width }) else { return nil }
        let minima = minimumWidths.map { max(1, ceil($0)) }
        if zip(equal, minima).allSatisfy({ $0.width >= $1 }) { return equal }
        guard minima.count == 3 else { return nil }

        guard minima.reduce(0, +) <= bounds.width else { return nil }
        // Reserve each binding minimum first, then share the residual evenly.
        var widths = minima
        var remaining = bounds.width
        let order = minima.indices.sorted { minima[$0] == minima[$1] ? $0 < $1 : minima[$0] > minima[$1] }
        for (rank, i) in order.enumerated() {
            let share = (remaining / CGFloat(order.count - rank)).rounded()
            widths[i] = max(minima[i], share)
            remaining -= widths[i]
        }
        var x = bounds.minX
        return widths.map { width in
            defer { x += width }
            return CGRect(x: x, y: bounds.minY, width: width, height: bounds.height)
        }
    }

    /// An app can report no minimum and still refuse an equal share. Keep its
    /// measured width for this arrangement. Each neighbor gets at most one
    /// chance to reveal a larger minimum before we verify the complete group.
    static func fitColumns(in bounds: CGRect, minimumWidths: inout [CGFloat],
                           place: (Int, CGRect) -> CGRect?) -> Bool {
        guard var targets = columnTargets(in: bounds, minimumWidths: minimumWidths) else { return false }
        var constrained = Set<Int>()
        for _ in 0...targets.count {
            var retry = false
            for (i, target) in targets.enumerated() {
                guard let actual = place(i, target) else { return false }
                if nearlyEqual(actual, target) { continue }
                guard actual.width > target.width + 1,
                      abs(actual.height - target.height) < 2 else { return false }
                minimumWidths[i] = max(minimumWidths[i], actual.width)
                guard constrained.insert(i).inserted,
                      let adjusted = columnTargets(in: bounds, minimumWidths: minimumWidths)
                else { return false }
                targets = adjusted
                retry = true
                break
            }
            if !retry { return true }
        }
        return false
    }

    static func arrangeRecent(count: Int, canFit: (Int) -> Bool, apply: (Int) -> Bool,
                              restore: () -> Bool, threeMinimaExceedWidth: () -> Bool = { false }) -> ArrangeResult {
        guard (1...3).contains(count) else { return .unavailable }
        func attempt(_ size: Int) -> ArrangeResult {
            guard canFit(size) else { return .unavailable }
            if apply(size) { return .arranged(size) }
            return restore() ? .unavailable : .pendingRestore
        }
        let first = attempt(count)
        guard first == .unavailable, count == 3, threeMinimaExceedWidth() else { return first }
        return attempt(2)
    }

    func toggle(excluding reserved: Set<CGWindowID> = [],
                joinPair: ((CGWindowID, Set<CGWindowID>) -> String?)? = nil) -> String {
        guard !changing else { return L10n.t("Adjusting windows…", zh: "正在调整窗口") }
        guard AXIsProcessTrusted() else { return L10n.t("Accessibility permission required", zh: "请允许辅助功能权限") }
        changing = true
        defer { changing = false }
        if releaseDisconnectedDisplay() { return L10n.t("Previous display disconnected; ended layout", zh: "原显示器已断开，已结束上次并排") }
        if originalDisplay != nil, !originalSpaceIsCurrent() { return L10n.t("Return to the original desktop to modify this group", zh: "请返回原桌面操作此分组") }
        if !originals.isEmpty {
            let focusedOriginal = frontIsOriginal()
            guard let display = originalDisplay,
                  activationHistory.focusedDisplayID == display.id || focusedOriginal else {
                return L10n.t("Restore windows on their original display", zh: "请在原显示器上还原窗口")
            }
            guard focusedOriginal else { return L10n.t("Focus a grouped window first to restore", zh: "请先聚焦要还原的分组窗口") }
            return undo()
        }
        guard Self.getWindowID != nil else { return L10n.t("Unable to identify desktop windows on this system", zh: "此系统无法识别桌面窗口") }
        activationHistory.refresh()
        let displays = currentDisplays()
        let targetDisplay: Display? = {
            if let focused = activationHistory.focusedDisplayID,
               let match = displays.first(where: { $0.id == focused }) { return match }
            if let front = NSWorkspace.shared.frontmostApplication,
               front.activationPolicy == .regular,
               let origin = Self.taskOrigin(for: front),
               let id = (origin.screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value,
               let match = displays.first(where: { $0.id == id }) { return match }
            if let primaryTop = NSScreen.screens.first?.frame.maxY {
                let mouse = NSEvent.mouseLocation
                let quartzPoint = CGPoint(x: mouse.x, y: primaryTop - mouse.y)
                if let match = displays.first(where: { $0.frame.contains(quartzPoint) }) { return match }
            }
            if let recent = activationHistory.recentDisplayID,
               let match = displays.first(where: { $0.id == recent }) { return match }
            return displays.first(where: { $0.id == CGMainDisplayID() }) ?? displays.first
        }()
        guard let display = targetDisplay else {
            return L10n.t("No active display available", zh: "未找到可用显示器")
        }
        guard let space = AppActivationHistory.activeSpace(on: display.id)?.id else {
            return L10n.t("Unable to determine current desktop", zh: "无法确认当前桌面")
        }
        let local = visibleWindows().filter { window in
            Self.inWorkspace(onScreen: true, windowDisplay: owner(of: window, among: displays)?.id,
                             targetDisplay: display.id, windowSpaces: AppActivationHistory.spaceMemberships(of: window.id), activeSpace: space)
        }
        let unreserved = local.filter { !reserved.contains($0.id) }
        guard !unreserved.isEmpty else {
            return L10n.t("No eligible windows on this desktop", zh: "当前桌面和显示器上还没有可并排的活跃窗口")
        }

        var source: Window?
        var usedFocusedSource = false
        if let front = NSWorkspace.shared.frontmostApplication,
           let frontID = readFocusedWindow(front.processIdentifier),
           let focused = unreserved.first(where: { $0.id == frontID && $0.app.processIdentifier == front.processIdentifier }),
           actuallyFocused(focused) {
            source = focused
            usedFocusedSource = true
        } else {
            source = unreserved.first
        }
        guard let source else { return L10n.t("Current window cannot start a new group", zh: "当前窗口无法用于新分组") }

        let recentAppIDs = activationHistory.recentDisplayID == display.id ? activationHistory.recentAppIDs : []
        let sourceApp = AppActivationHistory.appID(source.app)
        let order = [sourceApp] + recentAppIDs.filter { $0 != sourceApp }
        // Disambiguate the representative before checking reservations. An app's
        // reserved or off-desktop window must not turn an inactive sibling into a visit.
        var representatives = [sourceApp: source.id]
        for appID in order.dropFirst().prefix(2) {
            guard let app = local.first(where: { AppActivationHistory.appID($0.app) == appID })?.app else { continue }
            representatives[appID] = representativeWindow(of: app)
        }
        let sourceIDs = Self.availableRepresentatives(order: order, representatives: representatives,
                                                      local: Set(local.map(\.id)), reserved: reserved)
        var selected = sourceIDs.compactMap { id in local.first(where: { $0.id == id }) }
        if selected.count < 2 {
            // Fall back to visible windows on the current desktop in front-to-back
            // WindowServer order so grouping works immediately without prior app switching
            // or after switching Spaces and returning.
            var seenIDs = Set(selected.map(\.id))
            var seenApps = Set(selected.map { AppActivationHistory.appID($0.app) })
            for candidate in unreserved where selected.count < 3 {
                let appID = AppActivationHistory.appID(candidate.app)
                guard !seenApps.contains(appID) else { continue }
                let repID = representativeWindow(of: candidate.app)
                let chosen = repID.flatMap { id in unreserved.first(where: { $0.id == id }) } ?? candidate
                guard seenIDs.insert(chosen.id).inserted else { continue }
                seenApps.insert(appID)
                selected.append(chosen)
            }
            if selected.count < 2 {
                for candidate in unreserved where selected.count < 2 {
                    guard seenIDs.insert(candidate.id).inserted else { continue }
                    selected.append(candidate)
                }
            }
        }
        if selected.count < 2 {
            let joinCandidates = Self.joinReservedCandidates(
                recentRepresentatives: Array(representatives.values),
                local: Set(local.map(\.id)),
                reserved: reserved
            )
            if let joined = joinPair?(source.id, joinCandidates) { return joined }
            os_log("Insufficient eligible windows on display %{public}u space %{public}llu: local=%{public}d unreserved=%{public}d reserved=%{public}d",
                   log: log, type: .default, display.id, space, Int32(local.count), Int32(unreserved.count), Int32(reserved.count))
            return L10n.t("Need at least 2 eligible windows on this desktop", zh: "当前桌面至少需要两个可加入的新窗口")
        }
        guard AppActivationHistory.activeSpace(on: display.id)?.id == space,
              (!usedFocusedSource || actuallyFocused(source)) else {
            return L10n.t("Active window changed; please try again", zh: "当前窗口已切换，请再试一次")
        }
        originalDisplay = display
        originalSpace = space

        let minima = selected.map { minimumSize(of: $0) ?? .zero }
        var widths = minima.map(\.width)
        var indices = Array(selected.indices)
        var exceededScreen = false
        let result = Self.arrangeRecent(count: selected.count, canFit: { count in
            if count == 2 && selected.count == 3 {
                // Keep the invoking window. Try the most recent partner that fits.
                guard let partner = [1, 2].first(where: {
                    minima[$0].height <= display.usable.height + 1 &&
                    Self.pairTargets(in: display.usable, minimumWidths: [widths[0], widths[$0]]) != nil
                }) else {
                    exceededScreen = true
                    return false
                }
                indices = [0, partner]
            }
            let fits = indices.allSatisfy { minima[$0].height <= display.usable.height + 1 } &&
                Self.columnTargets(in: display.usable, minimumWidths: indices.map { widths[$0] }) != nil
            if !fits { exceededScreen = true }
            return fits
        }, apply: { _ in
            let candidates = indices.map { selected[$0] }
            let ids = Set(candidates.map(\.id))
            self.originals = local.filter { ids.contains($0.id) }
            var measured = indices.map { widths[$0] }
            let complete = self.fit(candidates, on: display, minimumWidths: &measured)
            for (i, width) in zip(indices, measured) { widths[i] = width }
            if !complete {
                exceededScreen = indices.contains(where: { minima[$0].height > display.usable.height + 1 }) ||
                    indices.map({ max(1, ceil(widths[$0])) }).reduce(0, +) > display.usable.width
            }
            return complete
        }, restore: {
            guard self.restoreOriginals(raise: false) else { return false }
            self.originals.removeAll()
            return true
        }, threeMinimaExceedWidth: { widths.map { max(1, ceil($0)) }.reduce(0, +) > display.usable.width })
        switch result {
        case .arranged:
            let status = finish(indices.map { selected[$0] })
            if indices.count < selected.count, let i = selected.indices.first(where: { !indices.contains($0) }) {
                fallbackGuest = selected[i]
                return L10n.t("3 columns exceeded screen width; ", zh: "三栏最小宽度超过屏宽，") + status
            }
            return status
        case .pendingRestore:
            observeFocus()
            if releaseDisconnectedDisplay() { return L10n.t("Previous display disconnected; ended layout", zh: "原显示器已断开，已结束这次并排") }
            if !originalSpaceIsCurrent() { return L10n.t("Desktop changed; return to original desktop to restore", zh: "桌面已切换，请回原桌面还原窗口") }
            return L10n.t("Some windows pending restore; return to original desktop and retry", zh: "部分窗口待还原，请回到原桌面后再按快捷键")
        case .unavailable:
            let names = selected.map(\.name).joined(separator: ", ")
            os_log("Unavailable (exceededScreen=%{public}d) on %{public}@ for %{public}@ widths=%{public}@",
                   log: log, type: .default, Int32(exceededScreen ? 1 : 0),
                   NSStringFromRect(display.usable), names, widths.map { String(Int($0.rounded())) }.joined(separator: ","))
            forget()
            return exceededScreen
                ? L10n.t("These windows cannot fit on the current screen", zh: "当前屏幕放不下这些窗口")
                : L10n.t("Could not arrange these windows; one window did not accept the layout", zh: "未能完成窗口排列，有窗口未接受目标位置或尺寸")
        }
    }

    /// Expand an existing 1- or 2-window group when an unreserved window on the
    /// same desktop would otherwise have no available partner. Keep the group's
    /// original undo geometry.
    func addThirdWindow(_ id: CGWindowID) -> String? {
        guard !changing, isArranged, (1...2).contains(ring.count), originals.count == ring.count,
              originalSpaceIsCurrent(), let display = originalDisplay else { return nil }
        let visible = visibleWindows()
        let byID = Dictionary(uniqueKeysWithValues: visible.map { ($0.id, $0) })
        let existing = ring.compactMap { byID[$0.id] }
        guard existing.count == ring.count, let newcomer = byID[id],
              !ring.contains(where: { $0.id == id }) else { return nil }
        let candidates = existing + [newcomer]
        guard candidates.allSatisfy(canWrite) else { return nil }
        changing = true
        defer { changing = false }
        let previous = originals
        let ids = Set(candidates.map(\.id))
        let before = visible.filter { ids.contains($0.id) }
        let combined = before.map { w in previous.first(where: { $0.id == w.id }) ?? w }
        originals = before
        var widths = candidates.map { minimumSize(of: $0)?.width ?? 0 }
        if fit(candidates, on: display, minimumWidths: &widths) {
            originals = combined
            return finish(candidates)
        }
        if restoreOriginals(raise: false) {
            originals = previous
            if ring.count == 2 {
                return L10n.t("Could not fit 3 windows; kept the 2-column layout", zh: "三个窗口未能完成排列，已恢复原来的两栏")
            }
            let exceeded = widths.map { max(1, ceil($0)) }.reduce(0, +) > display.usable.width
            return exceeded
                ? L10n.t("These windows cannot fit on the current screen", zh: "当前屏幕放不下这些窗口")
                : L10n.t("Could not arrange these windows; one window did not accept the layout", zh: "未能完成窗口排列，有窗口未接受目标位置或尺寸")
        }
        originals = combined
        ring.removeAll()
        isArranged = false
        observeFocus()
        return L10n.t("Some windows pending restore; return to original desktop and retry", zh: "部分窗口待还原，请回到原桌面后再按快捷键")
    }

    private func finish(_ selected: [Window]) -> String {
        ring = selected
        isArranged = true
        raiseInOriginalOrder()
        observeFocus()
        os_log("Arranged %{public}@", log: log, type: .default, selected.map(\.name).joined(separator: ", "))
        return L10n.t("Arranged \(selected.count) columns", zh: "已排为 \(selected.count) 个竖栏")
    }

    private func forget() {
        stopObservingFocus()
        originals.removeAll()
        ring.removeAll()
        originalDisplay = nil
        originalSpace = nil
        fallbackGuest = nil
        isArranged = false
    }

    private func undo(raise: Bool = true) -> String {
        let count = originals.count
        stopObservingFocus()
        isArranged = false
        ring.removeAll()
        if restoreOriginals(raise: raise) {
            forget()
            return L10n.t("Restored \(count) windows", zh: "已还原 \(count) 个窗口的布局")
        }
        observeFocus()
        return L10n.t("Some windows pending restore; show them on the original desktop and retry", zh: "部分窗口待还原，请回到原桌面、显示窗口后再试")
    }

    var ownsFallbackGuestFocus: Bool {
        guard !changing, isArranged, let guest = fallbackGuest, canWrite(guest) else { return false }
        return actuallyFocused(guest)
    }

    func dissolveFromSwitcher() -> String? {
        guard !changing, scopedGroup() != nil else { return nil }
        changing = true
        defer { changing = false }
        return undo(raise: false)
    }

    func stop() {
        let shouldRestore = !originals.isEmpty && originalDisplay?.id == activationHistory.focusedDisplayID &&
            originalSpaceIsCurrent() && AXIsProcessTrusted()
        if shouldRestore { _ = restoreOriginals() }
        forget()
    }

    private func releaseDisconnectedDisplay() -> Bool {
        guard originalDisplay != nil, displayRestoreState() == .disconnected else { return false }
        // macOS relocates these windows. Old global coordinates can now point
        // at a different monitor and must never be replayed on surviving displays.
        forget()
        return true
    }

    private func owner(of window: Window, among displays: [Display]) -> Display? {
        Self.displayIndex(for: window.serverBounds, in: displays.map(\.frame)).map { displays[$0] }
    }

    /// Under Stage Manager, windows parked in other stages' side-strip thumbnails
    /// still report their full unscaled AX frame while WindowServer renders them
    /// shrunk or off-screen in `kCGWindowBounds`. Require the live WindowServer
    /// bounds to match the AX frame so off-stage thumbnails are never treated as
    /// active desktop windows.
    static func isOnStageFrame(windowServerBounds: CGRect, accessibilityFrame: CGRect) -> Bool {
        guard !windowServerBounds.isEmpty, !accessibilityFrame.isEmpty,
              windowServerBounds.origin.x.isFinite, windowServerBounds.origin.y.isFinite,
              windowServerBounds.width.isFinite, windowServerBounds.height.isFinite,
              accessibilityFrame.origin.x.isFinite, accessibilityFrame.origin.y.isFinite,
              accessibilityFrame.width.isFinite, accessibilityFrame.height.isFinite else { return false }
        let tolerance: CGFloat = min(24, max(4, min(accessibilityFrame.width, accessibilityFrame.height) * 0.2))
        return abs(windowServerBounds.minX - accessibilityFrame.minX) <= tolerance &&
            abs(windowServerBounds.minY - accessibilityFrame.minY) <= tolerance &&
            abs(windowServerBounds.width - accessibilityFrame.width) <= tolerance &&
            abs(windowServerBounds.height - accessibilityFrame.height) <= tolerance
    }

    static func inWorkspace(onScreen: Bool, windowDisplay: CGDirectDisplayID?, targetDisplay: CGDirectDisplayID,
                            windowSpaces: [UInt64]?, activeSpace: UInt64?) -> Bool {
        guard onScreen, windowDisplay == targetDisplay, let activeSpace else { return false }
        return windowSpaces.map { Set($0) == [activeSpace] } == true
    }

    private func originalSpaceIsCurrent() -> Bool {
        guard let display = originalDisplay, let space = originalSpace else { return false }
        return AppActivationHistory.activeSpace(on: display.id)?.id == space
    }

    private func liveFrame(_ window: Window, rows: [[String: Any]], displays: [Display]) -> CGRect? {
        guard let display = originalDisplay, !window.app.isHidden, !window.app.isTerminated,
              let row = rows.first(where: { $0[kCGWindowNumber as String] as? CGWindowID == window.id &&
                                            $0[kCGWindowOwnerPID as String] as? pid_t == window.app.processIdentifier }),
              (row[kCGWindowAlpha as String] as? CGFloat ?? 1) > 0, let frame = bounds(of: row), !frame.isEmpty,
              let i = Self.displayIndex(for: frame, in: displays.map(\.frame)),
              Self.inWorkspace(onScreen: true, windowDisplay: displays[i].id, targetDisplay: display.id,
                               windowSpaces: AppActivationHistory.spaceMemberships(of: window.id), activeSpace: originalSpace) else { return nil }
        return frame
    }

    private func canWrite(_ window: Window) -> Bool {
        originalSpaceIsCurrent() && liveFrame(window, rows: windowRows(), displays: currentDisplays()) != nil
    }

    static func displayIndex(for window: CGRect, in screens: [CGRect]) -> Int? {
        var largest: CGFloat = 0
        var index: Int?
        for (i, screen) in screens.enumerated() {
            let overlap = screen.intersection(window)
            let area = overlap.isNull ? 0 : overlap.width * overlap.height
            if area > largest { largest = area; index = i }
        }
        return index
    }

    enum DisplayRestore: Equatable {
        case relocating, disconnected, offset(CGFloat, CGFloat)
    }

    static func restoreDisplay(_ id: CGDirectDisplayID, savedFrame: CGRect,
                               currentFrames: [CGDirectDisplayID: CGRect]) -> DisplayRestore {
        guard !currentFrames.isEmpty else { return .relocating }
        guard let frame = currentFrames[id] else { return .disconnected }
        return .offset(frame.minX - savedFrame.minX, frame.minY - savedFrame.minY)
    }

    private func displayRestoreState() -> DisplayRestore {
        guard let saved = originalDisplay else { return .relocating }
        let frames = Dictionary(uniqueKeysWithValues: currentDisplays().map { ($0.id, $0.frame) })
        return Self.restoreDisplay(saved.id, savedFrame: saved.frame, currentFrames: frames)
    }

    private func fit(_ windows: [Window], on display: Display, minimumWidths: inout [CGFloat]) -> Bool {
        var attempted = Set<CGWindowID>()
        let complete = Self.fitColumns(in: display.usable, minimumWidths: &minimumWidths) { i, target in
            let window = windows[i]
            guard canWrite(window) else {
                os_log("Fit aborted: %{public}@ (id %{public}u) is no longer writable on display %{public}u",
                       log: log, type: .default, window.name, window.id, display.id)
                return nil
            }
            guard let monitor = currentDisplays().first(where: { $0.id == display.id }),
                  nearlyEqual(monitor.usable, display.usable) else {
                os_log("Fit aborted: display %{public}u usable bounds changed", log: log, type: .default, display.id)
                return nil
            }
            guard let frame = readFrame(window.element) else {
                os_log("Fit aborted: could not read AX frame for %{public}@", log: log, type: .default, window.name)
                return nil
            }
            if nearlyEqual(frame, target) { return frame }
            attempted.insert(window.id)
            let placed = place(window, at: target, within: display.usable)
            os_log("%{public}@ target %{public}@ actual %{public}@", log: log, type: .default,
                   window.name, NSStringFromRect(target), placed.frame.map(NSStringFromRect) ?? "unavailable")
            // Some apps reject the requested size but still move and return
            // their usable frame. Verify that frame against the final targets.
            return placed.frame
        }
        // Unattempted windows never enter rollback or the two-pane undo record.
        if !complete { originals.removeAll { !attempted.contains($0.id) } }
        return complete
    }

    private func restoreOriginals(raise: Bool = true) -> Bool {
        guard !originals.isEmpty else { return true }
        guard originalSpaceIsCurrent(), let space = originalSpace, let display = originalDisplay,
              case let .offset(dx, dy) = displayRestoreState() else { return false }
        let active = visibleWindows()
        let available = originals.filter { saved in
            active.contains { $0.id == saved.id && CFEqual($0.element, saved.element) } && canWrite(saved)
        }
        var complete = true
        for window in originals where !available.contains(where: { $0.id == window.id }) && !window.app.isTerminated {
            if let spaces = AppActivationHistory.spaceMemberships(of: window.id), !spaces.isEmpty, Set(spaces) != [space] { continue }
            if let live = active.first(where: { $0.id == window.id }),
               owner(of: live, among: currentDisplays())?.id != display.id { continue }
            var role: CFTypeRef?
            // Closed windows have nothing to restore. Hidden windows, windows on other
            // Spaces, and temporarily unresponsive apps retain their undo records.
            if AXUIElementCopyAttributeValue(window.element, kAXRoleAttribute as CFString, &role) != .invalidUIElement {
                complete = false
            }
        }
        for window in available {
            let target = window.frame.offsetBy(dx: dx, dy: dy)
            var restored = place(window, at: target, within: nil).frame
            if restored.map({ nearlyEqual($0, target) }) != true {
                restored = place(window, at: target, within: nil).frame
            }
            if restored.map({ nearlyEqual($0, target) }) != true {
                os_log("%{public}@ restore target %{public}@ actual %{public}@", log: log, type: .default,
                       window.name, NSStringFromRect(target), restored.map(NSStringFromRect) ?? "unavailable")
                complete = false
            }
        }
        if raise { raiseInOriginalOrder(available) }
        return complete
    }

    private func raiseInOriginalOrder(_ available: [Window]? = nil) {
        guard originalSpaceIsCurrent() else { return }
        let windows = (available ?? originals).filter { canWrite($0) }
        guard let first = windows.first else { return }
        if !first.app.isActive { first.app.activate(options: [.activateIgnoringOtherApps]) }
        for window in windows.reversed() {
            if canWrite(window) { AXUIElementPerformAction(window.element, kAXRaiseAction as CFString) }
        }
    }

    var hasDividers: Bool { isArranged && ring.count >= 2 }

    private func bounds(of row: [String: Any]) -> CGRect? {
        guard let values = row[kCGWindowBounds as String] as? [String: Any] else { return nil }
        return CGRect(dictionaryRepresentation: values as CFDictionary)
    }

    func dividerFrames() -> [CGRect] {
        guard hasDividers, !changing else { return [] }
        return dividerFrames(in: windowRows())
    }

    private func dividerFrames(in rows: [[String: Any]]) -> [CGRect] {
        guard hasDividers, !changing, originalSpaceIsCurrent() else { return [] }
        let displays = currentDisplays()
        var frames: [CGRect] = []
        for window in ring {
            guard let frame = liveFrame(window, rows: rows, displays: displays) else { return [] }
            if let previous = frames.last,
               abs(previous.maxX - frame.minX) >= 2 || abs(previous.minY - frame.minY) >= 2 ||
               abs(previous.maxY - frame.maxY) >= 2 { return [] }
            frames.append(frame)
        }
        return frames
    }

    private func readFocusedWindow(_ pid: pid_t) -> CGWindowID? {
        guard let getWindowID = Self.getWindowID, let value = attribute(AXUIElementCreateApplication(pid), kAXFocusedWindowAttribute),
              CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        var id: CGWindowID = 0
        return getWindowID(value as! AXUIElement, &id) == .success ? id : nil
    }

    // Focus notifications arrive on the main run loop, outside the keyboard
    // filter. An app can own both a grouped window and an unrelated one.
    private func recordFocus(_ pid: pid_t) {
        let id = readFocusedWindow(pid)
        focusedIDs[pid] = id
        if pid == NSWorkspace.shared.frontmostApplication?.processIdentifier,
           let id, ring.contains(where: { $0.id == id && $0.app.processIdentifier == pid }) {
            lastGroupedFocus = id
        }
    }

    private func watchFocus(_ pid: pid_t) {
        guard focusObservers[pid] == nil else { return }
        let update: AXObserverCallback = { _, element, notification, context in
            guard let context else { return }
            let owner = Unmanaged<WindowManager>.fromOpaque(context).takeUnretainedValue()
            if notification as String == kAXUIElementDestroyedNotification {
                DispatchQueue.main.async { [weak owner] in
                    owner?.removeClosed { CFEqual($0.element, element) }
                }
                return
            }
            if notification as String == kAXFocusedWindowChangedNotification {
                var pid: pid_t = 0
                if AXUIElementGetPid(element, &pid) == .success {
                    owner.recordFocus(pid)
                    owner.onWindowFocusChange?()
                }
            } else {
                owner.scheduleMembershipCheck()
            }
        }
        var observer: AXObserver?
        let app = AXUIElementCreateApplication(pid)
        guard AXObserverCreate(pid, update, &observer) == .success, let observer else { return }
        if AXObserverAddNotification(observer, app, kAXFocusedWindowChangedNotification as CFString,
                                     Unmanaged.passUnretained(self).toOpaque()) == .success {
            focusEventPIDs.insert(pid)
        }
        // Keep observing membership even if the app declines focus notifications.
        focusObservers[pid] = observer
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        recordFocus(pid)
    }

    private func observeFocus() {
        stopObservingFocus()
        for pid in Set(originals.map({ $0.app.processIdentifier })) { watchFocus(pid) }
        for window in originals {
            guard let observer = focusObservers[window.app.processIdentifier] else { continue }
            for name in [kAXUIElementDestroyedNotification, kAXWindowMiniaturizedNotification,
                         kAXWindowDeminiaturizedNotification, kAXWindowMovedNotification, kAXWindowResizedNotification,
                         kAXMovedNotification, kAXResizedNotification] {
                AXObserverAddNotification(observer, window.element, name as CFString, Unmanaged.passUnretained(self).toOpaque())
            }
        }
        appActivationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let self, self.originalSpaceIsCurrent(),
                  let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            if self.focusObservers[app.processIdentifier] != nil {
                self.recordFocus(app.processIdentifier)
                self.scheduleMembershipCheck()
            }
        }
        visibleMemberIDs = ring.map(\.id)
        let center = NSWorkspace.shared.notificationCenter
        visibilityObservers = [NSWorkspace.didHideApplicationNotification, NSWorkspace.didUnhideApplicationNotification].map { name in
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                guard let self, let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      self.ring.contains(where: { $0.app.processIdentifier == app.processIdentifier }) else { return }
                self.scheduleMembershipCheck()
            }
        }
    }

    private func scheduleMembershipCheck() {
        guard isArranged else { return }
        membershipCheck?.cancel()
        let check = DispatchWorkItem { [weak self] in
            guard let self, self.isArranged else { return }
            let ids = self.scopedGroup()?.ids ?? []
            guard ids != self.visibleMemberIDs else { return }
            self.visibleMemberIDs = ids
            self.onSpaceExit?()
        }
        membershipCheck = check
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: check)
    }

    func pruneInvalidWindows() {
        guard !changing, (!originals.isEmpty || !ring.isEmpty) else { return }
        if releaseDisconnectedDisplay() { return }
        let onOriginalSpace = originalSpaceIsCurrent()
        removeClosed(notify: false) { window in
            if window.app.isTerminated { return true }
            guard onOriginalSpace else { return false }
            var role: CFTypeRef?
            return AXUIElementCopyAttributeValue(window.element, kAXRoleAttribute as CFString, &role) == .invalidUIElement
        }
    }

    private func removeClosed(notify: Bool = true, where matches: (Window) -> Bool) {
        guard originals.contains(where: matches) || ring.contains(where: matches) else { return }
        originals.removeAll(where: matches)
        ring.removeAll(where: matches)
        if originals.isEmpty && ring.isEmpty { forget() }
        if notify { onSpaceExit?() }
    }

    private func stopObservingFocus() {
        if let appActivationObserver { NSWorkspace.shared.notificationCenter.removeObserver(appActivationObserver) }
        appActivationObserver = nil
        for observer in focusObservers.values {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        }
        focusObservers.removeAll()
        focusEventPIDs.removeAll()
        focusedIDs.removeAll()
        lastGroupedFocus = nil
        membershipCheck?.cancel()
        membershipCheck = nil
        visibleMemberIDs.removeAll()
        for observer in visibilityObservers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        visibilityObservers.removeAll()
        limitedNudge = nil
    }

    private func seam(for id: CGWindowID?, pid: pid_t, delta: CGFloat) -> Int? {
        guard let id, let column = ring.firstIndex(where: { $0.id == id && $0.app.processIdentifier == pid })
        else { return nil }
        return WindowLayout.dividerIndex(focusedColumn: column, count: ring.count, delta: delta)
    }

    /// Called in the event tap: no Accessibility messaging here.
    func keyboardDividerCandidate(for delta: CGFloat) -> Int? {
        guard hasDividers, !changing, let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
              ring.contains(where: { $0.app.processIdentifier == pid }) else { return nil }
        let rows = windowRows()
        guard !dividerFrames(in: rows).isEmpty else { return nil }
        return seam(for: cachedFocusedID(pid, in: rows), pid: pid, delta: delta)
    }

    private func cachedFocusedID(_ pid: pid_t, in rows: [[String: Any]]) -> CGWindowID? {
        if focusEventPIDs.contains(pid) { return focusedIDs[pid] }
        // For apps without AX focus notifications, let an unknown front window
        // keep its keys. The deferred action still rechecks the actual AX focus.
        let top = rows.first { $0[kCGWindowOwnerPID as String] as? pid_t == pid }
        return top?[kCGWindowNumber as String] as? CGWindowID
    }

    func focusedDividerIndex(for delta: CGFloat) -> Int? {
        guard hasDividers, !changing, let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
              ring.contains(where: { $0.app.processIdentifier == pid }), !dividerFrames().isEmpty else { return nil }
        let id = readFocusedWindow(pid)
        focusedIDs[pid] = id
        return seam(for: id, pid: pid, delta: delta)
    }

    /// Test both sides at the actual click height. A floating panel, sheet or
    /// other application's window must receive its own pointer events.
    func canDragDivider(at index: Int, point: CGPoint) -> Bool {
        guard hasDividers, !changing else { return false }
        let rows = windowRows(includingOtherLayers: true)
        let frames = dividerFrames(in: rows)
        guard index >= 0, index < frames.count - 1 else { return false }
        let left = frames[index], right = frames[index + 1]
        guard abs(point.x - left.maxX) <= 6, point.y >= max(left.minY, right.minY),
              point.y < min(left.maxY, right.maxY) else { return false }
        func topWindow(at x: CGFloat) -> CGWindowID? {
            let probe = CGPoint(x: x, y: point.y)
            let row = rows.first {
                $0[kCGWindowOwnerPID as String] as? pid_t != getpid() &&
                ($0[kCGWindowAlpha as String] as? CGFloat ?? 1) > 0 &&
                bounds(of: $0)?.contains(probe) == true
            }
            return row?[kCGWindowNumber as String] as? CGWindowID
        }
        return topWindow(at: min(left.maxX - 2, point.x)) == ring[index].id &&
               topWindow(at: max(right.minX + 2, point.x)) == ring[index + 1].id
    }

    func moveDivider(at index: Int, to x: CGFloat) -> String? {
        let frames = dividerFrames()
        limitedNudge = nil
        return resizeDivider(at: index, to: x, in: frames, keyboard: false)
    }

    func nudgeDivider(at index: Int, by delta: CGFloat) -> String? {
        guard focusedDividerIndex(for: delta) == index else { return nil }
        let frames = dividerFrames()
        guard index >= 0, index < frames.count - 1 else { return nil }
        let edge = frames[index].maxX
        let now = ProcessInfo.processInfo.systemUptime
        if let limited = limitedNudge, limited.index == index, limited.rightward == (delta > 0),
           abs(limited.edge - edge) < 2, now - limited.time < 0.75 {
            limitedNudge?.time = now
            return nil
        }
        limitedNudge = nil
        return resizeDivider(at: index, to: edge + delta, in: frames, keyboard: true)
    }

    private func resizeDivider(at index: Int, to x: CGFloat, in frames: [CGRect], keyboard: Bool) -> String? {
        guard index >= 0, index < frames.count - 1 else { return nil }
        let pair = [ring[index], ring[index + 1]]
        let left = frames[index], right = frames[index + 1]
        // Match the WindowServer snapshot to the AX handles before any write.
        for (window, expected) in zip(pair, [left, right]) {
            guard let frame = readFrame(window.element), nearlyEqual(frame, expected),
                  attribute(window.element, "AXFullScreen") as? Bool != true else { return nil }
        }
        changing = true
        defer { changing = false }
        let bounds = left.union(right)
        let result = WindowLayout.resizeDivider(left: left, right: right, to: x) { side, target in
            let placed = self.place(pair[side], at: target, within: bounds, immediateWhenMatched: keyboard)
            return placed.accepted ? placed.frame : nil
        }
        switch result {
        case .unchanged: return nil
        case .limited:
            if keyboard {
                limitedNudge = (index, x > left.maxX, left.maxX, ProcessInfo.processInfo.systemUptime)
            }
            return L10n.t("Reached window minimum width", zh: "已到窗口的最小宽度")
        case let .failed(restored):
            if keyboard && restored {
                limitedNudge = (index, x > left.maxX, left.maxX, ProcessInfo.processInfo.systemUptime)
            }
            return restored
                ? L10n.t("App rejected width; restored previous divider position", zh: "应用未接受栏宽，已恢复拖动前的位置")
                : L10n.t("Some windows failed to restore; press toggle shortcut to undo", zh: "部分窗口未能恢复，可按排列快捷键还原")
        case let .moved(edge):
            os_log("Divider %d at %.0f, widths %.0f / %.0f", log: log, type: .default,
                   index, Double(edge), Double(edge - left.minX), Double(right.maxX - edge))
            return L10n.t(
                "Resized columns · \(Int((edge - left.minX).rounded())) / \(Int((right.maxX - edge).rounded())) pt",
                zh: "已调整栏宽 · \(Int((edge - left.minX).rounded())) / \(Int((right.maxX - edge).rounded())) 点"
            )
        }
    }

    /// The WindowServer can already show the new key window while the AX
    /// observer is still reporting the previous one (or has no notifications).
    /// Use the front application's first visible normal window in the tap.
    static func frontPaneIndex(rows: [[String: Any]], pid: pid_t, members: [CGWindowID]) -> Int? {
        let front = rows.first {
            $0[kCGWindowOwnerPID as String] as? pid_t == pid &&
            ($0[kCGWindowAlpha as String] as? CGFloat ?? 1) > 0
        }
        guard let id = front?[kCGWindowNumber as String] as? CGWindowID else { return nil }
        return members.firstIndex(of: id)
    }

    struct KeyboardFocus {
        let pid: pid_t
        let id: CGWindowID
    }

    /// Read keyboard focus directly when reserving or executing a system
    /// hotkey. Activation notifications and window stacking can both lag it.
    static func keyboardFocus() -> KeyboardFocus? {
        let system = AXUIElementCreateSystemWide()
        var value: CFTypeRef?
        guard let getWindowID, AXUIElementCopyAttributeValue(system, kAXFocusedApplicationAttribute as CFString, &value) == .success,
              let appValue = value, CFGetTypeID(appValue) == AXUIElementGetTypeID() else { return nil }
        let app = appValue as! AXUIElement
        AXUIElementSetMessagingTimeout(app, 0.10)
        var pid: pid_t = 0, id = CGWindowID(0)
        guard AXUIElementGetPid(app, &pid) == .success,
              AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &value) == .success,
              let window = value, CFGetTypeID(window) == AXUIElementGetTypeID(),
              getWindowID(window as! AXUIElement, &id) == .success else { return nil }
        return KeyboardFocus(pid: pid, id: id)
    }

    private func navigationState(from focus: KeyboardFocus? = nil) -> (live: [Window], index: Int)? {
        guard isArranged, !changing, originalSpaceIsCurrent(),
              let front = focus?.pid ?? NSWorkspace.shared.frontmostApplication?.processIdentifier,
              ring.contains(where: { $0.app.processIdentifier == front }) else { return nil }
        let rows = windowRows()
        let displays = currentDisplays()
        let live = ring.filter { liveFrame($0, rows: rows, displays: displays) != nil }
        let index: Int?
        if let focus { index = live.firstIndex { $0.id == focus.id } }
        else { index = Self.frontPaneIndex(rows: rows, pid: front, members: live.map(\.id)) }
        guard let index, live[index].app.processIdentifier == front else { return nil }
        return (live, index)
    }

    var canCycle: Bool { (navigationState()?.live.count ?? 0) >= 2 }

    func canCycle(from focus: KeyboardFocus) -> Bool { (navigationState(from: focus)?.live.count ?? 0) >= 2 }

    func swapPane(from focus: KeyboardFocus, right: Bool) -> String? {
        guard let state = navigationState(from: focus) else { return nil }
        let id = focus.id
        let next = state.index + (right ? 1 : -1)
        guard state.live.indices.contains(next) else { return nil }
        let pair = [state.live[state.index], state.live[next]]
        guard actuallyFocused(pair[0]),
              let a = ring.firstIndex(where: { $0.id == id }),
              let b = ring.firstIndex(where: { $0.id == pair[1].id }),
              pair.allSatisfy({ canWrite($0) && attribute($0.element, "AXFullScreen") as? Bool != true }),
              let first = readFrame(pair[0].element), let second = readFrame(pair[1].element) else { return nil }
        changing = true
        defer { changing = false }
        let result = WindowLayout.swapFrames(first, second) { index, target in
            let window = pair[index]
            guard self.canWrite(window) else { return nil }
            var origin = target.origin
            guard let value = AXValueCreate(.cgPoint, &origin),
                  AXUIElementSetAttributeValue(window.element, kAXPositionAttribute as CFString, value) == .success else { return nil }
            return self.settled(window.element, expecting: target, immediateWhenMatched: true)
        }
        switch result {
        case .swapped:
            ring.swapAt(a, b)
            limitedNudge = nil
            lastGroupedFocus = id
            scheduleMembershipCheck()
            if !actuallyFocused(pair[0]), !self.focus(pair[0]) {
                return L10n.t("Swapped windows; focus could not be restored", zh: "窗口已交换，焦点未能恢复")
            }
            return right
                ? L10n.t("Swapped with right window", zh: "已与右侧窗口交换位置")
                : L10n.t("Swapped with left window", zh: "已与左侧窗口交换位置")
        case let .failed(restored):
            return restored
                ? L10n.t("Window rejected new position; restored original layout", zh: "窗口未接受新位置，已恢复原位")
                : L10n.t("Some windows failed to restore; undo from the menu bar", zh: "部分窗口未能恢复，可从菜单栏还原")
        }
    }

    static func cycleIndex(from current: Int, in count: Int, forward: Bool) -> Int? {
        guard count >= 2, (0..<count).contains(current) else { return nil }
        return (current + (forward ? 1 : count - 1)) % count
    }

    func cycle(forward: Bool, from focus: KeyboardFocus) -> (apps: [NSRunningApplication], selected: Int, screen: NSScreen)? {
        guard let state = navigationState(from: focus),
              let next = Self.cycleIndex(from: state.index, in: state.live.count, forward: forward) else { return nil }
        return selectPane(state.live[next], from: state.live[state.index])
    }

    func selectPane(index: Int, pid: pid_t) -> (apps: [NSRunningApplication], selected: Int, screen: NSScreen)? {
        guard let state = navigationState(), state.live.indices.contains(index),
              state.live[index].app.processIdentifier == pid else { return nil }
        return selectPane(state.live[index], from: state.live[state.index])
    }

    private func selectPane(_ target: Window, from source: Window) -> (apps: [NSRunningApplication], selected: Int, screen: NSScreen)? {
        guard actuallyFocused(source) else { return nil }
        guard focus(target), let display = originalDisplay,
              let screen = NSScreen.screens.first(where: {
                  ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == display.id
              }), originalSpaceIsCurrent() else { return nil }
        let rows = windowRows(), displays = currentDisplays()
        let live = ring.filter { liveFrame($0, rows: rows, displays: displays) != nil }
        guard let selected = live.firstIndex(where: { $0.id == target.id }),
              actuallyFocused(target) else { return nil }
        focusedIDs[target.app.processIdentifier] = target.id
        lastGroupedFocus = target.id
        os_log("Cycle %{public}@", log: log, type: .default, target.name)
        return (live.map(\.app), selected, screen)
    }

    var groupWindowIDs: Set<CGWindowID> { Set(originals.map(\.id)).union(ring.map(\.id)) }
    var focusedMember: Bool { navigationState() != nil }

    /// Includes a partially completed arrangement whose windows still require undo.
    var ownsFrontWindow: Bool { !changing && frontIsOriginal() }

    private func frontIsOriginal() -> Bool {
        guard originalSpaceIsCurrent(), let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
              let id = readFocusedWindow(pid),
              let window = (ring + originals).first(where: { $0.id == id && $0.app.processIdentifier == pid }) else { return false }
        return canWrite(window) && actuallyFocused(window)
    }

    private var workspaceScreen: NSScreen? {
        guard let display = originalDisplay else { return nil }
        return NSScreen.screens.first { ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == display.id }
    }

    func scopedGroup() -> (ids: [CGWindowID], apps: [NSRunningApplication], screen: NSScreen)? {
        guard isArranged, !changing, originalSpaceIsCurrent(), let screen = workspaceScreen else { return nil }
        let rows = windowRows(), displays = currentDisplays()
        let live = ring.filter { liveFrame($0, rows: rows, displays: displays) != nil }
        guard !live.isEmpty else { return nil }
        return (live.map(\.id), live.map(\.app), screen)
    }

    var memberApplications: [NSRunningApplication] { ring.map(\.app) }

    /// Determine which display owns the gesture, independently of the
    /// application list. A frontmost application may have no open windows.
    static func taskOrigin(for front: NSRunningApplication) -> (screen: NSScreen, window: CGWindowID?)? {
        let screens = NSScreen.screens
        guard let top = screens.first?.frame.maxY else { return nil }
        let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], 0) as? [[String: Any]] ?? []
        if let row = rows.first(where: {
            $0[kCGWindowLayer as String] as? Int == 0 && $0[kCGWindowOwnerPID as String] as? pid_t == front.processIdentifier &&
            ($0[kCGWindowAlpha as String] as? CGFloat ?? 1) > 0
        }), let bounds = row[kCGWindowBounds as String] as? NSDictionary,
           let frame = CGRect(dictionaryRepresentation: bounds), let id = row[kCGWindowNumber as String] as? CGWindowID,
           let index = displayIndex(for: frame, in: screens.map({ quartzRect(fromAppKit: $0.frame, primaryTop: top) })) {
            return (screens[index], id)
        }
        let screen = front.bundleIdentifier == "com.apple.finder"
            ? screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) : NSScreen.main
        return screen.map { ($0, nil) }
    }

    /// Order of raises for a selected native group. Only live panes on the
    /// original desktop participate. The remembered pane is raised last.
    static func activationOrder(frontToBack: [CGWindowID], live: Set<CGWindowID>,
                                remembered: CGWindowID?) -> [CGWindowID] {
        let fronts = frontToBack.filter(live.contains)
        guard let selected = remembered.flatMap({ fronts.contains($0) ? $0 : nil }) ?? fronts.first else { return [] }
        return fronts.reversed().filter { $0 != selected } + [selected]
    }

    /// Called only after the host confirms activation of this group's native
    /// proxy. A regular source window cannot be required while the proxy is frontmost.
    @discardableResult
    func focusGroup() -> Bool {
        guard isArranged, !changing, originalSpaceIsCurrent() else { return false }
        let rows = windowRows(), displays = currentDisplays()
        let live = ring.filter { liveFrame($0, rows: rows, displays: displays) != nil }
        let byID = Dictionary(uniqueKeysWithValues: live.map { ($0.id, $0) })
        let order = Self.activationOrder(frontToBack: rows.compactMap { $0[kCGWindowNumber as String] as? CGWindowID },
                                         live: Set(byID.keys), remembered: lastGroupedFocus)
        guard let id = order.last, let target = byID[id], focus(target) else { return false }
        if order.count > 1 {
            for other in order.dropLast() {
                if let window = byID[other], canWrite(window) { AXUIElementPerformAction(window.element, kAXRaiseAction as CFString) }
            }
            guard focus(target) else { return false }
        }
        lastGroupedFocus = target.id
        focusedIDs[target.app.processIdentifier] = target.id
        return true
    }

    private func actuallyFocused(_ window: Window) -> Bool {
        guard let value = attribute(AXUIElementCreateSystemWide(), kAXFocusedApplicationAttribute),
              CFGetTypeID(value) == AXUIElementGetTypeID() else { return false }
        var pid: pid_t = 0
        guard AXUIElementGetPid(value as! AXUIElement, &pid) == .success,
              pid == window.app.processIdentifier else { return false }
        return readFocusedWindow(pid) == window.id
    }

    private func hasOnlyLocalWindows(_ window: Window) -> Bool {
        guard let getWindowID = Self.getWindowID, let display = originalDisplay, let space = originalSpace,
              let elements = attribute(AXUIElementCreateApplication(window.app.processIdentifier),
                                       kAXWindowsAttribute) as? [AXUIElement], !elements.isEmpty else { return false }
        let rows = windowRows(), displays = currentDisplays()
        return elements.allSatisfy { element in
            var id: CGWindowID = 0
            guard getWindowID(element, &id) == .success,
                  let row = rows.first(where: { $0[kCGWindowNumber as String] as? CGWindowID == id }),
                  let frame = bounds(of: row), let i = Self.displayIndex(for: frame, in: displays.map(\.frame)) else { return false }
            return Self.inWorkspace(onScreen: true, windowDisplay: displays[i].id, targetDisplay: display.id,
                                    windowSpaces: AppActivationHistory.spaceMemberships(of: id), activeSpace: space)
        }
    }

    private func focus(_ target: Window) -> Bool {
        guard canWrite(target), attribute(target.element, "AXFullScreen") as? Bool != true,
              attribute(target.element, kAXMinimizedAttribute) as? Bool != true else { return false }
        // Set the actual local window first. Activating an app before choosing
        // its window can take the user to that app's last-used Space.
        AXUIElementSetAttributeValue(target.element, kAXMainAttribute as CFString, kCFBooleanTrue)
        guard canWrite(target), AXUIElementPerformAction(target.element, kAXRaiseAction as CFString) == .success,
              canWrite(target) else { return false }
        let pid = target.app.processIdentifier
        if !target.app.isActive {
            // Some inactive apps publish no AXFocusedWindow. Only activate such
            // an app if all its windows are verifiably local.
            guard readFocusedWindow(pid) == target.id || hasOnlyLocalWindows(target),
                  canWrite(target), target.app.activate(options: [.activateIgnoringOtherApps]) else { return false }
        }
        guard canWrite(target) else { return false }
        AXUIElementPerformAction(target.element, kAXRaiseAction as CFString)
        // LaunchServices activation may be asynchronous. Verify via the system
        // AX element, independent of queued NSWorkspace focus notifications.
        let deadline = ProcessInfo.processInfo.systemUptime + 0.13
        repeat {
            guard canWrite(target) else { return false }
            if actuallyFocused(target) { return true }
            if ProcessInfo.processInfo.systemUptime >= deadline { return false }
            Thread.sleep(forTimeInterval: 0.012)
        } while true
    }

    static func quartzRect(fromAppKit rect: CGRect, primaryTop: CGFloat) -> CGRect {
        CGRect(x: rect.minX, y: primaryTop - rect.maxY, width: rect.width, height: rect.height)
    }

    private func currentDisplays() -> [Display] {
        let screens = NSScreen.screens
        guard let top = screens.first?.frame.maxY else { return [] }
        return screens.compactMap { screen in
            guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
            return Display(id: id.uint32Value, frame: Self.quartzRect(fromAppKit: screen.frame, primaryTop: top),
                           usable: Self.quartzRect(fromAppKit: screen.visibleFrame, primaryTop: top))
        }
    }

    private func windowRows(includingOtherLayers: Bool = false) -> [[String: Any]] {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
        let rows = list as? [[String: Any]] ?? []
        return includingOtherLayers ? rows : rows.filter { $0[kCGWindowLayer as String] as? Int == 0 }
    }

    private func windowElements(for pid: pid_t, hasSubstantialWindow: Bool) -> [AXUIElement] {
        let appElement = AXUIElementCreateApplication(pid)
        func collect() -> [AXUIElement] {
            var elements = (attribute(appElement, kAXWindowsAttribute) as? [AXUIElement]) ?? []
            for name in [kAXFocusedWindowAttribute, kAXMainWindowAttribute] {
                if let value = attribute(appElement, name), CFGetTypeID(value) == AXUIElementGetTypeID() {
                    elements.append(value as! AXUIElement)
                }
            }
            return elements
        }
        var elements = collect()
        if elements.isEmpty && hasSubstantialWindow {
            // Some Electron/Chromium apps do not expose AX windows until
            // AXManualAccessibility is requested.
            if AXUIElementSetAttributeValue(appElement, "AXManualAccessibility" as CFString, kCFBooleanTrue) == .success {
                elements = collect()
            }
        }
        return elements
    }

    private func visibleWindows() -> [Window] {
        guard let getWindowID = Self.getWindowID else { return [] }
        var pids = Set<pid_t>()
        var substantialPIDs = Set<pid_t>()
        var order: [CGWindowID: Int] = [:]
        var serverBounds: [CGWindowID: CGRect] = [:]
        for (index, row) in windowRows().enumerated() {
            guard let pid = row[kCGWindowOwnerPID as String] as? pid_t, pid != getpid(),
                  let number = row[kCGWindowNumber as String] as? CGWindowID,
                  (row[kCGWindowAlpha as String] as? CGFloat ?? 1) > 0,
                  let rowBounds = bounds(of: row), !rowBounds.isEmpty else { continue }
            pids.insert(pid)
            order[number] = index
            serverBounds[number] = rowBounds
            if rowBounds.width >= 100, rowBounds.height >= 100 {
                substantialPIDs.insert(pid)
            }
        }
        var result: [Window] = []
        var seen = Set<CGWindowID>()
        for pid in pids {
            guard let app = NSRunningApplication(processIdentifier: pid),
                  app.activationPolicy == .regular, !app.isHidden
            else { continue }
            let elements = windowElements(for: pid, hasSubstantialWindow: substantialPIDs.contains(pid))
            if elements.isEmpty && substantialPIDs.contains(pid) {
                os_log("Skipping %{public}@ (pid %{public}d): no AX windows exposed",
                       log: log, type: .default, app.localizedName ?? "unknown", pid)
                continue
            }
            for element in elements {
                var id: CGWindowID = 0
                guard getWindowID(element, &id) == .success, order[id] != nil,
                      let cgBounds = serverBounds[id], !seen.contains(id) else { continue }
                let role = attribute(element, kAXRoleAttribute) as? String
                let subrole = attribute(element, kAXSubroleAttribute) as? String
                guard AppActivationHistory.isEligibleWindowRole(role: role, subrole: subrole),
                      attribute(element, kAXMinimizedAttribute) as? Bool != true,
                      attribute(element, "AXFullScreen") as? Bool != true,
                      isSettable(element, kAXSizeAttribute), isSettable(element, kAXPositionAttribute),
                      let frame = readFrame(element) else { continue }
                if subrole != kAXStandardWindowSubrole, frame.width < 100 || frame.height < 100 { continue }
                guard Self.isOnStageFrame(windowServerBounds: cgBounds, accessibilityFrame: frame) else {
                    os_log("Skipping off-stage %{public}@ (id %{public}u): server %{public}@ ax %{public}@",
                           log: log, type: .default, app.localizedName ?? "unknown", id,
                           NSStringFromRect(cgBounds), NSStringFromRect(frame))
                    continue
                }
                seen.insert(id)
                result.append(Window(id: id, element: element, frame: frame, serverBounds: cgBounds, app: app))
            }
        }
        return result.sorted { order[$0.id]! < order[$1.id]! }
    }

    private func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }

    private func isSettable(_ element: AXUIElement, _ name: String) -> Bool {
        var settable = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(element, name as CFString, &settable) == .success && settable.boolValue
    }

    private func readFrame(_ element: AXUIElement) -> CGRect? {
        var point = CGPoint.zero
        var size = CGSize.zero
        var values: CFArray?
        let names = [kAXPositionAttribute, kAXSizeAttribute] as CFArray
        if AXUIElementCopyMultipleAttributeValues(element, names, [], &values) == .success,
           let list = values as? [AnyObject], list.count == 2,
           CFGetTypeID(list[0]) == AXValueGetTypeID(), CFGetTypeID(list[1]) == AXValueGetTypeID(),
           AXValueGetValue(list[0] as! AXValue, .cgPoint, &point),
           AXValueGetValue(list[1] as! AXValue, .cgSize, &size),
           size.width > 0, size.height > 0 {
            return CGRect(origin: point, size: size)
        }
        guard let posValue = attribute(element, kAXPositionAttribute), CFGetTypeID(posValue) == AXValueGetTypeID(),
              let sizeValue = attribute(element, kAXSizeAttribute), CFGetTypeID(sizeValue) == AXValueGetTypeID(),
              AXValueGetValue(posValue as! AXValue, .cgPoint, &point),
              AXValueGetValue(sizeValue as! AXValue, .cgSize, &size),
              size.width > 0, size.height > 0 else { return nil }
        return CGRect(origin: point, size: size)
    }

    private func minimumSize(of window: Window) -> CGSize? {
        for name in ["AXMinSize", "AXMinimumSize"] {
            guard let raw = attribute(window.element, name), CFGetTypeID(raw) == AXValueGetTypeID() else { continue }
            var size = CGSize.zero
            if AXValueGetValue(raw as! AXValue, .cgSize, &size),
               size.width > 0, size.height >= 0, size.width.isFinite, size.height.isFinite { return size }
        }
        return nil
    }

    /// AX geometry is asynchronous for some apps. Take several read-only samples between writes.
    private func settled(_ element: AXUIElement, expecting target: CGRect, immediateWhenMatched: Bool = false) -> CGRect? {
        var previous = readFrame(element)
        if immediateWhenMatched {
            for _ in 0..<3 {
                if let frame = previous, nearlyEqual(frame, target) { return frame }
                Thread.sleep(forTimeInterval: 0.008)
                previous = readFrame(element)
            }
            if let frame = previous, nearlyEqual(frame, target) { return frame }
        }
        var quiet = 0
        for _ in 0..<13 {
            Thread.sleep(forTimeInterval: 0.045)
            guard let next = readFrame(element) else { return nil }
            quiet = previous.map { nearlyEqual($0, next) } == true ? quiet + 1 : 0
            if quiet >= (nearlyEqual(next, target) ? 2 : 5) { return next }
            previous = next
        }
        return previous
    }

    @discardableResult
    private func place(_ window: Window, at target: CGRect, within bounds: CGRect?,
                       immediateWhenMatched: Bool = false) -> (frame: CGRect?, accepted: Bool) {
        guard canWrite(window), let current = readFrame(window.element) else { return (nil, false) }
        if nearlyEqual(current, target) { return (current, true) }
        let app = AXUIElementCreateApplication(window.app.processIdentifier)
        let key = "AXEnhancedUserInterface" as CFString
        let enhanced = attribute(app, key as String) as? Bool
        let suspended = enhanced == true && AXUIElementSetAttributeValue(app, key, kCFBooleanFalse) == .success
        os_log("%{public}@ AXEnhancedUI %{public}@ suspended %{public}d", log: log, type: .default,
               window.name, enhanced.map { String($0) } ?? "unavailable", Int32(suspended ? 1 : 0))
        defer {
            if suspended {
                var restored = AXUIElementSetAttributeValue(app, key, kCFBooleanTrue)
                if restored != .success { restored = AXUIElementSetAttributeValue(app, key, kCFBooleanTrue) }
                if restored != .success {
                    os_log("%{public}@ restore AXEnhancedUI error %{public}d", log: log, type: .error,
                           window.name, restored.rawValue)
                }
            }
        }
        let minimum = minimumSize(of: window) ?? .zero
        var size = CGSize(width: max(target.width, minimum.width), height: max(target.height, minimum.height))
        guard let axSize = AXValueCreate(.cgSize, &size) else { return (nil, false) }
        func position(for size: CGSize) -> CGPoint {
            guard let bounds else { return target.origin }
            return CGPoint(x: max(bounds.minX, min(target.minX, bounds.maxX - size.width)),
                           y: max(bounds.minY, min(target.minY, bounds.maxY - size.height)))
        }
        func move(to origin: CGPoint) -> AXError {
            var point = origin
            guard canWrite(window) else { return .invalidUIElement }
            guard let value = AXValueCreate(.cgPoint, &point) else { return .illegalArgument }
            return AXUIElementSetAttributeValue(window.element, kAXPositionAttribute as CFString, value)
        }
        func resize() -> AXError {
            guard canWrite(window) else { return .invalidUIElement }
            return AXUIElementSetAttributeValue(window.element, kAXSizeAttribute as CFString, axSize)
        }
        let first = resize()
        let anchor = position(for: readFrame(window.element)?.size ?? size)
        var moved = move(to: anchor)
        var resized = resize()
        var result = settled(window.element, expecting: target, immediateWhenMatched: immediateWhenMatched)
        if let actual = result {
            let desired = position(for: actual.size)
            if abs(actual.minX - desired.x) >= 2 || abs(actual.minY - desired.y) >= 2 {
                moved = move(to: desired)
                result = settled(window.element, expecting: CGRect(origin: desired, size: actual.size),
                                 immediateWhenMatched: immediateWhenMatched)
            }
        }
        if let actual = result,
           actual.width < size.width - 1 || actual.height < size.height - 1 {
            // An async move away from the right/bottom screen edge can unlock
            // room that macOS clamped during the initial resize.
            resized = resize()
            result = settled(window.element, expecting: target, immediateWhenMatched: immediateWhenMatched)
            if let afterResize = result {
                let desired = position(for: afterResize.size)
                if abs(afterResize.minX - desired.x) >= 2 || abs(afterResize.minY - desired.y) >= 2 {
                    moved = move(to: desired)
                    result = settled(window.element, expecting: CGRect(origin: desired, size: afterResize.size),
                                     immediateWhenMatched: immediateWhenMatched)
                }
            }
        }
        if first != .success || moved != .success || resized != .success {
            os_log("%{public}@ AX size/position/size results %{public}d %{public}d %{public}d", log: log, type: .default,
                   window.name, first.rawValue, moved.rawValue, resized.rawValue)
        }
        guard canWrite(window) else { return (nil, false) }
        return (result, moved == .success && resized == .success)
    }

}

private func nearlyEqual(_ a: CGRect, _ b: CGRect) -> Bool {
    abs(a.minX - b.minX) < 2 && abs(a.minY - b.minY) < 2 &&
    abs(a.width - b.width) < 2 && abs(a.height - b.height) < 2
}
