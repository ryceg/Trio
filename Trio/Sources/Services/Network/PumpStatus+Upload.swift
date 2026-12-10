import CoreData
import Foundation
import LoopKit

extension PumpStatus {
    /// The pump status the Nightscout and Nocturne uploads report: read from the pump manager,
    /// or the last stored status without one.
    static func forUpload(pumpManager: PumpManager?, storage: PumpStatusStorage) async -> PumpStatus? {
        guard let liveStatus = pumpManager?.status else {
            return await storage.lastPumpStatus()
        }
        let deliveryState = PumpStatusStored.DeliveryState(liveStatus.basalDeliveryState)
        let pumpStatus = PumpStatus(deliveryState: deliveryState, bolusing: liveStatus.bolusState != .noBolus, timestamp: Date())
        // The suspend lookback applies to delivery active since a real date.
        guard deliveryState == .active, case let .active(deliveryActiveSince) = liveStatus.basalDeliveryState else {
            return pumpStatus
        }

        let context = CoreDataStack.shared.newTaskContext()
        context.name = "pumpStatusForUpload"
        let eventTypes: [PumpEventStored.EventType] = [.pumpSuspend, .pumpResume, .tempBasal, .bolus]
        let predicate = NSPredicate(
            format: "timestamp >= %@ AND type IN %@ AND \(NSPredicate.notScheduledBasal) AND (bolus == nil OR bolus.isExternal == NO)",
            Date.oneDayAgo as NSDate,
            eventTypes.map(\.rawValue)
        )
        let lastEvent: (type: String, date: Date)? = await context.perform {
            do {
                let request = PumpEventStored.fetch(predicate, ascending: false, fetchLimit: 1)
                guard let event = try context.fetch(request).first, let type = event.type, let date = event.timestamp
                else { return nil }
                return (type, date)
            } catch {
                warning(.storage, "Pump event fetch for the upload status failed", error: error)
                return nil
            }
        }

        return pumpStatus.includingSuspend(deliveryActiveSince: deliveryActiveSince, lastPumpEvent: lastEvent)
    }
}
