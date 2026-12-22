import Foundation

/// The languages and countries YouTube Music can be asked for.
enum ContentLocale {
    struct Option: Identifiable, Hashable {
        /// As YouTube names it ("zh-CN", "US").
        var id: String
        var name: String
    }

    private static let languageCodes = [
        "af", "ar", "az", "bg", "bn", "bs", "ca", "cs", "da", "de", "el", "en", "en-GB", "es", "es-419", "et", "eu", "fa", "fi",
        "fil", "fr", "fr-CA", "gl", "he", "hi", "hr", "hu", "hy", "id", "is", "it", "ja", "ka", "kk", "km", "ko", "lo", "lt", "lv",
        "mk", "ml", "mn", "mr", "ms", "my", "ne", "nl", "no", "pl", "pt", "pt-PT", "ro", "ru", "si", "sk", "sl", "sq", "sr", "sv",
        "sw", "ta", "te", "th", "tr", "uk", "ur", "uz", "vi", "zh-CN", "zh-HK", "zh-TW", "zu",
    ]

    private static let regionCodes = [
        "AE", "AR", "AT", "AU", "AZ", "BA", "BD", "BE", "BG", "BH", "BO", "BR", "BY", "CA", "CH", "CL", "CN", "CO", "CR", "CY", "CZ",
        "DE", "DK", "DO", "DZ", "EC", "EE", "EG", "ES", "FI", "FR", "GB", "GE", "GH", "GR", "GT", "HK", "HN", "HR", "HU", "ID", "IE",
        "IL", "IN", "IQ", "IS", "IT", "JM", "JO", "JP", "KE", "KH", "KR", "KW", "KZ", "LA", "LB", "LI", "LK", "LT", "LU", "LV", "LY",
        "MA", "MD", "ME", "MK", "MT", "MX", "MY", "NG", "NI", "NL", "NO", "NP", "NZ", "OM", "PA", "PE", "PG", "PH", "PK", "PL", "PR",
        "PT", "PY", "QA", "RO", "RS", "RU", "SA", "SE", "SG", "SI", "SK", "SN", "SV", "TH", "TN", "TR", "TW", "TZ", "UA", "UG", "US",
        "UY", "VE", "VN", "YE", "ZA", "ZW",
    ]

    /// Each language by its own name, as in System Settings. `current` is
    /// listed even if it's not one of these: earlier versions took any code.
    static func languages(including current: String) -> [Option] {
        options(languageCodes, current) { code in
            let own = Locale(identifier: code)
            return own.localizedString(forIdentifier: code).map { $0.prefix(1).capitalized(with: own) + $0.dropFirst() }
        }
    }

    static func regions(including current: String) -> [Option] {
        options(regionCodes, current) { Locale.current.localizedString(forRegionCode: $0) }
    }

    private static func options(_ codes: [String], _ current: String, _ name: (String) -> String?) -> [Option] {
        (codes.contains(current) ? codes : codes + [current])
            .map { Option(id: $0, name: name($0) ?? $0) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}
