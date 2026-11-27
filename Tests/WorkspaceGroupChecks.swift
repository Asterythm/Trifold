import AppKit

@main
enum WorkspaceGroupChecks {
    static func main() {
        var checks = 0
        func check(_ value: Bool, _ message: String) {
            precondition(value, message)
            checks += 1
        }
        let empty = WorkspaceGroups()
        check(empty.nativeGroups.isEmpty, "No native entry for an empty workspace")
        check(!empty.focusNativeGroup(UUID()), "An unknown or retired proxy never focuses a window")

        let g = UUID(), h = UUID()
        let owners: [pid_t: [UUID]] = [1: [g,h], 2: [g], 4: [h]]
        let tasks: [pid_t] = [3,1,2,3,4,5,6]
        check(WorkspaceGroups.taskTargets(processes: tasks, membership: owners, focusedGroup: nil)
              == [.application(3), .group(g), .group(h), .application(5), .application(6)],
              "All regular processes participate even without local visible windows; grouped apps collapse")
        check(WorkspaceGroups.taskTargets(processes: [1,3,2,4,5], membership: owners, focusedGroup: h)
              == [.group(h), .group(g), .application(3), .application(5)], "Current group leads when an app has two groups")
        check(WorkspaceGroups.taskTargets(processes: [2,1,5,6,3], membership: [1:[g],2:[g]], focusedGroup: nil)
              == [.group(g), .application(5), .application(6), .application(3)], "Outside apps retain recency order")
        check(WorkspaceGroups.taskTargets(processes: [2,1], membership: [1:[g],2:[g]], focusedGroup: g)
              == [.group(g)], "One group occupies one slot")
        let frontRows: [[String: Any]] = [
            [kCGWindowOwnerPID as String: pid_t(1), kCGWindowNumber as String: CGWindowID(3), kCGWindowAlpha as String: CGFloat(0)],
            [kCGWindowOwnerPID as String: pid_t(1), kCGWindowNumber as String: CGWindowID(4)],
            [kCGWindowOwnerPID as String: pid_t(1), kCGWindowNumber as String: CGWindowID(5)]
        ]
        check(WindowManager.frontPaneIndex(rows: frontRows, pid: 1, members: [9,4]) == 1,
              "A newly frontmost pane works before any AX notification, even behind an invisible window")
        check(WindowManager.frontPaneIndex(rows: frontRows, pid: 1, members: [9,5]) == nil,
              "An unrelated front window of the same app keeps its shortcut")

        let rows: [CGWindowID] = [90, 23, 44, 21, 55, 22]
        let ids: Set<CGWindowID> = [21, 22, 23]
        check(WindowManager.activationOrder(frontToBack: rows, live: ids, remembered: 21) == [22, 23, 21],
              "Raise live panes back-to-front and finish on the remembered pane")
        check(WindowManager.activationOrder(frontToBack: rows, live: ids, remembered: nil) == [22, 21, 23],
              "The group's frontmost pane is a deterministic fallback")
        check(WindowManager.activationOrder(frontToBack: rows, live: [22, 23], remembered: 21) == [22, 23],
              "A closed, minimized or migrated remembered window is never raised")
        check(WindowManager.activationOrder(frontToBack: rows, live: [21], remembered: 22) == [21],
              "A surviving single-pane group remains a usable native target")
        check(WindowManager.activationOrder(frontToBack: rows, live: [], remembered: 21).isEmpty,
              "A group with no panes on this display and Space is ineligible")
        check(WindowManager.activationOrder(frontToBack: [90, 44], live: ids, remembered: 21).isEmpty,
              "A vanished window cannot be promoted solely from the saved layout")

        for count in 2...3 {
            for start in 0..<count {
                let f = WindowManager.cycleIndex(from: start, in: count, forward: true)
                let r = WindowManager.cycleIndex(from: start, in: count, forward: false)
                check(f == (start + 1) % count, "Forward cycling wraps in column order")
                check(r == (start + count - 1) % count, "Reverse cycling wraps in column order")
                check(f.flatMap { WindowManager.cycleIndex(from: $0, in: count, forward: false) } == start,
                      "Direction changes are reversible")
            }
        }
        for count in 0...1 {
            check(WindowManager.cycleIndex(from: 0, in: count, forward: true) == nil,
                  "A single surviving pane leaves the shortcut available")
        }
        check(WindowManager.cycleIndex(from: -1, in: 3, forward: false) == nil, "Stale focus cannot cycle")
        check(WindowManager.cycleIndex(from: 2, in: 2, forward: true) == nil, "A removed column cannot cycle")
        print("\(checks) native-group activation, scope and bidirectional navigation checks passed.")
    }
}
