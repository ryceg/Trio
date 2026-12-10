import Foundation
import NocturneSDK

/// The permissions a token needs for everything Trio uploads to Nocturne.
///
/// A `readwrite` scope allows reads, writes and deletes of its category. `health.readwrite`
/// covers glucose, treatments, devices and therapy settings, and `*` covers everything.
enum NocturneUploadScope: String, CaseIterable {
    case glucose = "glucose.readwrite"
    case treatments = "treatments.readwrite"
    case devices = "devices.readwrite"
    case therapy = "therapy.readwrite"

    static let health = "health.readwrite"
    static let fullAccess = "*"

    /// The upload scopes that `grantedScopes` does not cover.
    static func missing(from grantedScopes: [String]) -> [NocturneUploadScope] {
        let granted = Set(grantedScopes)
        guard !granted.contains(fullAccess), !granted.contains(health) else { return [] }
        return allCases.filter { !granted.contains($0.rawValue) }
    }
}

/// Why a Nocturne request failed, in the terms a user can act on.
enum NocturneError: LocalizedError, Equatable {
    /// 401: no credential, or a credential that is not valid for this site.
    case unauthorized
    /// 403: the token is valid but lacks the permission the request needs.
    case forbidden
    /// 404: the host matches no Nocturne site, or the record does not exist.
    case notFound
    /// 409: the record conflicts with one the user deleted in Nocturne.
    case conflict
    /// 429: too many requests.
    case rateLimited
    /// 503: the site is not set up yet, or is in recovery mode.
    case unavailable
    /// Any other HTTP status.
    case http(status: Int)
    /// A successful status with a body that is not what the request expects.
    case invalidResponse
    /// The request did not complete: no connection, a timeout, or an unreadable response.
    case transport(String)

    init(_ error: Error) {
        guard case let .error(status, _, response, underlying) = error as? ErrorResponse else {
            self = .transport(error.localizedDescription)
            return
        }
        // The SDK also reports requests it could not build or send with a status, but no response.
        guard response is HTTPURLResponse else {
            self = .transport(underlying.localizedDescription)
            return
        }
        self.init(status: status, underlying: underlying)
    }

    /// `status` is the HTTP status, or a negative SDK code when no response arrived.
    init(status: Int, underlying: Error) {
        switch status {
        case 401: self = .unauthorized
        case 403: self = .forbidden
        case 404: self = .notFound
        case 409: self = .conflict
        case 429: self = .rateLimited
        case 503: self = .unavailable
        case 200 ..< 300: self = .invalidResponse
        case 100 ..< 600: self = .http(status: status)
        default: self = .transport(underlying.localizedDescription)
        }
    }

    var errorDescription: String? {
        switch self {
        case .unauthorized:
            return String(localized: "The token is not valid for this Nocturne site.")
        case .forbidden:
            return String(localized: "The token does not have the permission for this request.")
        case .notFound:
            return String(localized: "No Nocturne site was found at this URL.")
        case .conflict:
            return String(localized: "The record conflicts with one that was deleted in Nocturne.")
        case .rateLimited:
            return String(localized: "Nocturne received too many requests. Trio will try again later.")
        case .unavailable:
            return String(localized: "The Nocturne site is not available. It may still need to be set up.")
        case let .http(status):
            return String(localized: "Nocturne answered with HTTP status \(status).")
        case .invalidResponse:
            return String(localized: "Nocturne sent a response that Trio could not read.")
        case let .transport(description):
            return description
        }
    }
}

extension NocturneSite {
    /// Checks that the URL reaches a Nocturne site that accepts the token.
    ///
    /// - Returns: The upload scopes the token lacks; empty when it can upload everything.
    func checkConnection() async throws -> [NocturneUploadScope] {
        do {
            let permissions = try await MyPermissionsAPI.myPermissionsGetMyPermissions(apiConfiguration: apiConfiguration)
            return NocturneUploadScope.missing(from: permissions.scopes ?? [])
        } catch {
            throw NocturneError(error)
        }
    }
}
