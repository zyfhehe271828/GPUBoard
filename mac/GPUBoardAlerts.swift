import SwiftUI

private final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

@main
@MainActor
struct GPUBoardAlerts: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var store: AlertStore

    init() {
        let model = AlertStore()
        _store = StateObject(wrappedValue: model)
        model.start()
    }

    var body: some Scene {
        Window("显卡提醒", id: "alerts") {
            Panel(store: store)
        }
        .windowResizability(.contentSize)

        MenuBarExtra("显卡提醒", systemImage: "fanblades") {
            AlertMenu(store: store)
        }
    }
}

private struct AlertMenu: View {
    @ObservedObject var store: AlertStore
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Text(store.status)
        Text(store.connection)
        Divider()
        Button("打开显卡提醒") {
            openWindow(id: "alerts")
            NSApp.activate(ignoringOtherApps: true)
        }
        if store.isBound {
            Button(store.isPaused ? "恢复推送" : "暂停推送") { store.setPaused(!store.isPaused) }
                .disabled(store.isTesting)
        }
        Button("退出显卡提醒") { NSApp.terminate(nil) }
    }
}

private struct Panel: View {
    @ObservedObject var store: AlertStore
    @State private var draft = ""
    @State private var confirmRemoval = false

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 12) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 56, height: 56)
                VStack(alignment: .leading, spacing: 4) {
                    Text("显卡提醒").font(.title.bold())
                    Text("任意一张显卡的利用率连续超过 3 分钟为 0% 时，推送一次。")
                        .foregroundStyle(.secondary)
                }
            }
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label(store.status, systemImage: store.isBound && !store.isPaused ? "bell.fill" : "bell.slash")
                        .font(.headline)
                    Spacer()
                    Text(store.connection).font(.callout).foregroundStyle(.secondary)
                }
                if let sample = store.engine.sample {
                    LazyVGrid(columns: Array(repeating: .init(.flexible()), count: 4), spacing: 10) {
                        ForEach(sample.gpus.sorted { $0.index < $1.index }, id: \.index) { card in
                            GPUReading(gpu: card, interval: store.engine.monitor.intervals[card.index])
                        }
                    }
                    let missing = (0..<4).filter { index in !sample.gpus.contains { $0.index == index } }
                    if !missing.isEmpty {
                        let numbers = missing.map(String.init).joined(separator: "、")
                        Text("GPU \(numbers) 未返回数据，已暂停这几张卡的计时。")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }
                if let sent = store.lastSent {
                    Text("上次推送  " + sent.formatted(date: .abbreviated, time: .standard))
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let problem = store.deliveryProblem {
                    Text(problem).foregroundStyle(.orange)
                }
            }
            Divider()
            if store.isBound {
                HStack {
                    Label("已绑定 Bark", systemImage: "checkmark.circle.fill").font(.headline)
                    Spacer()
                    Button("发送测试") { Task { await store.testAndBind(nil) } }
                    Button(store.isPaused ? "恢复推送" : "暂停推送") { store.setPaused(!store.isPaused) }
                    Button("解绑") { confirmRemoval = true }
                }
                .disabled(store.isTesting)
                .confirmationDialog("停止推送并从 Mac 钥匙串删除 Bark 密钥？", isPresented: $confirmRemoval) {
                    Button("解绑", role: .destructive) { store.unbind() }
                    Button("取消", role: .cancel) {}
                }
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("绑定 iPhone").font(.headline)
                        Spacer()
                        Link("获取 Bark ↗", destination: URL(string: "https://apps.apple.com/cn/app/id1403753865")!)
                    }
                    Text("在 Bark 首页点「复制」右侧的下箭头，选「复制Key」，粘贴到下方。")
                    HStack(spacing: 10) {
                        SecureField("Bark 密钥、推送链接或使用示例", text: $draft)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit(bind)
                        Button("绑定并测试", action: bind)
                            .buttonStyle(.borderedProminent)
                            .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    .controlSize(.large)
                    .disabled(store.isTesting)
                    Text("密钥保存在 Mac 钥匙串。Bark 首次加载图标时，请连接 Tailscale。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if store.isTesting {
                HStack { ProgressView().controlSize(.small); Text("正在发送测试通知…") }
            } else if let problem = store.problem {
                Text(problem).foregroundStyle(.red).textSelection(.enabled)
            } else if let feedback = store.feedback {
                Label(feedback, systemImage: "checkmark.circle.fill").foregroundStyle(.teal)
            }
            if store.isBound, let date = store.lastIconTransfer {
                Label("风扇图标已传输  " + date.formatted(date: .omitted, time: .standard), systemImage: "fanblades")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Text("关闭窗口后仍在菜单栏运行。请保持 Mac 唤醒并运行看板，iPhone 锁屏后也能接收提醒。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding(24)
        .frame(width: 530, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func bind() {
        guard !draft.isEmpty, !store.isTesting else { return }
        let input = draft
        Task {
            await store.testAndBind(input)
            if store.isBound { draft = "" }
        }
    }
}

private struct GPUReading: View {
    let gpu: StatusResponse.Sample.GPU
    let interval: GPUIdleMonitor.Interval?

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("GPU \(gpu.index)").font(.callout.weight(.medium)).foregroundStyle(.secondary)
            Text(gpu.utilization.map { $0.formatted() + "%" } ?? "—")
                .font(.system(.title, design: .rounded, weight: .semibold))
            if let interval {
                let duration = Int(interval.duration)
                Text(String(format: "持续 %d:%02d", duration / 60, duration % 60))
                    .foregroundStyle(.teal)
            } else {
                Text(gpu.utilization == nil ? "不可用" : "使用中").foregroundStyle(.secondary)
            }
        }
        .font(.caption)
        .monospacedDigit()
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(interval == nil ? Color.secondary.opacity(0.09) : Color.teal.opacity(0.12),
                    in: RoundedRectangle(cornerRadius: 12))
    }
}
