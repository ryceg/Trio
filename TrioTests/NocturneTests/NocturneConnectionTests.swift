import Foundation
import NocturneSDK
import Testing

@testable import Trio

@Suite("Nocturne Connection Tests") struct NocturneConnectionTests {
    @Test("A site URL is trimmed and loses its trailing slashes") func normalizesURL() {
        #expect(NocturneSite.normalizedURL(from: " https://alice.example.test/ ")?.absoluteString == "https://alice.example.test")
        #expect(NocturneSite.normalizedURL(from: "https://alice.example.test//")?.absoluteString == "https://alice.example.test")
        #expect(NocturneSite.normalizedURL(from: "https://alice.example.test")?.absoluteString == "https://alice.example.test")
    }

    @Test("A site URL must be https and name a host") func rejectsInvalidURL() {
        #expect(NocturneSite.normalizedURL(from: "http://alice.example.test") == nil)
        #expect(NocturneSite.normalizedURL(from: "alice.example.test") == nil)
        #expect(NocturneSite.normalizedURL(from: "https://") == nil)
        #expect(NocturneSite.normalizedURL(from: "https://alice.example.test?x=1") == nil)
        #expect(NocturneSite.normalizedURL(from: "https://alice.example.test#top") == nil)
        #expect(NocturneSite.normalizedURL(from: "https://user:secret@alice.example.test") == nil)
        #expect(NocturneSite.normalizedURL(from: "https://alice.example.test/api/v4") == nil)
        #expect(NocturneSite.normalizedURL(from: "") == nil)
    }

    @Test("The token goes in a bearer Authorization header") func sendsBearerToken() throws {
        let url = try #require(URL(string: "https://alice.example.test"))
        let configuration = NocturneSite(url: url, token: "noc_synthetic").apiConfiguration
        #expect(configuration.basePath == "https://alice.example.test")
        #expect(configuration.customHeaders["Authorization"] == "Bearer noc_synthetic")
    }

    @Test("Each upload scope is missing until a scope covers it") func missingScopes() {
        #expect(NocturneUploadScope.missing(from: []) == NocturneUploadScope.allCases)
        #expect(NocturneUploadScope.missing(from: ["glucose.read", "treatments.readwrite"]) == [.glucose, .devices, .therapy])
        #expect(NocturneUploadScope.missing(from: NocturneUploadScope.allCases.map(\.rawValue)).isEmpty)
        #expect(NocturneUploadScope.missing(from: ["health.readwrite"]).isEmpty)
        #expect(NocturneUploadScope.missing(from: ["*"]).isEmpty)
    }

    @Test("HTTP statuses map to the errors a user can act on") func mapsStatuses() {
        let underlying = URLError(.badServerResponse)
        #expect(NocturneError(status: 401, underlying: underlying) == .unauthorized)
        #expect(NocturneError(status: 403, underlying: underlying) == .forbidden)
        #expect(NocturneError(status: 404, underlying: underlying) == .notFound)
        #expect(NocturneError(status: 409, underlying: underlying) == .conflict)
        #expect(NocturneError(status: 429, underlying: underlying) == .rateLimited)
        #expect(NocturneError(status: 503, underlying: underlying) == .unavailable)
        #expect(NocturneError(status: 500, underlying: underlying) == .http(status: 500))
        #expect(NocturneError(status: 200, underlying: underlying) == .invalidResponse)
        #expect(NocturneError(status: -1, underlying: underlying) == .transport(underlying.localizedDescription))
    }

    @Test("A request that got no response is a transport failure, whatever status the SDK gives") func mapsMissingResponse() throws {
        let underlying = URLError(.cannotFindHost)
        let url = try #require(URL(string: "https://alice.example.test"))
        let response = try #require(HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil))

        #expect(NocturneError(ErrorResponse.error(415, nil, nil, underlying)) == .transport(underlying.localizedDescription))
        #expect(NocturneError(ErrorResponse.error(404, nil, response, underlying)) == .notFound)
    }
}
