import SwiftUI
import UIKit
import WebKit
import Combine

// MARK: - 底部四栏（与官方 App.kt 首页 / 任务 / 日志 / 设置 一致）

enum M7Tab: String, CaseIterable, Identifiable {
    case home
    case tasks
    case logs
    case settings

    var id: String { rawValue }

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
        case .tasks: return "list.bullet.rectangle"
        case .logs: return "doc.text"
        case .settings: return "gearshape.fill"
        }
    }
}

enum DetailRoute: Identifiable {
    case task(OfficialTask)
    case challengeHub

    var id: String {
        switch self {
        case .task(let task): return "task_\(task.rawValue)"
        case .challengeHub: return "challenge_hub"
        }
    }
}

enum LivePanelState {
    case none
    case inline
    case full
}

struct ShareItem: Identifiable {
    let id = UUID()
    let url: URL
}

// MARK: - AppState：连接官方 TaskCoordinator、WebCloudHost 与统一日志通道

@MainActor
final class AppState: ObservableObject {
    let host = WebCloudHost()

    lazy var official: TaskCoordinator = {
        do {
            let store = try TaskPersistentStore()
            let contract = try CoreContractBundle.load()
            let adapter = MobileWebCloudHostAdapter(host: host)
            let runtime = EmbeddedPythonRuntime(host: adapter,
                                                executable: CPythonExecutable(adapter: adapter))
            return TaskCoordinator(store: store, contract: contract, runtime: runtime) { [weak self] level, message in
                Task { @MainActor [weak self] in
                    self?.log(level, message, category: .app)
                }
            }
        } catch {
            LogWriter.appendCrash("核心运行环境初始化失败：\(error.localizedDescription)")
            fatalError("核心运行环境初始化失败：\(error.localizedDescription)")
        }
    }()

    @Published var logs: [LogLine] = []
    @Published var bridgeReady = false
    @Published var cloudLoggedIn: Bool?
    @Published var webChecking = false
    @Published var webStatusOverride: String?
    @Published var tab: M7Tab = .home
    @Published var logSegment = 0
    @Published var faqHighlightCode: String?

    @Published var homeTask: OfficialTask {
        didSet { UserDefaults.standard.set(homeTask.rawValue, forKey: "m7_home_task_raw") }
    }

    @Published var keepScreenAwake: Bool {
        didSet {
            UserDefaults.standard.set(keepScreenAwake, forKey: "m7_keep_screen_awake")
            applyScreenAwake()
        }
    }

    private let logWriter = LogWriter()
    var logFileURL: URL { logWriter.fileURL }

    init() {
        let defaults = UserDefaults.standard
        if let raw = defaults.string(forKey: "m7_home_task_raw"), let task = OfficialTask(rawValue: raw) {
            self.homeTask = task
        } else {
            self.homeTask = .routine
        }
        if defaults.object(forKey: "m7_keep_screen_awake") != nil {
            self.keepScreenAwake = defaults.bool(forKey: "m7_keep_screen_awake")
        } else {
            self.keepScreenAwake = true
        }

        host.onLog = { [weak self] level, message in
            // WebView 内部加载与桥接日志归入「设备事件」，避免把运行日志刷乱。
            Task { @MainActor [weak self] in
                self?.log(level, message, category: .device)
            }
        }
        host.onBridgeStateChanged = { [weak self] ready in
            Task { @MainActor [weak self] in
                self?.bridgeReady = ready
                if ready { self?.refreshProbe() }
            }
        }
        // Python 解释器与宿主桥内部日志只进「设备事件」。官方核心日志走 bridge.log → onLogLine。
        PythonLogSink.install { [weak self] level, message in
            Task { @MainActor [weak self] in
                let tag: String
                switch level {
                case 2: tag = "ERROR"
                case 1: tag = "WARN"
                default: tag = "INFO"
                }
                self?.log(tag, message, category: .device)
            }
        }

        _ = official
        official.onLogLine = { [weak self] line in
            if Thread.isMainThread {
                self?.appendLine(line)
            } else {
                DispatchQueue.main.async { [weak self] in
                    self?.appendLine(line)
                }
            }
        }

        applyScreenAwake()
        log("INFO", "三月七小助手已启动（网页云游戏模式）", category: .app)
    }

    func applyScreenAwake() {
        UIApplication.shared.isIdleTimerDisabled = keepScreenAwake
    }

    func appendLine(_ line: LogLine) {
        logs.append(line)
        if logs.count > 3000 {
            logs.removeFirst(logs.count - 3000)
        }
        logWriter.append(line)
    }

    func log(_ level: String, _ message: String, category: LogCategory = .app, heading: Bool = false) {
        let line = LogLine(time: Date(), level: LogLevel.parse(level), category: category, message: message, heading: heading)
        if Thread.isMainThread {
            appendLine(line)
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.appendLine(line)
            }
        }
    }

    func clearLogs() {
        logs.removeAll()
        logWriter.clearFile()
    }

    func startTask(_ task: OfficialTask) {
        if official.isBusy {
            log("WARN", "已有任务正在运行（\(official.selectedTask.title)），请先停止本轮。", category: .app)
            return
        }
        official.select(task)
        guard official.selectedTask == task else { return }
        clearLogs()
        official.start()
        // 首页开始任务时顺带展开画面，方便看登录与排队情况；在其它页开启时不打断阅读。
        if tab == .home {
            // liveState 由 ContentView 控制，这里只切 tab 状态不强制弹窗
        }
    }

    func stopTask() { official.stop() }
    func pauseTask() { official.pause() }
    func resumeTask() { official.resume() }

    func refreshProbe() {
        Task { @MainActor in
            guard bridgeReady else { return }
            if let probe = try? await host.probe(), probe.ok {
                if let logged = probe.loggedIn {
                    self.cloudLoggedIn = logged
                }
            }
        }
    }

    func recheckWebView() {
        guard !webChecking else { return }
        webChecking = true
        webStatusOverride = nil
        Task { @MainActor in
            defer { webChecking = false }
            do {
                try await host.ensureBridge(timeoutMs: 15_000)
                bridgeReady = true
                if let probe = try? await host.probe(), probe.ok {
                    cloudLoggedIn = probe.loggedIn
                    webStatusOverride = probe.summary
                }
                log("INFO", "网页桥接重新检查通过", category: .device)
            } catch {
                bridgeReady = false
                webStatusOverride = "尚未连接，请在下方画面中登录或刷新网页"
                log("WARN", "网页桥接检查未通过：\(error.localizedDescription)", category: .device)
            }
        }
    }

    func openLoginPage() {
        host.loadLogin()
    }

    func openGamePage() {
        host.loadGame()
    }

    func logoutCloud() {
        Task { @MainActor in
            await host.clearLoginData()
            cloudLoggedIn = false
            host.loadLogin()
            log("INFO", "已清除登录缓存并打开登录页，请重新扫码登录", category: .app)
        }
    }

    func plainLogsText() -> String {
        logs.map(\.exportText).joined(separator: "\n")
    }

    func exportPlainLogFile() throws -> URL {
        try logWriter.exportFile()
    }

    func exportFeedbackFile() throws -> URL {
        try logWriter.exportDiagnosticFile(header: diagnosticHeader())
    }

    func diagnosticHeader() -> String {
        let info = Bundle.main.infoDictionary ?? [:]
        let ver = info["CFBundleShortVersionString"] as? String ?? "dev"
        let build = info["CFBundleVersion"] as? String ?? "?"
        let os = ProcessInfo.processInfo.operatingSystemVersionString
        var lines: [String] = []
        lines.append("三月七小助手 iOS · 诊断信息")
        lines.append("app_version=\(ver) (\(build))")
        lines.append("device=\(UIDevice.current.model)")
        lines.append("system=\(UIDevice.current.systemName) \(UIDevice.current.systemVersion) (\(os))")
        lines.append("run_mode=webview_cloud, webview_provider=WKWebView")
        lines.append("bridge_version=\(host.bridgeVersion ?? "unknown"), bridge_ready=\(bridgeReady)")
        lines.append("cloud_logged_in=\(cloudLoggedIn.map { $0 ? "true" : "false" } ?? "unknown")")
        lines.append("selected_task=\(official.selectedTask.rawValue), phase=\(official.phase.rawValue)")
        lines.append("runtime_quarantined=\(official.runtimeQuarantined)")
        if !official.summary.isEmpty { lines.append("summary=\(official.summary)") }
        if let err = official.errorMessage { lines.append("last_error=\(err)") }
        lines.append("core_settings_count=\(official.configuration.count)")
        return lines.joined(separator: "\n")
    }
}

