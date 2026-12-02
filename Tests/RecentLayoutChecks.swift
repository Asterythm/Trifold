import CoreGraphics

@main
enum RecentLayoutChecks {
    static func main() {
        var checked = 0
        func check(_ value: Bool, _ message: String) {
            precondition(value, message)
            checked += 1
        }

        let apps = ["mail", "editor", "editor", "chat", "shell", "mail", "browser"]
        let cases: [([String], [String], [Int])] = [
            (apps, ["closed", "browser", "editor", "chat", "browser"], [6, 1]),
            (apps, ["editor", "editor", "shell"], [1, 4]),
            (apps, ["editor", "shell", "editor", "chat", "browser"], [1, 4]),
            (apps, ["browser", "chat", "shell", "editor"], [6, 3, 4]),
            (apps, [], []),
            (["editor", "editor", "mail", "mail"], ["closed", "mail"], [2]),
            (["chat", "chat", "chat"], ["chat", "chat", "chat"], [0]),
            (["chat", "chat", "chat"], ["editor"], []),
            ([], ["closed"], []),
        ]
        for (visible, recency, expected) in cases {
            let selected = WindowManager.recentWindowIndices(appIDs: visible, recentAppIDs: recency)
            check(selected == expected, "only the last three visits participate; repeated and unavailable visits never pull in another app")
        }

        // External displays may extend above, left or right of the primary in
        // AppKit. AX and WindowServer share a top-left Quartz coordinate space.
        let monitors: [(CGRect, CGRect)] = [
            (CGRect(x: 0, y: 0, width: 1512, height: 982),
             CGRect(x: 0, y: 0, width: 1512, height: 982)),
            (CGRect(x: -1920, y: 0, width: 1920, height: 1080),
             CGRect(x: -1920, y: -98, width: 1920, height: 1080)),
            (CGRect(x: 0, y: 982, width: 1920, height: 1080),
             CGRect(x: 0, y: -1080, width: 1920, height: 1080)),
            (CGRect(x: 1512, y: -200, width: 1920, height: 1080),
             CGRect(x: 1512, y: 102, width: 1920, height: 1080))
        ]
        for (appKit, quartz) in monitors {
            let region = WindowManager.quartzRect(fromAppKit: appKit, primaryTop: 982)
            check(region == quartz, "external monitor location respects the primary display's top edge")
            let layout = WindowLayout.columns(in: region, count: 3)
            check(layout.count == 3 && layout.first?.minX == region.minX && layout.last?.maxX == region.maxX &&
                  layout.allSatisfy { region.contains($0) }, "window rectangles remain inside the selected display")
        }

        let quartzScreens = monitors.map { $0.1 }
        let crossingLeft = CGRect(x: -300, y: 40, width: 400, height: 500)
        let crossingAbove = CGRect(x: 100, y: -60, width: 400, height: 100)
        check(WindowManager.displayIndex(for: crossingLeft, in: quartzScreens) == 1,
              "straddling window belongs to external left where most area falls")
        check(WindowManager.displayIndex(for: crossingAbove, in: [quartzScreens[0], quartzScreens[2]]) == 1,
              "straddling window belongs to external above where most area falls")
        check(WindowManager.displayIndex(for: CGRect(x: 5000, y: 5000, width: 50, height: 50),
                                         in: quartzScreens) == nil, "offscreen windows do not choose a monitor")
        let primary: CGDirectDisplayID = 1, ext: CGDirectDisplayID = 2
        let old = quartzScreens[1]
        check(WindowManager.restoreDisplay(ext, savedFrame: old, currentFrames: [:]) == .relocating,
              "transient no-screen list preserves undo during reconfiguration")
        check(WindowManager.restoreDisplay(ext, savedFrame: old, currentFrames: [primary: quartzScreens[0]])
                == .disconnected, "retired external monitor does not permanently block future arrangements")
        check(WindowManager.restoreDisplay(ext, savedFrame: old, currentFrames: [primary: quartzScreens[0], ext: old])
                == .offset(0, 0), "same external screen restores without translation")
        let relocated = old.offsetBy(dx: 3432, dy: 98)
        check(WindowManager.restoreDisplay(ext, savedFrame: old, currentFrames: [primary: quartzScreens[0], ext: relocated])
                == .offset(3432, 98), "repositioned monitor translates undo frames into its new global coordinates")

        // Two windows of one app share its bundle ID; a window on another
        // desktop or monitor can never stand in for the current one.
        let sameAppWindows: [(String, Bool, CGDirectDisplayID?, [UInt64]?)] = [
            ("A", true, ext, [102]),
            ("A", true, primary, [101]),
            ("A", true, ext, [101]),
            ("B", false, ext, [101]),
            ("B", true, ext, [101]),
            ("C", true, ext, nil)
        ]
        let scoped = sameAppWindows.indices.filter {
            let (_, shown, display, spaces) = sameAppWindows[$0]
            return WindowManager.inWorkspace(onScreen: shown, windowDisplay: display, targetDisplay: ext,
                                             windowSpaces: spaces, activeSpace: 101)
        }
        let chosen = WindowManager.recentWindowIndices(appIDs: scoped.map { sameAppWindows[$0].0 },
                                                       recentAppIDs: ["A", "B", "C"]).map { scoped[$0] }
        check(chosen == [2, 4], "window selection uses the eligible window of A and B on this exact display and Space")
        check(!WindowManager.inWorkspace(onScreen: true, windowDisplay: ext, targetDisplay: ext,
                                         windowSpaces: [101, 102], activeSpace: 101),
              "a pinned All Desktops window cannot be moved from one desktop")
        check(!WindowManager.inWorkspace(onScreen: true, windowDisplay: nil, targetDisplay: ext,
                                         windowSpaces: [101], activeSpace: 101), "unknown display cannot leak into a known Space")
        check(!WindowManager.inWorkspace(onScreen: false, windowDisplay: ext, targetDisplay: ext,
                                         windowSpaces: nil, activeSpace: nil),
              "when Space IDs are unavailable a hidden window can never join")
        check(!WindowManager.inWorkspace(onScreen: true, windowDisplay: ext, targetDisplay: ext,
                                         windowSpaces: nil, activeSpace: nil),
              "even an on-screen window cannot stand in for a verified active Space")

        // The most recent app is the rearmost of its app group in the native
        // window list. Give each distinct window a different original position.
        let indices = WindowManager.recentWindowIndices(appIDs: apps, recentAppIDs: ["browser", "editor", "chat"])
        let screen = CGRect(x: -1500, y: 33, width: 1500, height: 900)
        let original = apps.indices.map { CGRect(x: CGFloat($0 * 40) - 1300, y: 60, width: 450, height: 600) }
        var live = original
        var trace: [String] = []
        let outcome = WindowManager.arrangeRecent(count: indices.count, canFit: { count in
            trace.append("fit\(count)")
            return true
        }, apply: { count in
            trace.append("apply\(count)")
            if count == 2 { check(live == original, "successful restore must precede fallback") }
            let frames = WindowLayout.columns(in: screen, count: count)
            for (i, frame) in zip(indices.prefix(count), frames) { live[i] = frame }
            return count == 2
        }, restore: {
            trace.append("restore")
            live = original
            return true
        })
        check(outcome == .unavailable && trace == ["fit3", "apply3", "restore"] && live == original,
              "a failed triplet restores every original without silently creating a pair")

        typealias Outcome = WindowManager.ArrangeResult
        func scenario(_ count: Int, fit: Set<Int>, apply: Set<Int>, restores: [Bool],
                      _ expected: Outcome, _ expectedTrace: [String]) {
            var order: [String] = []
            var index = 0
            let result = WindowManager.arrangeRecent(count: count, canFit: { n in
                order.append("fit\(n)")
                return fit.contains(n)
            }, apply: { n in
                order.append("apply\(n)")
                return apply.contains(n)
            }, restore: {
                order.append("restore")
                precondition(index < restores.count, "unnecessary restore")
                defer { index += 1 }
                return restores[index]
            })
            check(result == expected && order == expectedTrace, "arrange outcome and exact mutations")
        }

        scenario(3, fit: [2, 3], apply: [3], restores: [], .arranged(3), ["fit3", "apply3"])
        scenario(3, fit: [2], apply: [2], restores: [], .unavailable, ["fit3"])
        scenario(3, fit: [], apply: [], restores: [], .unavailable, ["fit3"])
        scenario(3, fit: [2, 3], apply: [], restores: [false], .pendingRestore, ["fit3", "apply3", "restore"])
        scenario(3, fit: [2, 3], apply: [], restores: [true, true], .unavailable,
                 ["fit3", "apply3", "restore"])
        scenario(3, fit: [2], apply: [], restores: [], .unavailable, ["fit3"])
        scenario(2, fit: [2], apply: [2], restores: [], .arranged(2), ["fit2", "apply2"])
        scenario(2, fit: [2], apply: [], restores: [true], .unavailable, ["fit2", "apply2", "restore"])
        scenario(1, fit: [1], apply: [1], restores: [], .arranged(1), ["fit1", "apply1"])
        // A wide pane in a compact layout. Check both reported
        // and subsequently observed minima in both app orders.
        let desktop = CGRect(x: -1512, y: 33, width: 1512, height: 949)
        let equal = WindowLayout.columns(in: desktop, count: 2)
        check(WindowManager.pairTargets(in: desktop, minimumWidths: [0, 0]) == equal,
              "unknown minima start at the 756-point seam")
        for widePaneIndex in [0, 1] {
            for flexibleMinimum: CGFloat in [0, 500, 532] {
                var minima = [flexibleMinimum, flexibleMinimum]
                minima[widePaneIndex] = 980
                let pair = WindowManager.pairTargets(in: desktop, minimumWidths: minima)
                check(pair?.count == 2 && pair?[widePaneIndex].width == 980 && pair?[1 - widePaneIndex].width == 532,
                      "wide app gets its minimum and the flexible neighbor gets the rest")
                if let pair {
                    check(pair[0].union(pair[1]) == desktop && pair[0].maxX == pair[1].minX,
                          "asymmetric pair stays contiguous and fills the whole display")
                }
            }
            let saved = [CGRect(x: -1400, y: 79, width: 1000, height: 700),
                         CGRect(x: -1070, y: 83, width: 1000, height: 760),
                         CGRect(x: -730, y: 91, width: 670, height: 815)]
            func runNativeClampScenario(count: Int, neighborMin: CGFloat, rejectPosition: Bool = false) -> (Outcome, [CGRect], Int) {
                var live = saved
                var measured = [CGFloat](repeating: 0, count: 3)
                var nativeMinimum: [CGFloat] = [neighborMin, neighborMin, 500]
                nativeMinimum[widePaneIndex] = 980
                var rollbacks = 0
                let result = WindowManager.arrangeRecent(count: count, canFit: { _ in true }, apply: { n in
                    var lowerBounds = Array(measured.prefix(n))
                    let fitted = WindowManager.fitColumns(in: desktop, minimumWidths: &lowerBounds) { i, request in
                        var actual = request
                        actual.size.width = max(request.width, nativeMinimum[i])
                        actual.origin.x = min(request.minX, desktop.maxX - actual.width)
                        if rejectPosition && i == 1 { actual.origin.y += 12 }
                        live[i] = actual
                        return actual
                    }
                    for i in lowerBounds.indices { measured[i] = lowerBounds[i] }
                    return fitted
                }, restore: {
                    rollbacks += 1
                    live = saved
                    return true
                }, threeMinimaExceedWidth: { measured.reduce(0,+) > desktop.width })
                return (result, live, rollbacks)
            }
            for initialCount in [2, 3] {
                let (adjusted, live, rollbacks) = runNativeClampScenario(count: initialCount, neighborMin: 500)
                check(adjusted == .arranged(2) && rollbacks == initialCount - 2 && live[widePaneIndex].width == 980,
                      "a measured 980 + 500 + 500 exceeds 1512 points and permits the pair")
                check(live[0].maxX == live[1].minX && live[2] == saved[2], "third frame untouched after fallback")
                let (overlap, stacked, restores) = runNativeClampScenario(count: initialCount, neighborMin: 640)
                check(overlap == .unavailable && stacked == saved && restores >= 1, "an oversized pair rolls back without overlap")
                let (failed, unchanged, restored) = runNativeClampScenario(count: initialCount, neighborMin: 640,
                                                                          rejectPosition: true)
                check(failed == .unavailable && restored >= 1 && unchanged == saved,
                      "position rejection restores all original frames")
            }
        }
        for minima: [CGFloat] in [[980, 533], [533, 980], [980, 980]] {
            let pair = WindowManager.pairTargets(in: desktop, minimumWidths: minima)
            check(pair == nil, "two known minima wider than the screen cannot create overlapping panes")
        }
        let externalFrame = CGRect(x: 0, y: 30, width: 1920, height: 1050)
        for n in 0..<3 {
            var minima = [CGFloat](repeating: 0, count: 3)
            var frames = Array(repeating: CGRect.zero, count: 3)
            check(WindowManager.fitColumns(in: externalFrame, minimumWidths: &minima) { i, target in
                var actual = target
                if i == n { actual.size.width = max(900, target.width) }
                frames[i] = actual
                return actual
            }, "learn the wide pane minimum on the external display")
            check(frames.enumerated().allSatisfy { $1.width == ($0 == n ? 900 : 510) } &&
                  frames.first?.minX == 0 && frames.last?.maxX == 1920, "900 plus two equal 510-point panes")
        }
        check(AppActivationHistory.isEligibleWindowRole(role: kAXWindowRole, subrole: kAXStandardWindowSubrole),
              "standard AXWindow is eligible")
        check(AppActivationHistory.isEligibleWindowRole(role: nil, subrole: kAXStandardWindowSubrole),
              "standard subrole alone is eligible")
        check(AppActivationHistory.isEligibleWindowRole(role: kAXWindowRole, subrole: nil),
              "AXWindow without subrole is eligible")
        check(AppActivationHistory.isEligibleWindowRole(role: kAXWindowRole, subrole: ""),
              "AXWindow with empty subrole is eligible")
        check(AppActivationHistory.isEligibleWindowRole(role: kAXWindowRole, subrole: kAXUnknownSubrole),
              "AXWindow with AXUnknown subrole is eligible")
        for excludedSubrole in [kAXDialogSubrole, kAXSystemDialogSubrole, kAXFloatingWindowSubrole, kAXSystemFloatingWindowSubrole, "AXSheet"] {
            check(!AppActivationHistory.isEligibleWindowRole(role: kAXWindowRole, subrole: excludedSubrole),
                  "non-standard window subrole \(excludedSubrole) is excluded")
        }
        check(!AppActivationHistory.isEligibleWindowRole(role: kAXApplicationRole, subrole: nil),
              "non-window AX role is excluded")
        check(!AppActivationHistory.isEligibleWindowRole(role: nil, subrole: nil),
              "missing role and subrole is excluded")

        let sharedSpaceRows: [[String: Any]] = [["Display Identifier": "Main", "id": 1]]
        check(AppActivationHistory.matchingDisplaySpacesRow(in: sharedSpaceRows, displayUUID: "EXT-UUID", isMainDisplay: false)?["id"] as? Int == 1,
              "single Main display space row applies to secondary display when separate Spaces is off")
        let separateSpaceRows: [[String: Any]] = [
            ["Display Identifier": "Main", "id": 1],
            ["Display Identifier": "ext-uuid", "id": 2]
        ]
        check(AppActivationHistory.matchingDisplaySpacesRow(in: separateSpaceRows, displayUUID: "EXT-UUID", isMainDisplay: false)?["id"] as? Int == 2,
              "separate Spaces matches display UUID case-insensitively")
        check(AppActivationHistory.matchingDisplaySpacesRow(in: separateSpaceRows, displayUUID: "OTHER-UUID", isMainDisplay: false) == nil,
              "separate Spaces does not misassign Main row to an unknown secondary display")

        check(WindowManager.joinReservedCandidates(recentRepresentatives: [10, 20], local: [10, 20, 30], reserved: [20, 30]) == [20],
              "prefer recently visited reserved window when joining an existing group")
        check(WindowManager.joinReservedCandidates(recentRepresentatives: [10], local: [10, 20, 30], reserved: [20, 30, 99]) == [20, 30],
              "fall back to local reserved windows when activation history was cleared after Space switch")
        check(WindowManager.joinReservedCandidates(recentRepresentatives: [10], local: [10], reserved: [99]).isEmpty,
              "off-desktop reserved windows are never join candidates")

        check(WindowManager.isOnStageFrame(
            windowServerBounds: CGRect(x: 458, y: 38, width: 1054, height: 944),
            accessibilityFrame: CGRect(x: 458, y: 38, width: 1054, height: 944)
        ), "matching WindowServer and AX frames identify an on-stage window")
        check(WindowManager.isOnStageFrame(
            windowServerBounds: CGRect(x: 0, y: 38, width: 756, height: 944),
            accessibilityFrame: CGRect(x: 2, y: 39, width: 754, height: 942)
        ), "minor border or rounding deltas still count as on-stage")
        check(WindowManager.isOnStageFrame(
            windowServerBounds: CGRect(x: 1200, y: 100, width: 900, height: 700),
            accessibilityFrame: CGRect(x: 1200, y: 100, width: 900, height: 700)
        ), "partially off-screen on-stage window still matches its AX frame")
        check(!WindowManager.isOnStageFrame(
            windowServerBounds: CGRect(x: -305, y: 433, width: 33, height: 62),
            accessibilityFrame: CGRect(x: 200, y: 100, width: 1200, height: 800)
        ), "auto-hidden Stage Manager strip thumbnail is excluded")
        check(!WindowManager.isOnStageFrame(
            windowServerBounds: CGRect(x: 12, y: 200, width: 140, height: 95),
            accessibilityFrame: CGRect(x: 200, y: 100, width: 1200, height: 800)
        ), "visible Stage Manager side-strip thumbnail is excluded")
        check(!WindowManager.isOnStageFrame(
            windowServerBounds: CGRect(x: 16, y: 180, width: 50, height: 40),
            accessibilityFrame: CGRect(x: 16, y: 180, width: 160, height: 120)
        ), "small window shrunk into a Stage Manager thumbnail is excluded")
        check(!WindowManager.isOnStageFrame(
            windowServerBounds: .zero,
            accessibilityFrame: CGRect(x: 100, y: 100, width: 800, height: 600)
        ), "empty WindowServer bounds are excluded")

        print("\(checked) recency, selection, flexible widths and rollback checks passed.")
    }
}
