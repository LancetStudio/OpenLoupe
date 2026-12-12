import Foundation
import Observation
import OpenLoupeCore

@MainActor
@Observable
public final class AppLanguageStore {
    public static let shared = AppLanguageStore()

    public var language: AppLanguage {
        didSet {
            guard language != oldValue else { return }
            OpenLoupeLocalization.setLanguage(language)
        }
    }

    private init() {
        self.language = OpenLoupeLocalization.currentLanguage
    }

    public var effectiveLocale: Locale {
        OpenLoupeLocalization.effectiveLocale(for: language)
    }

    public func string(_ key: String) -> String {
        OpenLoupeLocalization.string(key, language: language)
    }

    public func format(_ key: String, _ args: CVarArg...) -> String {
        let template = OpenLoupeLocalization.string(key, language: language)
        return String(format: template, locale: effectiveLocale, arguments: args)
    }
}
