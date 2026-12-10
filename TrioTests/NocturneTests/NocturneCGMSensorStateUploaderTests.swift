import Foundation
import G6SensorCore
import G7SensorKit
import NocturneSDK
import Testing

@testable import Trio

@Suite("Nocturne CGM Sensor State Uploader Tests") struct NocturneCGMSensorStateUploaderTests {
    private func makeUploader() throws -> NocturneCGMSensorStateUploader {
        let defaults = try #require(UserDefaults(suiteName: "NocturneCGMSensorStateUploaderTests.\(UUID().uuidString)"))
        return NocturneCGMSensorStateUploader(defaults: defaults)
    }

    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    @Test("A recorded state becomes a CGM system event keyed on its time") func mapsState() {
        let event = NocturneCGMSensorStateUploader.systemEvent(
            from: .init(state: "sensorFailed", kind: .failure, date: start)
        )

        #expect(event.eventType == .hazard)
        #expect(event.category == .cgm)
        #expect(event.code == "sensorFailed")
        #expect(event.description == "No usable CGM reading: sensorFailed")
        #expect(event.mills == 1_800_000_000_000)
        #expect(event.source == NocturneRecord.dataSource)
        #expect(event.originalId == "trio-cgm-sensor-state:1800000000000:sensorFailed")
    }

    @Test("A state's kind sets the event's severity") func severityByKind() {
        #expect(NocturneCGMSensorStateUploader.eventType(of: .failure) == .hazard)
        #expect(NocturneCGMSensorStateUploader.eventType(of: .problem) == .warning)
        #expect(NocturneCGMSensorStateUploader.eventType(of: .routine) == .info)
    }

    @Test("A recorded state keeps the kind its reading reported") func keepsKind() throws {
        let uploader = try makeUploader()

        _ = uploader.observe(.unreliable(state: "warmup", kind: .routine), at: start)

        #expect(uploader.pending() == [.init(state: "warmup", kind: .routine, date: start)])
    }

    @Test("A state is recorded once until usable readings resume") func recordsEachStateOnce() throws {
        let uploader = try makeUploader()

        #expect(uploader.observe(.unreliable(state: "warmup", kind: .routine), at: start))
        #expect(!uploader.observe(.unreliable(state: "warmup", kind: .routine), at: start.addingTimeInterval(300)))
        #expect(!uploader.observe(.reliable, at: start.addingTimeInterval(600)))
        #expect(uploader.observe(.unreliable(state: "warmup", kind: .routine), at: start.addingTimeInterval(900)))

        #expect(uploader.pending() == [
            .init(state: "warmup", kind: .routine, date: start),
            .init(state: "warmup", kind: .routine, date: start.addingTimeInterval(900))
        ])
    }

    @Test("A change of state is recorded without usable readings between") func recordsChangeOfState() throws {
        let uploader = try makeUploader()

        _ = uploader.observe(.unreliable(state: "warmup", kind: .routine), at: start)
        #expect(uploader.observe(.unreliable(state: "sensorFailed", kind: .failure), at: start.addingTimeInterval(300)))

        #expect(uploader.pending().map(\.state) == ["warmup", "sensorFailed"])
        #expect(uploader.pending().map(\.kind) == [.routine, .failure])
    }

    @Test("A reading without a sensor state records nothing and leaves the log as it was") func unavailableIsIgnored(
    ) throws {
        let uploader = try makeUploader()

        _ = uploader.observe(.unreliable(state: "warmup", kind: .routine), at: start)
        #expect(!uploader.observe(.unavailable, at: start.addingTimeInterval(300)))
        #expect(!uploader.observe(.unreliable(state: "warmup", kind: .routine), at: start.addingTimeInterval(600)))

        #expect(uploader.pending().count == 1)
    }

    @Test("A state seen while not recording is passed over, and the log still follows readings") func notRecording(
    ) throws {
        let uploader = try makeUploader()

        #expect(!uploader.observe(.unreliable(state: "excessNoise", kind: .problem), at: start, recording: false))
        #expect(uploader.pending().isEmpty)
        #expect(!uploader.observe(.unreliable(state: "excessNoise", kind: .problem), at: start.addingTimeInterval(300)))

        _ = uploader.observe(.reliable, at: start.addingTimeInterval(600), recording: false)
        #expect(uploader.observe(.unreliable(state: "excessNoise", kind: .problem), at: start.addingTimeInterval(900)))
    }

    @Test("A new sensor session records the state the last one ended in again") func newSessionRecordsAgain() throws {
        let uploader = try makeUploader()

        _ = uploader.observe(.unreliable(state: "warmup", kind: .routine), at: start)
        uploader.startSensor(startedAt: start.addingTimeInterval(3600))

        #expect(uploader.observe(.unreliable(state: "warmup", kind: .routine), at: start.addingTimeInterval(3600)))
    }

    @Test("An uploaded state is forgotten, and one recorded since stays pending") func markUploaded() throws {
        let uploader = try makeUploader()
        _ = uploader.observe(.unreliable(state: "warmup", kind: .routine), at: start)
        let uploaded = try #require(uploader.pending().first)
        _ = uploader.observe(.unreliable(state: "sensorFailed", kind: .failure), at: start.addingTimeInterval(300))

        uploader.markUploaded(uploaded)

        #expect(uploader.pending() == [.init(state: "sensorFailed", kind: .failure, date: start.addingTimeInterval(300))])
    }

    @Test("Only the newest states wait when uploads keep failing") func pendingIsBounded() throws {
        let uploader = try makeUploader()

        for index in 0 ..< NocturneCGMSensorStateUploader.pendingLimit + 5 {
            _ = uploader.observe(
                .unreliable(state: "state\(index)", kind: .problem),
                at: start.addingTimeInterval(Double(index))
            )
        }

        let pending = uploader.pending()
        #expect(pending.count == NocturneCGMSensorStateUploader.pendingLimit)
        #expect(pending.first?.state == "state5")
        #expect(pending.last?.state == "state\(NocturneCGMSensorStateUploader.pendingLimit + 4)")
    }

    @Test("The log and pending states survive a new uploader on the same defaults") func persists() throws {
        let defaults = try #require(UserDefaults(suiteName: "NocturneCGMSensorStateUploaderTests.\(UUID().uuidString)"))
        _ = NocturneCGMSensorStateUploader(defaults: defaults)
            .observe(.unreliable(state: "warmup", kind: .routine), at: start)

        let relaunched = NocturneCGMSensorStateUploader(defaults: defaults)

        #expect(relaunched.pending() == [.init(state: "warmup", kind: .routine, date: start)])
        #expect(!relaunched.observe(.unreliable(state: "warmup", kind: .routine), at: start.addingTimeInterval(300)))
    }
}

