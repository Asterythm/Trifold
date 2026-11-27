import Foundation

enum L10n {
    static var isChinese: Bool {
        Locale.preferredLanguages.first?.lowercased().hasPrefix("zh") == true
    }

    static func t(_ en: String, zh: String) -> String {
        isChinese ? zh : en
    }
}
