import AppKit
import ApplicationServices
import Carbon
import os.log

private let appName = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "Trifold"
private let toggleSignature: OSType = 0x54494C45

private let shortcutReleased: EventHandlerUPP = { _, event, _ in
    guard let event else { return OSStatus(eventNotHandledErr) }
    var received = EventHotKeyID()
    let result = GetEventParameter(event, EventParamName(kEventParamDirectObject),
                                   EventParamType(typeEventHotKeyID), nil,
                                   MemoryLayout<EventHotKeyID>.size, nil, &received)
    guard result == noErr, received.signature == toggleSignature,
          let delegate = NSApp.delegate as? AppDelegate, delegate.ownsToggle(received.id) else { return OSStatus(eventNotHandledErr) }
    delegate.toggleWindows()
    return noErr
}

private final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let windows = WorkspaceGroups()
    private let switcherHUD = WorkspaceSwitcherHUD()
    private lazy var nativeEntries = NativeGroupEntries { [weak self] id in
        guard let self, self.windows.focusNativeGroup(id) else { return }
        self.dividers.refreshFrames()
    }
    private var taskSession: TaskSession?
    private var taskRevision: UInt = 0
    private var skipActivation = Set<SwitchTarget>()
    private var hoveredPane: SwitcherItem.ID?
    private lazy var switcher: WorkspaceSwitcher = WorkspaceSwitcher(
        canCycle: { [weak self] in self?.windows.canCycle ?? false },
        cycle: { [weak self] forward in self?.cycleGroupedWindow(forward: forward) },
        endPresentation: { [weak self] in self?.switcherHUD.hide() },
        stepTask: { [weak self] forward in self?.stepTask(forward: forward) ?? false },
        finishTasks: { [weak self] commit in self?.finishTasks(commit: commit) }
    )
    private lazy var dividers = WorkspaceDividers(
        frames: { [weak self] in self?.windows.dividerFrames() ?? [] },
        canDrag: { [weak self] index, point in self?.windows.canDragDivider(at: index, point: point) ?? false },
        move: { [weak self] index, x in
            guard let self, let message = self.windows.moveDivider(at: index, to: x) else { return }
            self.showStatus(message)
            os_log("Divider: %{public}@", log: self.log, type: .default, message)
        }
    )
    private lazy var dividerKeys = WorkspaceDividerKeys(
        target: { [weak self] delta in self?.windows.keyboardDividerCandidate(for: delta) },
        nudge: { [weak self] index, delta in
            guard let self, let message = self.windows.nudgeDivider(at: index, by: delta) else { return }
            self.dividers.refreshFrames()
            self.showStatus(message)
        },
        swapSource: { [weak self] in self?.windows.swapSource },
        swap: { [weak self] id, right in self?.swapWindow(id, right: right) }
    )
    private var isPlacingWindows = false
    private var statusItem: NSStatusItem!
    private var clearMenuMessage: DispatchWorkItem?
    private var hotKey: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private var toggleID: UInt32 = 0
    private let permissionItem = NSMenuItem(title: L10n.t("Accessibility Permission Required — Set Up…", zh: "需要辅助功能权限 — 点击授权…"), action: #selector(showOnboarding), keyEquivalent: "")
    private let permissionSeparator = NSMenuItem.separator()
    private let toggleItem = NSMenuItem(title: L10n.t("Arrange Windows", zh: "并排最近窗口"), action: #selector(toggleWindows), keyEquivalent: "")
    private let cheatSheetMenu = NSMenu(title: L10n.t("Shortcut Reference", zh: "快捷键速查"))
    private let loginMenuItem = NSMenuItem(title: L10n.t("Launch at Login", zh: "开机自动启动"), action: #selector(toggleLoginItem), keyEquivalent: "")
    private var bindings = ShortcutBindings.defaults
    private var shortcutLabel: String { bindings.label(.toggleGroup) }
    private var shortcutAPI: ShortcutAPI?
    private var isSuspendedForRecording = false
    private var accessibilityObserver: NSObjectProtocol?
    private lazy var preferences: ShortcutPreferences = {
        let controller = ShortcutPreferences { [unowned self] changes in try self.applyBindings(changes) }
        controller.onDidSave = { [weak self] _ in self?.onboarding.refreshShortcuts() }
        controller.onRecordingStateChanged = { [weak self] recording in
            self?.setShortcutsSuspendedForRecording(recording)
        }
        return controller
    }()
    private lazy var onboarding = OnboardingWindow(
        bindings: { [unowned self] in self.bindings },
        onOpenAccessibility: { [weak self] in self?.openSettings() },
        onOpenShortcuts: { [weak self] in self?.editShortcuts() },
        onTryNow: { [weak self] in self?.toggleWindows() },
        onTrustChanged: { [weak self] trusted in
            guard let self else { return }
            self.refreshStatusBarAppearance()
            if trusted {
                self.showStatus(L10n.t("Ready · Press \(self.shortcutLabel) to arrange windows", zh: "已就绪 · 按 \(self.shortcutLabel) 分组窗口"))
            }
        }
    )
    private static let bindingsKey = "ShortcutBindings.v1"

    func ownsToggle(_ id: UInt32) -> Bool { hotKey != nil && id == toggleID }

    private func setShortcutsSuspendedForRecording(_ suspended: Bool) {
        guard isSuspendedForRecording != suspended else { return }
        isSuspendedForRecording = suspended
        if suspended {
            if let hotKey {
                UnregisterEventHotKey(hotKey)
                self.hotKey = nil
            }
            dividerKeys.stop()
            switcher.stop()
        } else {
            do {
                try registerToggle(bindings.first(.toggleGroup))
            } catch {
                showStatus(error.localizedDescription)
            }
            if windows.isArranged {
                _ = switcher.start()
                refreshPaneHotKeys()
                _ = dividerKeys.start()
            }
        }
    }

    private func registerToggle(_ chord: KeyChord?) throws {
        var replacement: EventHotKeyRef?
        let id = toggleID &+ 1
        if let chord {
            let result = RegisterEventHotKey(UInt32(chord.key), chord.carbon, EventHotKeyID(signature: toggleSignature, id: id),
                                             GetApplicationEventTarget(), UInt32(kEventHotKeyExclusive), &replacement)
            guard result == noErr else {
                throw BindingError(L10n.t("Group shortcut is already in use (\(result))", zh: "建组快捷键已被占用（\(result)）"))
            }
        }
        if let hotKey { UnregisterEventHotKey(hotKey) }
        hotKey = replacement
        toggleID = id
    }

    private func applyBindings(_ edits: [String:String]) throws -> ShortcutBindings {
        let updated = try ShortcutBindings(bindings.values.merging(edits) { _, new in new })
        guard updated.values != bindings.values || (!isSuspendedForRecording && hotKey == nil && updated.first(.toggleGroup) != nil) else { return bindings }
        switcher.configure(updated)
        if !isSuspendedForRecording {
            do {
                if updated.first(.toggleGroup) != bindings.first(.toggleGroup) || hotKey == nil {
                    try registerToggle(updated.first(.toggleGroup))
                }
            } catch {
                switcher.configure(bindings)
                refreshPaneHotKeys()
                throw error
            }
        }
        dividerKeys.configure(updated)
        bindings = updated
        UserDefaults.standard.set(updated.values.filter { ShortcutBindings.defaults.values[$0.key] != $0.value }, forKey: Self.bindingsKey)
        refreshShortcutLabels()
        refreshPaneHotKeys()
        onboarding.refreshShortcuts()
        preferences.syncExternal(updated)
        return updated
    }

    private func refreshShortcutLabels() {
        let actionTitle = windows.isFrontWindowGrouped
            ? L10n.t("Dissolve Current Group", zh: "解散当前窗口组")
            : L10n.t("Arrange Windows", zh: "并排最近窗口")
        toggleItem.title = "\(actionTitle)    \(shortcutLabel)"
        refreshCheatSheetMenu()
        refreshStatusBarAppearance()
    }

    private func refreshCheatSheetMenu() {
        cheatSheetMenu.removeAllItems()
        for action in BindingAction.allCases where action.scope == 0 {
            let item = NSMenuItem(title: "\(action.info.label)    \(bindings.label(action))", action: nil, keyEquivalent: "")
            item.isEnabled = false
            cheatSheetMenu.addItem(item)
        }
    }

    private func refreshStatusBarAppearance() {
        guard let button = statusItem?.button else { return }
        let trusted = AXIsProcessTrusted()
        button.appearsDisabled = !trusted
        if !trusted {
            button.toolTip = "\(appName) · \(L10n.t("Accessibility permission required", zh: "需要辅助功能权限"))"
        } else {
            let count = windows.activeGroupCount
            button.toolTip = count > 0
                ? L10n.t("\(appName) · \(count) active group\(count == 1 ? "" : "s") · \(shortcutLabel)", zh: "\(appName) · \(count) 个活跃窗口组 · \(shortcutLabel)")
                : L10n.t("\(appName) · \(shortcutLabel) to group or dissolve", zh: "\(appName) · \(shortcutLabel) 创建或解散当前组")
        }
    }

    @objc private func editShortcuts() { preferences.show(bindings) }
    @objc private func showOnboarding() { onboarding.show() }

    @objc private func toggleLoginItem() {
        let next = !LoginItemManager.isEnabled
        do {
            try LoginItemManager.setEnabled(next)
            loginMenuItem.state = LoginItemManager.isEnabled ? .on : .off
            if next && LoginItemManager.requiresApproval {
                showStatus(L10n.t("Allow \(appName) in System Settings → Login Items", zh: "请在「系统设置 → 登录项」中允许 \(appName)"))
                LoginItemManager.openLoginItemsSettings()
            } else {
                showStatus(next
                    ? L10n.t("Launch at Login enabled", zh: "已开启开机自动启动")
                    : L10n.t("Launch at Login disabled", zh: "已关闭开机自动启动"))
            }
        } catch {
            showStatus(L10n.t("Failed to update Launch at Login", zh: "开机启动设置失败"))
            os_log("Login item error: %{public}@", log: log, type: .error, error.localizedDescription)
        }
    }

    private var waitingPermissionTitle: String {
        L10n.t("Waiting for Accessibility permission", zh: "等待辅助功能权限")
    }

    private var readyTitle: String {
        L10n.t("Ready", zh: "就绪")
    }

    func menuWillOpen(_ menu: NSMenu) {
        let trusted = AXIsProcessTrusted()
        permissionItem.isHidden = trusted
        permissionSeparator.isHidden = trusted
        let actionTitle = windows.isFrontWindowGrouped
            ? L10n.t("Dissolve Current Group", zh: "解散当前窗口组")
            : L10n.t("Arrange Windows", zh: "并排最近窗口")
        toggleItem.title = "\(actionTitle)    \(shortcutLabel)"
        loginMenuItem.state = LoginItemManager.isEnabled ? .on : .off
        if !trusted {
            lastAction.title = waitingPermissionTitle
        } else if lastAction.title == waitingPermissionTitle || lastAction.title == readyTitle {
            let count = windows.activeGroupCount
            lastAction.title = count > 0
                ? L10n.t("\(count) active group\(count == 1 ? "" : "s")", zh: "当前 \(count) 个窗口组运行中")
                : L10n.t("Ready · Open 2–3 windows to arrange", zh: "就绪 · 打开 2–3 个窗口即可分组")
        }
        refreshStatusBarAppearance()
    }

    private let log = OSLog(subsystem: "org.trifoldapp.Trifold", category: "app")
    private let lastAction = NSMenuItem(title: L10n.t("Ready", zh: "就绪"), action: nil, keyEquivalent: "")

    private func swapWindow(_ id: CGWindowID, right: Bool) {
        guard let message = windows.swapPane(source: id, right: right) else { return }
        dividers.refreshFrames()
        showStatus(message)
        os_log("Swap: %{public}@", log: log, type: .default, message)
    }

    private func cycleGroupedWindow(forward: Bool) {
        guard let selection = windows.cycle(forward: forward), switcher.isPresenting else { return }
        showPanes(selection)
    }

    private func showPanes(_ selection: (apps: [NSRunningApplication], selected: Int, screen: NSScreen)) {
        let items = selection.apps.enumerated().map { SwitcherItem(id: .pane($0.offset, $0.element.processIdentifier), app: $0.element) }
        hoveredPane = items[selection.selected].id
        switcherHUD.show(items: items, selected: selection.selected, on: selection.screen)
    }

    private func stepTask(forward: Bool) -> Bool {
        guard var session = taskSession ?? windows.taskSession() else { return false }
        session.step(forward: forward)
        present(session)
        return true
    }

    private func present(_ session: TaskSession) {
        taskSession = session
        taskRevision &+= 1
        let revision = taskRevision
        DispatchQueue.main.async { [weak self] in
            guard let self, self.taskRevision == revision else { return }
            let items = session.items.map { choice -> SwitcherItem in
                var item = SwitcherItem(id: .task(choice.target), app: choice.app)
                if case let .group(id) = choice.target {
                    item.groupIcon = self.nativeEntries.icon(for: id)
                    item.groupTitle = self.windows.groupTitle(for: id)
                }
                return item
            }
            self.switcherHUD.show(items: items, selected: session.selected, on: session.screen)
        }
    }

    private func finishTasks(commit: Bool) {
        let session = taskSession
        let skipSelected = session.map { skipActivation.contains($0.items[$0.selected].target) } ?? false
        skipActivation.removeAll()
        taskSession = nil
        taskRevision &+= 1
        switcherHUD.hide()
        guard commit, !skipSelected, let session else { return }
        let revision = taskRevision
        DispatchQueue.main.async { [weak self] in
            guard let self, self.taskRevision == revision else { return }
            self.windows.commit(session)
        }
    }

    private func pointSelection(at point: CGPoint) -> Bool {
        guard let hit = switcherHUD.item(atQuartzPoint: point) else { return false }
        switch hit {
        case let .task(target):
            guard var session = taskSession, let index = session.items.firstIndex(where: { $0.target == target }) else { return false }
            if index != session.selected {
                session.selected = index
                present(session)
            }
        case let .pane(index, pid):
            guard switcher.isPresenting else { return false }
            if hoveredPane != hit {
                hoveredPane = hit
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.hoveredPane == hit,
                          let selection = self.windows.selectPane(index: index, pid: pid) else { return }
                    if self.switcher.isPresenting { self.showPanes(selection) }
                }
            }
        }
        return true
    }

    private func command(_ action: TaskCommand) {
        guard var session = taskSession, session.items.indices.contains(session.selected) else { return }
        if action == .first || action == .last {
            session.selected = action == .first ? 0 : session.items.count - 1
            present(session)
            return
        }
        let item = session.items[session.selected]
        let dissolving: Bool
        if case .group = item.target { dissolving = action == .close || action == .quit } else { dissolving = false }
        if dissolving || action == .expose { switcher.cancelGesture() }
        if case .application = item.target {
            if action == .quit && item.app.bundleIdentifier != "com.apple.finder" {
                skipActivation.insert(item.target)
            } else if action == .hide {
                if item.app.isHidden { skipActivation.remove(item.target) } else { skipActivation.insert(item.target) }
            }
        }
        DispatchQueue.main.async { [weak self] in
            guard let self, let now = self.windows.taskSession(), now.screen == session.screen,
                  now.originPID == session.originPID, now.origin == session.origin,
                  let live = now.items.first(where: { $0.target == item.target }),
                  live.app.isEqual(item.app), !live.app.isTerminated else { return }
            switch item.target {
            case let .group(id):
                if dissolving, let message = self.windows.dissolve(id) {
                    self.showStatus(message)
                    self.syncNativeEntries()
                    self.dividers.refreshFrames()
                } else if action == .expose {
                    _ = self.windows.focusNativeGroup(id)
                }
            case .application:
                switch action {
                case .quit: if live.app.bundleIdentifier != "com.apple.finder" { _ = live.app.terminate() }
                case .close: _ = SwitcherApplicationActions.close(in: live.app)
                case .hide: if live.app.isHidden { live.app.unhide() } else { live.app.hide() }
                case .expose: SwitcherApplicationActions.showWindows(of: live.app)
                case .restore: SwitcherApplicationActions.restoreMinimized(in: live.app)
                case .first, .last: break
                }
            }
        }
    }

    @objc private func applicationExited(_ note: Notification) {
        guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              var session = taskSession, let i = session.items.firstIndex(where: { $0.target == .application(app.processIdentifier) })
        else { return }
        session.items.remove(at: i)
        guard !session.items.isEmpty, app.processIdentifier != session.originPID else { switcher.cancelGesture(); return }
        if i < session.selected { session.selected -= 1 }
        session.selected = min(session.selected, session.items.count - 1)
        present(session)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        dividerKeys.systemOwnsSwap = { [weak self] right in self?.switcher.ownsSwap(right: right) ?? false }
        switcher.swapPane = { [weak self] right in
            guard let self, let id = self.windows.swapSource else { return }
            self.swapWindow(id, right: right)
        }
        switcher.pointSelection = { [weak self] point in self?.pointSelection(at: point) ?? false }
        switcher.taskCommand = { [weak self] action in self?.command(action) }
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(applicationExited(_:)),
            name: NSWorkspace.didTerminateApplicationNotification, object: nil)
        windows.onWindowFocusChange = { [weak self] in self?.refreshPaneHotKeys() }
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(frontApplicationChanged(_:)),
            name: NSWorkspace.didActivateApplicationNotification, object: nil)
        windows.onSpaceExit = { [weak self] in
            guard let self else { return }
            self.switcher.cancelGesture()
            self.refreshPaneHotKeys()
            self.syncNativeEntries()
        }
        windows.startActivationTracking()
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.setAccessibilityLabel(appName)
            button.image = NSImage(systemSymbolName: "rectangle.split.3x1",
                                   accessibilityDescription: appName)
            button.imagePosition = .imageLeading
            if button.image == nil { button.title = appName }
            button.toolTip = L10n.t("\(appName) · \(shortcutLabel) to group or dissolve", zh: "\(appName) · \(shortcutLabel) 创建或解散当前组")
        }

        let menu = NSMenu()
        menu.delegate = self

        permissionItem.target = self
        permissionItem.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: L10n.t("Permission required", zh: "需要权限"))
        menu.addItem(permissionItem)
        menu.addItem(permissionSeparator)

        toggleItem.target = self
        menu.addItem(toggleItem)
        lastAction.isEnabled = false
        menu.addItem(lastAction)
        menu.addItem(.separator())

        let cheatSheetItem = NSMenuItem(title: L10n.t("Shortcut Reference", zh: "快捷键速查"), action: nil, keyEquivalent: "")
        cheatSheetItem.submenu = cheatSheetMenu
        menu.addItem(cheatSheetItem)

        let shortcuts = menu.addItem(withTitle: L10n.t("Shortcut Settings…", zh: "快捷键设置…"), action: #selector(editShortcuts), keyEquivalent: ",")
        shortcuts.target = self

        loginMenuItem.target = self
        menu.addItem(loginMenuItem)

        let guide = menu.addItem(withTitle: L10n.t("Quick Start & Permissions…", zh: "快速上手与权限…"), action: #selector(showOnboarding), keyEquivalent: "")
        guide.target = self

        menu.addItem(.separator())
        menu.addItem(withTitle: L10n.t("Quit \(appName)", zh: "退出 \(appName)"), action: #selector(NSApplication.terminate(_:)),
                     keyEquivalent: "q")
        statusItem.menu = menu

        var event = EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                                  eventKind: UInt32(kEventHotKeyReleased))
        let target = GetApplicationEventTarget()
        let result = InstallEventHandler(target, shortcutReleased, 1, &event, nil, &handler)
        let saved = UserDefaults.standard.dictionary(forKey: Self.bindingsKey) as? [String:String] ?? [:]
        let loaded = ShortcutBindings.loadPersisted(saved)
        bindings = loaded.bindings
        if !loaded.dropped.isEmpty {
            UserDefaults.standard.set(bindings.values.filter { ShortcutBindings.defaults.values[$0.key] != $0.value }, forKey: Self.bindingsKey)
            os_log("Dropped invalid saved shortcuts: %{public}@", log: log, type: .default, loaded.dropped.joined(separator: ", "))
        }
        switcher.configure(bindings)
        dividerKeys.configure(bindings)
        do {
            guard result == noErr else {
                throw BindingError(L10n.t("Unable to install group shortcut (\(result))", zh: "无法安装建组快捷键（\(result)）"))
            }
            try registerToggle(bindings.first(.toggleGroup))
        } catch { lastAction.title = error.localizedDescription }
        refreshShortcutLabels()
        shortcutAPI = ShortcutAPI { [unowned self] args in
            try ShortcutAPI.dispatch(args, current: self.bindings, apply: self.applyBindings)
        }
        accessibilityObserver = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.apple.accessibility.api"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            // macOS posts the notification slightly before AXIsProcessTrusted() flips.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                guard let self else { return }
                self.refreshStatusBarAppearance()
                if AXIsProcessTrusted() && self.lastAction.title == self.waitingPermissionTitle {
                    self.showStatus(L10n.t("Ready · Press \(self.shortcutLabel) to arrange windows", zh: "已就绪 · 按 \(self.shortcutLabel) 分组窗口"))
                }
            }
        }
        os_log("Shortcuts API: %{public}d, accessibility: %{public}d", log: log, type: .default,
               Int32(shortcutAPI?.available == true ? 1 : 0), Int32(AXIsProcessTrusted() ? 1 : 0))
        if !AXIsProcessTrusted() || !OnboardingWindow.hasCompleted {
            DispatchQueue.main.async { [weak self] in
                self?.onboarding.show()
            }
        }
    }

    private func refreshPaneHotKeys() {
        switcher.refreshPaneHotKeys(active: windows.canReservePaneKeys)
    }

    @objc private func frontApplicationChanged(_ notification: Notification) {
        refreshPaneHotKeys()
    }

    @objc func toggleWindows() {
        guard !isPlacingWindows else { return }
        isPlacingWindows = true
        defer { isPlacingWindows = false }
        guard AXIsProcessTrusted() else {
            showStatus(waitingPermissionTitle)
            onboarding.show()
            return
        }
        switcher.cancelGesture()
        let baseMessage = windows.toggle()
        var logMessage = baseMessage
        var statusMessage = baseMessage
        clearMenuMessage?.cancel()
        if let button = statusItem.button, button.image != nil {
            button.title = ""
            let succeeded = baseMessage.hasPrefix("已") || baseMessage.hasPrefix("Arranged") || baseMessage.hasPrefix("Restored")
            if !succeeded {
                button.title = " " + baseMessage
                let clear = DispatchWorkItem { [weak button] in button?.title = "" }
                clearMenuMessage = clear
                DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: clear)
            }
        }
        syncNativeEntries()
        if windows.isArranged {
            let enabled = switcher.start()
            refreshPaneHotKeys()
            let hasSharedEdge = windows.dividerFrames().count >= 2
            if dividers.start(), hasSharedEdge { logMessage += ", draggable divider" }
            if dividerKeys.start() {
                if hasSharedEdge { logMessage += " · resize " + bindings.label(.resizeLeft) + " / " + bindings.label(.resizeRight) }
                logMessage += " · swap " + bindings.label(.swapLeft) + " / " + bindings.label(.swapRight)
            }
            dividers.refreshFrames()
            os_log("Workspace shortcut enabled: %{public}d", log: log, type: .default, Int32(enabled ? 1 : 0))
            if enabled {
                logMessage += " · switch " + bindings.label(.taskNext) + " · pane " + bindings.label(.paneNext)
            } else {
                logMessage += ", switcher shortcuts unavailable"
                statusMessage += L10n.t(" (switcher shortcuts unavailable)", zh: "（切换快捷键暂不可用）")
            }
        } else {
            dividerKeys.stop()
            dividers.stop()
            switcher.stop()
        }
        os_log("Layout: %{public}@", log: log, type: .default, logMessage)
        showStatus(statusMessage)
    }

    private func syncNativeEntries() {
        nativeEntries.sync(windows.nativeGroups)
        refreshStatusBarAppearance()
    }

    private func showStatus(_ message: String) {
        lastAction.title = message
        statusItem.button?.toolTip = "\(appName) · \(message)"
    }

    @objc func openSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        DispatchQueue.main.async { [weak self] in
            self?.onboarding.show()
        }
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let accessibilityObserver {
            DistributedNotificationCenter.default().removeObserver(accessibilityObserver)
            self.accessibilityObserver = nil
        }
        dividerKeys.stop()
        dividers.stop()
        switcher.stop()
        windows.onSpaceExit = nil
        nativeEntries.stop()
        windows.stop()
        if let hotKey { UnregisterEventHotKey(hotKey) }
        if let handler { RemoveEventHandler(handler) }
    }
}

if CommandLine.arguments.dropFirst().first == "shortcuts" {
    exit(ShortcutAPI.runClient(Array(CommandLine.arguments.dropFirst(2))))
}
let app = NSApplication.shared
private let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
