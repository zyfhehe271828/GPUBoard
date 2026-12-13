import SwiftUI

private enum DashboardPage: String, Hashable {
    case gpus
    case tasks
}

private struct PollingContext: Equatable {
    let address: String
    let isActive: Bool
}

@MainActor
struct DashboardView: View {
    @ObservedObject var store: DashboardStore
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("dashboardPage") private var page = DashboardPage.gpus
    @State private var showsSettings = false
    @State private var isLaunching = true

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("选择页面", selection: $page) {
                    Text("显卡总览").tag(DashboardPage.gpus)
                    Text(store.snapshot?.detailUser.map { "我的任务 · " + $0 } ?? "我的任务")
                        .tag(DashboardPage.tasks)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)
                .padding(.bottom, 8)

                List {
                    Section {
                        HStack(spacing: 10) {
                            ServerMark(isLive: store.isLive)
                                .opacity(isLaunching ? 0 : 1)
                            VStack(alignment: .leading, spacing: 3) {
                                if let snapshot = store.snapshot {
                                    Text(snapshot.hostname ?? "GPU 服务器").font(.headline)
                                    if let time = store.receivedAt {
                                        Text("更新于 " + time.formatted(date: .omitted, time: .standard))
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                                Text(store.message).font(.subheadline)
                            }
                            Spacer()
                            if store.isRefreshing { ProgressView().controlSize(.small) }
                        }
                        .accessibilityElement(children: .combine)
                        let idle = store.idleMonitor.idleIndices
                        if !idle.isEmpty {
                            let numbers = idle.map(String.init).joined(separator: "、")
                            Label("GPU \(numbers) 的利用率已连续超过 3 分钟为 0%。",
                                  systemImage: "bell.fill")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.primary)
                                .accessibilityAddTraits(.isStaticText)
                        }
                    }
                    if let snapshot = store.snapshot, store.isLive {
                        switch page {
                        case .gpus: GPUOverview(snapshot: snapshot, monitor: store.idleMonitor)
                        case .tasks: TaskOverview(snapshot: snapshot)
                        }
                    } else {
                        Section {
                            Button("设置看板地址", action: { showsSettings = true })
                            if !store.address.isEmpty {
                                Button("重新连接") { Task { await store.refresh() } }
                                    .disabled(store.isRefreshing)
                            }
                        }
                    }
                }
                .listStyle(.insetGrouped)
                .id(page)
                .refreshable { await store.refresh() }
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("服务器看板")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button { showsSettings = true } label: { Image(systemName: "gearshape") }
                        .accessibilityLabel("连接设置")
                }
            }
            .sheet(isPresented: $showsSettings) {
                AddressSettings(store: store)
            }
        }
        .modifier(LaunchAnimation(isLaunching: $isLaunching))
        .task(id: PollingContext(address: store.address, isActive: scenePhase == .active)) {
            if scenePhase == .active && !store.address.isEmpty {
                await store.poll()
            } else {
                store.suspend()
            }
        }
    }
}

@MainActor
private struct AddressSettings: View {
    @ObservedObject var store: DashboardStore
    @Environment(\.dismiss) private var dismiss
    @State private var draft: String
    @State private var inputError: String?

    init(store: DashboardStore) {
        self.store = store
        _draft = State(initialValue: store.address)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("http://100.x.x.x:8765", text: $draft)
                        .accessibilityLabel("Mac 看板网址")
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.done)
                        .onSubmit(save)
                        .onChange(of: draft) { _ in inputError = nil }
                } header: {
                    Text("Mac 看板网址")
                } footer: {
                    Text("填写手机通过 Tailscale 访问网页看板时使用的地址，包含 http:// 或 https:// 和端口。")
                }
                if let inputError {
                    Text(inputError).foregroundColor(.red)
                }
                Section {
                    Label("显卡利用率连续超过 3 分钟为 0%", systemImage: "bell")
                    Link("在 iPhone 上获取 Bark", destination: URL(string: "https://apps.apple.com/cn/app/id1403753865")!)
                } header: {
                    Text("锁屏提醒")
                } footer: {
                    Text("在 Mac 上打开「显卡提醒」，粘贴 Bark 推送链接并绑定。Mac 保持唤醒并运行看板和提醒程序时，锁屏也能接收推送。手机只显示本次前台观测时长。")
                }
            }
            .navigationTitle("连接设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("保存", action: save) }
            }
        }
    }

    private func save() {
        do {
            try store.saveAddress(draft)
            dismiss()
        } catch {
            inputError = error.localizedDescription
        }
    }
}

