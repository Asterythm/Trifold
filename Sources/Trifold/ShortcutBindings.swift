import AppKit
import Carbon

enum BindingAction: String, CaseIterable {
    case toggleGroup, paneNext, panePrevious, taskNext, taskPrevious, resizeLeft, resizeRight, swapLeft, swapRight
    case paneCancel, taskClose, taskQuit, taskHide, taskFirst, taskLast, taskExpose, taskBack, taskForward, taskAccept, taskCancel, taskRestore

    var info: (label: String, initial: String) {
        switch self {
        case .toggleGroup: return (L10n.t("Group or Dissolve Windows", zh: "创建或解散组"), "ctrl+opt+j")
        case .paneNext: return (L10n.t("Next Window in Group", zh: "组内下一栏"), "opt+tab")
        case .panePrevious: return (L10n.t("Previous Window in Group", zh: "组内上一栏"), "opt+shift+tab")
        case .taskNext: return (L10n.t("Next Group or App", zh: "下一个组或应用"), "cmd+tab")
        case .taskPrevious: return (L10n.t("Previous Group or App", zh: "上一个组或应用"), "cmd+shift+tab")
        case .resizeLeft: return (L10n.t("Move Divider Left", zh: "分界向左"), "ctrl+opt+left")
        case .resizeRight: return (L10n.t("Move Divider Right", zh: "分界向右"), "ctrl+opt+right")
        case .swapLeft: return (L10n.t("Swap with Left Column", zh: "与左栏交换"), "ctrl+opt+shift+left")
        case .swapRight: return (L10n.t("Swap with Right Column", zh: "与右栏交换"), "ctrl+opt+shift+right")
        case .paneCancel: return (L10n.t("Close Group Switcher", zh: "关闭组内切换器"), "escape")
        case .taskClose: return (L10n.t("Close Selected Window", zh: "关闭选中窗口"), "w")
        case .taskQuit: return (L10n.t("Quit Selected App", zh: "退出选中应用"), "q")
        case .taskHide: return (L10n.t("Hide Selected App", zh: "隐藏选中应用"), "h")
        case .taskFirst: return (L10n.t("Select First Item", zh: "选中第一项"), "home")
        case .taskLast: return (L10n.t("Select Last Item", zh: "选中最后一项"), "end")
        case .taskExpose: return (L10n.t("Show App Windows", zh: "显示应用的窗口"), "up, down")
        case .taskBack: return (L10n.t("Select Previous Item", zh: "选中前一项"), "left, grave")
        case .taskForward: return (L10n.t("Select Next Item", zh: "选中后一项"), "right")
        case .taskAccept: return (L10n.t("Confirm Selection", zh: "确认选择"), "return, space")
        case .taskCancel: return (L10n.t("Cancel Selection", zh: "取消选择"), "escape, period")
        case .taskRestore: return (L10n.t("Restore Minimized on Release", zh: "松手时恢复最小化窗口"), "opt")
        }
    }
    var scope: Int {
        switch self {
        case .toggleGroup, .paneNext, .panePrevious, .taskNext, .taskPrevious, .resizeLeft, .resizeRight, .swapLeft, .swapRight: return 0
        case .paneCancel: return 1
        default: return 2
        }
    }
}

struct BindingError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct KeyChord: Equatable {
    let key: Int
    let flags: CGEventFlags
    static let flagsMask: CGEventFlags = [.maskCommand,.maskControl,.maskAlternate,.maskShift]
    static let modifiers: [(String, CGEventFlags, Int)] = [
        ("ctrl", .maskControl, controlKey), ("opt", .maskAlternate, optionKey),
        ("shift", .maskShift, shiftKey), ("cmd", .maskCommand, cmdKey)
    ]
    static let functionKeyCodes: Set<Int> = [122,120,99,118,96,97,98,100,101,109,103,111,105,107,113,106,64,79,80,90]

