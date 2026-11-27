import AppKit

private final class PreferencesCardView: NSView {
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
            layer?.backgroundColor = (isDark ? NSColor.white.withAlphaComponent(0.045) : NSColor.black.withAlphaComponent(0.03)).cgColor
            layer?.borderColor = NSColor.separatorColor.withAlphaComponent(isDark ? 0.35 : 0.25).cgColor
        }
    }
}

private final class ShortcutRecorderControl: NSView {
    let action: BindingAction
    private let pillButton = NSButton(title: "", target: nil, action: nil)
    private let clearButton = NSButton()
    private let resetButton = NSButton()
    private var monitor: Any?
    private(set) var isRecording = false

    var onBeginRecording: ((ShortcutRecorderControl) -> Void)?
    var onEndRecording: ((ShortcutRecorderControl) -> Void)?
    var onInvalidCapture: ((String) -> Void)?
    var onChange: ((BindingAction, String) -> Void)?

    var rawValue: String = "" {
        didSet { updateAppearance() }
    }

    init(action: BindingAction) {
        self.action = action
        super.init(frame: .zero)

        pillButton.isBordered = false
        pillButton.wantsLayer = true
        pillButton.layer?.cornerRadius = 6
        pillButton.layer?.cornerCurve = .continuous
        pillButton.layer?.borderWidth = 1
        pillButton.font = .monospacedSystemFont(ofSize: 12, weight: .medium)
        pillButton.target = self
        pillButton.action = #selector(pillClicked)
        pillButton.setAccessibilityLabel(action.info.label)
        pillButton.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            pillButton.widthAnchor.constraint(equalToConstant: 148),
            pillButton.heightAnchor.constraint(equalToConstant: 26),
        ])

        clearButton.isBordered = false
        clearButton.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: L10n.t("Disable", zh: "停用"))
        clearButton.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 13, weight: .regular)
        clearButton.contentTintColor = .tertiaryLabelColor
        clearButton.toolTip = L10n.t("Disable this shortcut (set to off)", zh: "停用此快捷键（设为 off）")
        clearButton.target = self
        clearButton.action = #selector(clearClicked)
        clearButton.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            clearButton.widthAnchor.constraint(equalToConstant: 20),
            clearButton.heightAnchor.constraint(equalToConstant: 20),
        ])

        resetButton.isBordered = false
        resetButton.image = NSImage(systemSymbolName: "arrow.uturn.backward.circle", accessibilityDescription: L10n.t("Reset to default", zh: "恢复默认"))
        resetButton.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 13, weight: .regular)
        resetButton.contentTintColor = .secondaryLabelColor
        resetButton.toolTip = L10n.t("Reset to default (\(ShortcutBindings.format(action.info.initial)))", zh: "恢复默认（\(ShortcutBindings.format(action.info.initial))）")
        resetButton.target = self
        resetButton.action = #selector(resetClicked)
        resetButton.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            resetButton.widthAnchor.constraint(equalToConstant: 20),
            resetButton.heightAnchor.constraint(equalToConstant: 20),
        ])

        let stack = NSStackView(views: [pillButton, clearButton, resetButton])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])

        updateAppearance()
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    @objc private func pillClicked() {
        if isRecording {
            stopRecording()
        } else {
            startRecording()
        }
    }

    @objc private func clearClicked() {
        stopRecording()
        rawValue = "off"
        onChange?(action, rawValue)
    }

    @objc private func resetClicked() {
        stopRecording()
        rawValue = action.info.initial
        onChange?(action, rawValue)
    }

    func startRecording() {
        guard !isRecording else { return }
        onBeginRecording?(self)
        isRecording = true
        updateAppearance()
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown]) { [weak self] event in
            guard let self else { return event }
            if event.type == .leftMouseDown {
                if let win = self.window, event.window === win {
                    let local = self.convert(event.locationInWindow, from: nil)
                    if !self.bounds.contains(local) {
                        self.stopRecording()
                    }
                } else {
                    self.stopRecording()
                }
                return event
            }
            let mods = event.modifierFlags.intersection([.control, .option, .shift, .command])
            let code = Int(event.keyCode)
            // Press Esc without modifiers to cancel recording (except for paneCancel, whose default is Esc).
            if code == 53 && mods.isEmpty && self.action != .paneCancel {
                self.stopRecording()
                return nil
            }
            if self.action.scope == 0 && mods.isEmpty && !KeyChord.functionKeyCodes.contains(code) {
                self.onInvalidCapture?(L10n.t(
                    "\"\(self.action.info.label)\" requires at least one modifier key (except F1–F20)",
                    zh: "「\(self.action.info.label)」需要至少一个修饰键（功能键 F1–F20 除外）"
                ))
                return nil
            }
            if let canonical = KeyChord.canonicalString(keyCode: code, modifiers: mods) {
                self.rawValue = canonical
                self.stopRecording()
                self.onChange?(self.action, canonical)
            }
            return nil
        }
    }

    func stopRecording() {
        guard isRecording || monitor != nil else { return }
        isRecording = false
        if let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
        updateAppearance()
        onEndRecording?(self)
    }

    private func setPillTitle(_ title: String, color: NSColor) {
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 12, weight: .medium),
            .foregroundColor: color,
            .paragraphStyle: style,
        ]
        pillButton.attributedTitle = NSAttributedString(string: title, attributes: attrs)
    }

    private func updateAppearance() {
        let normalized = rawValue.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let isOff = normalized.isEmpty || normalized == "off"
        let isDefault = normalized == action.info.initial

        clearButton.isHidden = isRecording || isOff
        resetButton.isHidden = isRecording || isDefault

        effectiveAppearance.performAsCurrentDrawingAppearance {
            let isDark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            if isRecording {
                setPillTitle(L10n.t("Press shortcut…", zh: "按下快捷键…"), color: .controlAccentColor)
                pillButton.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.14).cgColor
                pillButton.layer?.borderColor = NSColor.controlAccentColor.cgColor
                pillButton.layer?.borderWidth = 1.5
            } else if isOff {
                setPillTitle(L10n.t("Unbound", zh: "未绑定"), color: .tertiaryLabelColor)
                pillButton.layer?.backgroundColor = (isDark ? NSColor.white.withAlphaComponent(0.05) : NSColor.black.withAlphaComponent(0.04)).cgColor
                pillButton.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.30).cgColor
                pillButton.layer?.borderWidth = 1
            } else {
                setPillTitle(ShortcutBindings.format(normalized), color: .labelColor)
                pillButton.layer?.backgroundColor = (isDark ? NSColor.white.withAlphaComponent(0.10) : NSColor.white.withAlphaComponent(0.90)).cgColor
                pillButton.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(isDark ? 0.45 : 0.35).cgColor
                pillButton.layer?.borderWidth = 1
            }
        }
    }

    deinit {
        if let monitor { NSEvent.removeMonitor(monitor) }
    }
}