private enum Display {
    static func number(_ value: Double?, digits: Int = 0) -> String {
        guard let value, value.isFinite else { return "—" }
        return value.formatted(.number.precision(.fractionLength(0...digits)))
    }

    static func count(_ value: Int?) -> String { value?.formatted() ?? "—" }

    static func duration(_ seconds: Double?) -> String {
        guard let seconds, seconds.isFinite, seconds >= 0, seconds < Double(Int.max) else { return "—" }
        let total = Int(seconds)
        if total >= 3600 { return String(format: "%d:%02d:%02d", total / 3600, total / 60 % 60, total % 60) }
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

private struct GPUOverview: View {
    let snapshot: DashboardSnapshot
    let monitor: GPUIdleMonitor

    var body: some View {
        if snapshot.gpuAvailable == false || snapshot.gpus.isEmpty {
            Section { Label("显卡采样暂不可用", systemImage: "exclamationmark.triangle") }
        } else {
            ForEach(snapshot.gpus.sorted { $0.index < $1.index }) { gpu in
                GPUCard(gpu: gpu, idle: monitor.intervals[gpu.index])
            }
        }
        Section("服务器资源") {
            LabeledContent("CPU 负载（1 分钟）", value: Display.number(snapshot.load1m, digits: 2))
            LabeledContent("可用 / 总内存", value: Display.number(snapshot.memory?["MemAvailable"], digits: 1)
                           + " / " + Display.number(snapshot.memory?["MemTotal"], digits: 1) + " GiB")
            LabeledContent("实验盘可用空间", value: Display.number(snapshot.diskGib, digits: 1) + " GiB")
        }
        .font(.subheadline)
    }
}

private struct GPUCard: View {
    let gpu: GPUDevice
    let idle: GPUIdleMonitor.Interval?
    @State private var showGraphics = false

    var body: some View {
        Section {
            VStack(alignment: .leading, spacing: 12) {
                Text(gpu.name ?? "GPU 型号未知").font(.headline)
                if gpu.available {
                    HStack(alignment: .firstTextBaseline) {
                        Text(Display.number(gpu.util) + "%").font(.system(.title, design: .rounded).weight(.semibold))
                        Text("利用率").font(.caption).foregroundStyle(.secondary)
                    }
                    if let util = gpu.util {
                        ProgressView(value: min(max(util, 0), 100), total: 100)
                            .tint(.teal).accessibilityLabel("GPU 利用率")
                    }
                    if let idle {
                        LabeledContent("连续 0% 时长", value: Display.duration(idle.duration))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    LabeledContent("已用 / 总显存", value: memory)
                    LabeledContent("温度", value: Display.number(gpu.temp) + " °C")
                    LabeledContent("功耗 / 上限", value: Display.number(gpu.power, digits: 1)
                                   + " / " + Display.number(gpu.powerLimit, digits: 1) + " W")
                } else {
                    Text("本卡采样暂不可用").foregroundStyle(.secondary)
                }
            }
            .font(.subheadline).padding(.vertical, 4)

            if gpu.available {
                let computes = gpu.processes.filter(\.isCompute)
                let graphics = gpu.processes.filter { !$0.isCompute }
                if computes.isEmpty {
                    Text("无可见计算进程").foregroundStyle(.secondary).font(.subheadline)
                } else {
                    if !gpu.computeUsers.isEmpty {
                        LabeledContent("计算用户", value: gpu.computeUsers.joined(separator: "、"))
                            .font(.subheadline.weight(.semibold))
                    }
                    ForEach(computes) { process in ProcessRow(process: process) }
                }
                if !graphics.isEmpty {
                    DisclosureGroup(isExpanded: $showGraphics) {
                        ForEach(graphics) { process in ProcessRow(process: process) }
                    } label: {
                        Text("图形及其他进程（\(graphics.count)）").font(.subheadline)
                    }
                }
            }
        } header: {
            HStack {
                Label("GPU \(gpu.index)", systemImage: "cpu")
                Spacer()
                Text(gpu.available ? (gpu.busy ? "计算中" : "无计算任务") : "状态未知")
            }
            .textCase(nil)
        }
    }

    private var memory: String {
        Display.number(gpu.used.map { $0 / 1024 }, digits: 1) + " / "
        + Display.number(gpu.total.map { $0 / 1024 }, digits: 1) + " GiB"
    }
}

private struct ProcessRow: View {
    let process: GPUProcess
    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 3) {
                Text(process.user ?? "用户未知").font(.subheadline.weight(.medium))
                Text("PID \(String(process.pid)) · \(process.name ?? "进程名未知")")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            Spacer()
            Text(Display.number(process.used) + " MiB")
                .monospacedDigit().font(.caption).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }
}

private struct TaskOverview: View {
    let snapshot: DashboardSnapshot

    var body: some View {
        let jobs = snapshot.jobs
        if jobs.isEmpty {
            Section {
                if snapshot.detailUser?.isEmpty != false {
                    Label("暂未收到服务器账号，已隐藏任务详情", systemImage: "person.crop.circle.badge.questionmark")
                } else {
                    Label("暂无运行中的任务", systemImage: "checklist").font(.headline)
                }
                if snapshot.detailUser?.isEmpty == false, (snapshot.ownComputeProcesses ?? 0) > 0 {
                    Text("检测到当前账号的计算进程，正在匹配任务信息。")
                        .foregroundStyle(.secondary).font(.subheadline)
                }
            }
        } else {
            ForEach(jobs) { job in
                Section {
                    TrainingCard(job: job)
                } header: {
                    if job.id == jobs.first?.id {
                        HStack {
                            Text("运行中 · \(jobs.count) 个任务")
                                .font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                            Spacer()
                            if jobs.count > 1, let fraction = TrainingJob.overallFraction(jobs) {
                                Text("总进度 " + Display.number(fraction * 100, digits: 1) + "%")
                                    .font(.caption.monospacedDigit())
                            }
                        }
                        .textCase(nil)
                    }
                }
            }
        }
    }
}

private struct TrainingCard: View {
    let job: TrainingJob
    @State private var expanded = false

    private var stage: String {
        let name = ["train": "训练", "render": "渲染", "metrics": "计算指标",
                    "initializing": "初始化"][job.stage] ?? job.stage
        guard job.stage == "train", let phase = job.phase, !phase.isEmpty else { return name }
        return name + " · " + (["joint": "联合", "rgb": "RGB", "thermal": "热红外"][phase] ?? phase)
    }

    private var detailsLabel: String {
        if let stages = job.stages, let current = stages.firstIndex(where: { $0.status == "current" }) {
            return "任务详情 · 第 \(current + 1) / \(stages.count) 阶段"
        }
        return "任务详情"
    }

    private var counter: some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Text(Display.count(job.current)).font(.title2.bold())
            Text("/ " + Display.count(job.goal) + " " + job.unitLabel)
                .font(.body.weight(.medium)).foregroundStyle(.secondary)
        }
        .monospacedDigit()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("当前" + Display.count(job.current) + job.unitLabel + "，共" + Display.count(job.goal) + job.unitLabel)
    }