    static let keys: [String: Int] = {
        let names = Array("abcdefghijklmnopqrstuvwxyz0123456789").map(String.init)
        let codes = [0,11,8,2,14,3,5,4,34,38,40,37,46,45,31,35,12,15,1,17,32,9,13,7,16,6,29,18,19,20,21,23,22,26,28,25]
        var map = Dictionary(uniqueKeysWithValues: zip(names,codes))
        for (i, key) in [122,120,99,118,96,97,98,100,101,109,103,111,105,107,113,106,64,79,80,90].enumerated() { map["f" + String(i + 1)] = key }
        map.merge(["left":123,"right":124,"up":126,"down":125,"tab":48,"return":36,"space":49,"escape":53,"home":115,"end":119,
                   "pageup":116,"pagedown":121,"delete":51,"forwarddelete":117,"period":47,"grave":50,"comma":43,
                   "minus":27,"equal":24,"slash":44,"backslash":42,"semicolon":41,"quote":39,"leftbracket":33,"rightbracket":30]) { a,_ in a }
        return map
    }()
    var carbon: UInt32 { UInt32(Self.modifiers.reduce(0) { $0 | (flags.contains($1.1) ? $1.2 : 0) }) }
    var hold: CGEventFlags {
        let base = flags.subtracting(.maskShift)
        return base.isEmpty ? flags : base
    }
    func matches(_ code: Int, _ actual: CGEventFlags) -> Bool {
        guard key == code, actual.intersection(Self.flagsMask) == flags, !actual.contains(.maskHelp) else { return false }
        // Apple adds Fn on the dedicated navigation and function-key rows.
        return !actual.contains(.maskSecondaryFn) || key >= 96
    }

    static let keyNamesByCode: [Int: String] = {
        var reverse: [Int: String] = [:]
        for (name, code) in keys where reverse[code] == nil {
            reverse[code] = name
        }
        return reverse
    }()

    static func keyName(for code: Int) -> String? {
        if let name = keyNamesByCode[code] { return name }
        guard (0...127).contains(code), ![54,55,56,57,58,59,60,61,62,63].contains(code) else { return nil }
        return "keycode\(code)"
    }

    static func canonicalString(keyCode: Int, modifiers: NSEvent.ModifierFlags) -> String? {
        guard let name = keyName(for: keyCode) else { return nil }
        var parts: [String] = []
        if modifiers.contains(.control) { parts.append("ctrl") }
        if modifiers.contains(.option) { parts.append("opt") }
        if modifiers.contains(.shift) { parts.append("shift") }
        if modifiers.contains(.command) { parts.append("cmd") }
        parts.append(name)
        return parts.joined(separator: "+")
    }
}

struct ShortcutBindings {
    static let defaults = try! ShortcutBindings([:])
    private(set) var values: [String:String] = [:]
    private var chords: [BindingAction:[KeyChord]] = [:]
    private(set) var restoreFlags: CGEventFlags = []

    /// Tolerantly loads persisted overrides from UserDefaults: drops unknown
    /// keys and any invalid or conflicting entries without disabling the app.
    static func loadPersisted(_ saved: [String: String]) -> (bindings: ShortcutBindings, dropped: [String]) {
        var accepted: [String: String] = [:]
        var dropped: [String] = []
        for (key, value) in saved {
            if BindingAction(rawValue: key) != nil {
                accepted[key] = value
            } else {
                dropped.append(key)
            }
        }
        if let parsed = try? ShortcutBindings(accepted) {
            return (parsed, dropped)
        }
        // Apply overrides one by one in deterministic order so a single bad
        // entry never invalidates valid user customizations or the main hotkey.
        var valid: [String: String] = [:]
        for action in BindingAction.allCases {
            guard let value = accepted[action.rawValue] else { continue }
            var candidate = valid
            candidate[action.rawValue] = value
            if (try? ShortcutBindings(candidate)) != nil {
                valid = candidate
            } else {
                dropped.append(action.rawValue)
            }
        }
        return ((try? ShortcutBindings(valid)) ?? .defaults, dropped)
    }

