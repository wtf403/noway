import Foundation

/// Fetches the product catalog over HTTP.
public struct ProductCatalogClient: Sendable {
    public let url: URL
    private let session: URLSession

    public init(
        url: URL = URL(string: "https://dummyjson.com/products?limit=100")!,
        session: URLSession = .shared
    ) {
        self.url = url
        self.session = session
    }

    /// Downloads and decodes the catalog.
    ///
    /// A non-2xx status is a failure, not an empty catalog: an empty catalog
    /// would overwrite good cached data with nothing.
    public func fetch() async throws -> [CatalogProduct] {
        let (data, response) = try await session.data(from: url)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw URLError(.badServerResponse)
        }
        return try CatalogCacheCodec.decoder().decode(ProductCatalogResponse.self, from: data).products
    }
}

/// Fetches, then persists, the catalog.
///
/// This is the whole refresh, independent of BGTaskScheduler, so it can be run
/// from the background task, on launch, or from a test.
public struct CatalogRefresher: Sendable {
    public let client: ProductCatalogClient
    public let store: CatalogCacheStore
    public let now: @Sendable () -> Date

    public init(
        client: ProductCatalogClient = ProductCatalogClient(),
        store: CatalogCacheStore,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.client = client
        self.store = store
        self.now = now
    }

    /// Fetches the catalog and saves it. On failure the previous cache is left
    /// untouched and the error is rethrown for the caller to reschedule.
    @discardableResult
    public func refresh() async throws -> CachedCatalog {
        let products = try await client.fetch()
        let catalog = CachedCatalog(products: products, fetchedAt: now())
        try store.save(catalog)
        return catalog
    }
}
