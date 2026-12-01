import AppKit

enum SwitchTarget: Hashable {
    case group(UUID)
    case application(pid_t)
}

struct TaskSession {
    var items: [(target: SwitchTarget, app: NSRunningApplication)]
    let screen: NSScreen
    let origin: CGWindowID?
    let originPID: pid_t
    var selected: Int

    mutating func step(forward: Bool) {
        if selected < 0 { selected = forward ? 0 : items.count - 1 }
        else { selected = (selected + (forward ? 1 : items.count - 1)) % items.count }
    }
}

/// Each manager owns the exact window IDs and undo frames from a single arrangement.
final class WorkspaceGroups {
    private struct Group {
        let id: UUID
        let firstDividerToken: Int
        let manager: WindowManager
    }

    private let activationHistory = AppActivationHistory()
    private var groups: [Group] = []
    private var nextDividerToken = 0
    private var dragGroupID: UUID?
    private var notifyingChange = false
    var onSpaceExit: (() -> Void)?
    var onWindowFocusChange: (() -> Void)?

    var isArranged: Bool { groups.contains { $0.manager.isArranged } }
    var hasDividers: Bool { groups.contains { $0.manager.hasDividers } }
    private var reserved: Set<CGWindowID> {
        groups.reduce(into: Set<CGWindowID>()) { $0.formUnion($1.manager.groupWindowIDs) }
    }

    func startActivationTracking() { activationHistory.start() }

    func toggle() -> String {
        pruneEmptyGroups()
        if let owner = groups.first(where: { $0.manager.ownsFrontWindow }) {
            let status = owner.manager.toggle()
            dragGroupID = nil
            groupChanged()
            return status
        }

        if let pair = groups.first(where: { $0.manager.ownsFallbackGuestFocus }),
           let message = pair.manager.dissolveFromSwitcher() {
            groupChanged()
            return message
        }

        let manager = WindowManager(activationHistory: activationHistory)
        let status = manager.toggle(excluding: reserved) { id, recentReserved in
            let owners = self.groups.filter { !$0.manager.groupWindowIDs.isDisjoint(with: recentReserved) }
            guard owners.count == 1, let message = owners[0].manager.addThirdWindow(id) else { return nil }
            self.groupChanged()
            return message
        }
        // Failed partial placements can still own an undo snapshot.
        if !manager.groupWindowIDs.isEmpty {
            let group = Group(id: UUID(), firstDividerToken: nextDividerToken, manager: manager)
            nextDividerToken += 2 // A group has at most two interior seams.
            groups.append(group)
            manager.onWindowFocusChange = { [weak self] in self?.onWindowFocusChange?() }
            manager.onSpaceExit = { [weak self] in self?.groupChanged() }
            groupChanged()
        }
        return status
    }

    private func pruneEmptyGroups() {
        for group in groups { group.manager.pruneInvalidWindows() }
        groups.removeAll { $0.manager.groupWindowIDs.isEmpty }
    }

