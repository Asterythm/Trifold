// Concatenate with AppActivationHistory.swift for access to its notification
// handlers. The injected front/focus providers never activate an application,
// install an input tap, move a pointer or post events to another process.
import AppKit

private extension AppActivationHistory {
    var rawVisits: [String] { history.visits }

    func notifyActivation(of app: NSRunningApplication) {
        activated(Notification(name: NSWorkspace.didActivateApplicationNotification, userInfo: [
            NSWorkspace.applicationUserInfoKey: app
        ]))
    }

    func notifySpaceChange() { spaceChanged(Notification(name: NSWorkspace.activeSpaceDidChangeNotification)) }
}

private func drainCallbacks(for seconds: TimeInterval) {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
        _ = RunLoop.main.run(mode: .default, before: min(deadline, Date().addingTimeInterval(0.005)))
    }
}

@main
enum AppActivationHistoryChecks {
    static func main() {
        var n = 0
        func check(_ value: Bool, _ description: String) {
            precondition(value, description)
            n += 1
        }

        for (a, b) in [("A", "B"), ("B", "A")] {
            var visits = AppVisitHistory()
            for id in ["C", a, b, a] { visits.recordVisit(id) }
            check(visits.recentAppIDs == [a, b, "C"], "one ABA keeps the third actual app")
            visits.recordVisit(a)
            check(visits.visits == ["C", a, b, a], "same-app repeats cannot complete alternation")
            visits.recordVisit(b)
            check(visits.visits == [a, b, a, b] && visits.recentAppIDs == [b, a], "four alternate activations select two")
            visits.recordVisit(a)
            check(visits.recentAppIDs == [a, b], "ongoing alternation retains pair in recent order")
            visits.recordVisit("D")
            check(visits.recentAppIDs == ["D", a, b], "another actual app ends alternation immediately")
        }

        // Compare the compact timeline to the original product rule for every
        // sequence of up to six activations, including adjacent duplicates.
        var patterns = 0
        func enumerate(_ stream: [String], compact: AppVisitHistory) {
            var full: [String] = []
            for id in stream where full.last != id { full.append(id) }
            let tail = Array(full.suffix(4))
            var seen = Set<String>()
            let recent = Array(full.reversed().filter { seen.insert($0).inserted }.prefix(3))
            let alternates = tail.count == 4 && tail[0] == tail[2] && tail[1] == tail[3]
            let expected = alternates ? [tail[3], tail[2]] : recent
            precondition(compact.visits == tail && compact.recentAppIDs == expected,
                         "Wrong layout for activation stream \(stream)")
            patterns += 1
            if stream.count < 6 {
                for next in ["A", "B", "C", "D"] {
                    var state = compact
                    state.recordVisit(next)
                    enumerate(stream + [next], compact: state)
                }
            }
        }
        enumerate([], compact: AppVisitHistory())
        check(patterns == 5461, "all streams through depth 6 were tested")

        // NSRunningApplication is the actual notification payload type. Use three
        // running app identities, but control the active snapshots in memory.
        var seen = Set<String>()
        let regular = NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular && $0.bundleIdentifier.map { seen.insert($0).inserted } == true
        }
        guard regular.count >= 3, let accessory = NSWorkspace.shared.runningApplications.first(where: {
            $0.activationPolicy == .accessory
        }) else { fatalError("These local fixtures require three regular app processes and one accessory process") }
        let (a, b, c) = (regular[0], regular[1], regular[2])
        let (A, B, C) = (a.bundleIdentifier!, b.bundleIdentifier!, c.bundleIdentifier!)
        let left = DesktopSpace(id: 110, uuid: "activation-test-first")
        let right = DesktopSpace(id: 210, uuid: "activation-test-second")
        let otherDesk = DesktopSpace(id: 111, uuid: "activation-test-other")
        var spaces: [CGDirectDisplayID: DesktopSpace] = [1: left, 2: right]
        let work = ActiveWindowContext(display: 1, space: left)
        var front: NSRunningApplication? = nil
        var contexts = [a.processIdentifier: work, b.processIdentifier: work, c.processIdentifier: work]
        let suite = "org.trifoldapp.Trifold.activation-tests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        func newTracker() -> AppActivationHistory {
            AppActivationHistory(defaults: defaults, frontmost: { front },
                                 focusedContext: { contexts[$0.processIdentifier] }, currentSpace: { spaces[$0] })
        }
        let tracker = newTracker()
        tracker.start()
        defer { tracker.stop() }
        check(tracker.rawVisits.isEmpty, "no current foreground application produces no history")
        front = a
        tracker.refresh()
        check(tracker.rawVisits == [A] && tracker.recentAppIDs == [A],
              "first usable active app is the only cold-start visit")
        tracker.notifyActivation(of: a)
        tracker.refresh()
        check(tracker.rawVisits == [A], "clicking or typing repeatedly in the current app adds no visits")
        tracker.notifyActivation(of: b)
        check(tracker.rawVisits == [A], "a background or stale notification cannot select its app")

        // The same OS notification represents Dock, Spotlight, an app raising
        // itself and keyboard switching. New front app identity is sufficient.
        front = c
        tracker.notifyActivation(of: c)
        tracker.refresh()
        front = a
        tracker.notifyActivation(of: a)
        front = b
        tracker.notifyActivation(of: b)
        front = a
        tracker.notifyActivation(of: a)
        tracker.refresh()
        check(tracker.rawVisits == [C, A, B, A] && tracker.recentAppIDs == [A, B, C],
              "activation alone records three apps, requiring no prior mouse or keyboard action")
        front = b
        tracker.notifyActivation(of: b)
        tracker.refresh()
        check(tracker.rawVisits == [A, B, A, B] && tracker.recentAppIDs == [B, A],
              "mixed origins of activation form the same ABAB pair")
        tracker.notifyActivation(of: b)
        tracker.refresh()
        check(tracker.rawVisits == [A, B, A, B], "repeated active-app notifications never double count one visit")
        let restarted = newTracker()
        restarted.start()
        check(restarted.recentAppIDs == [B, A] && restarted.rawVisits == [A, B, A, B],
              "restart in verified same monitor and Space preserves ABAB without a duplicate")
        restarted.stop()

        front = accessory
        tracker.notifyActivation(of: accessory)
        tracker.refresh()
        check(tracker.rawVisits == [A, B, A, B], "menu-bar/accessory processes do not become workspace targets")

        // Activation arrives before the destination has finished focusing a
        // standard window. Confirm when the AX context actually becomes usable.
        contexts[c.processIdentifier] = nil
        front = c
        tracker.notifyActivation(of: c)
        check(tracker.rawVisits == [A, B, A, B], "unverified destination window is not yet a visit")
        contexts[c.processIdentifier] = work
        drainCallbacks(for: 0.35)
        check(tracker.rawVisits.last == C && tracker.recentAppIDs == [C, B, A],
              "focus settling shortly after activation commits without fresh user input")

        // A slow application's delayed retry must not commit after focus moved away.
        let beforeLate = tracker.rawVisits
        contexts[a.processIdentifier] = nil
        front = a
        tracker.notifyActivation(of: a)
        front = c
        tracker.notifyActivation(of: c)
        contexts[a.processIdentifier] = work
        drainCallbacks(for: 0.35)
        check(tracker.rawVisits == beforeLate, "superseded focus retry does not add a stale visit")

        // Same app on another monitor or desktop has no shared timeline.
        contexts[c.processIdentifier] = ActiveWindowContext(display: 2, space: right)
        tracker.refresh()
        check(tracker.recentDisplayID == 2 && tracker.recentAppIDs == [C] && tracker.rawVisits == [C],
              "same app moved to another monitor starts a separate work context")
        spaces[2] = otherDesk
        contexts[c.processIdentifier] = ActiveWindowContext(display: 2, space: otherDesk)
        tracker.notifySpaceChange()
        tracker.refresh()
        check(tracker.recentDisplayID == 2 && tracker.rawVisits == [C], "desktop change seeds only verified current app")
        contexts[a.processIdentifier] = ActiveWindowContext(display: 2, space: right)
        front = a
        tracker.notifyActivation(of: a)
        tracker.refresh()
        check(tracker.rawVisits == [C], "off-Space focused window cannot contaminate the new desktop")
        spaces[2] = nil
        let unknown = newTracker()
        unknown.start()
        check(unknown.recentAppIDs.isEmpty, "restart cannot restore previous history on an unverified desktop")
        unknown.stop()

        defaults.removePersistentDomain(forName: suite)
        defaults.set(["visits": [C, A, B, A], "mostRecent": [A, B, C], "display": 1, "space": left.uuid]
                     as [String: Any], forKey: "CommandTabVisits.v2")
        front = a
        contexts[a.processIdentifier] = work
        let scopedLegacy = newTracker()
        scopedLegacy.start()
        check(scopedLegacy.rawVisits == [C, A, B, A] && scopedLegacy.recentAppIDs == [A, B, C],
              "verified scoped v2 visits transfer to the foreground history once")
        front = b
        scopedLegacy.notifyActivation(of: b)
        scopedLegacy.refresh()
        check(scopedLegacy.recentAppIDs == [B, A] && scopedLegacy.rawVisits == [A, B, A, B],
              "actual new active app completes alternation across migration")
        scopedLegacy.stop()

        defaults.removePersistentDomain(forName: suite)
        defaults.set([C, A, B], forKey: "CommandTabVisits.v1")
        front = a
        contexts[a.processIdentifier] = work
        let migrated = newTracker()
        migrated.start()
        check(migrated.recentAppIDs == [A] && migrated.rawVisits == [A],
              "unscoped old history cannot contribute on cold launch; only actual foreground is seeded")
        migrated.stop()
        print("\(n) active-app, focus and scope checks passed, including \(patterns) activation patterns.")
    }
}
