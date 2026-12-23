import Foundation

@main enum LocalizationTests {
    static func main() {
        let system = ScopeLanguage.system
        if let index = CommandLine.arguments.firstIndex(of: "--expect-language") {
            let expected = CommandLine.arguments[index + 1]
            let active = ScopeStrings.shared.language
            precondition(system.resolved().rawValue == expected && active == system.resolved())
            precondition((L("Language") == "Language") == (active == .english))
            print("Native preferences \(Locale.preferredLanguages) selected \(active.rawValue)")
            return
        }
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
        var driverCount = 0
        for (key, template) in ScopeStrings.chinese where key.hasPrefix("driver.") {
            let args = [filename, "2", "37", "4"]
            let message = ScopeStrings.format(template, args)
            let english = ScopeStrings.format(String(key.dropFirst("driver.".count)), args)
            let error = ScopeError(english)
            precondition(error.scopeDescription == english)
            strings.language = .simplifiedChinese
            precondition(error.scopeDescription == message)
            strings.language = .english
            driverCount += 1
        }
        precondition(driverCount > 70)
        let external = NSError(domain: "external", code: 7, userInfo: [NSLocalizedDescriptionKey: filename])
        precondition(external.scopeDescription == filename)
        precondition(ScopeError(filename).scopeDescription == filename)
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
