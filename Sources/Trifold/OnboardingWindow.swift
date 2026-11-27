import AppKit
import ApplicationServices

private final class OnboardingCardView: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 1
        updateColors()
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let isDark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            layer?.backgroundColor = (isDark ? NSColor.white.withAlphaComponent(0.05) : NSColor.black.withAlphaComponent(0.035)).cgColor
            layer?.borderColor = NSColor.separatorColor.withAlphaComponent(isDark ? 0.35 : 0.25).cgColor
        }
    }
}

private final class KeycapBadge: NSView {
    private let label = NSTextField(labelWithString: "")

    init(text: String) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 6
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 1

        label.stringValue = text
        label.font = .monospacedSystemFont(ofSize: 12, weight: .medium)
        label.textColor = .labelColor
        label.alignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)

        NSLayoutConstraint.activate([
            label.topAnchor.constraint(equalTo: topAnchor, constant: 3),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -3),
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
        ])
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        updateColors()
    }

    required init?(coder: NSCoder) { nil }

    var text: String {
        get { label.stringValue }
        set { label.stringValue = newValue }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let isDark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            layer?.backgroundColor = (isDark ? NSColor.white.withAlphaComponent(0.10) : NSColor.white.withAlphaComponent(0.85)).cgColor
            layer?.borderColor = NSColor.separatorColor.withAlphaComponent(isDark ? 0.45 : 0.40).cgColor
        }
    }
}

final class OnboardingWindow: NSObject, NSWindowDelegate {
    static let completedKey = "OnboardingCompleted.v1"

    static var hasCompleted: Bool {
        UserDefaults.standard.bool(forKey: completedKey)
    }

    static func markCompleted() {
        UserDefaults.standard.set(true, forKey: completedKey)
    }

    private let bindings: () -> ShortcutBindings
    private let onOpenAccessibility: () -> Void
    private let onOpenShortcuts: () -> Void
    private let onTryNow: () -> Void
    private let onTrustChanged: (Bool) -> Void

    private var window: NSWindow?
    private var pollTimer: Timer?
    private var lastTrusted = AXIsProcessTrusted()

    private let trustIcon = NSImageView()
    private let trustTitle = NSTextField(labelWithString: "")
    private let trustDetail = NSTextField(wrappingLabelWithString: "")
    private let openAccessButton = NSButton(title: L10n.t("Open Settings", zh: "打开设置"), target: nil, action: nil)

    private var toggleBadge: KeycapBadge?
    private var paneBadge: KeycapBadge?
    private var taskBadge: KeycapBadge?
    private var resizeBadge: KeycapBadge?

    private let loginCheckbox = NSButton(checkboxWithTitle: L10n.t("Launch Trifold at Login", zh: "登录 macOS 时自动启动 Trifold"), target: nil, action: nil)
    private let loginNote = NSTextField(labelWithString: "")
    private let tryNowButton = NSButton(title: L10n.t("Arrange Windows Now", zh: "立即并排当前窗口"), target: nil, action: nil)
    private let closeButton = NSButton(title: L10n.t("Done", zh: "完成"), target: nil, action: nil)

    init(
        bindings: @escaping () -> ShortcutBindings,
        onOpenAccessibility: @escaping () -> Void,
        onOpenShortcuts: @escaping () -> Void,
        onTryNow: @escaping () -> Void,
        onTrustChanged: @escaping (Bool) -> Void
    ) {
        self.bindings = bindings
        self.onOpenAccessibility = onOpenAccessibility
        self.onOpenShortcuts = onOpenShortcuts
        self.onTryNow = onTryNow
        self.onTrustChanged = onTrustChanged
        super.init()
    }

