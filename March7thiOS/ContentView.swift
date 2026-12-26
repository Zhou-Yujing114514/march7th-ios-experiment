import SwiftUI
import UIKit
import WebKit

// MARK: - 配色取自 m7a 安卓端 Theme.kt

enum M7Theme {
    static let bg = Color(red: 1.0, green: 0.973, blue: 0.980)            // #FFF8FA
    static let card = Color.white
    static let primary = Color(red: 0.788, green: 0.227, blue: 0.463)     // #C93A76
    static let primaryEnd = Color(red: 0.722, green: 0.200, blue: 0.420)  // #B8336B
    static let secondary = Color(red: 0.180, green: 0.420, blue: 0.761)   // #2E6BC2
    static let onSurface = Color(red: 0.133, green: 0.102, blue: 0.118)   // #221A1E
    static let onSurfaceVariant = Color(red: 0.353, green: 0.278, blue: 0.310)
    static let surfaceVariant = Color(red: 0.965, green: 0.882, blue: 0.910)
    static let outlineVariant = Color(red: 0.937, green: 0.851, blue: 0.878)
    static let heroStart = Color(red: 1.0, green: 0.878, blue: 0.922)     // #FFE0EB
    static let heroEnd = Color(red: 0.886, green: 0.929, blue: 1.0)       // #E2EDFF
    static let success = Color(red: 0.118, green: 0.482, blue: 0.294)
    static let successContainer = Color(red: 0.835, green: 0.953, blue: 0.878)
}

enum M7Tab: String, CaseIterable {
    case home, tasks, logs, settings

    var title: String {
        switch self {
        case .home: return "首页"
        case .tasks: return "任务"
        case .logs: return "日志"
        case .settings: return "设置"
        }
    }

    var icon: String {
        switch self {
        case .home: return "house.fill"
        case .tasks: return "list.bullet.rectangle.portrait.fill"
        case .logs: return "doc.text.fill"
        case .settings: return "gearshape.fill"
        }
    }
}

@MainActor
final class AppState: ObservableObject {
    let host = WebCloudHost()
    lazy var engine = TaskEngine(host: host)
    lazy var official: TaskCoordinator = {
        do {
            let store = try TaskPersistentStore()
            let contract = try CoreContractBundle.load()
            let adapter = MobileWebCloudHostAdapter(host: host)
            let runtime = EmbeddedPythonRuntime(host: adapter,
                                                executable: CPythonExecutable(adapter: adapter))
            return TaskCoordinator(store: store, contract: contract, runtime: runtime) { [weak self] level, message in
                self?.log(level, message, source: "runtime")
            }
        } catch {
            // 日志区可能还没建立，先把致命错误写到文件，便于下次导出排查。
            LogWriter.appendCrash("核心运行环境初始化失败：\(error.localizedDescription)")
            fatalError("核心运行环境初始化失败：\(error.localizedDescription)")
        }
    }()

    @Published var logs: [LogLine] = []
    @Published var bridgeReady = false
    @Published var mode: CloudMode = .loginPortrait
    @Published var tab: M7Tab = .home
    @Published var webExpanded = true
    @Published var dimmed = false
    @Published var selectedFlowID: String = "daily_rewards"
    let flows = FlowLoader.load()
    private let logWriter = LogWriter()

    init() {
        host.onLog = { [weak self] level, message in self?.log(level, message, source: "web") }
        host.onBridgeStateChanged = { [weak self] ready in self?.bridgeReady = ready }
        engine.onLog = { [weak self] level, message in self?.log(level, message, source: "engine") }
        // Python 的 print / logging / warnings / traceback 会逐行进入日志区，
        // 这样任务卡在某一步时能看到官方核心的原始输出。
        PythonLogSink.install { [weak self] level, message in
            let tag: String
            switch level {
            case 2: tag = "ERROR"
            case 1: tag = "WARN"
            default: tag = "INFO"
            }
            self?.log(tag, message, source: "python")
        }
        log("INFO", "iOS 实验版已启动，请先在登录页登录官服云·星穹铁道", source: "app")
    }

