import CoreData

/// Reports each change to the rows that still need uploading to Nocturne.
///
/// Fires when a pending row appears, changes, or drops out after it is marked uploaded.
/// Bound to the view context, so it also sees rows that background contexts save,
/// including batch-inserted glucose through the persistent history merge.
final class NocturneUploadTrigger {
    private let controller: NSFetchedResultsController<NSManagedObject>
    private let delegate = FetchedResultsControllerDelegate()

    init(
        entity: NSManagedObject.Type,
        predicate: NSPredicate,
        sortKey: String,
        context: NSManagedObjectContext,
        onChange: @escaping () -> Void
    ) {
        let request = NSFetchRequest<NSManagedObject>(entityName: String(describing: entity))
        request.predicate = predicate
        request.sortDescriptors = [NSSortDescriptor(key: sortKey, ascending: true)]
        request.fetchBatchSize = 50
        controller = NSFetchedResultsController(
            fetchRequest: request,
            managedObjectContext: context,
            sectionNameKeyPath: nil,
            cacheName: nil
        )
        delegate.onContentChange = onChange
        controller.delegate = delegate
    }

    /// Starts watching. Must run on the context's queue.
    func start() throws {
        try controller.performFetch()
    }
}
