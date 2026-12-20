/// The server's built-in Garden demo and the app's local Garden have different
/// record IDs. Never collapse a capture, upload, or unique sample based on its
/// name, place, or footage alone.
public enum GardenCatalogAlias {
    public static func matches(
        sceneID: String, isMock: Bool, owner: String,
        serverSourceDigest: String?, bundledSourceDigest: String?
    ) -> Bool {
        guard sceneID == "sample-depth-video-v1-1", isMock, owner.isEmpty,
              let serverSourceDigest, let bundledSourceDigest,
              !bundledSourceDigest.isEmpty else { return false }
        return serverSourceDigest == bundledSourceDigest
    }
}