// MARK: - WKWebView 挂载（makeUIView 前先把 webView 从旧容器摘下，避免同一实例两处挂载冲突）

@MainActor
struct CloudWebView: UIViewRepresentable {
    let webView: WKWebView

    func makeUIView(context: Context) -> WKWebView {
        if webView.superview != nil {
            webView.removeFromSuperview()
        }
        webView.isOpaque = false
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

// MARK: - 官方组件库（ui/Components.kt 的 SwiftUI 对应）

struct ScreenTitle: View {
    let title: String
    var subtitle: String? = nil
    @Environment(\.m7Palette) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.system(size: 22, weight: .bold))
                .foregroundStyle(theme.onSurface)
            if let subtitle = subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(.system(size: 13))
                    .foregroundStyle(theme.onSurfaceVariant)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, 12)
        .padding(.bottom, 12)
    }
}

struct SectionLabel: View {
    let text: String
    var trailing: String? = nil
    @Environment(\.m7Palette) private var theme

    var body: some View {
        HStack(alignment: .lastTextBaseline) {
            Text(text)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(theme.primary)
            Spacer(minLength: 8)
            if let trailing = trailing, !trailing.isEmpty {
                Text(trailing)
                    .font(.system(size: 11))
                    .foregroundStyle(theme.onSurfaceVariant)
            }
        }
        .padding(.horizontal, 4)
        .padding(.top, 18)
        .padding(.bottom, 8)
    }
}

struct OfficialSegmented: View {
    let options: [String]
    let selected: Int
    let onSelect: (Int) -> Void

    @Environment(\.m7Palette) private var theme

