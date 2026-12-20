import Foundation

/// One product from the open catalog API.
///
/// Only the fields the screen uses are kept: the identity, what to show, and the
/// price. `thumbnail` is decoded as a string first and turned into a URL, so one
/// malformed image link does not fail the whole page.
public struct Product: Identifiable, Hashable, Sendable, Decodable {
    public let id: Int
    public let title: String
    public let description: String
    public let price: Double
    public let thumbnailURL: URL?

    private enum CodingKeys: String, CodingKey {
        case id, title, description, price, thumbnail
    }

    public init(
        id: Int,
        title: String,
        description: String,
        price: Double,
        thumbnailURL: URL?
    ) {
        self.id = id
        self.title = title
        self.description = description
        self.price = price
        self.thumbnailURL = thumbnailURL
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(Int.self, forKey: .id)
        title = try container.decode(String.self, forKey: .title)
        description = try container.decodeIfPresent(String.self, forKey: .description) ?? ""
        price = try container.decode(Double.self, forKey: .price)
        let thumbnail = try container.decodeIfPresent(String.self, forKey: .thumbnail)
        thumbnailURL = thumbnail.flatMap(URL.init(string:))
    }
}

/// One page of the product list, as the API returns it.
public struct ProductPage: Sendable, Equatable, Decodable {
    public let products: [Product]
    /// How many products exist in total, across every page.
    public let total: Int
    /// Offset of the first product in this page.
    public let skip: Int
    /// Page size that was requested.
    public let limit: Int

    public init(products: [Product], total: Int, skip: Int, limit: Int) {
        self.products = products
        self.total = total
        self.skip = skip
        self.limit = limit
    }
}