    init(_ overrides: [String:String]) throws {
        guard overrides.keys.allSatisfy({ BindingAction(rawValue: $0) != nil }) else {
            throw BindingError(L10n.t("Unknown shortcut action", zh: "存在未知的快捷键动作"))
        }
        for action in BindingAction.allCases {
            let raw = (overrides[action.rawValue] ?? action.info.initial).lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
            values[action.rawValue] = raw
            if raw == "off" { continue }
            let alternatives = raw.components(separatedBy: ",")
            guard action.scope != 0 && action != .taskRestore || alternatives.count == 1 else {
                throw BindingError(L10n.t("\"\(action.info.label)\" only accepts a single key combination", zh: "「\(action.info.label)」只接受一个组合键"))
            }
            for alternative in alternatives {
                var parts = alternative.components(separatedBy: "+").map { $0.trimmingCharacters(in: .whitespaces) }
                let name = action == .taskRestore ? nil : parts.popLast()
                var flags = CGEventFlags()
                for part in parts {
                    let alias = ["control":"ctrl","option":"opt","alt":"opt","command":"cmd"][part] ?? part
                    guard let flag = KeyChord.modifiers.first(where: { $0.0 == alias })?.1, !flags.contains(flag) else {
                        throw BindingError(L10n.t("Invalid modifier \"\(part)\"", zh: "无效的修饰键「\(part)」"))
                    }
                    flags.insert(flag)
                }
                guard let name else { restoreFlags = flags; continue }
                let code: Int
                if let known = KeyChord.keys[name] { code = known }
                else if name.hasPrefix("keycode"), let n = Int(name.dropFirst(7)), (0...127).contains(n),
                        ![54,55,56,57,58,59,60,61,62,63].contains(n) { code = n }
                else {
                    throw BindingError(L10n.t("Unknown key \"\(name)\"; use a key name or keycode number", zh: "不认识「\(name)」；请用键名或 keycode 加数字"))
                }
                if action.scope == 0 && flags.isEmpty && !KeyChord.functionKeyCodes.contains(code) {
                    throw BindingError(L10n.t("\"\(action.info.label)\" requires at least one modifier key (except F1–F20)", zh: "「\(action.info.label)」需要至少一个修饰键（功能键 F1–F20 除外）"))
                }
                let chord = KeyChord(key: code, flags: flags)
                if let prior = chords.first(where: { $0.key.scope == action.scope && $0.value.contains(chord) }) {
                    throw BindingError(L10n.t("\"\(action.info.label)\" conflicts with \"\(prior.key.info.label)\"", zh: "「\(action.info.label)」与「\(prior.key.info.label)」键位重复"))
                }
                chords[action,default:[]].append(chord)
            }
        }
        for (open, scope) in [(BindingAction.taskNext,2),(.taskPrevious,2),(.paneNext,1),(.panePrevious,1)] {
            guard let opener = first(open) else { continue }
            for action in BindingAction.allCases where action.scope == scope {
                for chord in chords[action] ?? [] {
                    if !chord.flags.intersection(opener.hold).isEmpty {
                        throw BindingError(L10n.t("\"\(action.info.label)\" does not need the switcher's held modifier", zh: "「\(action.info.label)」中无需重复切换器按住的修饰键"))
                    }
                    let expanded = KeyChord(key: chord.key, flags: chord.flags.union(opener.hold))
                    if let conflict = [BindingAction.toggleGroup,.paneNext,.panePrevious,.taskNext,.taskPrevious,.swapLeft,.swapRight,.resizeLeft,.resizeRight].first(where: { first($0) == expanded }) {
                        throw BindingError(L10n.t("\"\(action.info.label)\" in switcher conflicts with \"\(conflict.info.label)\"", zh: "切换器中的「\(action.info.label)」与「\(conflict.info.label)」键位重复"))
                    }
                }
            }
        }
    }

    func first(_ action: BindingAction) -> KeyChord? { chords[action]?.first }
    func match(_ action: BindingAction, _ key: Int, _ flags: CGEventFlags) -> Bool {
        chords[action]?.contains(where: { $0.matches(key, flags) }) == true
    }
    func label(_ action: BindingAction) -> String {
        Self.format(values[action.rawValue] ?? "off")
    }
    static func format(_ raw: String) -> String {
        let trimmed = raw.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "off" else { return L10n.t("Unbound", zh: "未绑定") }
        let glyphs: [String: String] = [
            "ctrl": "⌃", "control": "⌃", "opt": "⌥", "alt": "⌥", "option": "⌥",
            "shift": "⇧", "cmd": "⌘", "command": "⌘",
            "left": "←", "right": "→", "up": "↑", "down": "↓",
            "tab": "Tab", "escape": "Esc", "return": "↩", "space": "Space",
            "delete": "⌫", "forwarddelete": "⌦", "home": "↖", "end": "↘",
            "pageup": "⇞", "pagedown": "⇟", "period": ".", "grave": "`", "comma": ",",
            "minus": "-", "equal": "=", "slash": "/", "backslash": "\\",
            "semicolon": ";", "quote": "'", "leftbracket": "[", "rightbracket": "]"
        ]
        return trimmed.split(separator: ",").map { alt in
            alt.split(separator: "+").map { token in
                let part = token.trimmingCharacters(in: .whitespaces)
                return glyphs[part] ?? part.uppercased()
            }.joined()
        }.joined(separator: " / ")
    }
}