    var body: some View {
        HStack(spacing: 0) {
            ForEach(Array(options.enumerated()), id: \.offset) { index, title in
                let isSelected = index == selected
                Button {
                    onSelect(index)
                } label: {
                    Text(title)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(isSelected ? theme.onPrimary : theme.onSurfaceVariant)
                        .frame(maxWidth: .infinity)
                        .frame(minHeight: 40)
                        .background(Capsule().fill(isSelected ? theme.primary : Color.clear))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(4)
        .background(Capsule().fill(theme.surfaceContainerHigh))
    }
}

struct IconBadge: View {
    let symbol: String
    var tone: Tone = .active
    var size: CGFloat = 40

    @Environment(\.m7Palette) private var theme

    var body: some View {
        ZStack {
            Circle().fill(tone.container(in: theme))
            Image(systemName: symbol)
                .font(.system(size: size * 0.48, weight: .semibold))
                .foregroundStyle(tone.content(in: theme))
        }
        .frame(width: size, height: size)
    }
}

struct BrandBadge: View {
    enum Kind { case pink, neutral, green }
    let text: String
    var kind: Kind = .pink

    @Environment(\.m7Palette) private var theme

    var body: some View {
        HStack(spacing: 4) {
            if kind == .green {
                Circle().fill(theme.success).frame(width: 5, height: 5)
            }
            Text(text)
                .font(.system(size: 10, weight: .semibold))
        }
        .foregroundStyle(foreground)
        .padding(.horizontal, 8)
        .padding(.vertical, 2)
        .background(Capsule().fill(backgroundColor))
    }

    private var backgroundColor: Color {
        switch kind {
        case .pink: return theme.primaryContainer
        case .neutral: return theme.surfaceVariant
        case .green: return theme.successContainer
        }
    }

    private var foreground: Color {
        switch kind {
        case .pink: return theme.primary
        case .neutral: return theme.onSurfaceVariant
        case .green: return theme.success
        }
    }
}

struct M7Row<Trailing: View>: View {
    let symbol: String?
    let iconTone: Tone
    let title: String
    let value: String?
    let badges: [BrandBadge]
    let summary: String?
    let trailing: Trailing

    @Environment(\.m7Palette) private var theme

    init(symbol: String? = nil, iconTone: Tone = .active, title: String, value: String? = nil,
         badges: [BrandBadge] = [], summary: String? = nil, @ViewBuilder trailing: () -> Trailing) {
        self.symbol = symbol
        self.iconTone = iconTone
        self.title = title
        self.value = value
        self.badges = badges
        self.summary = summary
        self.trailing = trailing()
    }

    var body: some View {
        HStack(spacing: symbol == nil ? 8 : 14) {
            if let symbol = symbol {
                IconBadge(symbol: symbol, tone: iconTone, size: 40)
            }
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(title)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(theme.onSurface)
                        .fixedSize(horizontal: false, vertical: true)
                    ForEach(Array(badges.enumerated()), id: \.offset) { _, badge in
                        badge
                    }
                }
                if let value = value, !value.isEmpty {
                    Text(value)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(theme.primary)
                }
                if let summary = summary, !summary.isEmpty {
                    Text(summary)
                        .font(.system(size: 12))
                        .foregroundStyle(theme.onSurfaceVariant)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 6)
            trailing
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(minHeight: 64)
        .contentShape(Rectangle())
    }
}

extension M7Row where Trailing == EmptyView {
    init(symbol: String? = nil, iconTone: Tone = .active, title: String, value: String? = nil,
         badges: [BrandBadge] = [], summary: String? = nil) {
        self.init(symbol: symbol, iconTone: iconTone, title: title, value: value,
                  badges: badges, summary: summary, trailing: { EmptyView() })
    }
}

struct RowDivider: View {
    @Environment(\.m7Palette) private var theme
    var body: some View {
        Rectangle()
            .fill(theme.outlineVariant)
            .frame(height: 1)
            .padding(.horizontal, 16)
    }
}

struct BrandSwitch: View {
    @Binding var isOn: Bool
    @Environment(\.m7Palette) private var theme

    var body: some View {
        Button {
            isOn.toggle()
        } label: {
            ZStack(alignment: isOn ? .trailing : .leading) {
                Capsule()
                    .fill(isOn ? theme.primary : theme.surfaceContainerHigh)
                    .overlay(Capsule().stroke(isOn ? Color.clear : theme.outline, lineWidth: 2))
                    .frame(width: 52, height: 32)
                Circle()
                    .fill(isOn ? theme.onPrimary : theme.outline)
                    .frame(width: isOn ? 22 : 16, height: isOn ? 22 : 16)
                    .padding(.horizontal, 5)
            }
            .frame(width: 52, height: 32)
        }
        .buttonStyle(.plain)
        .animation(.easeInOut(duration: 0.18), value: isOn)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}

struct ChevronIcon: View {
    @Environment(\.m7Palette) private var theme
    var body: some View {
        Image(systemName: "chevron.right")
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(theme.outline)
    }
}

// MARK: - 根视图

@MainActor
struct ContentView: View {
    @StateObject private var state = AppState()
    @Environment(\.colorScheme) private var systemScheme
    @Environment(\.scenePhase) private var scenePhase

    @AppStorage("m7_theme_mode") private var themeModeRaw: String = ThemeMode.system.rawValue

    @State private var route: DetailRoute?
    @State private var liveState: LivePanelState = .none
    @State private var showLogoutConfirm = false
    @State private var feedbackSheetPresented = false

    private var themeMode: ThemeMode { ThemeMode(rawValue: themeModeRaw) ?? .system }

    private var resolvedDark: Bool {
        switch themeMode {
        case .system: return systemScheme == .dark
        case .light: return false
        case .dark: return true
        }
    }

    private var theme: M7Palette { M7Palette.make(dark: resolvedDark) }

    var body: some View {
        NavigationView {
            rootStack
                .navigationBarHidden(true)
        }
        .navigationViewStyle(.stack)
        .environment(\.m7Palette, theme)
        .preferredColorScheme(themeMode.preferredColorScheme)
        .accentColor(theme.primary)
        .sheet(isPresented: $feedbackSheetPresented) {
            FeedbackSheetView(
                state: state,
                coordinator: state.official,
                onOpenFAQ: { code in
                    feedbackSheetPresented = false
                    state.logSegment = 1
                    state.faqHighlightCode = code
                    state.tab = .logs
                }
            )
        }
        .confirmationDialog("退出云·星穹铁道登录？", isPresented: $showLogoutConfirm, titleVisibility: .visible) {
            Button("退出登录并重新登录", role: .destructive) {
                state.logoutCloud()
                liveState = .inline
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("会清除当前网页登录数据，并打开新的扫码登录页面。")
        }
        .onChange(of: scenePhase) { phase in
            switch phase {
            case .background:
                state.official.didEnterBackground()
                UIApplication.shared.isIdleTimerDisabled = false
            case .active:
                state.official.didEnterForeground()
                state.applyScreenAwake()
                if state.bridgeReady { state.refreshProbe() }
            default:
                break
            }
        }
        .onChange(of: liveState) { _ in
            // WebView 重新挂载后若桥掉了，后台补一次检查，不打扰主界面。
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                if state.bridgeReady { state.refreshProbe() }
            }
        }
    }

    // MARK: 主体与常驻 WebView 挂载

    private var rootStack: some View {
        ZStack {
            VStack(spacing: 0) {
                if liveState == .inline {
                    inlineLivePanel
                }
                ZStack {
                    if liveState == .none {
                        // 隐藏但不脱离窗口树的停靠位置：window != nil，Python 不会误判后台，
                        // 被上方不透明背景挡住，用户完全看不见也摸不到。
                        CloudWebView(webView: state.host.webView)
                            .frame(width: 360, height: 200)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                    tabContent
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(theme.background)
                        .zIndex(1)
                }
                bottomTabBar
            }
            .background(theme.background)

            if liveState == .full {
                fullLiveOverlay
            }

            navigationLinkLayer
        }
        .background(theme.background.ignoresSafeArea())
    }

    @ViewBuilder
    private var tabContent: some View {
        switch state.tab {
        case .home:
            HomeScreenView(
                state: state,
                coordinator: state.official,
                onOpenTasks: { state.tab = .tasks },
                onSelectTask: { task in openTaskDetail(task) },
                onStartHome: { state.startTask(state.homeTask); if liveState == .none { liveState = .inline } },
                onStop: { state.stopTask() },
                onPause: { state.pauseTask() },
                onResume: { state.resumeTask() },
                onShowGame: { state.openGamePage(); liveState = .inline },
                onLogin: { state.openLoginPage(); liveState = .inline },
                onLogout: { showLogoutConfirm = true }
            )
        case .tasks:
            OfficialTasksView(
                coordinator: state.official,
                homeTask: state.homeTask,
                onSelectTask: { task in openTaskDetail(task) },
                onOpenChallengeHub: { route = .challengeHub }
            )
        case .logs:
            LogsScreenView(
                state: state,
                coordinator: state.official,
                onOpenFeedback: { presentFeedbackSheet() }
            )
        case .settings:
            SettingsScreenView(
                state: state,
                coordinator: state.official,
                themeModeRaw: $themeModeRaw,
                onShowGame: { state.openGamePage(); liveState = .inline },
                onLogin: { state.openLoginPage(); liveState = .inline },
                onLogout: { showLogoutConfirm = true },
                onOpenLogs: { state.tab = .logs },
                onOpenFeedback: { presentFeedbackSheet() }
            )
        }
    }

    // 顶层统一托管反馈弹窗：日志页「反馈」与常见问题「上报问题」共用同一入口。
    private func presentFeedbackSheet() {
        feedbackSheetPresented = true
    }

    private var bottomTabBar: some View {
        VStack(spacing: 0) {
            Rectangle().fill(theme.outlineVariant).frame(height: 0.5)
            HStack(spacing: 0) {
                ForEach(M7Tab.allCases) { item in
                    let selected = state.tab == item
                    Button {
                        state.tab = item
                    } label: {
                        VStack(spacing: 4) {
                            ZStack {
                                Capsule()
                                    .fill(selected ? theme.primaryContainer : Color.clear)
                                    .frame(width: 58, height: 28)
                                Image(systemName: item.icon)
                                    .font(.system(size: 19))
                                    .foregroundStyle(selected ? theme.primary : theme.onSurfaceVariant)
                            }
                            .frame(height: 28)
                            Text(item.title)
                                .font(.system(size: 12, weight: selected ? .semibold : .regular))
                                .foregroundStyle(selected ? theme.primary : theme.onSurfaceVariant)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.top, 6)
                        .padding(.bottom, 4)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.bottom, 2)
        }
        .background(theme.surfaceContainerLow.ignoresSafeArea(edges: .bottom))
    }

    // MARK: WebView 三态（inline 顶栏 / full 全屏 / none 停靠）

    private var inlineLivePanel: some View {
        PanelBox {
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    Circle()
                        .fill(state.bridgeReady ? theme.success : theme.warning)
                        .frame(width: 8, height: 8)
                    Text(state.bridgeReady ? "云·星穹铁道 · 已连接" : "云·星穹铁道 · 加载中")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(theme.onSurface)
                    Spacer(minLength: 4)
                    Button {
                        state.host.reload()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(theme.primary)
                            .frame(width: 28, height: 28)
                    }
                    .buttonStyle(.plain)
                    Button("全屏") {
                        liveState = .full
                    }
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(theme.primary)
                    Button("收起") {
                        liveState = .none
                    }
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(theme.onSurfaceVariant)
                }
                .padding(.horizontal, 14)
                .frame(height: 42)

                CloudWebView(webView: state.host.webView)
                    .aspectRatio(16.0 / 9.0, contentMode: .fit)
                    .frame(maxWidth: .infinity)
                    .background(Color.black)
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 6)
        .padding(.bottom, 6)
        .background(theme.background)
    }

    private var fullLiveOverlay: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Button {
                    liveState = .none
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "chevron.down")
                        Text("收起")
                    }
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(theme.primary)
                }
                .buttonStyle(.plain)
                Spacer()
                Text("云·星穹铁道")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(theme.onSurface)
                Spacer()
                Button("竖屏登录") { state.openLoginPage() }
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(theme.primary)
                Button("游戏画面") { state.openGamePage() }
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(theme.primary)
            }
            .padding(.horizontal, 14)
            .frame(height: 50)
            .background(theme.surfaceContainerLow)

            CloudWebView(webView: state.host.webView)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black)
        }
        .background(theme.background.ignoresSafeArea())
        .zIndex(50)
    }

    // MARK: 路由跳转与反馈 Sheet

