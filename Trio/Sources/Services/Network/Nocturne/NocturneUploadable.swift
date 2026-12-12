import CoreData

/// A stored row that tracks whether it has reached Nocturne.
protocol NocturneUploadable: NSManagedObject {
    var isUploadedToNocturne: Bool { get set }
}

extension GlucoseStored: NocturneUploadable {}
extension CarbEntryStored: NocturneUploadable {}
extension PumpEventStored: NocturneUploadable {}
extension OrefDetermination: NocturneUploadable {}
extension OverrideStored: NocturneUploadable {}
extension OverrideRunStored: NocturneUploadable {}
extension TempTargetStored: NocturneUploadable {}
extension TempTargetRunStored: NocturneUploadable {}
extension TherapyProfileSwitchStored: NocturneUploadable {}

enum NocturneUploadMarker {
    /// Marks the rows uploaded. Skips rows deleted since they were read, and rows for which
    /// `isStillCurrent` is false because they changed while their upload was in flight; those
    /// stay pending and go up again on the next run.
    static func markUploaded<Row: NocturneUploadable>(
        _: Row.Type,
        _ objectIDs: [NSManagedObjectID],
        in context: NSManagedObjectContext,
        isStillCurrent: @escaping (Row) -> Bool = { _ in true }
    ) async throws {
        guard !objectIDs.isEmpty else { return }
        try await context.perform {
            for objectID in objectIDs {
                guard let row = try? context.existingObject(with: objectID) as? Row, isStillCurrent(row) else { continue }
                row.isUploadedToNocturne = true
            }
            guard context.hasChanges else { return }
            try context.save()
        }
    }
}
