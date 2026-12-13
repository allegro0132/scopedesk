import Foundation

/// Preference identifiers are stable across the UI, saved settings and the CLI.
enum ScopeLanguage: String, CaseIterable {
    case system
    case english = "en"
    case simplifiedChinese = "zh-Hans"

    func resolved(preferred: [String] = Locale.preferredLanguages) -> ScopeLanguage {
        guard self == .system else { return self }
        for tag in preferred {
            let language = tag.prefix { $0 != "-" && $0 != "_" }.lowercased()
            switch language {
            case "zh": return .simplifiedChinese
            case "en": return .english
            default: continue
            }
        }
        return .english
    }

    /// Always keep native names readable, even if the wrong UI language was selected.
    var nativeName: String {
        switch self {
        case .system: return L("System Default")
        case .english: return "English"
        case .simplifiedChinese: return ScopeStrings.chinese["Simplified Chinese"] ?? "Simplified Chinese"
        }
    }
}

/// The catalog is immutable. Only the active language changes. Background capture,
/// exports, renderers and stdio tools can read it without touching AppKit.
final class ScopeStrings: @unchecked Sendable {
    static let shared = ScopeStrings()
    static let chinese: [String: String] = {
        let data = Data(ScopeCatalog.chineseJSON.utf8)
        return (try? JSONDecoder().decode([String: String].self, from: data)) ?? [:]
    }()

    /// Long descriptions use stable keys and retain the English text in code.
    static func text(_ key: String, fallback: String) -> String {
        shared.language == .simplifiedChinese ? chinese[key] ?? fallback : fallback
    }

    private let lock = NSLock()
    private var active = ScopeLanguage.system.resolved()

    var language: ScopeLanguage {
        get { lock.withLock { active } }
        set {
            let resolved = newValue == .system ? newValue.resolved() : newValue
            lock.withLock { active = resolved }
        }
    }

    /// Insert values once. User values such as filenames can contain percent
    /// signs, braces and other placeholders, and must never be reinterpreted.
    static func format(_ template: String, _ arguments: [Any]) -> String {
        guard !arguments.isEmpty else { return template }
        var result = ""
        var rest = template[...]
        while let start = rest.firstIndex(of: "{") {
            let number = rest.index(after: start)
            result += rest[..<start]
            if let end = rest[number...].firstIndex(of: "}"),
               let index = Int(rest[number..<end]), arguments.indices.contains(index) {
                result += String(describing: arguments[index])
                rest = rest[rest.index(after: end)...]
            } else {
                result += "{"
                rest = rest[number...]
            }
        }
        result += rest
        return result
    }
}

/// English is the source language and the fallback for missing translations.
/// Numbered placeholders allow translations to reorder interpolated values.
func L(_ english: String, _ arguments: Any...) -> String {
    ScopeStrings.format(ScopeStrings.text(english, fallback: english), arguments)
}

/// The shared driver predates ScopeDesk and emits Chinese ScopeError strings.
/// Match only complete, known messages at the presentation boundary. Leave
/// foreign errors, user data and the original driver untouched.
private enum DriverMessages {
    static let templates: [(english: String, parts: [Substring])] = ScopeStrings.chinese.compactMap { key, value in
        guard key.hasPrefix("driver.") else { return nil }
        var rest = value[...]
        var parts: [Substring] = []
        while let marker = rest.range(of: "{\(parts.count)}") {
            parts.append(rest[..<marker.lowerBound])
            rest = rest[marker.upperBound...]
        }
        parts.append(rest)
        return (String(key.dropFirst("driver.".count)), parts)
    }

    static func english(_ message: String) -> String {
        for (english, parts) in templates where message.hasPrefix(parts[0]) {
            var rest = message.dropFirst(parts[0].count)
            var parameters = [Substring]()
            for suffix in parts.dropFirst() {
                if suffix.isEmpty {
                    parameters.append(rest)
                    rest = rest.suffix(0)
                } else if let range = rest.range(of: suffix) {
                    parameters.append(rest[..<range.lowerBound])
                    rest = rest[range.upperBound...]
                } else { break }
            }
            if rest.isEmpty, parameters.count + 1 == parts.count {
                return ScopeStrings.format(english, parameters)
            }
        }
        return message
    }
}

extension Error {
    var scopeDescription: String {
        guard let error = self as? ScopeError, ScopeStrings.shared.language == .english else {
            return localizedDescription
        }
        return DriverMessages.english(error.message)
    }
}
