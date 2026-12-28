import SwiftUI
import Combine

/// Keep the preference local to ScopeDesk. Never override AppleLanguages or
/// the system region. Tests supply their own defaults and language provider.
@MainActor final class DeskLanguage: ObservableObject {
    static let preferenceKey = "ScopeDesk.interfaceLanguage"

    @Published private(set) var choice: ScopeLanguage
    @Published private(set) var system: ScopeLanguage
    @Published private(set) var active: ScopeLanguage
    private let defaults: UserDefaults
    private let preferredLanguages: () -> [String]
    private var observer: AnyCancellable?

    init(defaults: UserDefaults = .standard,
         preferredLanguages: @escaping () -> [String] = { Locale.preferredLanguages }) {
        self.defaults = defaults
        self.preferredLanguages = preferredLanguages
        let saved = defaults.string(forKey: Self.preferenceKey).flatMap(ScopeLanguage.init) ?? .system
        let detected = ScopeLanguage.system.resolved(preferred: preferredLanguages())
        let initial = saved == .system ? detected : saved
        choice = saved
        system = detected
        active = initial
        ScopeStrings.shared.language = initial
        #if os(macOS)
        let activated = NSApplication.didBecomeActiveNotification
        #else
        let activated = UIApplication.didBecomeActiveNotification
        #endif
        let center = NotificationCenter.default
        observer = center.publisher(for: NSLocale.currentLocaleDidChangeNotification)
            .merge(with: center.publisher(for: activated))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshPreferences() }
    }

    private func refreshPreferences() {
        #if os(iOS)
        // Settings.bundle writes to this app's defaults while it is inactive.
        // Read the selection without writing it back or rebuilding the workspace.
        let saved = defaults.string(forKey: Self.preferenceKey).flatMap(ScopeLanguage.init) ?? .system
        if choice != saved { choice = saved }
        #endif
        refreshSystem()
    }

    func choose(_ language: ScopeLanguage) {
        guard language != choice else { return }
        if language == .system {
            defaults.removeObject(forKey: Self.preferenceKey)
        } else {
            defaults.set(language.rawValue, forKey: Self.preferenceKey)
        }
        choice = language
        refreshSystem()
    }

    func refreshSystem() {
        let detected = ScopeLanguage.system.resolved(preferred: preferredLanguages())
        if system != detected { system = detected }
        let next = choice == .system ? detected : choice
        if next != active {
            ScopeStrings.shared.language = next
            active = next
        }
    }

    var locale: Locale { Locale(identifier: active.rawValue) }

    func title(_ language: ScopeLanguage) -> String {
        language == .system ? L("System Default ({0})", system.nativeName) : language.nativeName
    }
}

struct LanguagePicker: View {
    @ObservedObject var language: DeskLanguage
    var body: some View {
        Picker(L("Language"), selection: Binding(get: { language.choice }, set: language.choose)) {
            ForEach(ScopeLanguage.allCases, id: \.self) { option in
                Text(verbatim: language.title(option)).tag(option)
            }
        }
    }
}

struct WaveformUnitPicker: View {
    @AppStorage(TriggerScale.Unit.key) private var unit = TriggerScale.Unit.millivolts
    var body: some View {
        Picker(L("Waveform units"), selection: $unit) {
            ForEach(TriggerScale.Unit.allCases, id: \.self) { Text(verbatim:$0.rawValue).tag($0) }
        }
    }
}

#if os(macOS)
struct LanguageMenu: View {
    @ObservedObject var language: DeskLanguage
    var body: some View {
        Menu {
            LanguagePicker(language: language).pickerStyle(.inline)
            Divider()
            WaveformUnitPicker()
        } label: {
            Image(systemName: "globe").font(.system(size: 15))
                .frame(width: 22, height: 27)
                .accessibilityLabel(L("Language"))
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .help(L("Language") + " · " + language.title(language.choice))
    }
}

struct DeskSettings: View {
    @ObservedObject var language: DeskLanguage
    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            Label(L("Interface Language"), systemImage: "globe").font(.headline)
            LanguagePicker(language: language)
                .labelsHidden().pickerStyle(.radioGroup)
            Text(L("Changes take effect immediately. Capture and analysis settings stay in place."))
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Divider()
            WaveformUnitPicker().pickerStyle(.segmented)
            Text(L("Voltage uses the channel calibration when available. Without calibration, signed ADC samples use percent of full scale. Recorded samples are unchanged."))
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
        }
        .frame(width: 330, alignment: .leading).padding(24)
        .environment(\.locale, language.locale)
        .navigationTitle(L("Settings"))
    }
}
#endif
