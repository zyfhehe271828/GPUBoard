import Foundation

struct DashboardReply: Decodable {
    let connected: Bool
    let snapshotAge: Double?
    let data: DashboardSnapshot?

    enum CodingKeys: String, CodingKey {
        case connected, data
        case snapshotAge = "snapshot_age"
    }

    var liveSnapshot: DashboardSnapshot? {
        guard connected, let snapshotAge, (0...30).contains(snapshotAge) else { return nil }
        return data
    }
}

struct DashboardSnapshot: Decodable {
    let hostname: String?
    let detailUser: String?
    let sampleTime: Double
    let gpus: [GPUDevice]
    let ownComputeProcesses: Int?
    let gpuAvailable: Bool?
    let load1m: Double?
    let diskGib: Double?
    let memory: [String: Double]?
    private let reportedJobs: [TrainingJob]

    var jobs: [TrainingJob] {
        guard let detailUser, !detailUser.isEmpty else { return [] }
        return reportedJobs.filter { $0.owner == detailUser && $0.status == "running" }
            .sorted { ($0.firstGPU, $0.scene, $0.method) < ($1.firstGPU, $1.scene, $1.method) }
    }

    enum CodingKeys: String, CodingKey {
        case hostname, gpus, memory
        case detailUser = "detail_user"
        case sampleTime = "sample_time"
        case reportedJobs = "jobs"
        case ownComputeProcesses = "own_compute_processes"
        case gpuAvailable = "gpu_available"
        case load1m = "load_1m"
        case diskGib = "disk_gib"
    }
}

struct GPUDevice: Decodable, Identifiable {
    let index: Int
    let uuid: String?
    let name: String?
    let util: Double?
    let used: Double?
    let total: Double?
    let temp: Double?
    let power: Double?
    let powerLimit: Double?
    let available: Bool
    let busy: Bool
    let processes: [GPUProcess]
    let computeUsers: [String]
    var id: Int { index }

    enum CodingKeys: String, CodingKey {
        case index, uuid, name, util, used, total, temp, power, available, busy, processes
        case powerLimit = "power_limit"
        case computeUsers = "compute_users"
    }
}

struct GPUProcess: Decodable, Identifiable {
    let pid: Int
    let user: String?
    let name: String?
    let type: String?
    let used: Double?
    var id: Int { pid }
    var isCompute: Bool { type?.contains("C") == true }
}

struct TrainingStage: Decodable {
    let name: String
    let status: String
    let goal: Int?

    var displayName: String {
        ["check_inputs": "输入检查", "render": "渲染", "evaluate": "评估",
         "validation": "验证", "metrics": "计算指标"][name] ?? name
    }
}

struct TrainingJob: Decodable, Identifiable {
    let taskID: String?
    let pid: Int?
    let trainerPID: Int?
    let gpuIndices: [Int]?
    let unit: String?
    let stages: [TrainingStage]?
    let owner: String
    let status: String
    let method: String
    let scene: String
    let stage: String
    let phase: String?
    let gpu: String?
    let lastLine: String?
    let iteration: Int?
    let iterations: Int?
    let step: Int?
    let totalSteps: Int?
    let lastSaved: Int?
    let percent: Double?
    let loss: Double?
    let speed: Double?
    let etaS: Double?
    let elapsedS: Double?
    let age: Double?
    let validation: [String: [String: Double?]]?
    var id: [String] {
        if let taskID, !taskID.isEmpty { return [owner, taskID] }
        return [owner, method, scene, gpu ?? "", (trainerPID ?? pid).map(String.init) ?? ""]
    }
    var firstGPU: Int { gpuIndices?.min() ?? gpu.flatMap(Int.init) ?? Int.max }
    var gpuText: String {
        if let gpuIndices, !gpuIndices.isEmpty {
            return gpuIndices.sorted().map(String.init).joined(separator: "、")
        }
        return gpu ?? "—"
    }
    var unitLabel: String { unit == "epoch" ? "轮" : "步" }
    var hasOverallCounter: Bool { step != nil || totalSteps != nil }
    var current: Int? { hasOverallCounter ? step : iteration }
    var goal: Int? { hasOverallCounter ? totalSteps : iterations }
    var fraction: Double? {
        if let current, let goal, current >= 0, goal > 0, current <= goal {
            return Double(current) / Double(goal)
        }
        if !hasOverallCounter, let percent, (0...100).contains(percent) { return percent / 100 }
        return nil
    }

