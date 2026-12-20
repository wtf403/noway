import Foundation

/// One feed visit. OS permission alone never opts the viewer in. The token
/// prevents a late permission result from reviving a dismissed / changed page.
public struct FeedHeadTrackingChoice: Sendable {
    public private(set) var optedIn: Bool
    public private(set) var pending: UUID?

    public init(defaultEnabled: Bool = false, cameraAuthorized: Bool = false) {
        optedIn = defaultEnabled && cameraAuthorized
    }

    public mutating func beginEnable() -> UUID {
        let token = UUID()
        pending = token
        return token
    }

    @discardableResult
    public mutating func finishEnable(_ token: UUID, authorized: Bool) -> Bool {
        guard pending == token else { return false }
        pending = nil
        optedIn = authorized
        return true
    }

    public mutating func cancelRequest() { pending = nil }
    public mutating func turnOff() {
        cancelRequest()
        optedIn = false
    }

    public func usesCamera(spatial: Bool, frontFaceSupported: Bool, foreground: Bool, authorized: Bool) -> Bool {
        optedIn && spatial && frontFaceSupported && foreground && authorized
    }
}
