import Foundation
import G6SensorCore
import G7SensorKit

/// What a single reading says about the sensor.
enum CGMSensorObservation: Equatable {
    case reliable
    case unreliable(state: String, kind: CGMSensorStateKind)
    /// No reading, or a manager Trio cannot read. Leaves the log untouched.
    case unavailable
}

/// What a state without reliable glucose says about the sensor.
enum CGMSensorStateKind: String, Codable {
    /// Part of a sensor's normal life: warming up, stopped or ended, or asking for a
    /// fingerstick calibration.
    case routine
    /// A problem that can clear or needs the user, such as noise, a calibration error, an
    /// expired session, or a state the kit does not know.
    case problem
    /// The sensor or session failed, by the kit's own account: a new sensor is needed.
    case failure
}

extension AlgorithmState {
    var observation: CGMSensorObservation {
        hasReliableGlucose ? .reliable : .unreliable(state: description, kind: kind)
    }

    private var kind: CGMSensorStateKind {
        if sensorFailed { return .failure }
        switch self {
        case .known(.warmup),
             .known(.stopped),
             .known(.sessionEnded),
             .known(.firstOfTwoBGsNeeded),
             .known(.secondOfTwoBGsNeeded),
             .known(.needsCalibration),
             .known(.outlierCalibrationRequest):
            return .routine
        default:
            return .problem
        }
    }
}

extension CalibrationState {
    var observation: CGMSensorObservation {
        hasReliableGlucose ? .reliable : .unreliable(state: description, kind: kind)
    }

    private var kind: CGMSensorStateKind {
        if isSensorFailed { return .failure }
        switch self {
        case .known(.warmup),
             .known(.stopped),
             .known(.needFirstInitialCalibration),
             .known(.needSecondInitialCalibration):
            return .routine
        default:
            return .problem
        }
    }
}

/// Decides which sensor states are reported: a state without reliable glucose
/// is noted once, and a reliable reading re-arms the log so a returning state
/// is noted again. The Nightscout notes and the Nocturne system events each
/// keep a log.
struct CGMSensorStateLog: Codable, Equatable {
    /// State being reported, or reported already.
    private(set) var notedState: String?
    private(set) var sensorSessionStart: Date?

    /// Returns the state to note, or nil. Call `uploadFailed` if its upload
    /// does not succeed.
    mutating func observe(_ observation: CGMSensorObservation) -> String? {
        switch observation {
        case .reliable:
            notedState = nil
            return nil
        case .unavailable:
            return nil
        case let .unreliable(state, _):
            guard state != notedState else { return nil }
            notedState = state
            return state
        }
    }

    /// Re-arms `state` so the next reading retries its note.
    mutating func uploadFailed(_ state: String) {
        if notedState == state { notedState = nil }
    }

    /// Re-discovering the session already tracked keeps the log.
    mutating func startSensor(startedAt: Date) {
        guard startedAt != sensorSessionStart else { return }
        sensorSessionStart = startedAt
        notedState = nil
    }
}
