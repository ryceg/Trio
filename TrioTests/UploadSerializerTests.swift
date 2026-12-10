import Foundation
import Testing

@testable import Trio

/// Covers what `NightscoutUploadSerializerTests` does not: a pipeline type other than
/// Nightscout's, and a reentrancy guard scoped to one serializer instance.
@Suite("Upload Serializer Tests") struct UploadSerializerTests {
    private enum TestPipeline: Hashable, Sendable {
        case alpha
        case beta
    }

    private actor Counter {
        private(set) var value = 0

        func increment() { value += 1 }
    }

    /// Records synchronously, so a reentrant call is seen as soon as `run(_:)` returns.
    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var raised = false

        var isRaised: Bool { lock.withLock { raised } }

        func raise() { lock.withLock { raised = true } }
    }

    @Test("Runs the pipelines of any pipeline type") func runsCustomPipelineType() async {
        let runs = Counter()
        let serializer = UploadSerializer<TestPipeline> { _ in
            await runs.increment()
        }

        await serializer.run(.alpha)
        await serializer.run(.beta)
        await serializer.run(.alpha)

        #expect(await runs.value == 3)
    }

    @Test(
        "Awaiting another serializer's run of an equal pipeline from inside an operation is not reentrant"
    ) func reentrancyGuardIsPerInstance() async {
        let innerRuns = Counter()
        let reentrant = Flag()

        let inner = UploadSerializer<TestPipeline>(
            uploadOperation: { _ in await innerRuns.increment() },
            onReentrantRun: { _ in reentrant.raise() }
        )
        let outer = UploadSerializer<TestPipeline>(
            uploadOperation: { _ in
                await inner.run(.alpha)
                // Awaited, not downgraded to a request: the inner run has finished.
                #expect(await innerRuns.value == 1)
            },
            onReentrantRun: { _ in reentrant.raise() }
        )

        await outer.run(.alpha)

        #expect(!reentrant.isRaised)
    }
}
