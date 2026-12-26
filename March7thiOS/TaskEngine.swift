import Foundation
import SwiftUI

struct TaskFlow: Identifiable, Codable {
    let id: String
    let name: String
    let steps: [TaskStep]
}

/// 任务执行器：逐条执行流程步骤，每步前检查取消状态，异常时释放全部输入。
@MainActor
final class TaskEngine: ObservableObject {
    let host: WebCloudHost
    let rewards: RewardTasks

    @Published var isRunning = false
    @Published var currentStep = ""
    @Published var lastFrame: UIImage?
    @Published var lastProbe: String = "未探测"

    var onLog: ((String, String) -> Void)?
    private var cancelled = false

    init(host: WebCloudHost) {
        self.host = host
        self.rewards = RewardTasks(host: host)
        self.rewards.onLog = { [weak self] msg in self?.onLog?("INFO", msg) }
        self.rewards.nav.onLog = { [weak self] msg in self?.onLog?("INFO", msg) }
        TemplateStore.onDiagnostic = { [weak self] msg in self?.onLog?("WARN", msg) }
    }

    private func log(_ message: String, _ level: String = "INFO") {
        onLog?(level, message)
    }

    func stop() {
        cancelled = true
        log("收到停止请求，将在当前步骤结束后停止", "WARN")
    }

    func probeOnce() async {
        do {
            try await host.ensureBridge()
            let info = try await host.probe()
            lastProbe = info.summary
            log("probe: \(info.summary)")
        } catch {
            lastProbe = "探测失败：\(error.localizedDescription)"
            log(lastProbe, "ERROR")
        }
    }

    func captureOnce() async {
        do {
            try await host.ensureBridge()
            let frame = try await host.captureFrame()
            lastFrame = frame.image
            log("抓帧成功 \(frame.width)×\(frame.height) seq=\(frame.frameSeq)")
        } catch {
            log("抓帧失败：\(error.localizedDescription)", "ERROR")
        }
    }

    func run(flow: TaskFlow) async {
        guard !isRunning else { return }
        cancelled = false
        isRunning = true
        defer {
            isRunning = false
            currentStep = ""
            Task { @MainActor in try? await host.releaseAll() }
        }

        log("开始流程：\(flow.name)（\(flow.steps.count) 步）")
        do {
            try await host.ensureBridge()
            for (index, step) in flow.steps.enumerated() {
                if cancelled {
                    log("流程已停止（第 \(index) 步）", "WARN")
                    break
                }
                currentStep = "\(index + 1)/\(flow.steps.count) \(step.label)"
                log("执行 \(currentStep)")
                try await execute(step)
            }
            if !cancelled { log("流程完成：\(flow.name)") }
        } catch {
            log("流程失败：\(error.localizedDescription)", "ERROR")
        }
    }