private final class MultiKeyInputControl: NSView, NSTextFieldDelegate {
    let action: BindingAction
    let textField = NSTextField()
    private let previewLabel = NSTextField(labelWithString: "")
    private let resetButton = NSButton()
    var onChange: ((BindingAction, String) -> Void)?

    var rawValue: String {
        get { textField.stringValue }
        set {
            textField.stringValue = newValue
            refreshPreview()
        }
    }

    init(action: BindingAction) {
        self.action = action
        super.init(frame: .zero)

        textField.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        textField.placeholderString = L10n.t("Key name or off", zh: "键名或 off")
        textField.delegate = self
        textField.setAccessibilityLabel(action.info.label)
        textField.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            textField.widthAnchor.constraint(equalToConstant: 146),
        ])

        previewLabel.font = .monospacedSystemFont(ofSize: 11, weight: .medium)
        previewLabel.textColor = .secondaryLabelColor
        previewLabel.alignment = .right
        previewLabel.lineBreakMode = .byTruncatingTail
        previewLabel.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            previewLabel.widthAnchor.constraint(equalToConstant: 72),
        ])

        resetButton.isBordered = false
        resetButton.image = NSImage(systemSymbolName: "arrow.uturn.backward.circle", accessibilityDescription: L10n.t("Reset to default", zh: "恢复默认"))
        resetButton.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 13, weight: .regular)
        resetButton.contentTintColor = .secondaryLabelColor
        resetButton.toolTip = L10n.t("Reset to default (\(action.info.initial))", zh: "恢复默认（\(action.info.initial)）")
        resetButton.target = self
        resetButton.action = #selector(resetClicked)
        resetButton.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            resetButton.widthAnchor.constraint(equalToConstant: 20),
            resetButton.heightAnchor.constraint(equalToConstant: 20),
        ])

        let stack = NSStackView(views: [textField, previewLabel, resetButton])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
    }

    required init?(coder: NSCoder) { nil }

    func controlTextDidChange(_ obj: Notification) {
        refreshPreview()
        onChange?(action, textField.stringValue)
    }

    @objc private func resetClicked() {
        textField.stringValue = action.info.initial
        refreshPreview()
        onChange?(action, textField.stringValue)
    }

    private func refreshPreview() {
        let normalized = textField.stringValue.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        previewLabel.stringValue = ShortcutBindings.format(normalized)
        resetButton.isHidden = normalized == action.info.initial
    }
}

