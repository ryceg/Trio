import Foundation
import NocturneSDK

/// Uploads the CGM states without usable glucose, such as a sensor warming up or failing, as
/// Nocturne system events in the CGM category, of the severity the state's kind gives them.
///
/// The CGM reports its state with every reading. A state is recorded once, and again only after
/// usable readings resume or a new sensor session starts, by the same rule as the Nightscout
/// notes (`CGMSensorStateLog`), but with a log of its own, so neither upload affects the other.
/// Recorded states wait in UserDefaults until their upload succeeds, so a state seen while
/// offline still reaches Nocturne, at the time it was seen.
final class NocturneCGMSensorStateUploader: @unchecked Sendable {
    static let logKey = "NocturneCGMSensorStateUploader.log"
    static let pendingKey = "NocturneCGMSensorStateUploader.pending"
    /// The most states kept waiting for an upload. A sensor rarely changes state, so the limit
    /// only matters when uploads fail for a long time; the oldest states are dropped first.
    static let pendingLimit = 100

    /// A state as the CGM named it, its kind, and when it was seen.
    struct Recorded: Codable, Equatable {
        let state: String
        let kind: CGMSensorStateKind
        let date: Date
    }

    private let defaults: UserDefaults
    /// Guards the log and the pending states, which readings and uploads change concurrently.
    private let lock = NSLock()

    init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    /// Records the state `observation` reports if it is one to upload. The log follows every
    /// observation, so with `recording` false, a state is passed over as if uploaded: one seen
    /// while no site is connected is not recorded later because it is still running.
    /// - Returns: Whether a state was recorded.
    func observe(_ observation: CGMSensorObservation, at date: Date, recording: Bool = true) -> Bool {
        lock.perform {
            let before = stored(CGMSensorStateLog.self, forKey: Self.logKey) ?? CGMSensorStateLog()
            var log = before
            let state = log.observe(observation)
            // Most readings change nothing, and a reading can come every minute.
            if log != before { store(log, forKey: Self.logKey) }
            guard recording, let state, case let .unreliable(_, kind) = observation else { return false }
            var pending = stored([Recorded].self, forKey: Self.pendingKey) ?? []
            pending.append(Recorded(state: state, kind: kind, date: date))
            if pending.count > Self.pendingLimit {
                let dropped = pending.count - Self.pendingLimit
                pending.removeFirst(dropped)
                warning(.nocturne, "Dropped the \(dropped) oldest CGM sensor states waiting for Nocturne")
            }
            store(pending, forKey: Self.pendingKey)
            return true
        }
    }

    /// A new sensor session records its first state again, even one the last session ended in.
    func startSensor(startedAt: Date) {
        lock.perform {
            var log = stored(CGMSensorStateLog.self, forKey: Self.logKey) ?? CGMSensorStateLog()
            log.startSensor(startedAt: startedAt)
            store(log, forKey: Self.logKey)
        }
    }

    /// The recorded states not yet uploaded, oldest first.
    func pending() -> [Recorded] {
        lock.perform { stored([Recorded].self, forKey: Self.pendingKey) ?? [] }
    }

    /// Forgets `recorded`, leaving any state recorded since.
    func markUploaded(_ recorded: Recorded) {
        lock.perform {
            let pending = stored([Recorded].self, forKey: Self.pendingKey) ?? []
            store(pending.filter { $0 != recorded }, forKey: Self.pendingKey)
        }
    }

    /// Uploads the pending states one by one, oldest first, and stops at the first failure.
    /// Nocturne keeps one event per `originalId`, so a state uploaded again, after a response
    /// that was lost, replaces the event rather than adding a copy.
    /// - Returns: The number of states uploaded.
    func upload(to site: NocturneSite) async throws -> Int {
        let waiting = pending()
        for recorded in waiting {
            _ = try await SystemEventsAPI.systemEventsCreateSystemEvent(
                createSystemEventRequest: Self.systemEvent(from: recorded),
                apiConfiguration: site.apiConfiguration
            )
            markUploaded(recorded)
        }
        return waiting.count
    }

    static func systemEvent(from recorded: Recorded) -> CreateSystemEventRequest {
        let mills = Int64((recorded.date.timeIntervalSince1970 * 1000).rounded())
        return CreateSystemEventRequest(
            eventType: eventType(of: recorded.kind),
            category: .cgm,
            code: recorded.state,
            description: "No usable CGM reading: \(recorded.state)",
            mills: mills,
            source: NocturneRecord.dataSource,
            // System events have no syncIdentifier. Nocturne keys them on this alone, across
            // every writer, hence the prefix. A state and its time identify it.
            originalId: "trio-cgm-sensor-state:\(mills):\(recorded.state)"
        )
    }

    /// Nocturne's severities: a failed sensor needs replacing, a problem may need the user, and
    /// a routine state is part of every sensor's life.
    static func eventType(of kind: CGMSensorStateKind) -> SystemEventType {
        switch kind {
        case .failure: .hazard
        case .problem: .warning
        case .routine: .info
        }
    }

    private func stored<Value: Decodable>(_: Value.Type, forKey key: String) -> Value? {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(Value.self, from: $0) }
    }

    /// Keeps what is stored if `value` cannot be encoded, rather than clearing it.
    private func store(_ value: some Encodable, forKey key: String) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        defaults.set(data, forKey: key)
    }
}
