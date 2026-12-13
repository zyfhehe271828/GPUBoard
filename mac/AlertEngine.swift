import Foundation

/// Read only the fields needed for alerting. Unrelated training-job data may change independently.
struct StatusResponse: Decodable {
    struct Sample: Decodable {
        struct GPU: Decodable {
            let index: Int
            let uuid: String?
            let available: Bool
            let util: Double?

            var utilization: Double? {
                guard available, let util, (0...100).contains(util) else { return nil }
                return util
            }
        }
        let hostname: String?
        let sampleTime: Double
        let gpuAvailable: Bool?
        let gpus: [GPU]
    }
    let connected: Bool
    let snapshotAge: Double?
    let data: Sample?

    static func decode(_ data: Data) throws -> StatusResponse {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(Self.self, from: data)
    }

    var live: Sample? {
        guard connected, let age = snapshotAge, (0...GPUIdleMonitor.maxSampleGap).contains(age),
              let data, data.sampleTime.isFinite, data.sampleTime >= 0,
              data.gpuAvailable != false, !data.gpus.isEmpty,
              Set(data.gpus.map(\.index)).count == data.gpus.count else { return nil }
        return data
    }
}

/// Delivery is separate from observation. Only an accepted Bark request disarms a card.
struct AlertEngine {
    struct Device: Hashable, Codable {
        let host: String?
        let hardware: String
        init(_ gpu: StatusResponse.Sample.GPU, host: String?) {
            self.host = host
            hardware = gpu.uuid ?? "slot-\(gpu.index)"
        }
    }
    struct Batch: Equatable {
        let cards: [Int: Device]
        var indices: [Int] { cards.keys.sorted() }
    }

    private(set) var monitor = GPUIdleMonitor()
    private(set) var sent: Set<Device>
    private(set) var sample: StatusResponse.Sample?
    private var lastReceipt: TimeInterval?

    init(sent: Set<Device> = []) {
        self.sent = sent
    }

    mutating func update(_ reply: StatusResponse?, now: TimeInterval) {
        guard let current = reply?.live else {
            sample = nil
            lastReceipt = nil
            monitor.interrupt()
            return
        }
        if let lastReceipt, now < lastReceipt || now - lastReceipt > GPUIdleMonitor.maxSampleGap {
            monitor.interrupt()
        }
        // The Mac polls faster than the collector. Never extend a streak with cached data.
        lastReceipt = now
        guard monitor.update(hostname: current.hostname, time: current.sampleTime, readings: current.gpus.map({
            .init(index: $0.index, uuid: $0.uuid, utilization: $0.utilization)
        })) else { return }
        sample = current
        for gpu in current.gpus where (gpu.utilization ?? 0) > 0 {
            sent.remove(Device(gpu, host: current.hostname))
        }
    }

    var pending: Batch? {
        guard let sample else { return nil }
        var cards: [Int: Device] = [:]
        for gpu in sample.gpus where monitor.intervals[gpu.index]?.reachedThreshold == true {
            let device = Device(gpu, host: sample.hostname)
            if !sent.contains(device) { cards[gpu.index] = device }
        }
        return cards.isEmpty ? nil : Batch(cards: cards)
    }

    mutating func acknowledge(_ batch: Batch) {
        // A card can resume while the HTTPS request is in flight. Do not disarm
        // the next interval when the response arrives after the next sample.
        for device in batch.cards.values {
            let resumed = sample?.gpus.contains {
                Device($0, host: sample?.hostname) == device && ($0.utilization ?? 0) > 0
            } == true
            if !resumed { sent.insert(device) }
        }
    }
}