    private func groupChanged() {
        pruneEmptyGroups()
        dragGroupID = nil
        // A single Space change notifies every manager. Publish the complete
        // set after the current batch, without activating any proxy or window.
        guard !notifyingChange else { return }
        notifyingChange = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.notifyingChange = false
            self.onSpaceExit?()
        }
    }

    func stop() {
        let existing = groups
        groups.removeAll()
        dragGroupID = nil
        for group in existing {
            group.manager.onSpaceExit = nil
            group.manager.stop()
        }
        activationHistory.stop()
    }

    private var focusedGroup: Group? { groups.first { $0.manager.focusedMember } }
    var canCycle: Bool { groups.contains { $0.manager.canCycle } }
    private func keyboardGroup() -> (manager: WindowManager, focus: WindowManager.KeyboardFocus)? {
        guard !groups.isEmpty, let focus = WindowManager.keyboardFocus(),
              let group = groups.first(where: { $0.manager.groupWindowIDs.contains(focus.id) }) else { return nil }
        return (group.manager, focus)
    }

    var canReservePaneKeys: Bool {
        guard let group = keyboardGroup() else { return false }
        return group.manager.canCycle(from: group.focus)
    }

    var nativeGroups: [(id: UUID, apps: [NSRunningApplication])] {
        groups.compactMap { group in
            guard let live = group.manager.scopedGroup() else { return nil }
            return (group.id, live.apps)
        }
    }

    var activeGroupCount: Int {
        groups.filter { $0.manager.isArranged }.count
    }

    var isFrontWindowGrouped: Bool {
        groups.contains { $0.manager.ownsFrontWindow || $0.manager.ownsFallbackGuestFocus }
    }

    func groupTitle(for id: UUID) -> String? {
        guard let group = groups.first(where: { $0.id == id }),
              let live = group.manager.scopedGroup() else { return nil }
        let names = live.apps.compactMap {
            $0.localizedName ?? $0.bundleURL?.deletingPathExtension().lastPathComponent
        }
        return names.isEmpty ? nil : names.joined(separator: " · ")
    }

    static func taskTargets(processes: [pid_t], membership: [pid_t: [UUID]],
                            focusedGroup: UUID?) -> [SwitchTarget] {
        var seen = Set<SwitchTarget>()
        var order: [SwitchTarget] = []
        if let focusedGroup {
            seen.insert(.group(focusedGroup))
            order.append(.group(focusedGroup))
        }
        for pid in processes {
            let targets = membership[pid]?.map(SwitchTarget.group) ?? [.application(pid)]
            for target in targets where seen.insert(target).inserted { order.append(target) }
        }
        return order
    }

    func taskSession() -> TaskSession? {
        guard let front = NSWorkspace.shared.frontmostApplication,
              let origin = WindowManager.taskOrigin(for: front) else { return nil }
        var membership: [pid_t: [UUID]] = [:]
        var representatives: [SwitchTarget: NSRunningApplication] = [:]
        var focusedGroup: UUID?
        for group in groups {
            guard let panes = group.manager.scopedGroup(), panes.screen == origin.screen else { continue }
            representatives[.group(group.id)] = panes.apps.first
            if let window = origin.window, panes.ids.contains(window) { focusedGroup = group.id }
            for app in group.manager.memberApplications {
                membership[app.processIdentifier, default: []].append(group.id)
            }
        }
        guard !membership.isEmpty else { return nil }

        let regular = NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular && !$0.isTerminated &&
            $0.bundleIdentifier?.hasPrefix("org.trifoldapp.Trifold.group.") != true
        }
        for app in regular { representatives[.application(app.processIdentifier)] = app }
        let candidates = [front.processIdentifier] + activationHistory.activeProcesses + regular.map(\.processIdentifier)
        let ordered = Self.taskTargets(processes: candidates.filter { representatives[.application($0)] != nil },
                                       membership: membership, focusedGroup: focusedGroup)
        let items = ordered.compactMap { target in representatives[target].map { (target, $0) } }
        guard !items.isEmpty else { return nil }
        let current = focusedGroup != nil || representatives[.application(front.processIdentifier)] != nil
        return TaskSession(items: items, screen: origin.screen, origin: origin.window, originPID: front.processIdentifier,
                           selected: current ? 0 : -1)
    }

    func dissolve(_ id: UUID) -> String? {
        guard let group = groups.first(where: { $0.id == id }),
              let result = group.manager.dissolveFromSwitcher() else { return nil }
        groupChanged()
        return result
    }

    func selectPane(index: Int, pid: pid_t) -> (apps: [NSRunningApplication], selected: Int, screen: NSScreen)? {
        focusedGroup?.manager.selectPane(index: index, pid: pid)
    }

    func commit(_ session: TaskSession) {
        guard session.items.indices.contains(session.selected),
              let now = taskSession(), now.screen == session.screen, now.origin == session.origin,
              now.originPID == session.originPID else { return }
        let target = session.items[session.selected].target
        guard let item = now.items.first(where: { $0.target == target }),
              now.selected < 0 || target != now.items[now.selected].target else { return }
        switch target {
        case let .group(id): _ = focusNativeGroup(id)
        case .application:
            if item.app.isHidden { item.app.unhide() }
            item.app.activate(options: [.activateIgnoringOtherApps])
        }
    }

    /// The caller validates that the corresponding proxy actually became active.
    @discardableResult
    func focusNativeGroup(_ id: UUID) -> Bool {
        groups.first(where: { $0.id == id })?.manager.focusGroup() ?? false
    }

    func cycle(forward: Bool) -> (apps: [NSRunningApplication], selected: Int, screen: NSScreen)? {
        guard let group = keyboardGroup() else { return nil }
        return group.manager.cycle(forward: forward, from: group.focus)
    }

    var swapSource: CGWindowID? {
        guard let group = keyboardGroup(), group.manager.canCycle(from: group.focus) else { return nil }
        return group.focus.id
    }

    func swapPane(source id: CGWindowID, right: Bool) -> String? {
        guard let group = keyboardGroup(), group.focus.id == id else { return nil }
        return group.manager.swapPane(from: group.focus, right: right)
    }

    func dividerFrames() -> [CGRect] {
        let group = focusedGroup
        dragGroupID = group?.id
        return group?.manager.dividerFrames() ?? []
    }

    func canDragDivider(at index: Int, point: CGPoint) -> Bool {
        guard let group = groups.first(where: { $0.id == dragGroupID }) else { return false }
        return group.manager.canDragDivider(at: index, point: point)
    }

    func moveDivider(at index: Int, to x: CGFloat) -> String? {
        guard let group = focusedGroup, group.id == dragGroupID else { return nil }
        return group.manager.moveDivider(at: index, to: x)
    }

    // WorkspaceDividerKeys checks its token again on each held/queued step.
    // Giving each group its own tokens prevents a delayed step from resizing
    // another group's identically indexed seam when focus moves between panes.
    func keyboardDividerCandidate(for delta: CGFloat) -> Int? {
        for group in groups {
            if let index = group.manager.keyboardDividerCandidate(for: delta) { return group.firstDividerToken + index }
        }
        return nil
    }

    func nudgeDivider(at token: Int, by delta: CGFloat) -> String? {
        guard let group = groups.first(where: {
            token == $0.firstDividerToken || token == $0.firstDividerToken + 1
        }) else { return nil }
        return group.manager.nudgeDivider(at: token - group.firstDividerToken, by: delta)
    }

}
