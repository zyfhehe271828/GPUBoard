import Combine
import Foundation

@MainActor
final class DashboardStore: ObservableObject {
    @Published private(set) var address: String
    @Published private(set) var snapshot: DashboardSnapshot?
    @Published private(set) var receivedAt: Date?
    @Published private(set) var isRefreshing = false
    @Published private(set) var message = ""
    @Published private(set) var idleMonitor = GPUIdleMonitor()

    private static let addressKey = "dashboardAddress"
    private let defaults: UserDefaults
    private let client = DashboardClient()
    private var requestID = UUID()
    private var nextPoll: TimeInterval = 5

    var isLive: Bool { snapshot != nil }

    init(defaults: UserDefaults = .standard,
         initialAddress: String? = ProcessInfo.processInfo.environment["GPUBOARD_INITIAL_ADDRESS"]) {
        self.defaults = defaults
        address = defaults.string(forKey: Self.addressKey) ?? ""
        message = address.isEmpty ? "请填写 Mac 上的看板地址。" : "等待连接看板…"
        #if DEBUG
        // A local Xcode deployment may seed a fresh install. Keep later user edits.
        if address.isEmpty, let initialAddress {
            try? saveAddress(initialAddress)
        }
        #endif
    }

    func saveAddress(_ text: String) throws {
        let statusURL = try DashboardEndpoint.statusURL(for: text)
        var base = URLComponents(url: statusURL, resolvingAgainstBaseURL: false)
        base?.path = ""
        guard let normalized = base?.url?.absoluteString else { throw DashboardError.invalidAddress }
        guard normalized != address else { return }
        suspend()
        address = normalized
        defaults.set(normalized, forKey: Self.addressKey)
        message = "正在连接看板…"
    }

    func refresh() async {
        guard !address.isEmpty, !isRefreshing else { return }
        let id = UUID()
        requestID = id
        nextPoll = 5
        isRefreshing = true
        defer { if id == requestID { isRefreshing = false } }
        if snapshot == nil { message = "正在连接看板…" }
        do {
            let endpoint = try DashboardEndpoint.statusURL(for: address)
            let reply = try await client.fetch(endpoint)
            guard !Task.isCancelled, id == requestID else { return }
            snapshot = reply.liveSnapshot
            // The GPU server's clock can differ from the phone's. Use the Mac's
            // sample age for display and retain the server time for idle detection.
            receivedAt = reply.snapshotAge.map { Date(timeIntervalSinceNow: -$0) }
            if let snapshot, snapshot.gpuAvailable != false,
               let age = reply.snapshotAge, age <= GPUIdleMonitor.maxSampleGap {
                idleMonitor.update(hostname: snapshot.hostname, time: snapshot.sampleTime,
                                   readings: snapshot.gpus.map { gpu in
                    .init(index: gpu.index, uuid: gpu.uuid, utilization: gpu.available ? gpu.util : nil)
                })
                // Align to the next 5-second server sample. A fixed sleep after
                // each request drifts by the network latency and can skip a sample.
                if !idleMonitor.intervals.isEmpty {
                    nextPoll = min(5, max(1, 5.3 - age))
                }
            } else {
                idleMonitor.interrupt()
            }
            message = snapshot != nil ? "服务器在线" : "Mac 看板在线，正在等待服务器的实时采样。"
        } catch {
            guard !Task.isCancelled, id == requestID else { return }
            snapshot = nil
            idleMonitor.interrupt()
            if let urlError = error as? URLError {
                switch urlError.code {
                case .appTransportSecurityRequiresSecureConnection:
                    message = "系统限制了此 HTTP 地址。请使用 Mac 的 Tailscale IP 或完整的 .ts.net 域名。"
                case .notConnectedToInternet, .cannotConnectToHost, .cannotFindHost, .timedOut, .networkConnectionLost:
                    message = "无法连接看板。请确认 Tailscale 已连接，Mac 上的看板正在运行。"
                default:
                    message = urlError.localizedDescription
                }
            } else {
                message = error.localizedDescription
            }
        }
    }

    func poll() async {
        guard !address.isEmpty else { return }
        while !Task.isCancelled {
            await refresh()
            do {
                try await Task.sleep(for: .seconds(nextPoll))
            } catch {
                return
            }
        }
    }

    func suspend() {
        requestID = UUID()
        isRefreshing = false
        snapshot = nil
        idleMonitor.interrupt()
    }
}

private struct DashboardClient {
    private let session: URLSession

    init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 7
        configuration.timeoutIntervalForResource = 9
        session = URLSession(configuration: configuration, delegate: RejectRedirects(), delegateQueue: nil)
    }

    func fetch(_ url: URL) async throws -> DashboardReply {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw DashboardError.invalidResponse }
        guard http.statusCode == 200 else { throw DashboardError.httpStatus(http.statusCode) }
        do {
            return try JSONDecoder().decode(DashboardReply.self, from: data)
        } catch {
            throw DashboardError.invalidResponse
        }
    }
}

private final class RejectRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
