import CoreData
import Foundation
import NocturneSDK

/// Uploads meals as carb intakes, with their fat and protein, and a meal's note as a Nocturne
/// note under the same sync identifier: a carb intake has no text of its own, and Nocturne
/// splits a Nightscout carb treatment's notes into a note the same way.
///
/// A meal is never changed in place: an edit replaces the row with a new one under a new
/// identifier, and deletes the old records from Nocturne through `deleteCarbIntake`.
struct NocturneCarbsUploader {
    let makeContext: () -> NSManagedObjectContext

    /// The longest note Nocturne accepts.
    static let noteLengthLimit = 10000

    struct Pending {
        var carbIntakes: [CreateCarbIntakeRequest] = []
        var notes: [UpsertNoteRequest] = []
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
                if let note = Self.note(from: row) {
                    pending.notes.append(note)
                }
            }
            return pending
        }
    }

    /// - Returns: The number of meals uploaded.
    func upload(to site: NocturneSite) async throws -> Int {
        let pending = try await pending()
        guard !pending.objectIDs.isEmpty else { return 0 }

        for chunk in pending.carbIntakes.chunks(ofCount: NocturneRecord.bulkLimit) {
            _ = try await CarbIntakeAPI.carbIntakeCreateBulk(
                createCarbIntakeRequest: chunk,
                apiConfiguration: site.apiConfiguration
            )
        }
        for chunk in pending.notes.chunks(ofCount: NocturneRecord.bulkLimit) {
            _ = try await NoteAPI.noteCreateBulk(upsertNoteRequest: chunk, apiConfiguration: site.apiConfiguration)
        }

        try await NocturneUploadMarker.markUploaded(CarbEntryStored.self, pending.objectIDs, in: makeContext())
        return pending.carbIntakes.count
    }

    /// Deletes the carb intake, and the note if there is one, uploaded for the meal row with
    /// this identifier. A record Nocturne does not hold counts as deleted. Both deletes are
    /// tried; the first failure is thrown.
    static func deleteCarbIntake(withSyncIdentifier id: UUID, from site: NocturneSite) async throws {
        let syncIdentifier = id.uuidString
        var firstError: Error?
        do {
            try await NocturneDeletion.ignoringNotFound {
                try await CarbIntakeAPI.carbIntakeDeleteBySyncIdentifier(
                    dataSource: NocturneRecord.dataSource,
                    syncIdentifier: syncIdentifier,
                    apiConfiguration: site.apiConfiguration
                )
            }
        } catch {
            firstError = error
        }
        do {
            try await NocturneDeletion.ignoringNotFound {
                try await NoteAPI.noteDeleteBySyncIdentifier(
                    dataSource: NocturneRecord.dataSource,
                    syncIdentifier: syncIdentifier,
                    apiConfiguration: site.apiConfiguration
                )
            }
        } catch {
            firstError = firstError ?? error
        }
        if let firstError { throw firstError }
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

    /// The meal's note, as Nightscout's carb treatment carries it in `notes`; nil when it has
    /// none.
    static func note(from row: CarbEntryStored) -> UpsertNoteRequest? {
        guard let id = row.id, let date = row.date,
              let text = row.note?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty
        else { return nil }
        return UpsertNoteRequest(
            timestamp: date,
            utcOffset: NocturneRecord.utcOffset(at: date),
            app: NocturneRecord.app,
            dataSource: NocturneRecord.dataSource,
            text: String(text.prefix(noteLengthLimit)),
            eventType: PumpEventStored.EventType.nsNote.rawValue,
            syncIdentifier: id.uuidString
        )
    }
}
