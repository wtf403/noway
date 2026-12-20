import Foundation

/// Why a catalog request failed, in words the screen can show.
public enum CatalogError: Error, Equatable, Sendable, LocalizedError {
    /// The request never produced a response: no network, timeout, cancelled host.
    case network(String)
    /// The server answered, but with a status outside 200..<300.
    case badStatus(Int)
    /// The server answered with data that is not a product page.
    case decoding

    public var errorDescription: String? {
        switch self {
        case .network(let reason):
            return reason.isEmpty ? "Could not reach the catalog." : reason
        case .badStatus(let code):
            return "The catalog answered with status \(code)."
        case .decoding:
            return "The catalog sent data that could not be read."
        }
    }
}

/// The one thing the catalog needs from the network, injected so tests never
/// touch it.
public protocol HTTPTransport: Sendable {
    func data(for request: URLRequest) async throws -> (Data, URLResponse)
}

/// The real transport, backed by URLSession.
public struct URLSessionTransport: HTTPTransport {
    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        try await session.data(for: request)
    }
}

/// A source of product pages.
public protocol ProductCatalog: Sendable {
    func page(limit: Int, skip: Int) async throws -> ProductPage
}

/// The DummyJSON product catalog: `GET /products?limit=&skip=`.
public struct DummyJSONCatalog: ProductCatalog {
    public static let defaultBaseURL = URL(string: "https://dummyjson.com")!

    private let baseURL: URL
    private let transport: any HTTPTransport

    public init(
        baseURL: URL = DummyJSONCatalog.defaultBaseURL,
        transport: any HTTPTransport = URLSessionTransport()
    ) {
        self.baseURL = baseURL
        self.transport = transport
    }

    /// The request for one page. Exposed so tests can check the query without a
    /// network call.
    public func request(limit: Int, skip: Int) throws -> URLRequest {
        guard var components = URLComponents(
            url: baseURL.appendingPathComponent("products"),
            resolvingAgainstBaseURL: false
        ) else {
            throw CatalogError.network("The catalog address is not valid.")
        }
        components.queryItems = [
            URLQueryItem(name: "limit", value: String(limit)),
            URLQueryItem(name: "skip", value: String(skip)),
        ]
        guard let url = components.url else {
            throw CatalogError.network("The catalog address is not valid.")
        }
        return URLRequest(url: url)
    }

    public func page(limit: Int, skip: Int) async throws -> ProductPage {
        let request = try request(limit: limit, skip: skip)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await transport.data(for: request)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as CatalogError {
            throw error
        } catch {
            throw CatalogError.network(error.localizedDescription)
        }

        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw CatalogError.badStatus(http.statusCode)
        }

        do {
            return try JSONDecoder().decode(ProductPage.self, from: data)
        } catch {
            throw CatalogError.decoding
        }
    }
}
