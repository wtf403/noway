#if os(iOS)
import SwiftUI

/// A language choice that redraws the whole interface when it changes.
///
/// Every view reads the current language from the environment, so changing the
/// stored preference invalidates all localized text at once.
struct NowayLanguageKey: EnvironmentKey {
    static let defaultValue = NowayLanguage.current
}

extension EnvironmentValues {
    var nowayLanguage: NowayLanguage {
        get { self[NowayLanguageKey.self] }
        set { self[NowayLanguageKey.self] = newValue }
    }
}

extension View {
    /// Localizes this view tree and refreshes it when the language changes.
    func nowayLocalized() -> some View {
        modifier(NowayLocalization())
    }
}

private struct NowayLocalization: ViewModifier {
    @AppStorage(NowayLanguage.preferenceKey) private var languageRaw = NowayLanguage.system.rawValue
    private var store = NowayLanguageStore.shared

    private var language: NowayLanguage {
        languageRaw == NowayLanguage.system.rawValue ? NowayLanguage.current : NowayLanguage(rawValue: languageRaw) ?? .english
    }

    func body(content: Content) -> some View {
        content
            .environment(\.nowayLanguage, language)
            .onAppear { store.language = language }
            .onChange(of: languageRaw) { store.language = language }
    }
}

/// `Text("…")` with the English literal as the key in the translation table.
func NowayText(_ key: String) -> Text {
    Text(NowayStrings.localized(key))
}

/// Localized text with runtime values interpolated.
func NowayText(_ format: String, _ arguments: CVarArg...) -> Text {
    Text(String(format: NowayStrings.localized(format), locale: Locale(identifier: NowayLanguage.current.rawValue), arguments: arguments))
}

#endif

/// Translated title of a `String`-backed enum or raw value, falling back to the
/// value itself when no translation exists.
///
/// Lives outside the iOS-only section so plain model types can use it, and so
/// the Swift package also builds for macOS, letting its unit tests run
/// without a simulator.
func NowayLocalized(_ value: String) -> String {
    NowayStrings.localized(value)
}