    private var navigationLinkLayer: some View {
        ZStack {
            NavigationLink(
                destination: Group {
                    if let route = route {
                        destinationView(for: route)
                            .navigationBarHidden(true)
                    } else {
                        Color.clear.navigationBarHidden(true)
                    }
                },
                isActive: Binding(
                    get: { route != nil },
                    set: { newValue in if !newValue { route = nil } }
                ),
                label: { EmptyView() }
            )
            .frame(width: 0, height: 0)
            .opacity(0)
        }
        .frame(width: 0, height: 0)
        .allowsHitTesting(false)
    }

    private func openTaskDetail(_ task: OfficialTask) {
        state.official.select(task)
        route = .task(task)
    }

    @ViewBuilder
    private func destinationView(for route: DetailRoute) -> some View {
        switch route {
        case .task(let task):
            detailShell(title: task.title) {
                OfficialTaskDetailView(
                    coordinator: state.official,
                    task: task,
                    isHomeTask: state.homeTask == task,
                    onSetHomeTask: { state.homeTask = task },
                    onStart: { t in state.startTask(t) },
                    onStop: { state.stopTask() },
                    onPause: { state.pauseTask() },
                    onResume: { state.resumeTask() },
                    onShowLive: {
                        self.route = nil
                        liveState = .inline
                        state.tab = .home
                    }
                )
            }
        case .challengeHub:
            detailShell(title: "逐光捡金") {
                ChallengeHubView(coordinator: state.official, onSelect: { t in
                    state.official.select(t)
                    self.route = .task(t)
                })
            }
        }
    }

    private func detailShell<Content: View>(title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Button { route = nil } label: {
                    HStack(spacing: 2) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 17, weight: .semibold))
                        Text("返回")
                            .font(.system(size: 16))
                    }
                    .foregroundStyle(theme.primary)
                }
                .buttonStyle(.plain)
                Text(title)
                    .font(.system(size: 18, weight: .bold))
                    .foregroundStyle(theme.onSurface)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(theme.background)

            content()
        }
        .background(theme.background)
        .navigationBarHidden(true)
    }
}

// MARK: - 首页（对齐截图 5）

@MainActor
struct HomeScreenView: View {
    @ObservedObject var state: AppState
    @ObservedObject var coordinator: TaskCoordinator
    let onOpenTasks: () -> Void
    let onSelectTask: (OfficialTask) -> Void
    let onStartHome: () -> Void
    let onStop: () -> Void
    let onPause: () -> Void
    let onResume: () -> Void
    let onShowGame: () -> Void
    let onLogin: () -> Void
    let onLogout: () -> Void

    @Environment(\.m7Palette) private var theme
    @State private var showHomeTaskPicker = false

    var body: some View {
        VStack(spacing: 0) {
            brandHeader
            ScrollView {
                VStack(spacing: 12) {
                    heroCard
                    dreamlandCard
                    doubleCardsRow
                    accountCard
                    notices
                }
                .padding(.horizontal, 16)
                .padding(.top, 4)
                .padding(.bottom, 14)
            }
            .background(theme.background)
            actionArea
        }
        .background(theme.background)
        .confirmationDialog("选择首页默认任务", isPresented: $showHomeTaskPicker, titleVisibility: .visible) {
            ForEach([OfficialTask.routine, .main, .daily, .power, .redeem, .currencyWars, .divergent], id: \.rawValue) { t in
                Button(t.title) { state.homeTask = t }
            }
            Button("取消", role: .cancel) {}
        }
    }

    private var brandHeader: some View {
        HStack(spacing: 10) {
            Image("brand_logo")
                .resizable()
                .scaledToFit()
                .frame(width: 34, height: 34)
                .clipShape(RoundedRectangle(cornerRadius: 9))
            Text("三月七小助手")
                .font(.system(size: 20, weight: .bold))
                .foregroundStyle(theme.onSurface)
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 10)
        .background(theme.background)
    }

