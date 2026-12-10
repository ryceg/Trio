import CoreData
import Foundation

extension NSPredicate {
    static var lastActiveAdjustmentNotYetUploadedToNightscout: NSPredicate {
        let date = Date.oneDayAgo
        return NSPredicate(
            format: "date >= %@ AND enabled == %@ AND isUploadedToNS == %@",
            date as NSDate,
            true as NSNumber,
            false as NSNumber
        )
    }

    static var activeAdjustmentNotYetUploadedToNocturne: NSPredicate {
        NSPredicate(
            format: "date >= %@ AND enabled == %@ AND isUploadedToNocturne == %@",
            Date.oneDayAgo as NSDate,
            true as NSNumber,
            false as NSNumber
        )
    }

    static var adjustmentRunsNotYetUploadedToNocturne: NSPredicate {
        NSPredicate(
            format: "endDate >= %@ AND isUploadedToNocturne == %@",
            Date.oneDayAgo as NSDate,
            false as NSNumber
        )
    }
}
