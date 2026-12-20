import Foundation

/// One product from the DummyJSON catalog.
///
/// Only the fields the app shows are decoded; everything else in the response is
/// ignored. The type is `Codable` so the same shape is used for the network
/// response and the local cache.
public struct CatalogProduct: Identifiable, Hashable, Codable, Sendable {
    public let id: Int
    public let title: String
    public let price: Double
    public let category: String
    public let thumbnail: String?
    public let rating: Double?
    public let stock: Int?

    public init(
        id: Int,
        title: String,
        price: Double,
        category: String,
        thumbnail: String? = nil,
        rating: Double? = nil,
        stock: Int? = nil
    ) {
        self.id = id
        self.title = title
        self.price = price
        self.category = category
        self.thumbnail = thumbnail
        self.rating = rating
        self.stock = stock
    }
}

/// The paged response from `https://dummyjson.com/products`.
public struct ProductCatalogResponse: Codable, Sendable {
    public let products: [CatalogProduct]
    public let total: Int
    public let skip: Int
    public let limit: Int

    public init(products: [CatalogProduct], total: Int, skip: Int, limit: Int) {
        self.products = products
        self.total = total
        self.skip = skip
        self.limit = limit
    }
}

/// A catalog as saved on disk, with the time it was fetched.
public struct CachedCatalog: Codable, Equatable, Sendable {
    public let products: [CatalogProduct]
    public let fetchedAt: Date

    public init(products: [CatalogProduct], fetchedAt: Date) {
        self.products = products
        self.fetchedAt = fetchedAt
    }
}

/// Encodes and decodes the catalog cache file.
///
/// The cache is plain Codable JSON: no SwiftData, no schema migration, and it can
/// be inspected or deleted by hand. Dates are ISO 8601 so the file stays readable.
public enum CatalogCacheCodec {
    public static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    public static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    public static func encode(_ catalog: CachedCatalog) throws -> Data {
        try encoder().encode(catalog)
    }

    public static func decode(_ data: Data) throws -> CachedCatalog {
        try decoder().decode(CachedCatalog.self, from: data)
    }
}

/// Reads and writes the catalog cache file.
///
/// A missing or corrupt file is not an error the caller has to handle: `load`
/// returns nil so the app falls back to an empty catalog and the next refresh
/// repairs it.
public struct CatalogCacheStore: Sendable {
    public let fileURL: URL

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    /// The default location: `Caches/catalog.json` in the app container.
    ///
    /// The Caches directory is the right home for re-downloadable data: iOS may
    /// purge it under storage pressure, and losing it only costs a refresh.
    public static func `default`(base: URL? = nil) -> CatalogCacheStore {
        let directory = base
            ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return CatalogCacheStore(fileURL: directory.appendingPathComponent("catalog.json"))
    }

    public func load() -> CachedCatalog? {
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        return try? CatalogCacheCodec.decode(data)
    }

    public func save(_ catalog: CachedCatalog) throws {
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let data = try CatalogCacheCodec.encode(catalog)
        try data.write(to: fileURL, options: [.atomic])
    }

    public func clear() {
        try? FileManager.default.removeItem(at: fileURL)
    }
}
