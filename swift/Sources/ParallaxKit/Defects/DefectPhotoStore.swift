import Foundation

/// Errors raised when a stored photo path points outside the store's folder.
public enum DefectPhotoStoreError: Error, Equatable {
    case invalidRelativePath(String)
}

/// Reads and writes defect photos under the app's documents directory.
///
/// Only relative paths are persisted (in `DefectMark.photoPath`), so the stored
/// value stays valid when the app container's absolute location changes between
/// launches. Paths always start with ``folderName`` and may not escape it.
public struct DefectPhotoStore: Sendable {
    /// Folder, relative to the base directory, that holds every defect photo.
    public static let folderName = "DefectPhotos"

    /// Usually the app's documents directory; tests pass a temporary directory.
    public let baseDirectory: URL

    public init(baseDirectory: URL) {
        self.baseDirectory = baseDirectory
    }

    /// The absolute folder holding the photos.
    public var photosDirectory: URL {
        baseDirectory.appendingPathComponent(Self.folderName, isDirectory: true)
    }

    /// A fresh relative path for one product's photo.
    public static func relativePath(
        productID: Int,
        fileExtension: String = "jpg",
        id: UUID = UUID()
    ) -> String {
        "\(folderName)/\(productID)-\(id.uuidString.lowercased()).\(normalizedExtension(fileExtension))"
    }

    /// Turns a stored relative path into an absolute file URL.
    ///
    /// Absolute paths and any path that leaves the photos folder are rejected,
    /// so a corrupted database value cannot read or delete unrelated files.
    public func fileURL(for relativePath: String) throws -> URL {
        let components = (relativePath as NSString).pathComponents
        guard !relativePath.isEmpty,
              !relativePath.hasPrefix("/"),
              components.first == Self.folderName,
              !components.contains("..")
        else {
            throw DefectPhotoStoreError.invalidRelativePath(relativePath)
        }
        return baseDirectory.appendingPathComponent(relativePath)
    }

    /// Writes image data and returns the relative path to store in the mark.
    @discardableResult
    public func save(
        _ data: Data,
        productID: Int,
        fileExtension: String = "jpg",
        id: UUID = UUID()
    ) throws -> String {
        let relativePath = Self.relativePath(
            productID: productID,
            fileExtension: fileExtension,
            id: id
        )
        let url = try fileURL(for: relativePath)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: url, options: .atomic)
        return relativePath
    }

    /// Loads a photo, or returns nil for a missing file or an invalid path.
    public func load(relativePath: String) -> Data? {
        guard let url = try? fileURL(for: relativePath) else { return nil }
        return try? Data(contentsOf: url)
    }

    public func exists(relativePath: String) -> Bool {
        guard let url = try? fileURL(for: relativePath) else { return false }
        return FileManager.default.fileExists(atPath: url.path)
    }

    /// Removes a photo. A missing file is not an error.
    public func delete(relativePath: String) throws {
        let url = try fileURL(for: relativePath)
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        try FileManager.default.removeItem(at: url)
    }

    private static func normalizedExtension(_ value: String) -> String {
        let trimmed = value
            .lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
        guard !trimmed.isEmpty,
              trimmed.allSatisfy({ $0.isLetter || $0.isNumber })
        else {
            return "jpg"
        }
        return trimmed
    }
}
