import SwiftUI
import UIKit
import WebKit

@MainActor
final class AppState: ObservableObject {
    let host = WebCloudHost()
    lazy var engine = TaskEngine(host: host)

    @Published var logs: [LogLine] = []
    @Published var bridgeReady = false
    @Published var mode: CloudMode = .loginPortrait
    @Published var selectedFlowID: String = "enter_game"
    let flows = FlowLoader.load()

    init() {
        host.onLog = { [weak self] level, message in
            self?.log(level, message)
        }
        host.onBridgeStateChanged = { [weak self] ready in
            self?.bridgeReady = ready
        }
        engine.onLog = { [weak self] level, message in
            self?.log(level, message)
        }
        log("INFO", "iOS 网页版宿主已启动，请先登录官服云·星穹铁道")
    }

    func log(_ level: String, _ message: String) {
        logs.append(LogLine(time: Date(), level: level, message: message))
        if logs.count > 400 { logs.removeFirst(logs.count - 400) }
    }

    func switchMode(_ newMode: CloudMode) {
        mode = newMode
        if newMode == .loginPortrait {
            host.loadLogin()
        } else {
            host.loadGame()
        }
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

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                // 模式切换
                Picker("视口模式", selection: Binding(
                    get: { state.mode },
                    set: { state.switchMode($0) }
                )) {
                    ForEach(CloudMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 12)
                .padding(.top, 8)

                // 状态条
                HStack {
                    Label(state.bridgeReady ? "bridge 已就绪" : "等待页面加载",
                          systemImage: state.bridgeReady ? "checkmark.circle.fill" : "clock")
                        .font(.caption)
                        .foregroundStyle(state.bridgeReady ? .green : .secondary)
                    Spacer()
                    Text(state.engine.lastProbe)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)

                // 主 WebView 画面（运行时需保持亮屏、留在前台）
                CloudWebView(webView: state.host.webView)
                    .frame(maxWidth: .infinity, minHeight: 220, maxHeight: .infinity)
                    .background(Color.black)
                    .overlay(alignment: .topTrailing) {
                        if let frame = state.engine.lastFrame {
                            Image(uiImage: frame)
                                .resizable()
                                .frame(width: 96, height: 54)
                                .clipShape(RoundedRectangle(cornerRadius: 6))
                                .overlay(RoundedRectangle(cornerRadius: 6).stroke(.white.opacity(0.4)))
                                .padding(8)
                                .onTapGesture {
                                    state.engine.lastFrame = nil
                                }
                        }
                    }

                Divider()

                // 快捷操作
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        Button("探测") { Task { await state.engine.probeOnce() } }
                        Button("抓帧") { Task { await state.engine.captureOnce() } }
                        Button("进游戏") { state.switchMode(.game1080) }
                        Button("重载") { state.host.reload() }
                        Button("退出云游戏") { Task { await state.host.exitCloudGame() } }
                        Button("清空登录", role: .destructive) {
                            Task { await state.host.clearLoginData() }
                        }
                    }
                    .buttonStyle(.bordered)
                    .font(.caption)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                }

                Divider()

                // 流程选择
                HStack {
                    Picker("流程", selection: $state.selectedFlowID) {
                        ForEach(state.flows) { flow in
                            Text(flow.name).tag(flow.id)
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()

                    if state.engine.isRunning {
                        Button("停止", role: .destructive) { state.engine.stop() }
                            .buttonStyle(.borderedProminent)
                    } else {
                        Button("开始") {
                            guard let flow = state.flows.first(where: { $0.id == state.selectedFlowID }) else { return }
                            Task { await state.engine.run(flow: flow) }
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)

                if state.engine.isRunning {
                    Text(state.engine.currentStep)
                        .font(.caption2)
                        .foregroundStyle(.blue)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 12)
                }

                Divider()

                // 日志
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            ForEach(state.logs) { line in
                                Text(line.formatted)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(line.level == "ERROR" ? .red :
                                                     line.level == "WARN" ? .orange : .primary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .id(line.id)
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                    }
                    .frame(height: 160)
                    .onChange(of: state.logs.count) { _, _ in
                        if let last = state.logs.last {
                            withAnimation { proxy.scrollTo(last.id, anchor: .bottom) }
                        }
                    }
                }
            }
            .navigationTitle("三月七 · iOS 实验版")
            .navigationBarTitleDisplayMode(.inline)
        }
    }
}

#Preview {
    ContentView()
}
