import Foundation

protocol SpeedSourceReader: AnyObject {
    var source: SourceMode { get }
    func poll(forceScan: Bool, now: Date)
    func snapshot(now: Date) -> SourceSnapshot
    func onceLines(now: Date) -> [String]
    var hasOnceData: Bool { get }
    /// Completed calls read during the last poll, with stable source-native IDs.
    func completedSpeedSamples(now: Date) -> [SpeedHistorySample]
}

extension SpeedSourceReader {
    func completedSpeedSamples(now: Date) -> [SpeedHistorySample] { [] }
}