final class ShortcutPreferences: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private var recorders: [BindingAction: ShortcutRecorderControl] = [:]
    private var multiInputs: [BindingAction: MultiKeyInputControl] = [:]
    private var pages: [NSView] = []
    private let segmented = NSSegmentedControl(labels: [
        L10n.t("Windows & Switching", zh: "窗口与切换"),
        L10n.t("Group Switcher", zh: "组内切换器"),
        L10n.t("App Switcher", zh: "应用切换器"),
    ], trackingMode: .selectOne, target: nil, action: nil)
    private let hintLabel = NSTextField(wrappingLabelWithString: "")
    private let statusIcon = NSImageView()
    private let statusLabel = NSTextField(wrappingLabelWithString: "")
    private let revertButton = NSButton(title: L10n.t("Revert", zh: "撤销更改"), target: nil, action: nil)
    private let saveButton = NSButton(title: L10n.t("Save", zh: "保存"), target: nil, action: nil)

    private var baseline: [String: String] = [:]
    private var draft: [String: String] = [:]
    private var isRecordingActive = false
    private let apply: ([String: String]) throws -> ShortcutBindings
    var onDidSave: ((ShortcutBindings) -> Void)?
    var onRecordingStateChanged: ((Bool) -> Void)?

    init(apply: @escaping ([String: String]) throws -> ShortcutBindings) {
        self.apply = apply
        super.init()
    }

    func show(_ settings: ShortcutBindings) {
        if window == nil { makeWindow() }
        if window?.isVisible != true {
            baseline = settings.values
            draft = settings.values
            syncControlsFromDraft()
            setStatus(message: "", kind: .neutral)
            updateDirtyButtons()
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    func syncExternal(_ settings: ShortcutBindings) {
        guard window?.isVisible == true else { return }
        let updated = settings.values
        for action in BindingAction.allCases {
            let key = action.rawValue
            let draftNorm = Self.normalize(draft[key])
            let baseNorm = Self.normalize(baseline[key])
            if draftNorm == baseNorm {
                draft[key] = updated[key]
            }
        }
        baseline = updated
        syncControlsFromDraft()
        updateDirtyButtons()
    }

    private static func normalize(_ value: String?) -> String {
        (value ?? "").lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private enum StatusKind { case neutral, success, error }

    private func setStatus(message: String, kind: StatusKind) {
        statusLabel.stringValue = message
        if message.isEmpty {
            statusIcon.isHidden = true
            return
        }
        statusIcon.isHidden = false
        switch kind {
        case .neutral:
            statusIcon.image = NSImage(systemSymbolName: "info.circle.fill", accessibilityDescription: nil)
            statusIcon.contentTintColor = .secondaryLabelColor
            statusLabel.textColor = .secondaryLabelColor
        case .success:
            statusIcon.image = NSImage(systemSymbolName: "checkmark.circle.fill", accessibilityDescription: nil)
            statusIcon.contentTintColor = .systemGreen
            statusLabel.textColor = .secondaryLabelColor
        case .error:
            statusIcon.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: nil)
            statusIcon.contentTintColor = .systemRed
            statusLabel.textColor = .systemRed
        }
    }

    private func makeWindow() {
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 528, height: 556),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        win.title = L10n.t("Trifold Shortcuts", zh: "Trifold 快捷键")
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
        root.spacing = 12
        root.translatesAutoresizingMaskIntoConstraints = false
        backdrop.addSubview(root)

        NSLayoutConstraint.activate([
            root.topAnchor.constraint(equalTo: backdrop.topAnchor, constant: 16),
            root.leadingAnchor.constraint(equalTo: backdrop.leadingAnchor, constant: 20),
            root.trailingAnchor.constraint(equalTo: backdrop.trailingAnchor, constant: -20),
            root.bottomAnchor.constraint(equalTo: backdrop.bottomAnchor, constant: -16),
        ])

        // Top Segmented Tab Bar
        segmented.selectedSegment = 0
        segmented.segmentStyle = .rounded
        segmented.target = self
        segmented.action = #selector(tabChanged)
        let segmentContainer = NSStackView(views: [segmented])
        segmentContainer.orientation = .horizontal
        segmentContainer.alignment = .centerY
        segmentContainer.distribution = .gravityAreas
        root.addArrangedSubview(segmentContainer)
        segmentContainer.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true

        // Hint Label
        hintLabel.font = .systemFont(ofSize: 12)
        hintLabel.textColor = .secondaryLabelColor
        hintLabel.maximumNumberOfLines = 2
        root.addArrangedSubview(hintLabel)
        hintLabel.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true

        // Pages Container
        let pageHost = NSView()
        pageHost.translatesAutoresizingMaskIntoConstraints = false
        pageHost.setContentHuggingPriority(.defaultLow, for: .vertical)
        root.addArrangedSubview(pageHost)
        pageHost.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true

        for scope in 0...2 {
            let page = buildPage(for: scope)
            page.translatesAutoresizingMaskIntoConstraints = false
            page.isHidden = scope != 0
            pageHost.addSubview(page)
            NSLayoutConstraint.activate([
                page.topAnchor.constraint(equalTo: pageHost.topAnchor),
                page.leadingAnchor.constraint(equalTo: pageHost.leadingAnchor),
                page.trailingAnchor.constraint(equalTo: pageHost.trailingAnchor),
                page.bottomAnchor.constraint(lessThanOrEqualTo: pageHost.bottomAnchor),
            ])
            pages.append(page)
        }

        // Status Bar
        statusIcon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)
        statusIcon.translatesAutoresizingMaskIntoConstraints = false
        statusIcon.isHidden = true
        NSLayoutConstraint.activate([
            statusIcon.widthAnchor.constraint(equalToConstant: 16),
            statusIcon.heightAnchor.constraint(equalToConstant: 16),
        ])

        statusLabel.font = .systemFont(ofSize: 12)
        statusLabel.maximumNumberOfLines = 2

        let statusRow = NSStackView(views: [statusIcon, statusLabel])
        statusRow.orientation = .horizontal
        statusRow.alignment = .centerY
        statusRow.spacing = 6
        statusRow.translatesAutoresizingMaskIntoConstraints = false
        statusRow.heightAnchor.constraint(greaterThanOrEqualToConstant: 20).isActive = true
        root.addArrangedSubview(statusRow)
        statusRow.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true

        // Footer Separator + Buttons
        let footerSep = NSBox()
        footerSep.boxType = .separator
        root.addArrangedSubview(footerSep)
        footerSep.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true

        let resetAll = NSButton(title: L10n.t("Restore Defaults", zh: "恢复全部默认"), target: self, action: #selector(resetFields))
        resetAll.bezelStyle = .rounded

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        revertButton.bezelStyle = .rounded
        revertButton.target = self
        revertButton.action = #selector(revertFields)

        saveButton.bezelStyle = .rounded
        saveButton.keyEquivalent = "\r"
        saveButton.target = self
        saveButton.action = #selector(saveFields)

        let footer = NSStackView(views: [resetAll, spacer, revertButton, saveButton])
        footer.orientation = .horizontal
        footer.alignment = .centerY
        footer.spacing = 8
        root.addArrangedSubview(footer)
        footer.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true

        updateHint(for: 0)
        win.layoutIfNeeded()
        win.center()
        self.window = win
    }

    private func buildPage(for scope: Int) -> NSView {
        let card = PreferencesCardView()
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 4),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -4),
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -14),
        ])

        let actions = BindingAction.allCases.filter { $0.scope == scope }
        for (index, action) in actions.enumerated() {
            if index > 0 {
                let divider = NSBox()
                divider.boxType = .separator
                stack.addArrangedSubview(divider)
                divider.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            }

            let name = NSTextField(labelWithString: action.info.label)
            name.font = .systemFont(ofSize: 13)
            name.textColor = .labelColor

            let spacer = NSView()
            spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

            let control: NSView
            if scope == 0 || scope == 1 {
                let recorder = ShortcutRecorderControl(action: action)
                recorder.onBeginRecording = { [weak self] active in
                    guard let self else { return }
                    self.stopAllRecordings(except: active)
                    self.setRecordingActive(true)
                }
                recorder.onEndRecording = { [weak self] _ in
                    self?.refreshRecordingState()
                }
                recorder.onInvalidCapture = { [weak self] message in
                    self?.setStatus(message: message, kind: .error)
                }
                recorder.onChange = { [weak self] changedAction, newValue in
                    self?.handleDraftChange(action: changedAction, value: newValue)
                }
                recorders[action] = recorder
                control = recorder
            } else {
                let multi = MultiKeyInputControl(action: action)
                multi.onChange = { [weak self] changedAction, newValue in
                    self?.handleDraftChange(action: changedAction, value: newValue)
                }
                multiInputs[action] = multi
                control = multi
            }

            let row = NSStackView(views: [name, spacer, control])
            row.orientation = .horizontal
            row.alignment = .centerY
            row.spacing = 10
            row.edgeInsets = NSEdgeInsets(top: 6, left: 0, bottom: 6, right: 0)
            stack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        return card
    }

    private func setRecordingActive(_ active: Bool) {
        guard isRecordingActive != active else { return }
        isRecordingActive = active
        onRecordingStateChanged?(active)
    }

    private func refreshRecordingState() {
        let anyActive = recorders.values.contains { $0.isRecording }
        setRecordingActive(anyActive)
    }

    private func stopAllRecordings(except active: ShortcutRecorderControl? = nil) {
        for recorder in recorders.values where recorder !== active {
            recorder.stopRecording()
        }
        if active == nil {
            setRecordingActive(false)
        }
    }

    private func handleDraftChange(action: BindingAction, value: String) {
        draft[action.rawValue] = value
        updateDirtyButtons()
        if hasUnsavedChanges {
            setStatus(message: L10n.t("Unsaved changes. Click Save to apply.", zh: "有未保存的更改，点击「保存」使其立即生效。"), kind: .neutral)
        } else {
            setStatus(message: "", kind: .neutral)
        }
    }

    private var hasUnsavedChanges: Bool {
        BindingAction.allCases.contains { action in
            Self.normalize(draft[action.rawValue]) != Self.normalize(baseline[action.rawValue])
        }
    }

    private func updateDirtyButtons() {
        let dirty = hasUnsavedChanges
        revertButton.isEnabled = dirty
        saveButton.isEnabled = dirty
    }

    private func syncControlsFromDraft() {
        for (action, recorder) in recorders {
            recorder.rawValue = draft[action.rawValue] ?? ""
        }
        for (action, multi) in multiInputs {
            multi.rawValue = draft[action.rawValue] ?? ""
        }
    }

    private func updateHint(for scope: Int) {
        switch scope {
        case 0:
            hintLabel.stringValue = L10n.t(
                "Click a shortcut box and press a key combination to record. Press Esc to cancel, or × to disable.",
                zh: "点击右侧按键框后直接按下组合键即可录制；按 Esc 取消，点 × 可停用。"
            )
        case 1:
            hintLabel.stringValue = L10n.t(
                "Active while holding the group switcher modifier. Click to record a new cancel key.",
                zh: "按住组内切换器修饰键时生效。点击按键框即可录制新的退出键。"
            )
        default:
            hintLabel.stringValue = L10n.t(
                "Active while holding the app switcher modifier. Separate multiple keys with commas (e.g. up, down), or enter off to disable.",
                zh: "按住应用切换器修饰键时生效。多个备选键用英文逗号分隔（如 up, down），输入 off 可停用。"
            )
        }
    }

    @objc private func tabChanged() {
        stopAllRecordings()
        let selected = segmented.selectedSegment
        for (index, page) in pages.enumerated() {
            page.isHidden = index != selected
        }
        updateHint(for: selected)
    }

    @objc private func resetFields() {
        stopAllRecordings()
        for action in BindingAction.allCases {
            draft[action.rawValue] = action.info.initial
        }
        syncControlsFromDraft()
        updateDirtyButtons()
        setStatus(message: L10n.t("Defaults restored. Click Save to apply.", zh: "已填入默认键位，点击「保存」以应用。"), kind: .neutral)
    }

    @objc private func revertFields() {
        stopAllRecordings()
        draft = baseline
        syncControlsFromDraft()
        updateDirtyButtons()
        setStatus(message: L10n.t("Unsaved changes reverted.", zh: "已撤销未保存的更改。"), kind: .neutral)
    }

    @objc private func saveFields() {
        stopAllRecordings()
        window?.makeFirstResponder(nil)
        let changes = BindingAction.allCases.reduce(into: [String: String]()) { edits, action in
            let current = Self.normalize(draft[action.rawValue])
            let saved = Self.normalize(baseline[action.rawValue])
            if current != saved {
                edits[action.rawValue] = current
            }
        }
        do {
            let updated = try apply(changes)
            baseline = updated.values
            draft = updated.values
            syncControlsFromDraft()
            updateDirtyButtons()
            setStatus(message: L10n.t("Saved. Shortcuts are now active.", zh: "已保存，快捷键已立即生效。"), kind: .success)
            onDidSave?(updated)
        } catch {
            setStatus(message: error.localizedDescription, kind: .error)
        }
    }

    func windowWillClose(_ notification: Notification) {
        stopAllRecordings()
    }
}
