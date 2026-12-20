import Foundation

/// Accumulates product pages into one list.
///
/// Pure state, no network and no UI: the screen asks whether there is more,
/// which page to request next, and hands back whatever the API returned.
public struct CatalogPager: Sendable, Equatable {
    /// Everything loaded so far, in server order, without duplicates.
    public private(set) var products: [Product] = []
    /// How many products exist in total, as last reported by the server.
    public private(set) var total = 0
    /// Offset for the next page.
    public private(set) var nextSkip = 0
    /// A page is in flight; further requests should be ignored.
    public private(set) var isLoading = false
    /// At least one page has been applied, so "empty" is a real answer.
    public private(set) var hasLoaded = false

    public init() {}

    /// Whether another page can be requested.
    public var hasMore: Bool {
        !isLoading && nextSkip < total
    }

    /// True after a successful load that produced no products.
    public var isEmpty: Bool {
        hasLoaded && products.isEmpty
    }

    /// Marks a page request as started. Returns false when one is already in
    /// flight, which lets the caller skip duplicate requests.
    @discardableResult
    public mutating func beginLoading() -> Bool {
        guard !isLoading else { return false }
        isLoading = true
        return true
    }

    /// Appends a loaded page, dropping products already in the list.
    public mutating func apply(_ page: ProductPage) {
        let known = Set(products.map(\.id))
        products.append(contentsOf: page.products.filter { !known.contains($0.id) })
        total = page.total
        // An empty page means there is nothing more to fetch, even if the
        // reported total disagrees, so the list cannot loop on it.
        nextSkip = page.products.isEmpty ? total : page.skip + page.products.count
        isLoading = false
        hasLoaded = true
    }

    /// Ends a failed request without losing what is already loaded.
    public mutating func failLoading() {
        isLoading = false
    }

    /// Forgets everything, for a user-initiated refresh.
    public mutating func reset() {
        self = CatalogPager()
    }
}