@Suite("CGM Sensor State Kind Tests") struct CGMSensorStateKindTests {
    private func kind(of observation: CGMSensorObservation) -> CGMSensorStateKind? {
        guard case let .unreliable(_, kind) = observation else { return nil }
        return kind
    }

    @Test("A G7 reading with reliable glucose is reliable") func g7Reliable() {
        #expect(AlgorithmState.known(.ok).observation == .reliable)
    }

    @Test("A G7 state keeps the kit's name") func g7Name() {
        #expect(AlgorithmState.known(.warmup).observation == .unreliable(state: "warmup", kind: .routine))
    }

    @Test("G7 states in a sensor's normal life are routine") func g7Routine() {
        let states: [AlgorithmState.State] = [
            .warmup, .stopped, .sessionEnded, .firstOfTwoBGsNeeded, .secondOfTwoBGsNeeded,
            .needsCalibration, .outlierCalibrationRequest
        ]
        for state in states {
            #expect(kind(of: AlgorithmState.known(state).observation) == .routine, "\(state)")
        }
    }

    @Test("G7 failures are failures") func g7Failure() {
        let states: [AlgorithmState.State] = [
            .sensorFailed, .sensorFailedDuetoCountsAberration, .sensorFailedDueToHighCountsAberration,
            .sensorFailedDueToLowCountsAberration, .sensorFailedDueToProgressiveSensorDecline,
            .sensorFailedDuetoResidualAberration, .sensorFailedDueToRestart, .sessionFailedDueToTransmitterError,
            .sessionFailedDueToUnrecoverableError, .transmitterFailed, .sivFailed, .sessionFailedOutOfRange
        ]
        for state in states {
            #expect(kind(of: AlgorithmState.known(state).observation) == .failure, "\(state)")
        }
    }

    @Test("G7 problems are problems") func g7Problem() {
        let states: [AlgorithmState.State] = [
            .temporarySensorIssue, .excessNoise, .expired, .sessionExpired, .calibrationError1,
            .calibrationError2, .calibrationLinearityFitFailure, .outOfCalibrationDueToOutlier
        ]
        for state in states {
            #expect(kind(of: AlgorithmState.known(state).observation) == .problem, "\(state)")
        }
    }

    @Test("A G7 state the kit does not know is a problem under the kit's name for it") func g7Unknown() {
        #expect(AlgorithmState.unknown(0xEE).observation == .unreliable(state: ".unknown(238)", kind: .problem))
    }

    @Test("A G6 reading with reliable glucose is reliable, calibration prompts included") func g6Reliable() {
        let states: [CalibrationState.State] = [
            .ok, .needCalibration7, .needCalibration14
        ]
        for state in states {
            #expect(CalibrationState.known(state).observation == .reliable, "\(state)")
        }
    }

    @Test("G6 states in a sensor's normal life are routine") func g6Routine() {
        let states: [CalibrationState.State] = [
            .warmup, .stopped, .needFirstInitialCalibration, .needSecondInitialCalibration
        ]
        for state in states {
            #expect(kind(of: CalibrationState.known(state).observation) == .routine, "\(state)")
        }
    }

    @Test("A G6 state the kit does not know is a problem under the kit's name for it") func g6Unknown() {
        #expect(CalibrationState.unknown(0xEE).observation == .unreliable(state: ".unknown(238)", kind: .problem))
    }

    @Test("G6 sensor and session failures are failures") func g6Failure() {
        let states: [CalibrationState.State] = [
            .sensorFailure11, .sensorFailure12, .sessionFailure15, .sessionFailure16, .sessionFailure17
        ]
        for state in states {
            #expect(kind(of: CalibrationState.known(state).observation) == .failure, "\(state)")
        }
    }

    @Test("G6 calibration errors and question marks are problems") func g6Problem() {
        let states: [CalibrationState.State] = [
            .calibrationError8, .calibrationError9, .calibrationError10, .calibrationError13,
            .questionMarks
        ]
        for state in states {
            #expect(kind(of: CalibrationState.known(state).observation) == .problem, "\(state)")
        }
    }
}
