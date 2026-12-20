#if os(iOS)
import Foundation

/// Where the Noway processing service lives.
///
/// The value is read from `UserDefaults` under `noway.apiBaseURL` so Settings
/// can edit it at runtime. When unset, `NowayAPIBaseURL` from Info.plist is
/// used, then the production origin.
enum NowayAPIConfiguration {
    static let userDefaultsKey = "noway.apiBaseURL"
    static let infoPlistKey = "NowayAPIBaseURL"
    static let fallbackBaseURL = URL(string: "https://noway.video")!

    /// Contract version this build speaks, sent as `X-Noway-Contract-Version`.
    ///
    /// The backend may be newer than the installed app: it renders responses
    /// for the version declared here (and v1 for clients that send nothing),
    /// so older app builds keep working after a backend rollout. Bump this
    /// only together with the decoder changes for the new contract.
    static let contractVersion = 2
    static let contractHeader = "X-Noway-Contract-Version"

    static var defaultBaseURL: URL {
        if let value = Bundle.main.object(forInfoDictionaryKey: infoPlistKey) as? String,
           let url = normalized(value) {
            return url
        }
        return fallbackBaseURL
    }

    static var baseURL: URL {
        get {
            if let value = UserDefaults.standard.string(forKey: userDefaultsKey),
               let url = normalized(value) {
                return url
            }
            return defaultBaseURL
        }
        set {
            UserDefaults.standard.set(newValue.absoluteString, forKey: userDefaultsKey)
        }
    }

    static func setBaseURL(_ url: URL?) {
        if let url {
            baseURL = url
        } else {
            UserDefaults.standard.removeObject(forKey: userDefaultsKey)
        }
    }

    static func normalized(_ value: String) -> URL? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.host != nil else { return nil }
        return url
    }

    /// Resolves a relative media or API path against a base URL.
    static func resolve(_ value: String, against base: URL) -> URL? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let absolute = URL(string: trimmed), absolute.scheme != nil {
            return absolute
        }
        let baseString = base.absoluteString.hasSuffix("/")
            ? base.absoluteString
            : base.absoluteString + "/"
        guard let root = URL(string: baseString) else { return nil }
        return URL(string: trimmed, relativeTo: root)?.absoluteURL
    }
}
#endif