    func log(_ level: String, _ message: String, source: String? = nil) {
        let line = LogLine(time: Date(), level: level.uppercased(), message: message, source: source)
        logs.append(line)
        if logs.count > 3000 { logs.removeFirst(logs.count - 3000) }
        logWriter.append(line)
    }

    /// 清空内存与当前会话日志文件。
    func clearLogs() {
        logs.removeAll()
        logWriter.clearFile()
    }

    /// 当前会话日志文件路径（便于在“文件” App 中定位）。
    var logFileURL: URL { logWriter.fileURL }

    /// 导出当前会话日志文件（供系统分享）。
    func exportLogs() throws -> URL {
        try logWriter.exportFile()
    }

    /// 复制文本：传入筛选结果时只复制筛选后的内容。
    func logPlainText(_ lines: [LogLine]? = nil) -> String {
        (lines ?? logs).map(\.fullFormatted).joined(separator: "\n")
    }

    /// 载入最近一次会话的日志文件（不含当前文件），插入到列表顶部。
    /// 返回成功解析的行数；0 表示没有可用历史。
    @discardableResult
    func loadPreviousLogs() -> Int {
        let fm = FileManager.default
        let currentName = logWriter.fileURL.lastPathComponent
        let urls = (try? fm.contentsOfDirectory(
            at: logWriter.directory,
            includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        let candidates = urls
            .filter { $0.pathExtension == "log" && $0.lastPathComponent != currentName }
            .sorted {
                let d0 = try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
                let d1 = try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
                return (d0 ?? .distantPast) > (d1 ?? .distantPast)
            }
        guard let url = candidates.first,
              let text = try? String(contentsOf: url, encoding: .utf8) else { return 0 }
        let parsed = text
            .components(separatedBy: .newlines)
            .compactMap { LogLine.parseHistory($0) }
        guard !parsed.isEmpty else { return 0 }
        logs.insert(contentsOf: parsed, at: 0)
        if logs.count > 3000 { logs.removeLast(logs.count - 3000) }
        return parsed.count
    }

    func switchMode(_ newMode: CloudMode) {
        mode = newMode
        if newMode == .loginPortrait {
            host.loadLogin()
        } else {
            host.loadGame()
        }
    }

    func runFlow(id: String) {
        guard let flow = flows.first(where: { $0.id == id }) else { return }
        selectedFlowID = id
        tab = .home
        Task { await engine.run(flow: flow) }
    }

    var statusTitle: String {
        if official.runtimeQuarantined { return "运行时已隔离 · 请重启应用" }
        if official.isBusy { return official.phase == .paused ? "任务已暂停" : "正在运行中" }
        if engine.isRunning { return "旧版领奖调试中" }
        if let error = official.errorMessage { return error }
        if !bridgeReady { return "等待云游戏就绪" }
        return "就绪 · 准备就绪"
    }

    var statusDetail: String {
        if official.isBusy || !official.summary.isEmpty { return official.summary.isEmpty ? official.selectedTask.title : official.summary }
        if engine.isRunning { return engine.currentStep }
        if !bridgeReady { return "登录官服云·星穹铁道后切到电脑模式" }
        return engine.lastProbe == "未探测" ? "bridge.js 已连接，可以开始任务" : engine.lastProbe
    }

    var mascot: String {
        if official.isBusy || engine.isRunning { return "chibi_typing" }
        if bridgeReady { return "chibi_ok" }
        return "chibi_wave"
    }
}

@MainActor
struct CloudWebView: UIViewRepresentable {
    let webView: WKWebView
    func makeUIView(context: Context) -> WKWebView { webView }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

@MainActor
struct ContentView: View {
    @StateObject private var state = AppState()
    @Environment(\.scenePhase) private var scenePhase

    // 日志页交互状态
    @State private var searchText = ""
    @State private var levelFilter: LogLevelFilter = .all
    @State private var autoScroll = true
    @State private var copied = false
    @State private var showClearConfirm = false
    @State private var shareItem: ShareItem?
    @State private var exportError: String?
    @State private var historyInfo: String?

    enum LogLevelFilter: String, CaseIterable, Identifiable {
        case all, info, warn, error
        var id: String { rawValue }
        var title: String {
            switch self {
            case .all: return "全部"
            case .info: return "信息"
            case .warn: return "警告"
            case .error: return "错误"
            }
        }
        func matches(_ level: String) -> Bool {
            switch self {
            case .all: return true
            case .info: return level == "INFO" || level == "DEBUG" || level == "VERBOSE"
            case .warn: return level == "WARN" || level == "WARNING"
            case .error: return level == "ERROR" || level == "FATAL" || level == "CRITICAL"
            }
        }
    }

    private static let logTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    var body: some View {
        ZStack {
            M7Theme.bg.ignoresSafeArea()

            VStack(spacing: 0) {
                topBar
                ScrollView(showsIndicators: false) {
                    VStack(spacing: 14) {
                        if state.tab == .home {
                            heroCard
                            livePanel
                            stepCard
                        } else if state.tab == .tasks {
                            tasksView
                        } else if state.tab == .logs {
                            logsView
                        } else {
                            settingsView
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 10)
                    .padding(.bottom, 16)
                }

                if state.tab == .home {
                    primaryAction
                }
                tabBar
            }
        }
        .onChange(of: scenePhase) { phase in
            switch phase {
            case .background: state.official.didEnterBackground()
            case .active: state.official.didEnterForeground()
            default: break
            }
        }
    }

    // MARK: - 顶部品牌栏

    private var topBar: some View {
        HStack(spacing: 10) {
            Image("brand_logo")
                .resizable()
                .frame(width: 36, height: 36)
                .clipShape(RoundedRectangle(cornerRadius: 10))
            VStack(alignment: .leading, spacing: 1) {
                Text("三月七小助手")
                    .font(.headline)
                    .foregroundStyle(M7Theme.onSurface)
                Text("日常交给三月七，开拓留给你")
                    .font(.caption2)
                    .foregroundStyle(M7Theme.onSurfaceVariant)
            }
            Spacer()
            Circle()
                .fill(state.bridgeReady ? M7Theme.success : M7Theme.primary.opacity(0.45))
                .frame(width: 9, height: 9)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(M7Theme.bg)
    }

    // MARK: - Hero 卡片（仿安卓首页渐变 + 立绘）

    private var heroCard: some View {
        ZStack(alignment: .leading) {
            LinearGradient(colors: [M7Theme.heroStart, M7Theme.heroEnd],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            HStack(alignment: .center, spacing: 4) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(state.statusTitle)
                        .font(.title3.bold())
                        .foregroundStyle(M7Theme.onSurface)
                    Text(state.statusDetail)
                        .font(.caption)
                        .foregroundStyle(M7Theme.onSurfaceVariant)
                        .lineLimit(2)
                    HStack(spacing: 6) {
                        Image(systemName: state.bridgeReady ? "checkmark.circle.fill" : "clock.fill")
                            .font(.caption2)
                        Text(state.mode == .game1080 ? "电脑模式 1920×1080" : "登录页")
                            .font(.caption2.weight(.medium))
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Color.white.opacity(0.75))
                    .clipShape(Capsule())
                    .foregroundStyle(state.bridgeReady ? M7Theme.success : M7Theme.primary)
                }
                Spacer(minLength: 0)
                Image(state.mascot)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 112, height: 152)
                    .shadow(color: .black.opacity(0.06), radius: 6, y: 4)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .frame(height: 176)
        .clipShape(RoundedRectangle(cornerRadius: 20))
        .shadow(color: M7Theme.primary.opacity(0.08), radius: 10, y: 4)
    }

    // MARK: - 云游戏实时画面（WKWebView 常驻，避免切页销毁）

    private var livePanel: some View {
        VStack(spacing: 0) {
            HStack {
                Label("游戏画面", systemImage: "gamecontroller.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(M7Theme.onSurface)
                Spacer()
                Button { state.webExpanded.toggle() } label: {
                    Image(systemName: state.webExpanded ? "chevron.up" : "chevron.down")
                        .font(.caption)
                        .foregroundStyle(M7Theme.onSurfaceVariant)
                }
                Button { state.dimmed.toggle() } label: {
                    Image(systemName: state.dimmed ? "sun.max.fill" : "moon.fill")
                        .font(.caption)
                        .foregroundStyle(M7Theme.onSurfaceVariant)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)

            CloudWebView(webView: state.host.webView)
                .frame(height: state.webExpanded ? 190 : 2)
                .clipped()
                .overlay {
                    if state.dimmed && state.webExpanded {
                        Color.black.opacity(0.55)
                            .onTapGesture { state.dimmed = false }
                    }
                }
                .background(Color(red: 0.09, green: 0.07, blue: 0.11))
        }
        .background(M7Theme.card)
        .clipShape(RoundedRectangle(cornerRadius: 18))
        .shadow(color: .black.opacity(0.04), radius: 6, y: 2)
    }

    // MARK: - 当前进度卡

    private var stepCard: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text(state.official.isBusy ? "当前任务 · \(state.official.selectedTask.title)" : "最近记录")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(M7Theme.onSurface)
                Spacer()
                if state.official.phase == .paused {
                    Button("继续") { state.official.resume() }.font(.caption.weight(.semibold))
                }
                if state.official.isBusy {
                    Button("停止") { state.official.stop() }
                        .font(.caption.weight(.semibold)).foregroundStyle(.red)
                }
            }
            if let record = state.official.lastRecord {
                ForEach(record.steps) { step in
                    HStack(spacing: 8) {
                        Image(systemName: step.status == .done ? "checkmark.circle.fill" :
                                step.status == .failed ? "xmark.circle.fill" :
                                step.status == .running ? "arrow.triangle.2.circlepath" : "circle")
                            .foregroundStyle(step.status == .failed ? Color.red :
                                                step.status == .done ? M7Theme.success : M7Theme.primary)
                        Text(step.name).font(.caption)
                        Spacer()
                        Text(step.status.rawValue).font(.caption2).foregroundStyle(M7Theme.onSurfaceVariant)
                    }
                }
                if let summary = record.summary, !summary.isEmpty {
                    Text(summary).font(.caption).foregroundStyle(M7Theme.onSurfaceVariant)
                }
            } else {
                Text("\(state.official.selectedTask.title) · \(state.official.runtime.availability.detail)")
                    .font(.caption).foregroundStyle(M7Theme.onSurfaceVariant)
            }
            if let error = state.official.errorMessage {
                Text(error).font(.caption).foregroundStyle(.red)
            }
            if state.official.isBusy {
                ProgressView().progressViewStyle(.linear).tint(M7Theme.primary)
            }
        }
        .padding(14)
        .background(M7Theme.card)
        .clipShape(RoundedRectangle(cornerRadius: 18))
        .shadow(color: M7Theme.primary.opacity(0.04), radius: 6, y: 2)
    }

    // MARK: - 底部大号渐变主按钮

    private var primaryDisabled: Bool {
        state.official.runtimeQuarantined ||
            (!state.bridgeReady && !state.engine.isRunning && !state.official.isBusy)
    }

    private var primaryAction: some View {
        VStack(spacing: 0) {
            Button {
                if state.engine.isRunning { state.engine.stop() }
                else if state.official.phase == .paused { state.official.resume() }
                else if state.official.isBusy { state.official.stop() }
                else { state.official.start() }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: (state.engine.isRunning || state.official.isBusy) && state.official.phase != .paused
                          ? "stop.circle.fill" : "play.circle.fill").font(.title3)
                    Text(state.official.runtimeQuarantined ? "请重启应用" :
                            state.engine.isRunning ? "停止旧版调试" :
                            state.official.phase == .paused ? "继续任务" :
                            state.official.isBusy ? "停止" : "开始\(state.official.selectedTask.title)")
                        .font(.headline.weight(.bold))
                }
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity).frame(height: 52)
                .background(LinearGradient(colors: [M7Theme.primary, M7Theme.primaryEnd],
                                           startPoint: .leading, endPoint: .trailing))
                .clipShape(RoundedRectangle(cornerRadius: 16))
                .shadow(color: M7Theme.primary.opacity(0.28), radius: 8, y: 4)
            }
            .disabled(primaryDisabled)
            .opacity(primaryDisabled ? 0.5 : 1)
            .padding(.horizontal, 16).padding(.top, 8).padding(.bottom, 6)
        }
        .background(M7Theme.bg)
    }

    // MARK: - 底部 Tab 栏

    private var tabBar: some View {
        HStack(spacing: 0) {
            ForEach(M7Tab.allCases, id: \.self) { item in
                Button {
                    state.tab = item
                } label: {
                    VStack(spacing: 3) {
                        Image(systemName: item.icon)
                            .font(.system(size: 19))
                        Text(item.title)
                            .font(.caption2.weight(.medium))
                    }
                    .foregroundStyle(state.tab == item ? M7Theme.primary : M7Theme.onSurfaceVariant.opacity(0.65))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                }
            }
        }
        .background(M7Theme.card)
        .overlay(alignment: .top) {
            Rectangle().fill(M7Theme.outlineVariant).frame(height: 1)
        }
    }

    // MARK: - 任务页

    private var tasksView: some View {
        VStack(alignment: .leading, spacing: 12) {
            sectionHeader("官方云游戏任务 · \(state.official.contract.settings.upstreamRevision.prefix(8))")
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                ForEach(OfficialTask.allCases) { task in
                    Button { state.official.select(task) } label: {
                        VStack(alignment: .leading, spacing: 7) {
                            Image(systemName: task.symbol).font(.title3)
                                .foregroundStyle(task == state.official.selectedTask ? M7Theme.primary : M7Theme.secondary)
                            Text(task.title).font(.caption.weight(.semibold))
                                .foregroundStyle(M7Theme.onSurface)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(12)
                        .frame(minHeight: 74, alignment: .topLeading)
                        .background(task == state.official.selectedTask ? M7Theme.surfaceVariant : M7Theme.card)
                        .overlay(RoundedRectangle(cornerRadius: 14).stroke(task == state.official.selectedTask ? M7Theme.primary : Color.clear, lineWidth: 1))
                        .clipShape(RoundedRectangle(cornerRadius: 14))
                    }
                    .disabled(state.official.isBusy)
                }
            }
            OfficialTaskConfigView(coordinator: state.official)

            sectionHeader("旧版领奖调试")
            taskCard(icon: "sparkles.rectangle.stack.fill", title: "日常领奖",
                     subtitle: "委托 · 邮件 · 支援 · 勋礼 · 短信 · 成就 · 实训",
                     id: "daily_rewards", accent: M7Theme.primary)
            taskCard(icon: "checklist", title: "每日实训",
                     subtitle: "领取实训任务卡片与档位礼盒",
                     id: "training", accent: M7Theme.secondary)

            sectionHeader("单项领奖")
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                miniTask(icon: "envelope.open.fill", title: "委托", id: "dispatch")
                miniTask(icon: "mail.stack.fill", title: "邮件", id: "mail")
                miniTask(icon: "gift.fill", title: "支援礼盒", id: "assist")
                miniTask(icon: "ticket.fill", title: "无名勋礼", id: "srpass")
                miniTask(icon: "trophy.fill", title: "成就", id: "achievement")
                miniTask(icon: "bubble.left.and.bubble.right.fill", title: "短信", id: "message")
            }

            sectionHeader("流程与调试")
            ForEach(state.flows.filter { !["daily_rewards", "training", "dispatch", "mail", "assist", "srpass", "achievement", "message"].contains($0.id) }) { flow in
                Button { state.runFlow(id: flow.id) } label: {
                    HStack {
                        Image(systemName: "slider.horizontal.3")
                            .foregroundStyle(M7Theme.secondary)
                        Text(flow.name)
                            .font(.subheadline)
                            .foregroundStyle(M7Theme.onSurface)
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.caption)
                            .foregroundStyle(M7Theme.onSurfaceVariant.opacity(0.5))
                    }
                    .padding(13)
                    .background(M7Theme.card)
                    .clipShape(RoundedRectangle(cornerRadius: 14))
                }
            }
            HStack(spacing: 10) {
                actionChip("探测画面", icon: "scope") { Task { await state.engine.probeOnce() } }
                actionChip("抓一帧", icon: "camera.fill") { Task { await state.engine.captureOnce() } }
            }
        }
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(.subheadline.weight(.bold))
            .foregroundStyle(M7Theme.onSurface)
            .padding(.top, 4)
    }

    private func taskCard(icon: String, title: String, subtitle: String,
                          id: String, accent: Color) -> some View {
        Button { state.runFlow(id: id) } label: {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .font(.title2)
                    .foregroundStyle(accent)
                    .frame(width: 42, height: 42)
                    .background(accent.opacity(0.12))
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(M7Theme.onSurface)
                    Text(subtitle).font(.caption2).foregroundStyle(M7Theme.onSurfaceVariant).lineLimit(2)
                }
                Spacer()
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(M7Theme.onSurfaceVariant.opacity(0.5))
            }
            .padding(14)
            .background(M7Theme.card)
            .clipShape(RoundedRectangle(cornerRadius: 16))
            .shadow(color: .black.opacity(0.04), radius: 6, y: 2)
        }
    }

    private func miniTask(icon: String, title: String, id: String) -> some View {
        Button { state.runFlow(id: id) } label: {
            VStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.title3)
                    .foregroundStyle(M7Theme.primary)
                Text(title)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(M7Theme.onSurface)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 14)
            .background(M7Theme.card)
            .clipShape(RoundedRectangle(cornerRadius: 14))
        }
    }

    private func actionChip(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: icon).font(.caption)
                Text(title).font(.caption.weight(.semibold))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
            .background(M7Theme.card)
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .foregroundStyle(M7Theme.onSurface)
        }
    }

    // MARK: - 日志页

    private var filteredLogs: [LogLine] {
        state.logs.filter { line in
            levelFilter.matches(line.level) &&
            (searchText.isEmpty ||
             line.message.localizedCaseInsensitiveContains(searchText) ||
             line.fullFormatted.localizedCaseInsensitiveContains(searchText))
        }
    }

    private func levelColor(_ level: String) -> Color {
        if level == "ERROR" || level == "FATAL" || level == "CRITICAL" { return .red }
        if level == "WARN" || level == "WARNING" { return Color.orange }
        return M7Theme.secondary
    }

    private func copyFilteredLogs() {
        UIPasteboard.general.string = state.logPlainText(filteredLogs)
        copied = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
    }

    @ViewBuilder private func logRow(_ line: LogLine) -> some View {
        HStack(alignment: .top, spacing: 7) {
            Circle()
                .fill(levelColor(line.level))
                .frame(width: 6, height: 6)
                .padding(.top, 5)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(Self.logTimeFormatter.string(from: line.time))
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(M7Theme.onSurfaceVariant)
                    Text(line.level)
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .foregroundStyle(levelColor(line.level))
                    if let src = line.source {
                        Text(src)
                            .font(.system(size: 9))
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(M7Theme.surfaceVariant)
                            .foregroundStyle(M7Theme.onSurfaceVariant)
                            .clipShape(Capsule())
                    }
                    Spacer(minLength: 0)
                }
                Text(line.message)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(
                        (line.level == "ERROR" || line.level == "FATAL") ? .red : M7Theme.onSurface)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
        }
        .padding(.horizontal, 4)
        .opacity(line.isHistory ? 0.6 : 1)
    }

    private var logsView: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("运行日志")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(M7Theme.onSurface)
                    Text("共 \(state.logs.count) 条 · 显示 \(filteredLogs.count) 条")
                        .font(.caption2)
                        .foregroundStyle(M7Theme.onSurfaceVariant)
                }
                Spacer()
                Button {
                    copyFilteredLogs()
                } label: {
                    Label(copied ? "已复制" : "复制",
                          systemImage: copied ? "checkmark" : "doc.on.doc")
                }
                .buttonStyle(.bordered)
                .tint(M7Theme.secondary)
                Button {
                    do { shareItem = ShareItem(url: try state.exportLogs()) }
                    catch { exportError = error.localizedDescription }
                } label: {
                    Label("导出", systemImage: "square.and.arrow.up")
                }
                .buttonStyle(.bordered)
                .tint(M7Theme.secondary)
                Button {
                    let count = state.loadPreviousLogs()
                    autoScroll = false
                    historyInfo = count > 0
                        ? "已载入上次会话的 \(count) 条日志（顶部灰色条目）"
                        : "没有可载入的历史日志"
                } label: {
                    Label("历史", systemImage: "clock.arrow.circlepath")
                }
                .buttonStyle(.bordered)
                .tint(M7Theme.secondary)
                Button(role: .destructive) {
                    showClearConfirm = true
                } label: {
                    Label("清空", systemImage: "trash")
                }
                .buttonStyle(.bordered)
                .tint(.red)
            }

            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(M7Theme.onSurfaceVariant)
                TextField("搜索日志内容…", text: $searchText)
                    .textFieldStyle(.plain)
                    .font(.caption)
                if !searchText.isEmpty {
                    Button { searchText = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                    }
                    .foregroundStyle(M7Theme.onSurfaceVariant)
                }
            }
            .padding(8)
            .background(M7Theme.card)
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(M7Theme.outlineVariant))

            HStack(spacing: 10) {
                Picker("级别", selection: $levelFilter) {
                    ForEach(LogLevelFilter.allCases) { f in
                        Text(f.title).tag(f)
                    }
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 280)
                Spacer()
                Toggle(isOn: $autoScroll) {
                    Text("自动滚动").font(.caption)
                }
                .toggleStyle(.switch)
                .tint(M7Theme.secondary)
            }

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        if filteredLogs.isEmpty {
                            VStack(spacing: 8) {
                                Image(systemName: "doc.text.magnifyingglass")
                                    .font(.largeTitle)
                                    .foregroundStyle(M7Theme.outlineVariant)
                                Text(state.logs.isEmpty
                                     ? "暂无日志，启动任务后这里会实时输出"
                                     : "没有匹配的日志")
                                    .font(.caption)
                                    .foregroundStyle(M7Theme.onSurfaceVariant)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 40)
                        }
                        ForEach(filteredLogs) { line in
                            logRow(line).id(line.id)
                        }
                    }
                    .padding(12)
                }
                .background(M7Theme.card)
                .clipShape(RoundedRectangle(cornerRadius: 16))
                .overlay(RoundedRectangle(cornerRadius: 16).stroke(M7Theme.outlineVariant))
                .frame(minHeight: 320)
                .onChange(of: filteredLogs.count) { _ in
                    guard autoScroll, let last = filteredLogs.last else { return }
                    withAnimation { proxy.scrollTo(last.id, anchor: .bottom) }
                }
            }

            Text(state.logFileURL.path)
                .font(.system(size: 9, design: .monospaced))
                .foregroundStyle(M7Theme.onSurfaceVariant)
                .lineLimit(1)
                .textSelection(.enabled)
        }
        .confirmationDialog("清空全部日志？", isPresented: $showClearConfirm, titleVisibility: .visible) {
            Button("清空内存与当前文件", role: .destructive) { state.clearLogs() }
            Button("取消", role: .cancel) {}
        }
        .sheet(item: $shareItem) { item in
            ShareSheet(url: item.url)
        }
        .alert("导出失败",
               isPresented: Binding(get: { exportError != nil },
                                    set: { if !$0 { exportError = nil } })) {
            Button("好的", role: .cancel) {}
        } message: {
            Text(exportError ?? "")
        }
        .alert("历史日志",
               isPresented: Binding(get: { historyInfo != nil },
                                    set: { if !$0 { historyInfo = nil } })) {
            Button("好的", role: .cancel) {}
        } message: {
            Text(historyInfo ?? "")
        }
    }

    // MARK: - 设置页

    private var settingsView: some View {
        VStack(alignment: .leading, spacing: 12) {
            sectionHeader("用哪个游戏")
            VStack(spacing: 8) {
                ForEach(CloudMode.allCases) { m in
                    Button {
                        state.switchMode(m)
                    } label: {
                        HStack {
                            Image(systemName: m == .game1080 ? "desktopcomputer" : "iphone")
                                .foregroundStyle(state.mode == m ? M7Theme.primary : M7Theme.onSurfaceVariant)
                            VStack(alignment: .leading) {
                                Text(m.displayName).font(.subheadline.weight(.medium))
                                Text(m == .game1080 ? "电脑模式，免 Shizuku / Root" : "米哈游通行证登录")
                                    .font(.caption2).foregroundStyle(M7Theme.onSurfaceVariant)
                            }
                            Spacer()
                            if state.mode == m {
                                Image(systemName: "checkmark.circle.fill").foregroundStyle(M7Theme.primary)
                            }
                        }
                        .padding(13)
                        .background(state.mode == m ? M7Theme.surfaceVariant : M7Theme.card)
                        .clipShape(RoundedRectangle(cornerRadius: 14))
                        .foregroundStyle(M7Theme.onSurface)
                    }
                }
            }
            sectionHeader("账号与会话")
            VStack(spacing: 8) {
                settingsRow(icon: "rectangle.portrait.and.arrow.right", title: "重载页面") { state.host.reload() }
                settingsRow(icon: "power", title: "退出云游戏（停止计时）") {
                    Task { await state.host.exitCloudGame() }
                }
                settingsRow(icon: "trash", title: "清空登录数据", destructive: true) {
                    Task { await state.host.clearLoginData() }
                }
            }
            sectionHeader("关于")
            VStack(alignment: .leading, spacing: 6) {
                Text("三月七小助手 · iOS 实验版 0.1.0")
                    .font(.caption.weight(.semibold)).foregroundStyle(M7Theme.onSurface)
                Text("桥接脚本与任务逻辑移植自 GPL-3.0 开源项目 March7thAssistant。运行时需留在 App 内、保持亮屏；仅供个人技术研究，请注意游戏条款风险。")
                    .font(.caption2).foregroundStyle(M7Theme.onSurfaceVariant)
            }
            .padding(14)
            .background(M7Theme.card)
            .clipShape(RoundedRectangle(cornerRadius: 14))
        }
    }

    private func settingsRow(icon: String, title: String, destructive: Bool = false,
                             action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Image(systemName: icon)
                    .foregroundStyle(destructive ? .red : M7Theme.primary)
                Text(title).font(.subheadline).foregroundStyle(destructive ? .red : M7Theme.onSurface)
                Spacer()
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(M7Theme.onSurfaceVariant.opacity(0.5))
            }
            .padding(13)
            .background(M7Theme.card)
            .clipShape(RoundedRectangle(cornerRadius: 14))
        }
    }
}

/// sheet(item:) 需要 Identifiable，而 URL 不遵循该协议，用包装类型承载。
struct ShareItem: Identifiable {
    let id = UUID()
    let url: URL
}

/// 系统分享面板，用于导出日志文件。
struct ShareSheet: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

#Preview {
    ContentView()
}
