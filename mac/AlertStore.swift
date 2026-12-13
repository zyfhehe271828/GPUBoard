import Foundation
import Combine

@MainActor
final class AlertStore: ObservableObject {
    @Published private(set) var engine: AlertEngine
    @Published private(set) var connection = "正在读取看板…"
    @Published private(set) var isBound = false
    @Published private(set) var isPaused: Bool
    @Published private(set) var isTesting = false
    @Published private(set) var feedback: String?
    @Published private(set) var problem: String?
    @Published private(set) var deliveryProblem: String?
    @Published private(set) var lastSent: Date?
    @Published private(set) var lastIconTransfer: Date?

    private let service: PushService
    private let notificationIcon = NotificationIcon()
    private let defaults: UserDefaults
    private var key: BarkKey?
    private var delivery: Task<Void, Never>?
    private var retryAfter = Date.distantPast
    private var retrySeconds: Double = 15
    private var bindingVersion = 0
    private var monitoringActivity: NSObjectProtocol?

    init(service: PushService = PushService(), defaults: UserDefaults = .standard) {
        self.service = service
        self.defaults = defaults
        isPaused = defaults.bool(forKey: "paused")
        lastSent = defaults.object(forKey: "lastSent") as? Date
        let stored = defaults.data(forKey: "notified").flatMap {
            try? JSONDecoder().decode(Set<AlertEngine.Device>.self, from: $0)
        }
        engine = AlertEngine(sent: stored ?? [])
    }

    var status: String {
        if !isBound { return "等待绑定 Bark" }
        if isPaused { return "已暂停推送" }
        if engine.sample?.gpus.contains(where: { $0.utilization != nil }) != true { return "等待有效采样" }
        if deliveryProblem != nil { return "推送待重试" }
        return "正在监测"
    }

    // Owned by the app, not the settings window. Closing the window keeps alerts active.
    func start() {
        notificationIcon.onTransfer = { [weak self] in self?.lastIconTransfer = Date() }
        do {
            key = try BarkKeychain.load()
            isBound = key != nil
        } catch {
            problem = error.localizedDescription
        }
        updateActivity()
        Task {
            while !Task.isCancelled {
                let reply = try? await service.read()
                consume(reply)
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
            }
        }
    }

    private func updateActivity() {
        // Keep the 2 s sampling loop responsive when the window is closed, without
        // keeping the machine awake when macOS would normally put it to sleep.
        if isBound && !isPaused {
            if monitoringActivity == nil {
                monitoringActivity = ProcessInfo.processInfo.beginActivity(
                    options: .userInitiatedAllowingIdleSystemSleep, reason: "监测显卡利用率并发送 Bark 提醒")
            }
        } else if let activity = monitoringActivity {
            ProcessInfo.processInfo.endActivity(activity)
            monitoringActivity = nil
        }
    }

    private func consume(_ reply: StatusResponse?) {
        let previous = engine.sent
        engine.update(reply, now: Date().timeIntervalSinceReferenceDate)
        if previous != engine.sent { persistSent() }
        if let sample = engine.sample {
            let count = sample.gpus.filter { $0.utilization != nil }.count
            connection = "\(count) / \(max(4, sample.gpus.count)) 张显卡可用"
        } else {
            connection = reply == nil ? "未连接本机看板（端口 8765）" : "服务器采样中断或过期，已停止计时"
        }
        guard let batch = engine.pending else {
            if deliveryProblem != nil { clearRetry() }
            return
        }
        guard let key, !isPaused, !isTesting, delivery == nil, Date() >= retryAfter else { return }
        let version = bindingVersion
        delivery = Task {
            defer { delivery = nil }
            do {
                let icon = await notificationIcon.prepare()
                try Task.checkCancellation()
                guard bindingVersion == version, !isPaused, engine.pending == batch else { return }
                try await service.send(.idle(batch.indices), to: key, icon: icon)
                guard bindingVersion == version else { return }
                engine.acknowledge(batch)
                persistSent()
                lastSent = Date()
                defaults.set(lastSent, forKey: "lastSent")
                clearRetry()
            } catch {
                guard !Task.isCancelled, bindingVersion == version, engine.pending != nil else { return }
                retryAfter = Date().addingTimeInterval(retrySeconds)
                deliveryProblem = "推送未确认。若仍为 0%，将在 \(Int(retrySeconds)) 秒后重试。"
                retrySeconds = min(300, retrySeconds * 2)
            }
        }
    }

    private func persistSent() {
        defaults.set(try? JSONEncoder().encode(engine.sent), forKey: "notified")
    }

    private func clearRetry() {
        retryAfter = .distantPast
        retrySeconds = 15
        deliveryProblem = nil
    }

    func testAndBind(_ input: String?) async {
        guard !isTesting else { return }
        isTesting = true
        defer { isTesting = false }
        feedback = nil
        problem = nil
        do {
            guard let candidate = try input.map(BarkKey.init) ?? key else { throw AlertError.invalidKey }
            let icon = await notificationIcon.prepare()
            try await service.send(.test, to: candidate, icon: icon)
            if input != nil {
                try BarkKeychain.save(candidate)
                bindingVersion += 1
                key = candidate
                isBound = true
                setPaused(false)
            }
            feedback = icon != nil ? "Bark 已接收带风扇图标的测试通知，请在 iPhone 上确认。"
                                   : "Bark 已接收测试通知。图标暂不可用，请检查 Tailscale。"
        } catch {
            problem = (error as? AlertError)?.errorDescription ?? "无法连接 Bark，请检查 Mac 的网络后重试。"
        }
    }

    func setPaused(_ value: Bool) {
        isPaused = value
        defaults.set(value, forKey: "paused")
        if value {
            delivery?.cancel()
            notificationIcon.stop()
        }
        updateActivity()
        clearRetry()
        feedback = nil
    }

    func unbind() {
        do {
            try BarkKeychain.remove()
            bindingVersion += 1
            delivery?.cancel()
            key = nil
            isBound = false
            notificationIcon.stop()
            lastSent = nil
            lastIconTransfer = nil
            defaults.removeObject(forKey: "lastSent")
            engine = AlertEngine()
            persistSent()
            setPaused(false)
            problem = nil
        } catch {
            problem = error.localizedDescription
        }
    }
}