    static func overallFraction(_ jobs: [Self]) -> Double? {
        guard let first = jobs.first, jobs.allSatisfy({ ($0.unit ?? "iteration") == (first.unit ?? "iteration") })
        else { return nil }
        var done = 0.0, total = 0.0
        for job in jobs {
            guard let value = job.current, let goal = job.goal, goal > 0, (0...goal).contains(value) else { return nil }
            done += Double(value)
            total += Double(goal)
        }
        return done / total
    }

    enum CodingKeys: String, CodingKey {
        case taskID = "task_id"
        case trainerPID = "trainer_pid"
        case gpuIndices = "gpu_indices"
        case pid, stages, unit
        case owner, status, method, scene, stage, phase, gpu, iteration, iterations, step
        case percent, loss, speed, age, validation
        case lastLine = "last_line"
        case totalSteps = "total_steps"
        case lastSaved = "last_saved"
        case etaS = "eta_s"
        case elapsedS = "elapsed_s"
    }
}

enum DashboardEndpoint {
    static func statusURL(for value: String) throws -> URL {
        let address = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasScheme = address.contains("://")
        guard !address.isEmpty,
              var parts = URLComponents(string: hasScheme ? address : "http://\(address)"),
              let scheme = parts.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = parts.host?.lowercased(), !host.isEmpty,
              parts.user == nil, parts.password == nil,
              parts.query == nil, parts.fragment == nil,
              ["", "/", "/api/status", "/api/status/"].contains(parts.path),
              parts.port.map({ (1...65535).contains($0) }) ?? true else {
            throw DashboardError.invalidAddress
        }
        if scheme == "http" && !allowsHTTP(host: host) {
            throw DashboardError.unsupportedHTTPHost
        }
        parts.scheme = scheme
        parts.host = host
        if !hasScheme && parts.port == nil { parts.port = 8765 }
        parts.path = "/api/status"
        guard let url = parts.url else { throw DashboardError.invalidAddress }
        return url
    }

    private static func allowsHTTP(host: String) -> Bool {
        if host == "localhost" || host.hasSuffix(".ts.net") { return true }
        let octets = host.split(separator: ".", omittingEmptySubsequences: false)
        guard octets.count == 4 else { return false }
        let values = octets.compactMap { UInt8($0) }
        guard values.count == 4,
              zip(octets, values).allSatisfy({ String($0.1) == String($0.0) }) else { return false }
        return values[0] == 10 || values[0] == 127 ||
            (values[0] == 100 && (64...127).contains(values[1])) ||
            (values[0] == 172 && (16...31).contains(values[1])) ||
            (values[0] == 192 && values[1] == 168)
    }
}

enum DashboardError: LocalizedError {
    case invalidAddress, unsupportedHTTPHost, invalidResponse, httpStatus(Int)

    var errorDescription: String? {
        switch self {
        case .invalidAddress: return "请输入看板地址，例如 http://100.64.0.10:8765。"
        case .unsupportedHTTPHost: return "HTTP 地址须使用 Tailscale 或局域网地址。其他地址请使用 HTTPS。"
        case .invalidResponse: return "地址返回的内容与看板接口不匹配。请检查 Mac 上运行的看板版本。"
        case .httpStatus(let status): return "看板返回 HTTP \(status)。请检查地址和端口。"
        }
    }
}
