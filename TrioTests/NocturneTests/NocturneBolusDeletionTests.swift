import Foundation
import NocturneSDK
import Testing

@testable import Trio

@Suite("Nocturne Bolus Deletion Tests") struct NocturneBolusDeletionTests {
    @Test("Only a user deletion removes linked boluses", arguments: [204, 404]) func deletionScope(status: Int) async throws {
        let server = Server(status: status)
        let configuration = NocturneSDKAPIConfiguration(basePath: "https://example.test", requestBuilderFactory: server)
        let event = WithdrawnPumpEvent(id: "pump/1&2", type: .bolus, timestamp: Date(), isUploadedToNightscout: false)
        let path = "/api/v4/insulin/boluses/by-sync-id"

        let result = try await NocturnePumpHistoryUploader.delete(event, using: configuration)
        #expect(result == (status == 404 ? .unconfirmedBolus : .complete))
        #expect(await server.requests.map(\.path) == [path + "/own"])

        try await NocturnePumpHistoryUploader.deleteBolus(withSyncIdentifier: event.id, using: configuration)
        let requests = await server.requests
        #expect(requests.map(\.path) == [path + "/own", path])
        for request in requests {
            let query = try #require(request.queryItems)
            #expect(query.first { $0.name == "dataSource" }?.value == "trio")
            #expect(query.first { $0.name == "syncIdentifier" }?.value == event.id)
        }
    }
}

/// Let the SDK build the real requests, then answer them without a network connection.
private actor Server: RequestBuilderFactory {
    let status: Int
    private(set) var requests: [URLComponents] = []

    init(status: Int) {
        self.status = status
    }

    nonisolated func getBuilder<T: Decodable>() -> RequestBuilder<T>.Type { Request<T>.self }
    nonisolated func getNonDecodableBuilder<T>() -> RequestBuilder<T>.Type { Request<T>.self }

    private func respond<T>(to request: RequestBuilder<T>) throws (ErrorResponse) -> NocturneSDK.Response<T> {
        guard let components = URLComponents(string: request.URLString), let url = components.url else {
            throw .error(-1, nil, nil, URLError(.badURL))
        }
        requests.append(components)
        #expect(request.method == "DELETE")
        guard status == 204, let body = () as? T else {
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)
            throw .error(status, nil, response, URLError(.badServerResponse))
        }
        return NocturneSDK.Response(statusCode: status, header: [:], body: body, bodyData: nil)
    }

    private final class Request<T: Sendable>: RequestBuilder<T>, @unchecked Sendable {
        override func execute() async throws (ErrorResponse) -> NocturneSDK.Response<T> {
            guard let server = apiConfiguration.requestBuilderFactory as? Server else {
                throw .error(-1, nil, nil, URLError(.badServerResponse))
            }
            return try await server.respond(to: self)
        }
    }
}
