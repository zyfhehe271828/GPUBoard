import Foundation

/// An interval is measured on the GPU server's clock, never by counting HTTP polls.
struct GPUIdleMonitor {
    static let threshold: TimeInterval = 180
    // This collector samples every 5 s. Do not bridge a missing sample.
    static let maxSampleGap: TimeInterval = 8

    struct Reading {
        let index: Int
        let uuid: String?
        let utilization: Double?
    }

    struct Interval: Equatable {
        let index: Int
        let uuid: String?
        let start: TimeInterval
        var duration: TimeInterval = 0
        var reachedThreshold: Bool { duration > GPUIdleMonitor.threshold }
    }

    private var host: String?
    private var lastTime: TimeInterval?
    private(set) var intervals: [Int: Interval] = [:]

    var idleIndices: [Int] {
        intervals.values.filter(\.reachedThreshold).map(\.index).sorted()
    }

    mutating func interrupt() {
        intervals.removeAll()
        lastTime = nil
    }

    /// Returns false for a repeated snapshot. A null or unavailable reading only
    /// interrupts that device, even if other devices remain at 0%.
    @discardableResult
    mutating func update(hostname: String?, time: TimeInterval, readings: [Reading]) -> Bool {
        guard time.isFinite, time >= 0 else {
            interrupt()
            return false
        }
        if hostname != host {
            interrupt()
            host = hostname
        }
        if let previous = lastTime {
            if previous == time { return false }
            if time < previous || time - previous > Self.maxSampleGap { interrupt() }
        }
        lastTime = time
        var next: [Int: Interval] = [:]
        for (index, cards) in Dictionary(grouping: readings, by: \.index) {
            guard index >= 0, cards.count == 1, let card = cards.first,
                  card.utilization == 0 else { continue }
            if var interval = intervals[index], interval.uuid == card.uuid {
                interval.duration = time - interval.start
                next[index] = interval
            } else {
                next[index] = Interval(index: index, uuid: card.uuid, start: time)
            }
        }
        intervals = next
        return true
    }
}
