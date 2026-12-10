import Foundation
import HealthKit
import LoopKit
import NocturneSDK
import Testing

@testable import Trio

@Suite("Nocturne Device Snapshots Tests") struct NocturneDeviceSnapshotsTests {
    private func status(
        battery: Double? = 0.42,
        basalDeliveryState: PumpManagerStatus.BasalDeliveryState? = .active(Date()),
        bolusState: PumpManagerStatus.BolusState = .noBolus
    ) -> PumpManagerStatus {
        PumpManagerStatus(
            timeZone: .current,
            device: HKDevice(
                name: "Pump",
                manufacturer: "Insulet",
                model: "Dash",
                hardwareVersion: nil,
                firmwareVersion: nil,
                softwareVersion: nil,
                localIdentifier: nil,
                udiDeviceIdentifier: nil
            ),
            pumpBatteryChargeRemaining: battery,
            basalDeliveryState: basalDeliveryState,
            bolusState: bolusState,
            insulinType: nil
        )
    }

    private static let delivering = PumpStatus(deliveryState: .active, bolusing: false, timestamp: nil)

    @Test("The pump is read from its status and reservoir") func readsPump() {
        let pump = NocturneDeviceState.Pump(status: status(), reservoir: 87.5, delivery: Self.delivering)

        #expect(pump.manufacturer == "Insulet")
        #expect(pump.model == "Dash")
        #expect(pump.reservoir == 87.5)
        #expect(pump.reservoirDisplay == nil)
        #expect(pump.batteryPercent == 42)
        #expect(pump.delivery == Self.delivering)
    }

    @Test("An Omnipod reservoir above 50 U is shown, not given as units") func readsReservoirAbove50Units() {
        let pump = NocturneDeviceState.Pump(status: status(), reservoir: 0xDEAD_BEEF, delivery: Self.delivering)

        #expect(pump.reservoir == nil)
        #expect(pump.reservoirDisplay == "50+ U")
    }

    @Test("Whether the pump is suspended comes from the delivery reading, not the pump manager's basal state")
    func suspendedFromDeliveryReading() throws {
        let delivery = PumpStatus(deliveryState: .inactive, bolusing: false, timestamp: nil)
        let state = NocturneDeviceState(
            pump: NocturneDeviceState.Pump(status: status(basalDeliveryState: .active(.distantPast)), reservoir: nil, delivery: delivery),
            phoneModel: nil,
            phoneBatteryPercent: nil,
            phoneIsCharging: nil
        )

        let pump = try #require(state.snapshots(ofCycle: "cycle", at: Date()).pump)

        #expect(pump.suspended == true)
        #expect(pump.bolusing == false)
        #expect(pump.pumpStatus == StatusType.suspended.rawValue)
    }

    @Test("A bolus in progress is bolusing") func reportsBolusing() throws {
        let delivery = PumpStatus(deliveryState: .active, bolusing: true, timestamp: nil)
        let state = NocturneDeviceState(
            pump: NocturneDeviceState.Pump(status: status(bolusState: .initiating), reservoir: nil, delivery: delivery),
            phoneModel: nil,
            phoneBatteryPercent: nil,
            phoneIsCharging: nil
        )

        let pump = try #require(state.snapshots(ofCycle: "cycle", at: Date()).pump)

        #expect(pump.bolusing == true)
        #expect(pump.pumpStatus == StatusType.bolusing.rawValue)
    }

    @Test("Both snapshots belong to the loop cycle") func snapshotsShareTheCycle() throws {
        let date = Date()
        let state = NocturneDeviceState(
            pump: NocturneDeviceState.Pump(status: status(), reservoir: 120, delivery: Self.delivering),
            phoneModel: "iPhone",
            phoneBatteryPercent: 80,
            phoneIsCharging: true
        )

        let (pump, uploader) = state.snapshots(ofCycle: "cycle", at: date)

        let pumpSnapshot = try #require(pump)
        #expect(pumpSnapshot.syncIdentifier == "cycle")
        #expect(pumpSnapshot.correlationId == "cycle")
        #expect(pumpSnapshot.dataSource == NocturneRecord.dataSource)
        #expect(pumpSnapshot.timestamp == date)
        #expect(pumpSnapshot.reservoir == 120)
        #expect(pumpSnapshot.batteryPercent == 42)
        #expect(pumpSnapshot.pumpStatus == StatusType.normal.rawValue)
        #expect(uploader.syncIdentifier == "cycle")
        #expect(uploader.correlationId == "cycle")
        #expect(uploader.name == "iPhone")
        #expect(uploader.battery == 80)
        #expect(uploader.isCharging == true)
        #expect(uploader.type == "phone")
    }

    @Test("Without a pump there is only the uploader snapshot") func noPump() {
        let state = NocturneDeviceState(pump: nil, phoneModel: "iPhone", phoneBatteryPercent: nil, phoneIsCharging: nil)

        let (pump, uploader) = state.snapshots(ofCycle: "cycle", at: Date())

        #expect(pump == nil)
        #expect(uploader.battery == nil)
    }
}