    private var heroCard: some View {
        ZStack {
            LinearGradient(colors: [theme.heroStart, theme.heroEnd], startPoint: .topLeading, endPoint: .bottomTrailing)
            HStack(alignment: .center, spacing: 6) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 4) {
                        Image(systemName: heroBadgeIcon)
                            .font(.system(size: 11))
                        Text(heroBadgeText)
                            .font(.system(size: 12, weight: .medium))
                    }
                    .foregroundStyle(theme.isDark ? theme.primary : theme.onSurface)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(Capsule().fill(theme.isDark ? Color.black.opacity(0.38) : Color.white.opacity(0.75)))

                    Text(heroTitle)
                        .font(.system(size: 22, weight: .bold))
                        .foregroundStyle(theme.isDark ? Color.white : theme.onSurface)
                    Text(heroSubtitle)
                        .font(.system(size: 12.5))
                        .foregroundStyle(theme.isDark ? Color(hex: 0xD3BFC8) : theme.onSurfaceVariant)
                        .lineSpacing(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Image(theme.isDark ? "christmas_dark" : "christmas_light")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 102, height: 116)
                    .allowsHitTesting(false)
            }
            .padding(16)
        }
        .clipShape(RoundedRectangle(cornerRadius: 22))
        .overlay(RoundedRectangle(cornerRadius: 22).stroke(theme.outlineVariant.opacity(0.6), lineWidth: 1))
    }

    private var heroBadgeIcon: String {
        switch coordinator.phase {
        case .running, .preparing, .waitingForGame, .cleaning: return "circle.fill"
        case .paused: return "pause.circle.fill"
        case .succeeded: return "checkmark.circle.fill"
        case .failed: return "exclamationmark.circle.fill"
        default: return "info.circle.fill"
        }
    }

    private var heroBadgeText: String {
        switch coordinator.phase {
        case .running: return "运行中"
        case .preparing: return "准备中"
        case .waitingForGame: return "连接云游戏"
        case .cleaning: return "收尾中"
        case .paused: return "已暂停"
        case .stopping: return "正在停止"
        case .succeeded: return "已完成"
        case .failed: return "未完成"
        case .stopped: return "已停止"
        case .idle: return "已停止"
        }
    }

    private var heroTitle: String {
        switch coordinator.phase {
        case .running, .preparing, .waitingForGame, .cleaning: return "正在运行"
        case .paused: return "任务已暂停"
        case .stopping: return "正在停止"
        case .succeeded: return "本轮已完成"
        case .failed: return "任务未完成"
        case .stopped: return "已停止"
        case .idle: return state.bridgeReady ? "准备就绪" : "已停止"
        }
    }

    private var heroSubtitle: String {
        switch coordinator.phase {
        case .running, .preparing, .waitingForGame, .cleaning, .stopping:
            return coordinator.summary.isEmpty ? "正在执行「\(coordinator.selectedTask.title)」。" : coordinator.summary
        case .paused:
            return coordinator.summary.isEmpty ? "脚本已暂停，点下方「继续」恢复。" : coordinator.summary
        case .succeeded:
            return coordinator.summary.isEmpty ? "本轮已顺利完成。" : coordinator.summary
        case .failed:
            if let err = coordinator.errorMessage, !err.isEmpty { return err }
            return coordinator.summary.isEmpty ? "本轮没有做完，去「日志」查看原因。" : coordinator.summary
        case .stopped:
            return "本轮已停止，可以重新开始。"
        case .idle:
            return state.bridgeReady ? "已连接网页版，可以开始。" : "本轮已停止，可以重新开始。"
        }
    }

    private var dreamlandCard: some View {
        Button { onSelectTask(.dreamland) } label: {
            PanelBox {
                M7Row(symbol: "waveform", iconTone: .active, title: "二相乐园游梦记",
                      badges: [BrandBadge(text: "限时", kind: .pink)],
                      summary: "推剧情、打无尽，做完自动领奖") {
                    ChevronIcon()
                }
            }
        }
        .buttonStyle(.plain)
    }

    private var doubleCardsRow: some View {
        HStack(spacing: 12) {
            Button(action: onShowGame) {
                PanelBox(padding: 14) {
                    VStack(alignment: .leading, spacing: 5) {
                        HStack {
                            IconBadge(symbol: "globe", tone: .success, size: 36)
                            Spacer()
                            ChevronIcon()
                        }
                        Text("用哪个游戏")
                            .font(.system(size: 12))
                            .foregroundStyle(theme.onSurfaceVariant)
                        Text("网页版")
                            .font(.system(size: 20, weight: .bold))
                            .foregroundStyle(theme.onSurface)
                        Text(state.bridgeReady ? "可以开始" : "点按查看/连接")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(state.bridgeReady ? theme.success : theme.primary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .buttonStyle(.plain)

            Button { showHomeTaskPicker = true } label: {
                PanelBox(padding: 14) {
                    VStack(alignment: .leading, spacing: 5) {
                        HStack {
                            IconBadge(symbol: "list.bullet", tone: .active, size: 36)
                            Spacer()
                            ChevronIcon()
                        }
                        Text("首页任务")
                            .font(.system(size: 12))
                            .foregroundStyle(theme.onSurfaceVariant)
                        Text(state.homeTask.title)
                            .font(.system(size: 20, weight: .bold))
                            .foregroundStyle(theme.onSurface)
                        Text("点按更换")
                            .font(.system(size: 12))
                            .foregroundStyle(theme.onSurfaceVariant)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .buttonStyle(.plain)
        }
    }

    private var accountCard: some View {
        let loggedIn = state.cloudLoggedIn == true
        return PanelBox {
            M7Row(symbol: "person.circle.fill", iconTone: loggedIn ? .success : .active,
                  title: "云·星穹铁道账号",
                  summary: loggedIn ? "已登录，可退出或换号" : "未登录或待确认，点右侧去登录") {
                Button(loggedIn ? "退出登录" : "去登录") {
                    if loggedIn { onLogout() } else { onLogin() }
                }
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(theme.primary)
                .buttonStyle(.plain)
            }
        }
    }

    private var notices: some View {
        VStack(spacing: 10) {
            PanelBox(padding: 12) {
                NoticeText(text: "网页版会用掉云·星穹铁道的时长，人多时要排队。切走或锁屏后任务会暂停，离开超过 3 分钟会自动结束本轮并退出云游戏。")
            }
            PanelBox(padding: 12) {
                NoticeText(text: "iOS 移植版还在完善，运行中可能遇到异常。遇到问题时，点「日志」页右上角的「反馈」，一键把这一轮的记录导出来。")
            }
            if state.official.runtimeQuarantined {
                PanelBox(padding: 12) {
                    NoticeText(text: "上次停止超时，运行时已隔离。为避免交叉操作，请完全关闭并重新打开小助手。")
                }
            }
        }
    }

    private var actionArea: some View {
        VStack(spacing: 0) {
            if coordinator.isBusy {
                HStack(spacing: 10) {
                    if coordinator.phase == .paused {
                        Button(action: onResume) {
                            Text("继续")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(theme.primary)
                                .frame(width: 64, height: 58)
                                .background(Capsule().fill(theme.card))
                                .overlay(Capsule().stroke(theme.outlineVariant, lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                    } else if coordinator.phase != .stopping && coordinator.phase != .cleaning {
                        Button(action: onPause) {
                            Text("暂停")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(theme.primary)
                                .frame(width: 64, height: 58)
                                .background(Capsule().fill(theme.card))
                                .overlay(Capsule().stroke(theme.outlineVariant, lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                    }
                    Button(action: onStop) {
                        HStack(spacing: 8) {
                            Image(systemName: "stop.fill")
                                .font(.system(size: 14, weight: .bold))
                            Text(coordinator.phase == .stopping ? "正在停止…" : "停止本轮")
                                .font(.system(size: 18, weight: .bold))
                        }
                        .foregroundStyle(theme.inverseOnSurface)
                        .frame(maxWidth: .infinity)
                        .frame(height: 58)
                        .background(Capsule().fill(theme.inverseSurface))
                    }
                    .buttonStyle(.plain)
                    .disabled(coordinator.phase == .stopping)
                }
            } else {
                Button(action: onStartHome) {
                    HStack(spacing: 8) {
                        Image(systemName: "play.fill")
                            .font(.system(size: 15, weight: .bold))
                        Text("开始\(state.homeTask.title)")
                            .font(.system(size: 18, weight: .bold))
                    }
                    .foregroundStyle(theme.onAction)
                    .frame(maxWidth: .infinity)
                    .frame(height: 58)
                    .background(
                        Capsule().fill(LinearGradient(colors: [theme.actionStart, theme.actionEnd], startPoint: .leading, endPoint: .trailing))
                    )
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 6)
        .padding(.bottom, 10)
        .background(theme.background)
    }
}

// MARK: - 日志页（对齐截图 2 与 3：运行日志 / 常见问题）

private enum LogFilter: String, CaseIterable {
    case all, info, warning, error

    var label: String {
        switch self {
        case .all: return "全部"
        case .info: return "信息"
        case .warning: return "警告"
        case .error: return "错误"
        }
    }

    func matches(_ line: LogLine) -> Bool {
        switch self {
        case .all: return true
        case .info: return line.level == .info || line.level == .debug
        case .warning: return line.level == .warning
        case .error: return line.level == .error
        }
    }
}

@MainActor
struct LogsScreenView: View {
    @ObservedObject var state: AppState
    @ObservedObject var coordinator: TaskCoordinator
    let onOpenFeedback: () -> Void

    @Environment(\.m7Palette) private var theme
    @State private var filter: LogFilter = .all
    @State private var query = ""
    @State private var showDevice = false
    @State private var stickToBottom = true
    @State private var expandedIDs: Set<UUID> = []
    @State private var openFAQCode: String?
    @State private var bannerDismissed = false

    private static let bottomAnchorID = "m7_log_bottom_anchor"

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("日志")
                    .font(.system(size: 22, weight: .bold))
                    .foregroundStyle(theme.onSurface)
                Spacer()
                Button(action: onOpenFeedback) {
                    HStack(spacing: 5) {
                        Image(systemName: "text.bubble")
                            .font(.system(size: 12))
                        Text("反馈")
                            .font(.system(size: 14, weight: .semibold))
                    }
                    .foregroundStyle(theme.primary)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 7)
                    .overlay(Capsule().stroke(theme.outline, lineWidth: 1.2))
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 12)

            OfficialSegmented(options: ["运行日志", "常见问题"], selected: state.logSegment) { index in
                state.logSegment = index
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 10)

            if state.logSegment == 0 {
                runLogView
            } else {
                faqView
            }
        }
        .background(theme.background)
        .onChange(of: coordinator.errorMessage) { _ in
            bannerDismissed = false
        }
        .onChange(of: state.faqHighlightCode) { code in
            if let code = code {
                state.logSegment = 1
                openFAQCode = code
                state.faqHighlightCode = nil
            }
        }
        .onAppear {
            if let code = state.faqHighlightCode {
                state.logSegment = 1
                openFAQCode = code
                state.faqHighlightCode = nil
            }
        }
    }

    // MARK: 运行日志

    private var categoryFiltered: [LogLine] {
        let base = showDevice ? state.logs : state.logs.filter { $0.category != .device }
        if query.isEmpty { return base }
        return base.filter { $0.message.localizedCaseInsensitiveContains(query) }
    }

    private func countFor(_ f: LogFilter) -> Int {
        categoryFiltered.filter { f.matches($0) }.count
    }

    private var visibleLines: [LogLine] {
        Array(categoryFiltered.filter { filter.matches($0) }.suffix(200))
    }

    private var runLogView: some View {
        VStack(spacing: 10) {
            if let err = coordinator.errorMessage, !err.isEmpty, !bannerDismissed,
               coordinator.phase == .failed || coordinator.phase == .paused || coordinator.phase == .stopped {
                noticeBanner(err)
            }
            filterChipsRow
            searchRow

            PanelBox {
                VStack(spacing: 0) {
                    ScrollViewReader { proxy in
                        ZStack(alignment: .bottomTrailing) {
                            ScrollView {
                                LazyVStack(alignment: .leading, spacing: 0) {
                                    if visibleLines.isEmpty {
                                        Text(state.logs.isEmpty ? "还没有日志，去首页点「开始」运行一轮试试。" : "当前筛选条件下没有日志。")
                                            .font(.system(size: 13))
                                            .foregroundStyle(theme.onSurfaceVariant)
                                            .frame(maxWidth: .infinity, alignment: .center)
                                            .padding(32)
                                    } else {
                                        ForEach(visibleLines) { line in
                                            logRow(line)
                                                .id(line.id)
                                        }
                                    }
                                    Color.clear
                                        .frame(height: 1)
                                        .id(Self.bottomAnchorID)
                                }
                            }
                            if !stickToBottom {
                                Button {
                                    withAnimation { proxy.scrollTo(Self.bottomAnchorID, anchor: .bottom) }
                                    stickToBottom = true
                                } label: {
                                    Image(systemName: "arrow.down")
                                        .font(.system(size: 14, weight: .bold))
                                        .foregroundStyle(theme.onPrimary)
                                        .frame(width: 36, height: 36)
                                        .background(Circle().fill(theme.primary))
                                        .shadow(radius: 3, y: 1)
                                }
                                .buttonStyle(.plain)
                                .padding(12)
                            }
                        }
                        .onChange(of: state.logs.count) { _ in
                            if stickToBottom {
                                DispatchQueue.main.async {
                                    proxy.scrollTo(Self.bottomAnchorID, anchor: .bottom)
                                }
                            }
                        }
                        .onAppear {
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                                proxy.scrollTo(Self.bottomAnchorID, anchor: .bottom)
                            }
                        }
                    }

                    Text("这里显示本轮最近 200 条运行日志，点「反馈」上报或打包时还会带上诊断详情")
                        .font(.system(size: 10.5))
                        .foregroundStyle(theme.onSurfaceVariant.opacity(0.85))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 10)
                        .frame(maxWidth: .infinity)
                }
            }
            .frame(maxHeight: .infinity)
            .padding(.horizontal, 16)
            .padding(.bottom, 8)
        }
        .background(theme.background)
    }

    private func noticeBanner(_ error: String) -> some View {
        let rec = FAQBank.recommend(logs: state.logs, errorMessage: error)
        return PanelBox(padding: 12) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 14))
                    .foregroundStyle(theme.warning)
                    .padding(.top, 1)
                VStack(alignment: .leading, spacing: 4) {
                    Text(rec.explanation)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(theme.onSurface)
                        .fixedSize(horizontal: false, vertical: true)
                    if let item = rec.item {
                        Button("查看「\(item.title)」处理方法") {
                            openFAQCode = item.code
                            state.logSegment = 1
                        }
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(theme.primary)
                        .buttonStyle(.plain)
                    }
                }
                Spacer(minLength: 4)
                Button { bannerDismissed = true } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(theme.onSurfaceVariant)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 16)
    }

    private var filterChipsRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(LogFilter.allCases, id: \.rawValue) { f in
                    let selected = filter == f
                    Button {
                        filter = f
                    } label: {
                        Text("\(f.label) \(countFor(f))")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(selected ? theme.primary : theme.onSurfaceVariant)
                            .padding(.horizontal, 14)
                            .frame(height: 34)
                            .background(Capsule().fill(selected ? theme.primaryContainer : theme.surfaceContainerHigh))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16)
        }
    }

    private var searchRow: some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 13))
                    .foregroundStyle(theme.onSurfaceVariant)
                TextField("搜索日志内容", text: $query)
                    .font(.system(size: 14))
                    .foregroundStyle(theme.onSurface)
                    .autocapitalization(.none)
                    .disableAutocorrection(true)
                if !query.isEmpty {
                    Button { query = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 14))
                            .foregroundStyle(theme.onSurfaceVariant)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 14)
            .frame(height: 40)
            .background(Capsule().fill(theme.surfaceContainerHigh))

            Button {
                showDevice.toggle()
            } label: {
                Text("设备事件")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(showDevice ? theme.primary : theme.onSurface)
                    .padding(.horizontal, 16)
                    .frame(height: 40)
                    .background(Capsule().fill(showDevice ? theme.primaryContainer : theme.surfaceContainerHigh))
                    .overlay(Capsule().stroke(showDevice ? theme.primary : theme.outlineVariant, lineWidth: 1))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 16)
    }

    private func logRow(_ line: LogLine) -> some View {
        let isExpanded = expandedIDs.contains(line.id)
        let canExpand = line.message.contains("\n") || line.message.count > 110 || line.previewMessage != line.message
        return Group {
            if line.heading {
                VStack(alignment: .leading, spacing: 6) {
                    Rectangle().fill(theme.primary.opacity(0.35)).frame(height: 1)
                    Text(line.message)
                        .font(.system(size: 12.5, weight: .bold))
                        .foregroundStyle(theme.primary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 14)
                .padding(.top, 8)
                .padding(.bottom, 4)
            } else {
                HStack(alignment: .top, spacing: 10) {
                    Text(line.timeText)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(theme.onSurfaceVariant)
                    Text(isExpanded ? line.message : line.previewMessage)
                        .font(.system(size: 12.5))
                        .foregroundStyle(logColor(line.level))
                        .lineLimit(isExpanded ? nil : 4)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 5)
                .contentShape(Rectangle())
                .onTapGesture {
                    guard canExpand else { return }
                    if isExpanded { expandedIDs.remove(line.id) } else { expandedIDs.insert(line.id) }
                }
            }
        }
    }

    private func logColor(_ level: LogLevel) -> Color {
        switch level {
        case .info: return theme.onSurface
        case .warning: return theme.warning
        case .error: return theme.error
        case .debug: return theme.onSurfaceVariant
        }
    }

    // MARK: 常见问题（截图 2）

    private var faqView: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    Text("点开对应的问题，按步骤处理后重新开始。仍然不行的话，点最下面的「上报问题」，把这一轮的记录发给我们。")
                        .font(.system(size: 13))
                        .foregroundStyle(theme.onSurfaceVariant)
                        .lineSpacing(3)
                        .padding(.horizontal, 16)
                        .padding(.top, 4)
                        .padding(.bottom, 2)

                    ForEach(FAQBank.commonWebErrors) { item in
                        FAQCardView(item: item, initiallyOpen: openFAQCode == item.code, openCode: openFAQCode)
                            .id(item.id)
                    }

                    PanelBox(padding: 16) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("照着做了还是不行？")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(theme.onSurface)
                            Text("把这一轮的记录上报给我们就行，不用再截图日志。")
                                .font(.system(size: 13))
                                .foregroundStyle(theme.onSurfaceVariant)
                            Button(action: onOpenFeedback) {
                                HStack(spacing: 6) {
                                    Image(systemName: "paperplane.fill")
                                        .font(.system(size: 13))
                                    Text("上报问题")
                                        .font(.system(size: 15, weight: .semibold))
                                }
                                .foregroundStyle(theme.onAction)
                                .padding(.horizontal, 22)
                                .frame(height: 44)
                                .background(Capsule().fill(LinearGradient(colors: [theme.actionStart, theme.actionEnd], startPoint: .leading, endPoint: .trailing)))
                            }
                            .buttonStyle(.plain)
                            .padding(.top, 4)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 24)
            }
            .onAppear {
                if let code = openFAQCode {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                        withAnimation { proxy.scrollTo(code, anchor: .top) }
                    }
                }
            }
        }
        .background(theme.background)
        .frame(maxHeight: .infinity)
    }
}

