/// The kinds of records Trio uploads to Nocturne. Runs are coalesced and serialized per
/// pipeline, so a burst of triggers never uploads the same pending rows twice at once.
enum NocturneUploadPipeline: CaseIterable, Sendable {
    case glucose
    case carbs
    case pumpHistory
    case deviceStatus
    case adjustments
    case sensorStarts
    case cgmSensorStates
    case profiles
    case profileSwitches
    case remoteControl
}