    private func execute(_ step: TaskStep) async throws {
        switch step {
        case .runTask(let name):
            await runNamedTask(name)

        case .clickEnter:
            _ = try await host.clickEnter()
            try await Task.sleep(nanoseconds: 600_000_000)

        case .selectQueue(let preferPaid):
            _ = try await host.selectQueue(preferPaid: preferPaid)
            try await Task.sleep(nanoseconds: 600_000_000)

        case .dismissOverlays:
            _ = try await host.dismissOverlays()
            try await Task.sleep(nanoseconds: 300_000_000)

        case .leaveQueue:
            _ = try await host.leaveQueue()

        case .stopGame:
            _ = try await host.stopGame()

        case .click(let x, let y):
            try await host.click(x: x, y: y)
            try await Task.sleep(nanoseconds: 250_000_000)

        case .drag(let fx, let fy, let tx, let ty, let durationMs):
            try await host.drag(fromX: fx, fromY: fy, toX: tx, toY: ty, durationMs: durationMs)
            try await Task.sleep(nanoseconds: 250_000_000)

        case .key(let key):
            try await host.tapKey(key)
            try await Task.sleep(nanoseconds: 150_000_000)

        case .wait(let ms):
            let chunks = max(1, ms / 200)
            for _ in 0..<chunks {
                if cancelled { return }
                try await Task.sleep(nanoseconds: 200_000_000)
            }

        case .waitText(let text, let timeoutMs):
            _ = try await waitForText(text, timeoutMs: timeoutMs)

        case .clickText(let text, let timeoutMs):
            guard let point = try await waitForText(text, timeoutMs: timeoutMs) else {
                throw CloudError.timeout("未找到文字「\(text)」")
            }
            try await host.click(x: point.x * CloudLayout.logicalWidth,
                                 y: point.y * CloudLayout.logicalHeight)
            try await Task.sleep(nanoseconds: 300_000_000)

        case .waitState(let state, let timeoutMs):
            let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000.0)
            while Date() < deadline && !cancelled {
                let info = try await host.probe()
                lastProbe = info.summary
                if info.entryState == state || info.summary.contains(state) { return }
                try await Task.sleep(nanoseconds: 500_000_000)
            }
            throw CloudError.timeout("等待状态 \(state)")

        case .capture:
            let frame = try await host.captureFrame()
            lastFrame = frame.image

        case .releaseAll:
            _ = try await host.releaseAll()
        }
    }

    private func waitForText(_ text: String, timeoutMs: Int) async throws -> CGPoint? {
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000.0)
        while Date() < deadline && !cancelled {
            let frame = try await host.captureFrame(quality: 82)
            lastFrame = frame.image
            if let point = await VisionHelper.findText(text, in: frame.image) {
                return point
            }
            try await Task.sleep(nanoseconds: 400_000_000)
        }
        return nil
    }

    /// 分发已移植的 m7a 任务（对应 tasks/reward/ 各模块）
    func runNamedTask(_ name: String) async {
        switch name {
        case "daily_rewards": await rewards.collectAll()
        case "training": _ = await rewards.collectTraining()
        case "dispatch": _ = await rewards.collectDispatch()
        case "mail": _ = await rewards.collectMail()
        case "assist": _ = await rewards.collectAssist()
        case "srpass": _ = await rewards.collectSRPass()
        case "achievement": _ = await rewards.collectAchievement()
        case "message": _ = await rewards.collectMessage()
        default: log("未知任务：\(name)", "WARN")
        }
    }

    // MARK: - 内置流程

    static let builtinFlows: [TaskFlow] = [
        TaskFlow(id: "daily_rewards", name: "日常领奖（委托/邮件/实训等）", steps: [
            .runTask("daily_rewards")
        ]),
        TaskFlow(id: "training", name: "每日实训领奖", steps: [
            .runTask("training")
        ]),
        TaskFlow(id: "dispatch", name: "委托奖励", steps: [.runTask("dispatch")]),
        TaskFlow(id: "mail", name: "邮件奖励", steps: [.runTask("mail")]),
        TaskFlow(id: "assist", name: "支援礼盒", steps: [.runTask("assist")]),
        TaskFlow(id: "srpass", name: "无名勋礼", steps: [.runTask("srpass")]),
        TaskFlow(id: "achievement", name: "成就奖励", steps: [.runTask("achievement")]),
        TaskFlow(id: "message", name: "短信奖励", steps: [.runTask("message")]),
        TaskFlow(id: "enter_game", name: "进入云游戏（关闭引导/开始/排队）", steps: [
            .dismissOverlays,
            .clickEnter,
            .selectQueue(false),
            .waitState("game_running", timeoutMs: 240_000)
        ]),
        TaskFlow(id: "claim_sample", name: "领取奖励（OCR 示例）", steps: [
            .waitState("game_running", timeoutMs: 120_000),
            .clickText("领取", timeoutMs: 15_000),
            .wait(ms: 800),
            .clickText("领取", timeoutMs: 8_000),
            .releaseAll
        ])
    ]
}

/// 从 Bundle/文档目录加载用户自定义流程（flows.json）。
@MainActor
enum FlowLoader {
    static func load() -> [TaskFlow] {
        var flows = TaskEngine.builtinFlows
        let candidates = [
            Bundle.main.url(forResource: "flows", withExtension: "json"),
            FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?
                .appendingPathComponent("flows.json")
        ].compactMap { $0 }
        for url in candidates {
            guard let data = try? Data(contentsOf: url),
                  let custom = try? JSONDecoder().decode([TaskFlow].self, from: data) else { continue }
            flows.append(contentsOf: custom)
            break
        }
        return flows
    }
}
