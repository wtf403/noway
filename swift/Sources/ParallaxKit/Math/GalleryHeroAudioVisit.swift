/// One physical sound pass per settled carousel visit, independent of the
/// lifetime of SwiftUI's player views. Only the main actor controls AVPlayer.
@MainActor
public final class GalleryHeroAudioVisit<ID: Equatable> {
    private(set) public var settledID: ID?
    private var pendingID: ID?
    private var stopActive: (() -> Void)?

    public init() {}

    public func reset(to id: ID?) {
        silence()
        settledID = id
    }

    public func settle(on id: ID, mayPlay: Bool) {
        guard settledID != id else { return }
        let isSwitch = settledID != nil
        reset(to: id)
        if isSwitch && mayPlay { pendingID = id }
    }

    public func take(for id: ID, stop: @escaping () -> Void) -> Bool {
        guard pendingID == id else { return false }
        pendingID = nil
        stopActive = stop
        return true
    }

    public func silence() {
        pendingID = nil
        stopActive?()
        stopActive = nil
    }
}