private struct FAQCardView: View {
    let item: FAQItem
    let initiallyOpen: Bool
    var openCode: String? = nil
    @State private var open: Bool = false
    @State private var initialized = false

    @Environment(\.m7Palette) private var theme

    var body: some View {
        PanelBox {
            VStack(alignment: .leading, spacing: 0) {
                Button {
                    withAnimation(.easeInOut(duration: 0.18)) { open.toggle() }
                } label: {
                    HStack {
                        Text(item.title)
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(theme.onSurface)
                            .multilineTextAlignment(.leading)
                        Spacer(minLength: 8)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(theme.onSurfaceVariant)
                            .rotationEffect(.degrees(open ? 180 : 0))
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 16)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if open {
                    Rectangle().fill(theme.outlineVariant).frame(height: 1).padding(.horizontal, 16)
                    Text(item.advice)
                        .font(.system(size: 13))
                        .foregroundStyle(theme.onSurfaceVariant)
                        .lineSpacing(4)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 14)
                }
            }
        }
        .onAppear {
            if !initialized {
                open = initiallyOpen || (openCode == item.code)
                initialized = true
            }
        }
        .onChange(of: openCode) { newCode in
            if let newCode = newCode, newCode == item.code {
                withAnimation(.easeInOut(duration: 0.18)) { open = true }
            }
        }
    }
}

