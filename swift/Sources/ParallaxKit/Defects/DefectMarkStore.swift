import Foundation
import SwiftData

/// Persists local defect marks in SwiftData.
///
/// Only local changes live here; the product catalog stays external. The store
/// works against any `ModelContext`, so tests can use a temporary on-disk
/// container and the app uses the shared one.
@MainActor
public final class DefectMarkStore {
    private let context: ModelContext

    public init(context: ModelContext) {
        self.context = context
    }

    /// The app-wide container, stored on disk so marks survive app restarts.
    public static func makeContainer() throws -> ModelContainer {
        try ModelContainer(
            for: DefectMark.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: false)
        )
    }

    /// Every stored row, as plain values for merging.
    public func rows() throws -> [DefectMarkRow] {
        let marks = try context.fetch(FetchDescriptor<DefectMark>())
        return marks.map {
            DefectMarkRow(
                productID: $0.productID,
                isDefective: $0.isDefective,
                photoPath: $0.photoPath,
                updatedAt: $0.updatedAt
            )
        }
    }

    /// The latest local mark per product.
    public func marks() throws -> [Int: DefectMarkRow] {
        DefectMarkMerge.latestByProduct(try rows())
    }

    /// Marks a product as defective, or clears the mark.
    ///
    /// A cleared mark is kept as a row with `isDefective == false`, so the
    /// status is explicit rather than merely absent. `photoPath` is preserved
    /// when only the status changes.
    @discardableResult
    public func setMark(
        productID: Int,
        isDefective: Bool,
        photoPath: String? = nil,
        at date: Date = .now
    ) throws -> DefectMarkRow {
        let descriptor = FetchDescriptor<DefectMark>(
            predicate: #Predicate { $0.productID == productID }
        )
        if let existing = try context.fetch(descriptor).first {
            existing.isDefective = isDefective
            existing.updatedAt = date
            if let photoPath {
                existing.photoPath = photoPath
            }
        } else {
            context.insert(
                DefectMark(
                    productID: productID,
                    isDefective: isDefective,
                    photoPath: photoPath,
                    updatedAt: date
                )
            )
        }
        try context.save()
        return DefectMarkRow(
            productID: productID,
            isDefective: isDefective,
            photoPath: photoPath,
            updatedAt: date
        )
    }

    /// Clears a product's mark.
    @discardableResult
    public func clearMark(productID: Int, at date: Date = .now) throws -> DefectMarkRow {
        try setMark(productID: productID, isDefective: false, at: date)
    }

    /// Attaches, replaces or removes a product's photo without changing its
    /// defect status. Passing nil removes the stored path.
    @discardableResult
    public func setPhotoPath(
        _ photoPath: String?,
        productID: Int,
        at date: Date = .now
    ) throws -> DefectMarkRow {
        let descriptor = FetchDescriptor<DefectMark>(
            predicate: #Predicate { $0.productID == productID }
        )
        let mark: DefectMark
        if let existing = try context.fetch(descriptor).first {
            mark = existing
        } else {
            mark = DefectMark(productID: productID, isDefective: false, updatedAt: date)
            context.insert(mark)
        }
        mark.photoPath = photoPath
        mark.updatedAt = date
        try context.save()
        return DefectMarkRow(
            productID: mark.productID,
            isDefective: mark.isDefective,
            photoPath: mark.photoPath,
            updatedAt: mark.updatedAt
        )
    }
}
