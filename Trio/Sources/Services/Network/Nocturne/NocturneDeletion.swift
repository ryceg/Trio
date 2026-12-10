import Foundation
import NocturneSDK

/// A record as Nocturne returns it, with the identity Trio uploaded it under.
protocol NocturneSyncedRecord {
    var id: String? { get }
    var dataSource: String? { get }
    var syncIdentifier: String? { get }
}

extension NocturneSDK.TempBasal: NocturneSyncedRecord {}
extension SensorGlucose: NocturneSyncedRecord {}
extension BGCheck: NocturneSyncedRecord {}

enum NocturneDeletion {
    /// Runs `delete`, counting a record Nocturne does not hold as deleted.
    static func ignoringNotFound(_ delete: () async throws -> Void) async throws {
        do {
            try await delete()
        } catch {
            guard NocturneError(error) == .notFound else { throw error }
        }
    }

    /// Deletes a record that Nocturne deletes only by its own id. Lists Trio's records starting
    /// within a minute of `date`, and deletes those uploaded under `syncIdentifier`. `list`
    /// filters on Trio's data source, so other writers' records cannot crowd Trio's out of it.
    static func delete<Record: NocturneSyncedRecord>(
        syncIdentifier: String,
        near date: Date,
        list: (_ from: Date, _ to: Date) async throws -> [Record],
        delete: (_ id: String) async throws -> Void
    ) async throws {
        let candidates = try await list(date.addingTimeInterval(-60), date.addingTimeInterval(60))
        for record in candidates
            where record.dataSource == NocturneRecord.dataSource && record.syncIdentifier == syncIdentifier
        {
            guard let id = record.id else { continue }
            try await ignoringNotFound { try await delete(id) }
        }
    }
}
