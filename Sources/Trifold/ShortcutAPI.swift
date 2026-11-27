import Foundation
import CoreFoundation

/// Requests are serviced on Trifold's main queue, alongside hotkey registration.
final class ShortcutAPI {
    static let name = "org.trifoldapp.Trifold.shortcuts.v1"
    private var port: CFMessagePort?
    private let handle: ([String]) throws -> [String:String]

    init(handle: @escaping ([String]) throws -> [String:String]) {
        self.handle = handle
        var context = CFMessagePortContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                           retain: nil, release: nil, copyDescription: nil)
        port = CFMessagePortCreateLocal(nil, Self.name as CFString, { _, _, payload, info in
            guard let info else { return nil }
            let api = Unmanaged<ShortcutAPI>.fromOpaque(info).takeUnretainedValue()
            let reply: [String:Any]
            do {
                guard let payload, CFDataGetLength(payload) <= 16384,
                      let args = try JSONSerialization.jsonObject(with: payload as Data) as? [String] else {
                    throw BindingError(L10n.t("Invalid request", zh: "无效的请求"))
                }
                reply = ["bindings": try api.handle(args)]
            } catch { reply = ["error": error.localizedDescription] }
            guard let data = try? JSONSerialization.data(withJSONObject: reply) else { return nil }
            return Unmanaged.passRetained(data as CFData)
        }, &context, nil)
        if let port { CFMessagePortSetDispatchQueue(port, .main) }
    }
    var available: Bool { port != nil }
    deinit { if let port { CFMessagePortInvalidate(port) } }

    static func dispatch(_ args: [String], current: ShortcutBindings,
                         apply: ([String:String]) throws -> ShortcutBindings) throws -> [String:String] {
        if args.isEmpty || args == ["list"] { return current.values }
        switch args.first {
        case "set":
            guard args.count >= 3 && args.count % 2 == 1 else {
                throw BindingError(L10n.t("Usage: trifold shortcuts set ACTION CHORD [ACTION CHORD ...]", zh: "用法：trifold shortcuts set 动作 组合键 [动作 组合键 …]"))
            }
            var changes: [String:String] = [:]
            for i in stride(from: 1, to: args.count, by: 2) {
                guard changes.updateValue(args[i+1], forKey: args[i]) == nil else {
                    throw BindingError(L10n.t("Duplicate action in request", zh: "同一个动作出现了两次"))
                }
            }
            return try apply(changes).values
        case "reset":
            if args.count == 1 { return try apply(ShortcutBindings.defaults.values).values }
            guard args.count == 2, let action = BindingAction(rawValue: args[1]) else {
                throw BindingError(L10n.t("Usage: trifold shortcuts reset [ACTION]", zh: "用法：trifold shortcuts reset [动作]"))
            }
            return try apply([action.rawValue: action.info.initial]).values
        default: throw BindingError(L10n.t("Available commands: list, set, reset", zh: "可用操作：list、set、reset"))
        }
    }

    static func runClient(_ args: [String]) -> Int32 {
        if args == ["--help"] || args == ["help"] {
            print("""
            trifold shortcuts list
            trifold shortcuts set ACTION CHORD [ACTION CHORD ...]
            trifold shortcuts reset [ACTION]
            Example: trifold shortcuts set swapLeft ctrl+opt+h swapRight ctrl+opt+l
            Use off to disable a binding. Switcher commands are relative to the held modifier.
            """)
            return 0
        }
        do {
            guard let remote = CFMessagePortCreateRemote(nil, name as CFString) else {
                throw BindingError(L10n.t("Please launch Trifold first", zh: "请先启动支持快捷键设置的 Trifold"))
            }
            let request = try JSONEncoder().encode(args)
            var reply: Unmanaged<CFData>?
            let status = CFMessagePortSendRequest(remote, 1, request as CFData, 2, 5, CFRunLoopMode.defaultMode.rawValue, &reply)
            guard status == kCFMessagePortSuccess, let data = reply?.takeRetainedValue(),
                  let result = try JSONSerialization.jsonObject(with: data as Data) as? [String:Any] else {
                throw BindingError(L10n.t("Trifold did not respond (\(status))", zh: "Trifold 未返回结果（\(status)）"))
            }
            if let message = result["error"] as? String { throw BindingError(message) }
            guard let bindings = result["bindings"] as? [String:String] else {
                throw BindingError(L10n.t("Invalid shortcut response", zh: "无效的快捷键响应"))
            }
            let resultData = try JSONSerialization.data(withJSONObject: bindings, options: [.prettyPrinted,.sortedKeys])
            print(String(decoding: resultData, as: UTF8.self))
            return 0
        } catch {
            FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
            return 1
        }
    }
}