// MARK: - 设置页（对齐截图 1：游戏 / 网页版 / 外观 / 系统 / 关于）

@MainActor
struct SettingsScreenView: View {
    @ObservedObject var state: AppState
    @ObservedObject var coordinator: TaskCoordinator
    @Binding var themeModeRaw: String
    let onShowGame: () -> Void
    let onLogin: () -> Void
    let onLogout: () -> Void
    let onOpenLogs: () -> Void
    let onOpenFeedback: () -> Void

    @Environment(\.m7Palette) private var theme
    @State private var showQueueDialog = false

    private var themeMode: ThemeMode { ThemeMode(rawValue: themeModeRaw) ?? .system }

    private var appVersionText: String {
        let info = Bundle.main.infoDictionary ?? [:]
        let ver = info["CFBundleShortVersionString"] as? String ?? "dev"
        let build = info["CFBundleVersion"] as? String ?? ""
        return build.isEmpty ? "v\(ver)" : "v\(ver) (\(build))"
    }

    var body: some View {
        VStack(spacing: 0) {
            ScreenTitle(title: "设置")
                .padding(.horizontal, 16)
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    SectionLabel(text: "游戏")
                    PanelBox {
                        VStack(spacing: 0) {
                            Button(action: onShowGame) {
                                M7Row(symbol: "globe", iconTone: .success, title: "用哪个游戏",
                                      summary: state.bridgeReady ? "网页版 · 可以开始" : "网页版 · 点按进入查看") {
                                    ChevronIcon()
                                }
                            }
                            .buttonStyle(.plain)
                            RowDivider()
                            M7Row(symbol: "ticket.fill", iconTone: .active, title: "使用付费时长",
                                  summary: "排队时用星云币时长走快速通道；免费时长用完时也会继续用星云币时长。") {
                                BrandSwitch(isOn: coordinator.binding(for: "cloud_game_use_paid_time"))
                            }
                            RowDivider()
                            Button { showQueueDialog = true } label: {
                                M7Row(symbol: "hourglass", iconTone: .active, title: "最长排队时间",
                                      value: queueValueText, summary: queueSummaryText) {
                                    ChevronIcon()
                                }
                            }
                            .buttonStyle(.plain)
                            RowDivider()
                            M7Row(symbol: "cellularbars", iconTone: .active, title: "允许使用移动数据",
                                  summary: "关闭时，手机用移动数据就不开始，运行中切到移动数据也会停止本轮；打开后照常用流量玩。") {
                                BrandSwitch(isOn: coordinator.binding(for: "cloud_game_use_mobile_data"))
                            }
                        }
                    }

                    SectionLabel(text: "网页版")
                    PanelBox {
                        VStack(spacing: 0) {
                            M7Row(symbol: "globe", iconTone: .success, title: "系统 WebView",
                                  summary: webViewSummary) {
                                Button(state.webChecking ? "检查中…" : "重新检查") {
                                    state.recheckWebView()
                                }
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(theme.primary)
                                .buttonStyle(.plain)
                            }
                            RowDivider()
                            M7Row(symbol: "person.circle.fill", iconTone: state.cloudLoggedIn == true ? .success : .active,
                                  title: "云·星穹铁道账号",
                                  summary: state.cloudLoggedIn == true ? "已登录，可退出或换号" : "未登录或待确认，点右侧登录") {
                                Button(state.cloudLoggedIn == true ? "退出登录" : "去登录") {
                                    if state.cloudLoggedIn == true { onLogout() } else { onLogin() }
                                }
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(theme.primary)
                                .buttonStyle(.plain)
                            }
                            RowDivider()
                            M7Row(symbol: "display", iconTone: .active, title: "兼容模式",
                                  summary: "强制使用兼容性更好的视频解码，减少卡顿、黑屏和加载失败。建议保持开启。") {
                                BrandSwitch(isOn: coordinator.binding(for: "cloud_game_compatible_mode"))
                            }
                        }
                    }

                    SectionLabel(text: "外观")
                    PanelBox(padding: 16) {
                        VStack(spacing: 14) {
                            HStack(spacing: 14) {
                                IconBadge(symbol: "paintpalette", tone: .active, size: 40)
                                Text("主题")
                                    .font(.system(size: 16, weight: .semibold))
                                    .foregroundStyle(theme.onSurface)
                                Spacer()
                            }
                            OfficialSegmented(
                                options: ThemeMode.allCases.map(\.title),
                                selected: ThemeMode.allCases.firstIndex(of: themeMode) ?? 0
                            ) { index in
                                themeModeRaw = ThemeMode.allCases[index].rawValue
                            }
                        }
                    }

                    SectionLabel(text: "系统")
                    PanelBox {
                        VStack(spacing: 0) {
                            Button {
                                if let url = URL(string: UIApplication.openSettingsURLString) {
                                    UIApplication.shared.open(url)
                                }
                            } label: {
                                M7Row(symbol: "battery.75", iconTone: .success, title: "后台运行与省电",
                                      summary: "iOS 切到后台会自动暂停任务（离开超过 3 分钟自动结束本轮），网页版需保持前台亮屏。点此打开系统设置。") {
                                    ChevronIcon()
                                }
                            }
                            .buttonStyle(.plain)
                            RowDivider()
                            M7Row(symbol: "sun.max.fill", iconTone: .active, title: "防止自动锁屏",
                                  summary: "运行时保持屏幕常亮，避免锁屏导致网页暂停。") {
                                BrandSwitch(isOn: $state.keepScreenAwake)
                            }
                        }
                    }

                    SectionLabel(text: "关于")
                    PanelBox {
                        VStack(spacing: 0) {
                            HStack(spacing: 14) {
                                Image("brand_logo")
                                    .resizable()
                                    .scaledToFit()
                                    .frame(width: 48, height: 48)
                                    .clipShape(RoundedRectangle(cornerRadius: 12))
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("三月七小助手")
                                        .font(.system(size: 17, weight: .semibold))
                                        .foregroundStyle(theme.onSurface)
                                    Text("版本 \(appVersionText)")
                                        .font(.system(size: 12))
                                        .foregroundStyle(theme.onSurfaceVariant)
                                }
                                Spacer()
                            }
                            .padding(16)
                            RowDivider()
                            Button {
                                if let url = URL(string: "https://github.com/Zhou-Yujing114514/march7th-ios-experiment") {
                                    UIApplication.shared.open(url)
                                }
                            } label: {
                                M7Row(symbol: "arrow.down.circle", iconTone: .active, title: "应用更新",
                                      summary: "前往 GitHub 仓库查看构建版本与提交记录") {
                                    ChevronIcon()
                                }
                            }
                            .buttonStyle(.plain)
                            RowDivider()
                            Button(action: onOpenLogs) {
                                M7Row(symbol: "doc.text", iconTone: .active, title: "日志与反馈",
                                      summary: "查看运行日志与常见问题，导出诊断记录") {
                                    ChevronIcon()
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 24)
            }
        }
        .background(theme.background)
        .confirmationDialog("最长排队时间", isPresented: $showQueueDialog, titleVisibility: .visible) {
            Button("无限制") { coordinator.intBinding(for: "cloud_game_max_queue_time", range: 0...600).wrappedValue = 0 }
            Button("15 分钟") { coordinator.intBinding(for: "cloud_game_max_queue_time", range: 0...600).wrappedValue = 15 }
            Button("30 分钟") { coordinator.intBinding(for: "cloud_game_max_queue_time", range: 0...600).wrappedValue = 30 }
            Button("60 分钟") { coordinator.intBinding(for: "cloud_game_max_queue_time", range: 0...600).wrappedValue = 60 }
            Button("120 分钟") { coordinator.intBinding(for: "cloud_game_max_queue_time", range: 0...600).wrappedValue = 120 }
            Button("取消", role: .cancel) {}
        }
    }

    private var queueValueText: String {
        let minutes = coordinator.configuration["cloud_game_max_queue_time"]?.intValue ?? 0
        return minutes <= 0 ? "无限制" : "\(minutes) 分钟"
    }

    private var queueSummaryText: String {
        let minutes = coordinator.configuration["cloud_game_max_queue_time"]?.intValue ?? 0
        return minutes <= 0 ? "不限排队时间，一直等到进入游戏或手动停止。" : "排队超过 \(minutes) 分钟还没进游戏就结束本轮。"
    }

    private var webViewSummary: String {
        if let override = state.webStatusOverride, !override.isEmpty {
            return override
        }
        if state.bridgeReady {
            if let ver = state.host.bridgeVersion, !ver.isEmpty {
                return "WKWebView · bridge \(ver) · 可以使用"
            }
            return "WKWebView（随 iOS 更新）· 可以使用"
        }
        return "WKWebView（随 iOS 更新）· 点「重新检查」连接"
    }
}


// MARK: - 反馈与上报 Sheet（替代豆包在日志页堆叠的复制/导出/历史/清空一排按钮）

@MainActor
struct FeedbackSheetView: View {
    @ObservedObject var state: AppState
    @ObservedObject var coordinator: TaskCoordinator
    let onOpenFAQ: (String) -> Void

