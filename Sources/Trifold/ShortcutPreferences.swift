import AppKit

final class ShortcutPreferences: NSObject {
    private var window: NSWindow?
    private var fields: [BindingAction:NSTextField] = [:]
    private let status = NSTextField(wrappingLabelWithString: "")
    private var baseline: [String:String] = [:]
    private let apply: ([String:String]) throws -> ShortcutBindings

    init(apply: @escaping ([String:String]) throws -> ShortcutBindings) { self.apply = apply }

    func show(_ settings: ShortcutBindings) {
        if window == nil { makeWindow() }
        if window?.isVisible != true {
            baseline = settings.values
            for (action, field) in fields { field.stringValue = baseline[action.rawValue] ?? "" }
            status.stringValue = ""
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    private func makeWindow() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 522, height: 510),
                              styleMask: [.titled,.closable], backing: .buffered, defer: false)
        window.title = "Trifold 快捷键"
        window.isReleasedWhenClosed = false
        window.center()
        self.window = window
        let tabs = NSTabView(frame: NSRect(x: 16, y: 72, width: 490, height: 426))
        window.contentView?.addSubview(tabs)
        for (scope, title) in ["窗口与切换", "组内切换器", "应用切换器"].enumerated() {
            let item = NSTabViewItem(identifier: scope)
            item.label = title
            let page = NSView()
            let stack = NSStackView()
            stack.orientation = .vertical
            stack.alignment = .leading
            stack.spacing = 5
            stack.translatesAutoresizingMaskIntoConstraints = false
            page.addSubview(stack)
            NSLayoutConstraint.activate([stack.topAnchor.constraint(equalTo: page.topAnchor, constant: 10),
                                         stack.leadingAnchor.constraint(equalTo: page.leadingAnchor, constant: 12)])
            let hint = NSTextField(labelWithString: scope == 0 ? "输入组合键，如 ctrl+opt+h。输入 off 可停用。" :
                                   "按住切换器修饰键时生效。多个备选键用英文逗号分隔。")
            hint.font = .systemFont(ofSize: 12)
            hint.textColor = .secondaryLabelColor
            stack.addArrangedSubview(hint)
            for action in BindingAction.allCases where action.scope == scope {
                let name = NSTextField(labelWithString: action.info.label)
                name.widthAnchor.constraint(equalToConstant: 168).isActive = true
                let input = NSTextField()
                input.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
                input.widthAnchor.constraint(equalToConstant: 255).isActive = true
                input.setAccessibilityLabel(action.info.label)
                fields[action] = input
                let row = NSStackView(views: [name,input])
                row.spacing = 8
                stack.addArrangedSubview(row)
            }
            item.view = page
            tabs.addTabViewItem(item)
        }
        status.frame = NSRect(x: 25, y: 46, width: 470, height: 24)
        status.font = .systemFont(ofSize: 12)
        window.contentView?.addSubview(status)
        let reset = NSButton(title: "恢复默认值", target: self, action: #selector(resetFields))
        reset.frame = NSRect(x: 18, y: 12, width: 110, height: 30)
        let save = NSButton(title: "保存", target: self, action: #selector(saveFields))
        save.frame = NSRect(x: 414, y: 12, width: 90, height: 30)
        save.keyEquivalent = "\r"
        window.contentView?.addSubview(reset)
        window.contentView?.addSubview(save)
    }

    @objc private func resetFields() {
        for (action, field) in fields { field.stringValue = action.info.initial }
        status.textColor = .secondaryLabelColor
        status.stringValue = "点击保存以应用默认键位。"
    }

    @objc private func saveFields() {
        window?.makeFirstResponder(nil)
        let changes = fields.reduce(into: [String:String]()) { edits, pair in
            let (action, field) = pair
            if field.stringValue != baseline[action.rawValue] { edits[action.rawValue] = field.stringValue }
        }
        do {
            baseline = try apply(changes).values
            for (action, field) in fields { field.stringValue = baseline[action.rawValue] ?? "" }
            status.textColor = .secondaryLabelColor
            status.stringValue = "已保存，快捷键已生效。"
        } catch {
            status.textColor = .systemRed
            status.stringValue = error.localizedDescription
        }
    }
}
