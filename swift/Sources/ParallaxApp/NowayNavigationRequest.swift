#if os(iOS)
import Foundation
import Observation

/// Holds a widget action through the loader and welcome screen without
/// changing onboarding state. The gallery consumes it once it can present.
@MainActor
@Observable
final class NowayNavigationRequest {
    static let shared = NowayNavigationRequest()
    var cameraRequested = false
    /// Stable key of a memory a notification asked to open.
    var memoryRequest: String?

    @discardableResult
    func handle(_ url: URL) -> Bool {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme?.lowercased() == "noway",
              parts.user == nil, parts.password == nil, parts.port == nil,
              parts.fragment == nil else { return false }
        switch parts.host?.lowercased() {
        case "camera":
            guard parts.path.isEmpty || parts.path == "/", parts.query == nil else { return false }
            cameraRequested = true
            return true
        case "memory":
            guard parts.path.isEmpty || parts.path == "/",
                  let items = parts.queryItems,
                  items.count == 1, items[0].name == "key",
                  let key = items[0].value, !key.isEmpty else { return false }
            memoryRequest = key
            return true
        default:
            return false
        }
    }
}
#endif
