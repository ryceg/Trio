import CoreData
import Foundation
import NocturneSDK

/// Uploads CGM readings as sensor glucose and manually entered readings as BG checks.
struct NocturneGlucoseUploader {
    let makeContext: () -> NSManagedObjectContext

    /// The pending rows, read in one pass, and the records that represent them.
    struct Pending {
        var sensorGlucose: [UpsertSensorGlucoseRequest] = []
        var bgChecks: [UpsertBGCheckRequest] = []
        /// Every pending row, including any without an identifier or date, which cannot be
        /// uploaded and is marked uploaded with the rest so it is not read again.
        var objectIDs: [NSManagedObjectID] = []
    }

    func pending() async throws -> Pending {
        let context = makeContext()
        context.name = "NocturneGlucoseUploader.pending"
        return try await context.perform {
            let request: NSFetchRequest<GlucoseStored> = GlucoseStored.fetchRequest()
            // The observer keeps its predicate, so set the moving cutoff only on this fetch.
            request.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
                NSPredicate.glucoseNotYetUploadedToNocturne,
                NSPredicate(format: "date <= %@", Date.glucoseFutureLimit as NSDate)
            ])
            request.sortDescriptors = [NSSortDescriptor(keyPath: \GlucoseStored.date, ascending: true)]

            var pending = Pending()
            for row in try context.fetch(request) {
                pending.objectIDs.append(row.objectID)
                if row.isManual {
                    if let bgCheck = Self.bgCheck(from: row) {
                        pending.bgChecks.append(bgCheck)
                    }
                } else if let sensorGlucose = Self.sensorGlucose(from: row) {
                    pending.sensorGlucose.append(sensorGlucose)
                }
            }
            return pending
        }
    }

    /// - Returns: The number of records uploaded.
    func upload(to site: NocturneSite) async throws -> Int {
        let pending = try await pending()
        guard !pending.objectIDs.isEmpty else { return 0 }

        let configuration = site.apiConfiguration
        for chunk in pending.sensorGlucose.chunks(ofCount: NocturneRecord.bulkLimit) {
            _ = try await SensorGlucoseAPI.sensorGlucoseCreateBulk(
                upsertSensorGlucoseRequest: chunk,
                apiConfiguration: configuration
            )
        }
        for chunk in pending.bgChecks.chunks(ofCount: NocturneRecord.bulkLimit) {
            _ = try await BGCheckAPI.bGCheckCreateBulk(upsertBGCheckRequest: chunk, apiConfiguration: configuration)
        }

        try await NocturneUploadMarker.markUploaded(GlucoseStored.self, pending.objectIDs, in: makeContext())
        return pending.sensorGlucose.count + pending.bgChecks.count
    }

    /// Deletes the record uploaded for the reading with this identifier: a BG check for a
    /// manual reading, sensor glucose otherwise. Nocturne deletes both only by its own id.
    static func deleteReading(
        withSyncIdentifier id: UUID,
        at date: Date,
        isManual: Bool,
        from site: NocturneSite
    ) async throws {
        let configuration = site.apiConfiguration
        if isManual {
            try await NocturneDeletion.delete(
                syncIdentifier: id.uuidString,
                near: date,
                list: { from, to in
                    try await BGCheckAPI.bGCheckGetAll(
                        from: from,
                        to: to,
                        limit: 100,
                        source: NocturneRecord.dataSource,
                        apiConfiguration: configuration
                    ).data ?? []
                },
                delete: { recordID in try await BGCheckAPI.bGCheckDelete(id: recordID, apiConfiguration: configuration) }
            )
        } else {
            try await NocturneDeletion.delete(
                syncIdentifier: id.uuidString,
                near: date,
                list: { from, to in
                    try await SensorGlucoseAPI.sensorGlucoseGetAll(
                        from: from,
                        to: to,
                        limit: 100,
                        source: NocturneRecord.dataSource,
                        apiConfiguration: configuration
                    ).data ?? []
                },
                delete: { recordID in try await SensorGlucoseAPI.sensorGlucoseDelete(id: recordID, apiConfiguration: configuration) }
            )
        }
    }

    static func sensorGlucose(from row: GlucoseStored) -> UpsertSensorGlucoseRequest? {
        guard let id = row.id, let date = row.date else { return nil }
        return UpsertSensorGlucoseRequest(
            timestamp: date,
            utcOffset: NocturneRecord.utcOffset(at: date),
            app: NocturneRecord.app,
            dataSource: NocturneRecord.dataSource,
            mgdl: Double(row.glucose),
            direction: row.direction.flatMap { BloodGlucose.Direction(from: $0) }.map { Self.glucoseDirection($0) },
            syncIdentifier: id.uuidString
        )
    }

    static func bgCheck(from row: GlucoseStored) -> UpsertBGCheckRequest? {
        guard let id = row.id, let date = row.date else { return nil }
        return UpsertBGCheckRequest(
            timestamp: date,
            utcOffset: NocturneRecord.utcOffset(at: date),
            app: NocturneRecord.app,
            dataSource: NocturneRecord.dataSource,
            glucose: Double(row.glucose),
            units: .mgDl,
            glucoseType: .finger,
            syncIdentifier: id.uuidString
        )
    }

    /// Nocturne has no triple arrows; they read as the double arrow in the same direction.
    static func glucoseDirection(_ direction: BloodGlucose.Direction) -> GlucoseDirection {
        switch direction {
        case .doubleUp,
             .tripleUp: return .doubleUp
        case .singleUp: return .singleUp
        case .fortyFiveUp: return .fortyFiveUp
        case .flat: return .flat
        case .fortyFiveDown: return .fortyFiveDown
        case .singleDown: return .singleDown
        case .doubleDown,
             .tripleDown: return .doubleDown
        case .none: return ._none
        case .notComputable: return .notComputable
        case .rateOutOfRange: return .rateOutOfRange
        }
    }
}
