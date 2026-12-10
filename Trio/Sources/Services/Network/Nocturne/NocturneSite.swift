import Foundation
import NocturneSDK

/// A Nocturne site and the API token Trio sends to it.
///
/// Nocturne finds the tenant from the host name, so the URL is the tenant's own host,
/// for example `https://alice.example.com`. The token is an API token (`noc_…`) or an
/// OAuth access token; both go in the `Authorization` header.
struct NocturneSite: Equatable {
    let url: URL
    let token: String

    /// Every request carries the configuration explicitly, so no state is kept in the
    /// SDK's shared configuration.
    var apiConfiguration: NocturneSDKAPIConfiguration {
        NocturneSDKAPIConfiguration(
            basePath: url.absoluteString,
            customHeaders: ["Authorization": "Bearer \(token)"],
            apiResponseQueue: Self.responseQueue
        )
    }

    /// The SDK delivers responses on the main queue by default; Trio awaits them, so
    /// they are delivered off the main thread instead.
    private static let responseQueue = DispatchQueue(label: "NocturneSite.responseQueue", qos: .utility)
}

extension NocturneSite {
    /// Reads the site the user connected, or nil when Nocturne is not set up.
    init?(keychain: Keychain) {
        guard let urlString = keychain.getValue(String.self, forKey: NocturneConfig.Config.urlKey),
              let url = URL(string: urlString),
              let token = keychain.getValue(String.self, forKey: NocturneConfig.Config.tokenKey),
              !token.isEmpty
        else {
            return nil
        }
        self.init(url: url, token: token)
    }

    /// The URL as entered, trimmed, without a trailing slash; nil unless it is an https URL with a host.
    ///
    /// The SDK appends each request's path (`/api/v4/…`) to this URL, so a URL with credentials,
    /// a query, a fragment or an API path of its own is rejected rather than sent malformed.
    static func normalizedURL(from input: String) -> URL? {
        var trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        guard let components = URLComponents(string: trimmed),
              components.scheme?.lowercased() == "https",
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil,
              !components.path.lowercased().split(separator: "/").contains("api"),
              let url = components.url
        else {
            return nil
        }
        return url
    }
}
