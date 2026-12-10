import Foundation

/// Coalesces and serializes upload runs per pipeline.
///
/// Runs of the same pipeline never overlap: concurrent runs would each fetch the
/// rows still marked as not uploaded and POST them twice, and Nightscout stores
/// concurrent identical POSTs as duplicates. A follow-up run re-fetches only
/// after the previous run has marked its rows uploaded, so nothing is sent twice.
///
/// An idle pipeline starts a run immediately; while a run is in flight, exactly one
/// follow-up is queued and further requests coalesce into it. No request is dropped.
/// Every run executes the upload operation provided at init.
///
/// A `run(_:)` issued from inside its own pipeline's upload operation would deadlock
/// awaiting itself; the serializer asserts in debug builds and downgrades the call to
/// a fire-and-forget request in release.
///
/// Each upload backend owns its own serializer over its own pipeline type, so the
/// reentrancy guard is scoped to one serializer instance.
actor UploadSerializer<Pipeline: Hashable & Sendable> {
    /// Uploads everything still pending for a pipeline.
    private let uploadOperation: @Sendable(Pipeline) async -> Void

    /// Called when `run(_:)` is invoked from inside the same pipeline's upload
    /// operation. Asserts by default; tests inject a recorder.
    private let onReentrantRun: @Sendable(Pipeline) -> Void

    /// Run currently in flight per pipeline.
    private var current: [Pipeline: Task<Void, Never>] = [:]
    /// Follow-up run queued behind the current one, at most one per pipeline.
    private var queued: [Pipeline: Task<Void, Never>] = [:]

    init(
        uploadOperation: @escaping @Sendable(Pipeline) async -> Void,
        onReentrantRun: @escaping @Sendable(Pipeline) -> Void = { pipeline in
            assertionFailure("run(.\(pipeline)) called from inside its own upload operation")
        }
    ) {
        self.uploadOperation = uploadOperation
        self.onReentrantRun = onReentrantRun
    }

    /// Fire-and-forget request. Coalesces into an already queued follow-up if present.
    /// Safe to call from inside an upload operation.
    func request(_ pipeline: Pipeline) {
        _ = scheduleRun(pipeline)
    }

    /// Awaitable request: returns once the run serving it has completed. For callers
    /// that must know the upload attempt has finished before proceeding.
    func run(_ pipeline: Pipeline) async {
        guard UploadSerializerActiveRun.current != activeRun(for: pipeline) else {
            onReentrantRun(pipeline)
            request(pipeline)
            return
        }
        await scheduleRun(pipeline).value
    }

    /// Returns the run that serves a request made now: the queued follow-up if one
    /// exists, a new follow-up chained behind the current run, or a fresh run.
    private func scheduleRun(_ pipeline: Pipeline) -> Task<Void, Never> {
        if let followUp = queued[pipeline] {
            return followUp
        }
        let activeRun = activeRun(for: pipeline)
        if let running = current[pipeline] {
            let followUp = Task { [running, uploadOperation, weak self] in
                await running.value
                await self?.promoteQueuedRun(pipeline)
                await UploadSerializerActiveRun.$current.withValue(activeRun) {
                    await uploadOperation(pipeline)
                }
                await self?.finishCurrentRun(pipeline)
            }
            queued[pipeline] = followUp
            return followUp
        }
        let run = Task { [uploadOperation, weak self] in
            await UploadSerializerActiveRun.$current.withValue(activeRun) {
                await uploadOperation(pipeline)
            }
            await self?.finishCurrentRun(pipeline)
        }
        current[pipeline] = run
        return run
    }

    private func activeRun(for pipeline: Pipeline) -> UploadSerializerActiveRun {
        UploadSerializerActiveRun(serializer: ObjectIdentifier(self), pipeline: pipeline)
    }

    private func promoteQueuedRun(_ pipeline: Pipeline) {
        current[pipeline] = queued[pipeline]
        queued[pipeline] = nil
    }

    private func finishCurrentRun(_ pipeline: Pipeline) {
        current[pipeline] = nil
    }
}

/// The serializer and pipeline whose upload operation the current task is executing.
///
/// Kept outside `UploadSerializer` because a generic type cannot declare the static
/// stored property that `@TaskLocal` needs.
private struct UploadSerializerActiveRun: Equatable, @unchecked Sendable {
    let serializer: ObjectIdentifier
    /// A `Hashable & Sendable` pipeline value, type-erased; sending it across tasks is safe.
    let pipeline: AnyHashable

    @TaskLocal static var current: UploadSerializerActiveRun?
}