    @ViewBuilder private var percentage: some View {
        if let fraction = job.fraction {
            Text(Display.number(fraction * 100, digits: 1) + "%")
                .font(.headline.monospacedDigit()).foregroundStyle(.primary)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(job.scene).font(.headline).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 6)
                Text("GPU " + job.gpuText)
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .padding(.horizontal, 9).padding(.vertical, 4)
                    .background(Color.teal.opacity(0.13), in: Capsule())
                    .layoutPriority(1)
            }
            Text(job.method + " · " + stage).font(.subheadline).foregroundStyle(.secondary)
            if job.current != nil || job.goal != nil {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline) {
                        counter.fixedSize()
                        Spacer(minLength: 12)
                        percentage.fixedSize()
                    }
                    VStack(alignment: .leading, spacing: 5) { counter; percentage }
                }
                if let fraction = job.fraction {
                    ProgressView(value: fraction).tint(.teal)
                        .accessibilityLabel(job.scene + " 训练进度")
                } else {
                    Text(job.current == nil ? "等待首条进度记录" : "训练尚未提供总数")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else if let fraction = job.fraction {
                percentage
                ProgressView(value: fraction).tint(.teal).accessibilityLabel("训练进度")
            } else {
                Label("运行中，暂未读到训练进度", systemImage: "clock")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            if let age = job.age, age > 90 {
                Label("进度已超过 90 秒未更新", systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.orange)
            }
        }
        .padding(.vertical, 4)

        DisclosureGroup(isExpanded: $expanded) {
            TrainingDetails(job: job)
        } label: {
            Text(detailsLabel).font(.subheadline)
        }
        .tint(.teal)
    }
}

