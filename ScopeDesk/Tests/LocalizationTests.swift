import Foundation

@main enum LocalizationTests {
    static func main() {
        let system = ScopeLanguage.system
        for preferences in [["zh-Hans-CN"], ["zh-Hant-TW"], ["zh_SG", "en_US"], ["fr", "ZH"]] {
            precondition(system.resolved(preferred: preferences) == .simplifiedChinese)
        }
        for preferences in [[], ["fr-FR"], ["en-US", "zh-CN"], ["zhx"], ["EN_gb"]] {
            precondition(system.resolved(preferred: preferences) == .english)
        }
        precondition(ScopeLanguage.english.resolved(preferred: ["zh"]) == .english)
        precondition(ScopeLanguage.simplifiedChinese.resolved(preferred: ["en"]) == .simplifiedChinese)
        let strings = ScopeStrings.shared
        let original = strings.language
        defer { strings.language = original }
        let filename = "{1} {0} %s / x.scope"
        precondition(ScopeStrings.format("{1} {0} {1}", [filename, 512]) == "512 \(filename) 512")
        precondition(ScopeStrings.format("{{0}} {2}", ["S"]) == "{S} {2}")
        precondition(ScopeStrings.format("A } {", [1]) == "A } {")
        strings.language = .english
        precondition(L("System Default") == "System Default")
        let name = ScopeLanguage.simplifiedChinese.nativeName
        precondition(name != "Simplified Chinese" && name.count == 4)
        strings.language = .simplifiedChinese
        precondition(L("Simplified Chinese") == name)
        precondition(L("System Default") != "System Default")
        precondition(L("System Default ({0})", filename).contains(filename))
        precondition(L("Untranslated {0}", "text") == "Untranslated text")
        let valid = ["Language", ScopeStrings.chinese["Language"]!]
        DispatchQueue.concurrentPerform(iterations: 500) { n in
            strings.language = n.isMultiple(of: 2) ? .english : .simplifiedChinese
            precondition(valid.contains(L("Language")))
        }
        print("Localization: system preference order, explicit overrides, fallback, formatting and concurrent reads passed")
    }
}