    @Environment(\.m7Palette) private var theme
    @Environment(\.dismiss) private var dismiss

    @State private var shareItem: ShareItem?
    @State private var copied = false
    @State private var showClearConfirm = false
    @State private var actionError: String?

    var body: some View {
        NavigationView {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    PanelBox(padding: 14) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("这一轮的问题怎么反馈")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(theme.onSurface)
                            Text("点「导出诊断与日志」会生成一个 .log 文件，里面有设备与系统版本、运行模式、网页桥状态、本轮结果和完整日志文件。把这个文件发给开发者即可，不用自己截图。")
                                .font(.system(size: 13))
                                .foregroundStyle(theme.onSurfaceVariant)
                                .lineSpacing(3)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }

                    recommendationCard

                    VStack(spacing: 10) {
                        actionButton(icon: "square.and.arrow.up.fill",
                                     title: "导出诊断与日志文件",
                                     subtitle: "生成带设备与运行诊断的 .log 文件，可分享到微信/文件/隔空投送") {
                            export(share: true)
                        }

                        actionButton(icon: copied ? "checkmark.circle.fill" : "doc.on.doc.fill",
                                     title: copied ? "已复制到剪贴板" : "复制当前日志文本",
                                     subtitle: "复制当前会话在内存中的日志（最多 3000 行）") {
                            UIPasteboard.general.string = state.plainLogsText()
                            copied = true
                            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { copied = false }
                        }

                        actionButton(icon: "doc.plaintext.fill",
                                     title: "导出纯运行日志文件",
                                     subtitle: "仅导出当前日志文件（不含诊断头），格式与安卓一致") {
                            export(share: true, rawOnly: true)
                        }

                        actionButton(icon: "trash.fill",
                                     title: "清空本轮日志",
                                     subtitle: "清空内存中的日志列表并删除当前日志文件",
                                     destructive: true) {
                            showClearConfirm = true
                        }
                    }

                    if let err = actionError {
                        PanelBox(padding: 12) {
                            Text("操作失败：\(err)")
                                .font(.system(size: 13))
                                .foregroundStyle(theme.error)
                        }
                    }

                    Text("当前日志文件位置：\(state.logFileURL.path)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(theme.onSurfaceVariant)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(16)
            }
            .background(theme.background)
            .navigationTitle("反馈与上报")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") { dismiss() }
                        .foregroundStyle(theme.primary)
                }
            }
        }
        .navigationViewStyle(.stack)
        .environment(\.m7Palette, theme)
        .accentColor(theme.primary)
        .sheet(item: $shareItem) { item in
            ShareSheet(items: [item.url])
        }
        .confirmationDialog("清空本轮日志？", isPresented: $showClearConfirm, titleVisibility: .visible) {
            Button("清空日志", role: .destructive) {
                state.clearLogs()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("清空后当前页面上的日志列表会被清空（建议先导出）。设置与任务进度不受影响。")
        }
    }

    private var recommendationCard: some View {
        let rec = FAQBank.recommend(logs: state.logs, errorMessage: coordinator.errorMessage)
        return PanelBox(padding: 14) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Image(systemName: "lightbulb.fill")
                        .font(.system(size: 14))
                        .foregroundStyle(theme.primary)
                    Text("先按常见问题排查")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(theme.onSurface)
                }
                Text(rec.explanation)
                    .font(.system(size: 13))
                    .foregroundStyle(theme.onSurfaceVariant)
                    .fixedSize(horizontal: false, vertical: true)
                if let item = rec.item {
                    Text("「\(item.title)」：\(item.advice)")
                        .font(.system(size: 12))
                        .foregroundStyle(theme.onSurfaceVariant)
                        .lineLimit(5)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("在「常见问题」中打开这一项") {
                        onOpenFAQ(item.code)
                    }
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(theme.primary)
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func actionButton(icon: String, title: String, subtitle: String, destructive: Bool = false,
                              action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(destructive ? theme.error : theme.primary)
                    .frame(width: 26)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(destructive ? theme.error : theme.onSurface)
                    Text(subtitle)
                        .font(.system(size: 12))
                        .foregroundStyle(theme.onSurfaceVariant)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 4)
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(theme.outline)
            }
            .padding(14)
            .background(RoundedRectangle(cornerRadius: 22).fill(theme.card))
            .overlay(RoundedRectangle(cornerRadius: 22).stroke(theme.outlineVariant, lineWidth: 1))
        }
        .buttonStyle(.plain)
    }

    private func export(share: Bool, rawOnly: Bool = false) {
        do {
            let url = rawOnly ? try state.exportPlainLogFile() : try state.exportFeedbackFile()
            actionError = nil
            if share {
                shareItem = ShareItem(url: url)
            }
        } catch {
            actionError = error.localizedDescription
        }
    }
}
