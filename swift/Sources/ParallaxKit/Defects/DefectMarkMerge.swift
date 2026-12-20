import Foundation

/// The local defect state for one product, detached from SwiftData.
///
/// Rows are plain values so the merge logic can be tested without a database,
/// and so views can render a snapshot instead of a live model object.
public struct DefectMarkRow: Equatable, Sendable {
    public let productID: Int
    public let isDefective: Bool
    public let photoPath: String?
    public let updatedAt: Date

    public init(productID: Int, isDefective: Bool, photoPath: String? = nil, updatedAt: Date) {
        self.productID = productID
        self.isDefective = isDefective
        self.photoPath = photoPath
        self.updatedAt = updatedAt
    }
}

/// Merges external catalog data with local marks.
///
/// The catalog is the source of product data and the database is the only
/// source of the defect status; nothing is written back to the catalog.
public enum DefectMarkMerge {

    /// The latest row per product.
    ///
    /// Rows for the same product are resolved by `updatedAt`, then by their
    /// position in the input, so an older duplicate never hides a newer mark.
    public static func latestByProduct(_ rows: [DefectMarkRow]) -> [Int: DefectMarkRow] {
        var latest: [Int: DefectMarkRow] = [:]
        for row in rows {
            if let existing = latest[row.productID], existing.updatedAt > row.updatedAt {
                continue
            }
            latest[row.productID] = row
        }
        return latest
    }

    /// The status shown for one product.
    ///
    /// A product without a local mark, or whose mark was cleared, is not
    /// defective; only an explicit, current mark makes it defective.
    public static func status(for productID: Int, marks: [Int: DefectMarkRow]) -> Bool {
        guard let mark = marks[productID] else { return false }
        return mark.isDefective
    }

    /// Pairs each catalog product with its status, keeping catalog order.
    ///
    /// - Parameters:
    ///   - productIDs: The identifiers of the external catalog, in display order.
    ///   - marks: Local marks, typically from ``latestByProduct(_:)``.
    public static func statuses(productIDs: [Int], marks: [Int: DefectMarkRow]) -> [(productID: Int, isDefective: Bool)] {
        productIDs.map { (productID: $0, isDefective: status(for: $0, marks: marks)) }
    }
}