    func show() {
        if window == nil { buildWindow() }
        refreshShortcuts()
        refreshLoginItem()
        refreshTrustState(notifyOnChange: false)
        startPollingIfNeeded()
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    func refreshShortcuts() {
        let current = bindings()
        toggleBadge?.text = current.label(.toggleGroup)
        paneBadge?.text = current.label(.paneNext)
        taskBadge?.text = current.label(.taskNext)
        resizeBadge?.text = "\(current.label(.resizeLeft)) / \(current.label(.resizeRight))"
    }

    private func buildWindow() {
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 472, height: 500),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        win.title = L10n.t("Welcome to Trifold", zh: "欢迎使用 Trifold")
        win.titlebarAppearsTransparent = true
        win.titleVisibility = .hidden
        win.isMovableByWindowBackground = true
        win.isReleasedWhenClosed = false
        win.delegate = self

        let backdrop = NSVisualEffectView()
        backdrop.material = .windowBackground
        backdrop.blendingMode = .behindWindow
        backdrop.state = .active
        win.contentView = backdrop

        let root = NSStackView()
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 16
        root.translatesAutoresizingMaskIntoConstraints = false
        backdrop.addSubview(root)

        NSLayoutConstraint.activate([
            root.topAnchor.constraint(equalTo: backdrop.topAnchor, constant: 34),
            root.leadingAnchor.constraint(equalTo: backdrop.leadingAnchor, constant: 24),
            root.trailingAnchor.constraint(equalTo: backdrop.trailingAnchor, constant: -24),
            root.bottomAnchor.constraint(equalTo: backdrop.bottomAnchor, constant: -20),
        ])

        // Header
        let header = NSStackView()
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = 14

        let appIcon = NSImageView()
        appIcon.image = NSApp.applicationIconImage
        appIcon.imageScaling = .scaleProportionallyUpOrDown
        appIcon.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            appIcon.widthAnchor.constraint(equalToConstant: 52),
            appIcon.heightAnchor.constraint(equalToConstant: 52),
        ])

        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        let titleLabel = NSTextField(labelWithString: version.isEmpty ? L10n.t("Welcome to Trifold", zh: "欢迎使用 Trifold") : "Trifold \(version)")
        titleLabel.font = .systemFont(ofSize: 20, weight: .bold)
        titleLabel.textColor = .labelColor

        let subtitleLabel = NSTextField(wrappingLabelWithString: L10n.t(
            "Group 2–3 windows side by side, and switch or resize them like a single app.",
            zh: "将 2–3 个常用窗口优雅并排，像单个应用一样切换与调整。"
        ))
        subtitleLabel.font = .systemFont(ofSize: 12.5)
        subtitleLabel.textColor = .secondaryLabelColor

        let titleStack = NSStackView(views: [titleLabel, subtitleLabel])
        titleStack.orientation = .vertical
        titleStack.alignment = .leading
        titleStack.spacing = 3

        header.addArrangedSubview(appIcon)
        header.addArrangedSubview(titleStack)
        root.addArrangedSubview(header)
        header.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true

        // Card 1: Accessibility Permission
        let accessCard = OnboardingCardView()
        accessCard.translatesAutoresizingMaskIntoConstraints = false

        trustIcon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 22, weight: .medium)
        trustIcon.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            trustIcon.widthAnchor.constraint(equalToConstant: 26),
            trustIcon.heightAnchor.constraint(equalToConstant: 26),
        ])

        trustTitle.font = .systemFont(ofSize: 13.5, weight: .semibold)
        trustTitle.textColor = .labelColor

        trustDetail.font = .systemFont(ofSize: 11.5)
        trustDetail.textColor = .secondaryLabelColor
        trustDetail.maximumNumberOfLines = 2

        let trustTextStack = NSStackView(views: [trustTitle, trustDetail])
        trustTextStack.orientation = .vertical
        trustTextStack.alignment = .leading
        trustTextStack.spacing = 2

        openAccessButton.bezelStyle = .rounded
        openAccessButton.controlSize = .regular
        openAccessButton.target = self
        openAccessButton.action = #selector(openAccessibilityClicked)
        openAccessButton.setContentHuggingPriority(.required, for: .horizontal)

        let accessRow = NSStackView(views: [trustIcon, trustTextStack, openAccessButton])
        accessRow.orientation = .horizontal
        accessRow.alignment = .centerY
        accessRow.spacing = 12
        accessRow.translatesAutoresizingMaskIntoConstraints = false
        accessCard.addSubview(accessRow)

        NSLayoutConstraint.activate([
            accessRow.topAnchor.constraint(equalTo: accessCard.topAnchor, constant: 12),
            accessRow.bottomAnchor.constraint(equalTo: accessCard.bottomAnchor, constant: -12),
            accessRow.leadingAnchor.constraint(equalTo: accessCard.leadingAnchor, constant: 14),
            accessRow.trailingAnchor.constraint(equalTo: accessCard.trailingAnchor, constant: -14),
        ])
        root.addArrangedSubview(accessCard)
        accessCard.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true

        // Card 2: Quick Cheat Sheet
        let guideCard = OnboardingCardView()
        guideCard.translatesAutoresizingMaskIntoConstraints = false

        let guideStack = NSStackView()
        guideStack.orientation = .vertical
        guideStack.alignment = .leading
        guideStack.spacing = 10
        guideStack.translatesAutoresizingMaskIntoConstraints = false
        guideCard.addSubview(guideStack)

        NSLayoutConstraint.activate([
            guideStack.topAnchor.constraint(equalTo: guideCard.topAnchor, constant: 12),
            guideStack.bottomAnchor.constraint(equalTo: guideCard.bottomAnchor, constant: -12),
            guideStack.leadingAnchor.constraint(equalTo: guideCard.leadingAnchor, constant: 14),
            guideStack.trailingAnchor.constraint(equalTo: guideCard.trailingAnchor, constant: -14),
        ])

        let guideHeader = NSTextField(labelWithString: L10n.t("Core Shortcuts", zh: "核心快捷键"))
        guideHeader.font = .systemFont(ofSize: 12, weight: .semibold)
        guideHeader.textColor = .secondaryLabelColor
        guideStack.addArrangedSubview(guideHeader)

        let b1 = KeycapBadge(text: "")
        let b2 = KeycapBadge(text: "")
        let b3 = KeycapBadge(text: "")
        let b4 = KeycapBadge(text: "")
        toggleBadge = b1
        paneBadge = b2
        taskBadge = b3
        resizeBadge = b4

        let rows: [(String, String, String, KeycapBadge)] = [
            ("rectangle.split.3x1",
             L10n.t("Group or Dissolve Windows", zh: "创建或解散当前组"),
             L10n.t("Arrange 2–3 open windows side by side", zh: "将当前桌面 2–3 个窗口并排"), b1),
            ("arrow.left.arrow.right",
             L10n.t("Switch Within Group", zh: "组内切换窗口"),
             L10n.t("Cycle focus between columns in the current group", zh: "在当前窗口组的各栏间快速轮换"), b2),
            ("square.stack.3d.up",
             L10n.t("Switch Groups & Apps", zh: "切换窗口组与应用"),
             L10n.t("Bring an entire group back together like one app", zh: "像单个应用一样切回整组窗口"), b3),
            ("slider.horizontal.below.rectangle",
             L10n.t("Resize Columns", zh: "调整栏宽或拖动分界"),
             L10n.t("Drag the seam with the mouse or hold arrow keys", zh: "鼠标拖拽窗口缝隙，或按住方向键加速"), b4),
        ]

        for (index, item) in rows.enumerated() {
            if index > 0 {
                let divider = NSBox()
                divider.boxType = .separator
                guideStack.addArrangedSubview(divider)
                divider.widthAnchor.constraint(equalTo: guideStack.widthAnchor).isActive = true
            }
            let row = makeShortcutRow(symbol: item.0, title: item.1, subtitle: item.2, badge: item.3)
            guideStack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: guideStack.widthAnchor).isActive = true
        }

        root.addArrangedSubview(guideCard)
        guideCard.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true

        // Launch at Login row
        loginCheckbox.font = .systemFont(ofSize: 12.5)
        loginCheckbox.target = self
        loginCheckbox.action = #selector(toggleLoginItem)

        loginNote.font = .systemFont(ofSize: 11)
        loginNote.textColor = .secondaryLabelColor
        loginNote.isHidden = true

        let loginStack = NSStackView(views: [loginCheckbox, loginNote])
        loginStack.orientation = .vertical
        loginStack.alignment = .leading
        loginStack.spacing = 2
        root.addArrangedSubview(loginStack)

        // Footer
        let footer = NSStackView()
        footer.orientation = .horizontal
        footer.alignment = .centerY
        footer.spacing = 8

        let customizeButton = NSButton(title: L10n.t("Customize Shortcuts…", zh: "自定义快捷键…"), target: self, action: #selector(openShortcutsClicked))
        customizeButton.bezelStyle = .rounded

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        closeButton.bezelStyle = .rounded
        closeButton.target = self
        closeButton.action = #selector(closeClicked)

        tryNowButton.bezelStyle = .rounded
        tryNowButton.keyEquivalent = "\r"
        tryNowButton.target = self
        tryNowButton.action = #selector(tryNowClicked)

        footer.addArrangedSubview(customizeButton)
        footer.addArrangedSubview(spacer)
        footer.addArrangedSubview(closeButton)
        footer.addArrangedSubview(tryNowButton)
        root.addArrangedSubview(footer)
        footer.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true

        win.layoutIfNeeded()
        win.center()
        self.window = win
    }

    private func makeShortcutRow(symbol: String, title: String, subtitle: String, badge: KeycapBadge) -> NSView {
        let iconView = NSImageView()
        if let image = NSImage(systemSymbolName: symbol, accessibilityDescription: title) {
            iconView.image = image
        }
        iconView.contentTintColor = .controlAccentColor
        iconView.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 14, weight: .medium)
        iconView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            iconView.widthAnchor.constraint(equalToConstant: 20),
            iconView.heightAnchor.constraint(equalToConstant: 20),
        ])

        let titleField = NSTextField(labelWithString: title)
        titleField.font = .systemFont(ofSize: 12.5, weight: .medium)
        titleField.textColor = .labelColor

        let subtitleField = NSTextField(labelWithString: subtitle)
        subtitleField.font = .systemFont(ofSize: 11)
        subtitleField.textColor = .secondaryLabelColor

        let textStack = NSStackView(views: [titleField, subtitleField])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 1

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let row = NSStackView(views: [iconView, textStack, spacer, badge])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 10
        return row
    }

    private func refreshTrustState(notifyOnChange: Bool) {
        let trusted = AXIsProcessTrusted()
        if trusted {
            trustIcon.image = NSImage(systemSymbolName: "checkmark.circle.fill", accessibilityDescription: L10n.t("Granted", zh: "已授权"))
            trustIcon.contentTintColor = .systemGreen
            trustTitle.stringValue = L10n.t("Accessibility Granted", zh: "辅助功能已授权")
            trustDetail.stringValue = L10n.t("Trifold is ready. Press the shortcut anytime to group windows.", zh: "Trifold 已就绪，随时可在桌面按快捷键分组窗口。")
            openAccessButton.isHidden = true
            tryNowButton.isEnabled = true
            closeButton.title = L10n.t("Done", zh: "完成")
            stopPolling()
        } else {
            trustIcon.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: L10n.t("Permission required", zh: "需要权限"))
            trustIcon.contentTintColor = .systemOrange
            trustTitle.stringValue = L10n.t("Accessibility Permission Required", zh: "需要辅助功能权限")
            trustDetail.stringValue = L10n.t("Enable Trifold in Privacy & Security → Accessibility. Status updates automatically.", zh: "请在「隐私与安全性 → 辅助功能」中打开 Trifold，授权后将自动检测。")
            openAccessButton.isHidden = false
            tryNowButton.isEnabled = false
            closeButton.title = L10n.t("Later", zh: "稍后再说")
        }
        if notifyOnChange && trusted != lastTrusted {
            onTrustChanged(trusted)
        }
        lastTrusted = trusted
    }

    private func refreshLoginItem() {
        loginCheckbox.state = LoginItemManager.isEnabled ? .on : .off
        if LoginItemManager.requiresApproval {
            loginNote.stringValue = L10n.t("Approve Trifold under System Settings → General → Login Items.", zh: "需要在「系统设置 → 通用 → 登录项」中允许 Trifold。")
            loginNote.textColor = .systemOrange
            loginNote.isHidden = false
        } else {
            loginNote.isHidden = true
        }
    }

    private func startPollingIfNeeded() {
        guard !AXIsProcessTrusted(), pollTimer == nil else { return }
        let timer = Timer(timeInterval: 0.8, repeats: true) { [weak self] _ in
            self?.refreshTrustState(notifyOnChange: true)
        }
        pollTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func stopPolling() {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    @objc private func openAccessibilityClicked() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
        _ = AXIsProcessTrustedWithOptions(options as CFDictionary)
        onOpenAccessibility()
        startPollingIfNeeded()
    }

    @objc private func toggleLoginItem() {
        let target = loginCheckbox.state == .on
        do {
            try LoginItemManager.setEnabled(target)
            refreshLoginItem()
            if target && LoginItemManager.requiresApproval {
                LoginItemManager.openLoginItemsSettings()
            }
        } catch {
            loginCheckbox.state = LoginItemManager.isEnabled ? .on : .off
            loginNote.stringValue = L10n.t("Failed to update Launch at Login: \(error.localizedDescription)", zh: "无法更新开机启动：\(error.localizedDescription)")
            loginNote.textColor = .systemRed
            loginNote.isHidden = false
        }
    }

    @objc private func openShortcutsClicked() {
        onOpenShortcuts()
    }

    @objc private func closeClicked() {
        Self.markCompleted()
        window?.close()
    }

    @objc private func tryNowClicked() {
        Self.markCompleted()
        window?.close()
        NSApp.hide(nil)
        // Allow the previously active desktop window to regain focus before grouping.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            self?.onTryNow()
        }
    }

    func windowWillClose(_ notification: Notification) {
        stopPolling()
    }

    deinit {
        stopPolling()
    }
}
