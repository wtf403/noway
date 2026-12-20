import Foundation
import SwiftData

/// A local, device-only mark that a product is defective.
///
/// The product catalog stays external: this record stores only the local
/// decision about one product, keyed by the catalog's product identifier. The
/// optional photo path is reserved for attaching a photo in a later lab.
@Model
public final class DefectMark {
    /// The product's identifier in the external catalog.
    public var productID: Int
    /// Whether the product is currently marked as defective.
    public var isDefective: Bool
    /// Path to a local photo of the defect, if one was attached.
    public var photoPath: String?
    /// When the mark was last changed.
    public var updatedAt: Date

    public init(
        productID: Int,
        isDefective: Bool = true,
        photoPath: String? = nil,
        updatedAt: Date = .now
    ) {
        self.productID = productID
        self.isDefective = isDefective
        self.photoPath = photoPath
        self.updatedAt = updatedAt
    }
}
