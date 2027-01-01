import Foundation

public enum AppLanguage: String, Codable, CaseIterable, Identifiable, Sendable {
    case system
    case zhHans = "zh-Hans"
    case english = "en"

    public var id: String { rawValue }

    /// The `.lproj` directory name inside the app bundle, or `nil` when following the macOS system language.
    public var lprojName: String? {
        switch self {
        case .system: return nil
        case .zhHans: return "zh-Hans"
        case .english: return "en"
        }
    }

    public var localeIdentifier: String? {
        lprojName
    }
}

/// Thread-safe runtime localization helper shared by `OpenLoupeCore` and `OpenLoupeApp`.
/// Enables live in-app switching between System Default, Simplified Chinese (`zh-Hans`), and English (`en`),
/// while syncing `AppleLanguages` so macOS system chrome and panels also align on next launch.
public enum OpenLoupeLocalization {
    public static let preferenceDefaultsKey = "OpenLoupe.AppLanguage.v1"

    private final class State: @unchecked Sendable {
        let lock = NSLock()
        var loaded = false
        var language: AppLanguage = .system
        var bundleCache: [String: Bundle] = [:]
    }

    private static let state = State()

    public static var currentLanguage: AppLanguage {
        state.lock.lock()
        defer { state.lock.unlock() }
        if !state.loaded {
            if let raw = UserDefaults.standard.string(forKey: preferenceDefaultsKey),
               let parsed = AppLanguage(rawValue: raw) {
                state.language = parsed
            } else {
                state.language = .system
            }
            state.loaded = true
        }
        return state.language
    }

    public static func setLanguage(_ language: AppLanguage, defaults: UserDefaults = .standard) {
        state.lock.lock()
        state.language = language
        state.loaded = true
        state.lock.unlock()

        defaults.set(language.rawValue, forKey: preferenceDefaultsKey)
        switch language {
        case .system:
            defaults.removeObject(forKey: "AppleLanguages")
        case .zhHans:
            defaults.set(["zh-Hans"], forKey: "AppleLanguages")
        case .english:
            defaults.set(["en"], forKey: "AppleLanguages")
        }
    }

    /// Re-reads persisted preference from `defaults` (useful in tests and multi-context sync).
    public static func reload(from defaults: UserDefaults = .standard) -> AppLanguage {
        let resolved: AppLanguage
        if let raw = defaults.string(forKey: preferenceDefaultsKey),
           let parsed = AppLanguage(rawValue: raw) {
            resolved = parsed
        } else {
            resolved = .system
        }
        state.lock.lock()
        state.language = resolved
        state.loaded = true
        state.lock.unlock()
        return resolved
    }

    /// Returns the macOS system preferred languages independent of any per-app `AppleLanguages` override.
    public static func systemPreferredLanguages(defaults: UserDefaults = .standard) -> [String] {
        if let global = defaults.persistentDomain(forName: UserDefaults.globalDomain)?["AppleLanguages"] as? [String],
           !global.isEmpty {
            return global
        }
        return Locale.preferredLanguages
    }

    /// Resolves the exact supported `.lproj` localization identifier for `language` inside `baseBundle`.
    /// Avoids relying on `Bundle.main` or `Locale.autoupdatingCurrent` re-evaluating after removing
    /// a launch-time `AppleLanguages` override.
    public static func resolvedLocalization(
        in baseBundle: Bundle = .main,
        for language: AppLanguage? = nil,
        systemLanguages: [String]? = nil
    ) -> String {
        let lang = language ?? currentLanguage
        if let explicit = lang.lprojName {
            return explicit
        }

        let prefs = (systemLanguages?.isEmpty == false) ? systemLanguages! : systemPreferredLanguages()
        let bundleLocs = baseBundle.localizations.filter { $0 != "Base" && !$0.isEmpty }
        let supported = bundleLocs.isEmpty ? ["en", "zh-Hans"] : bundleLocs
        if let matched = Bundle.preferredLocalizations(from: supported, forPreferences: prefs).first,
           !matched.isEmpty {
            return matched
        }
        return "en"
    }

    public static func effectiveLocale(
        for language: AppLanguage? = nil,
        in baseBundle: Bundle = .main,
        systemLanguages: [String]? = nil,
        regionIdentifier: String? = Locale.autoupdatingCurrent.region?.identifier
    ) -> Locale {
        let langID = resolvedLocalization(in: baseBundle, for: language, systemLanguages: systemLanguages)
        if let region = regionIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
           !region.isEmpty,
           !langID.contains("_") {
            return Locale(identifier: "\(langID)_\(region)")
        }
        return Locale(identifier: langID)
    }

    public static func activeBundle(
        in baseBundle: Bundle = .main,
        for language: AppLanguage? = nil,
        systemLanguages: [String]? = nil
    ) -> Bundle {
        let lproj = resolvedLocalization(in: baseBundle, for: language, systemLanguages: systemLanguages)
        let cacheKey = "\(baseBundle.bundlePath)\0\(lproj)"
        state.lock.lock()
        if let cached = state.bundleCache[cacheKey] {
            state.lock.unlock()
            return cached
        }
        state.lock.unlock()

        let resolved: Bundle
        if let path = baseBundle.path(forResource: lproj, ofType: "lproj"),
           let lprojBundle = Bundle(path: path) {
            resolved = lprojBundle
        } else {
            // Fallback when `resolvedLocalization` carries a region/script variant (e.g. `zh-Hans-CN` -> `zh-Hans`)
            let fallbackPrefix = lproj.split(separator: "-").prefix(2).joined(separator: "-")
            if !fallbackPrefix.isEmpty,
               let path = baseBundle.path(forResource: fallbackPrefix, ofType: "lproj"),
               let lprojBundle = Bundle(path: path) {
                resolved = lprojBundle
            } else {
                resolved = baseBundle
            }
        }

        state.lock.lock()
        if state.bundleCache.count >= 64 {
            state.bundleCache.removeAll(keepingCapacity: true)
        }
        state.bundleCache[cacheKey] = resolved
        state.lock.unlock()
        return resolved
    }

    public static func string(
        _ key: String,
        bundle: Bundle = .main,
        language: AppLanguage? = nil,
        systemLanguages: [String]? = nil
    ) -> String {
        activeBundle(in: bundle, for: language, systemLanguages: systemLanguages)
            .localizedString(forKey: key, value: key, table: nil)
    }

    public static func format(
        _ key: String,
        _ args: CVarArg...,
        bundle: Bundle = .main,
        language: AppLanguage? = nil,
        systemLanguages: [String]? = nil
    ) -> String {
        let lang = language ?? currentLanguage
        let template = string(key, bundle: bundle, language: lang, systemLanguages: systemLanguages)
        let locale = effectiveLocale(for: lang, in: bundle, systemLanguages: systemLanguages)
        return String(format: template, locale: locale, arguments: args)
    }
}