private struct TrainingDetails: View {
    let job: TrainingJob

    var body: some View {
        Group {
            if let limit = job.iterations, limit != job.goal || job.iteration != job.current {
                LabeledContent("当前阶段", value: Display.count(job.iteration) + " / " + Display.count(limit) + " " + job.unitLabel)
            }
            if let pid = job.trainerPID ?? job.pid { LabeledContent("进程 PID", value: String(pid)) }
            if let loss = job.loss { LabeledContent("损失", value: Display.number(loss, digits: 6)) }
            if let speed = job.speed {
                LabeledContent("训练速度", value: Display.number(speed, digits: 2) + " it/s")
            }
            if let elapsed = job.elapsedS { LabeledContent("本阶段已用", value: Display.duration(elapsed)) }
            if let remaining = job.etaS { LabeledContent("预计训练剩余", value: Display.duration(remaining)) }
            if let saved = job.lastSaved { LabeledContent("最近保存", value: Display.count(saved) + " " + job.unitLabel) }
            if let age = job.age { LabeledContent("进度更新", value: Display.number(age) + " 秒前") }
            if let stages = job.stages, !stages.isEmpty {
                VStack(alignment: .leading, spacing: 12) {
                    Text("阶段计划").font(.subheadline.weight(.semibold))
                    ForEach(stages.indices, id: \.self) { i in
                        let item = stages[i]
                        let active = item.status == "current"
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Image(systemName: active ? "circle.inset.filled" : item.status == "previous" ? "circle.fill" : "circle")
                                .font(.caption2).foregroundStyle(active ? Color.teal : Color.secondary)
                                .accessibilityHidden(true)
                            Text(item.displayName).fontWeight(active ? .semibold : .regular)
                            Spacer(minLength: 4)
                            if let goal = item.goal {
                                Text(Display.count(goal) + " " + job.unitLabel).foregroundStyle(.secondary).monospacedDigit()
                            }
                            Text(active ? "当前" : item.status == "previous" ? "已过" : "计划中")
                                .font(.caption.weight(active ? .bold : .regular))
                                .foregroundStyle(active ? Color.primary : Color.secondary)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
                .padding(.vertical, 4)
            }
            if let validation = job.validation, !validation.isEmpty {
                DisclosureGroup("验证指标") {
                    ForEach(validation.keys.sorted(), id: \.self) { modality in
                        if let scores = validation[modality] {
                            ForEach(scores.keys.sorted(), id: \.self) { metric in
                                LabeledContent(modality + " · " + metric, value: Display.number(scores[metric] ?? nil, digits: 4))
                            }
                        }
                    }
                }
            }
            if let line = job.lastLine, !line.isEmpty {
                DisclosureGroup("最新输出") {
                    Text(line).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                }
            }
        }
        .font(.subheadline)
    }
}
