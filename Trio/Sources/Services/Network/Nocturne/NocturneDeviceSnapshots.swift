import Foundation
import HealthKit
import LoopKit
import NocturneSDK

/// The pump and the phone as they are when a loop cycle is uploaded.
struct NocturneDeviceState: Equatable {
    struct Pump: Equatable {
        var manufacturer: String?
        var model: String?
        /// Units left; nil when unknown, or when the pump only reports `reservoirDisplay`.
        var reservoir: Double?
        var reservoirDisplay: String?
        var batteryPercent: Int?
        /// Whether the pump is delivering, as the Nightscout upload reports it.
        var delivery: PumpStatus
    }

    var pump: Pump?
    var phoneModel: String?
    var phoneBatteryPercent: Int?
    var phoneIsCharging: Bool?

    /// The pump and uploader snapshots of the loop cycle `id`, read at `date`. They share the
    /// cycle's APS snapshot syncIdentifier and correlationId, so a later read for the same
    /// cycle replaces them.
    func snapshots(
        ofCycle id: String,
        at date: Date
    ) -> (pump: UpsertPumpSnapshotRequest?, uploader: UpsertUploaderSnapshotRequest) {
        let utcOffset = NocturneRecord.utcOffset(at: date)
        let pumpSnapshot = pump.map { pump in
            UpsertPumpSnapshotRequest(
                timestamp: date,
                utcOffset: utcOffset,
                app: NocturneRecord.app,
                dataSource: NocturneRecord.dataSource,
                syncIdentifier: id,
                correlationId: id,
                manufacturer: pump.manufacturer,
                model: pump.model,
                reservoir: pump.reservoir,
                reservoirDisplay: pump.reservoirDisplay,
                batteryPercent: pump.batteryPercent,
                bolusing: pump.delivery.bolusing,
                suspended: pump.delivery.suspended,
                pumpStatus: pump.delivery.status.rawValue
            )
        }
        let uploaderSnapshot = UpsertUploaderSnapshotRequest(
            timestamp: date,
            utcOffset: utcOffset,
            app: NocturneRecord.app,
            dataSource: NocturneRecord.dataSource,
            syncIdentifier: id,
            correlationId: id,
            name: phoneModel,
            battery: phoneBatteryPercent,
            isCharging: phoneIsCharging,
            type: "phone"
        )
        return (pumpSnapshot, uploaderSnapshot)
    }

    /// Uploads the pump and uploader snapshots of the loop cycle `id`.
    func upload(ofCycle id: String, at date: Date = Date(), to site: NocturneSite) async throws {
        let (pump, uploader) = snapshots(ofCycle: id, at: date)
        let configuration = site.apiConfiguration
        if let pump {
            _ = try await PumpSnapshotAPI.pumpSnapshotCreatePumpSnapshots(
                upsertPumpSnapshotRequest: [pump],
                apiConfiguration: configuration
            )
        }
        _ = try await UploaderSnapshotAPI.uploaderSnapshotCreateUploaderSnapshots(
            upsertUploaderSnapshotRequest: [uploader],
            apiConfiguration: configuration
        )
    }
}

extension NocturneDeviceState.Pump {
    /// The marker `PumpManager.currentReservoir` returns for an Omnipod reading above 50 U.
    private static let above50Units: Decimal = 0xDEAD_BEEF

    init(status: PumpManagerStatus, reservoir: Decimal?, delivery: PumpStatus) {
        manufacturer = status.device.manufacturer
        model = status.device.model
        if reservoir == Self.above50Units {
            self.reservoir = nil
            reservoirDisplay = "50+ U"
        } else {
            self.reservoir = reservoir.map { NSDecimalNumber(decimal: $0).doubleValue }
            reservoirDisplay = nil
        }
        batteryPercent = status.pumpBatteryChargeRemaining.map { Int(($0 * 100).rounded()) }
        self.delivery = delivery
    }
}
