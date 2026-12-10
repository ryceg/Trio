import CoreData
import Foundation
import NocturneSDK

/// Uploads meals as carb intakes, with their fat and protein.
///
/// A meal is never changed in place: an edit replaces the row with a new one under a new
/// identifier, and deletes the old record from Nocturne through `deleteCarbIntake`.
struct NocturneCarbsUploader {
    let makeContext: () -> NSManagedObjectContext

    struct Pending {
        var carbIntakes: [CreateCarbIntakeRequest] = []
        /// Every pending row, including any without an identifier or date, which cannot be
        /// uploaded and is marked uploaded with the rest so it is not read again.
        var objectIDs: [NSManagedObjectID] = []
    }

    func pending() async throws -> Pending {
        let context = makeContext()
        context.name = "NocturneCarbsUploader.pending"
        return try await context.perform {
            let request: NSFetchRequest<CarbEntryStored> = CarbEntryStored.fetchRequest()
            request.predicate = NSPredicate.carbsNotYetUploadedToNocturne
            request.sortDescriptors = [NSSortDescriptor(keyPath: \CarbEntryStored.date, ascending: true)]

            var pending = Pending()
            for row in try context.fetch(request) {
                pending.objectIDs.append(row.objectID)
                if let carbIntake = Self.carbIntake(from: row) {
                    pending.carbIntakes.append(carbIntake)
                }
            }
            return pending
        }
    }

    /// - Returns: The number of records uploaded.
    func upload(to site: NocturneSite) async throws -> Int {
        let pending = try await pending()
        guard !pending.objectIDs.isEmpty else { return 0 }

        for chunk in pending.carbIntakes.chunks(ofCount: NocturneRecord.bulkLimit) {
            _ = try await CarbIntakeAPI.carbIntakeCreateBulk(
                createCarbIntakeRequest: chunk,
                apiConfiguration: site.apiConfiguration
            )
        }

        try await NocturneUploadMarker.markUploaded(CarbEntryStored.self, pending.objectIDs, in: makeContext())
        return pending.carbIntakes.count
    }

    /// Deletes the carb intake uploaded for the meal row with this identifier. A record
    /// Nocturne does not hold counts as deleted.
    static func deleteCarbIntake(withSyncIdentifier id: UUID, from site: NocturneSite) async throws {
        do {
            try await CarbIntakeAPI.carbIntakeDeleteBySyncIdentifier(
                dataSource: NocturneRecord.dataSource,
                syncIdentifier: id.uuidString,
                apiConfiguration: site.apiConfiguration
            )
        } catch {
            guard NocturneError(error) == .notFound else { throw error }
        }
    }

    static func carbIntake(from row: CarbEntryStored) -> CreateCarbIntakeRequest? {
        guard let id = row.id, let date = row.date else { return nil }
        return CreateCarbIntakeRequest(
            timestamp: date,
            utcOffset: NocturneRecord.utcOffset(at: date),
            app: NocturneRecord.app,
            dataSource: NocturneRecord.dataSource,
            carbs: row.carbs,
            syncIdentifier: id.uuidString,
            fatGrams: row.fat > 0 ? row.fat : nil,
            proteinGrams: row.protein > 0 ? row.protein : nil
        )
    }
}
