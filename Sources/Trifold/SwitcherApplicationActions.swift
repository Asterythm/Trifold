import AppKit
import ApplicationServices

/// Operate on the selected process even when a different application owns the keyboard.
enum SwitcherApplicationActions {
    private static func attribute(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, key as CFString, &value) == .success else { return nil }
        return value
    }

    private static func element(_ value: CFTypeRef?) -> AXUIElement? {
        guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    @discardableResult
    static func close(in app: NSRunningApplication) -> Bool {
        guard !app.isTerminated else { return false }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.25)
        // Use the application's own Command-W command, which may close a tab
        // or open a save sheet. Never dispatch a session-wide keyboard shortcut.
        if let bar = element(attribute(root, kAXMenuBarAttribute)),
           let menus = attribute(bar, kAXChildrenAttribute) as? [AXUIElement] {
            var commandWDisabled = false
            for menu in menus where !commandWDisabled {
                guard let submenu = (attribute(menu, kAXChildrenAttribute) as? [AXUIElement])?.first,
                      let items = attribute(submenu, kAXChildrenAttribute) as? [AXUIElement] else { continue }
                for item in items where (attribute(item, kAXMenuItemCmdCharAttribute) as? String)?.lowercased() == "w" &&
                        (attribute(item, kAXMenuItemCmdModifiersAttribute) as? NSNumber)?.intValue == 0 {
                    if attribute(item, kAXEnabledAttribute) as? Bool == true {
                        return AXUIElementPerformAction(item, kAXPressAction as CFString) == .success
                    }
                    commandWDisabled = true
                    break
                }
            }
        }
        guard let window = element(attribute(root, kAXFocusedWindowAttribute)) ?? element(attribute(root, kAXMainWindowAttribute)),
              let close = element(attribute(window, kAXCloseButtonAttribute)),
              attribute(close, kAXEnabledAttribute) as? Bool == true else { return false }
        return AXUIElementPerformAction(close, kAXPressAction as CFString) == .success
    }

    static func restoreMinimized(in app: NSRunningApplication) {
        let root = AXUIElementCreateApplication(app.processIdentifier)
        guard !app.isTerminated, let windows = attribute(root, kAXWindowsAttribute) as? [AXUIElement],
              let window = windows.first(where: { attribute($0, kAXMinimizedAttribute) as? Bool == true }) else { return }
        AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
    }

    static func showWindows(of app: NSRunningApplication) {
        guard !app.isTerminated else { return }
        if app.isHidden { app.unhide() }
        guard app.activate(options: [.activateIgnoringOtherApps]) else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            guard NSWorkspace.shared.frontmostApplication?.isEqual(app) == true,
                  let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.exposelauncher"),
                  let executable = Bundle(url: url)?.executableURL else { return }
            let control = Process()
            control.executableURL = executable
            control.arguments = ["2"]
            try? control.run()
        }
    }
}
