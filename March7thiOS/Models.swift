import Foundation
import UIKit

/// 网页版两种视口模式，与 m7a 安卓版一致。
enum CloudMode: String, CaseIterable, Identifiable {
    case loginPortrait = "login_portrait"
    case game1080 = "game_1080"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .loginPortrait: return "登录页（竖屏）"
        case .game1080: return "游戏页（电脑 1920×1080）"
        }
    }

    var url: URL {
        switch self {
        case .loginPortrait: return URL(string: "https://sr.mihoyo.com/cloud/m/")!
        case .game1080: return URL(string: "https://sr.mihoyo.com/cloud/")!
        }
    }

    /// 与 m7a WebCloudHost.uaForViewportMode 一致。
    var userAgent: String {
        switch self {
        case .loginPortrait:
            return "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"
        case .game1080:
            return "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
        }
    }
}

/// 逻辑坐标系，与 bridge.js 保持一致。
enum CloudLayout {
    static let logicalWidth = 1920.0
    static let logicalHeight = 1080.0
}

/// bridge.js window.m7cloud.probe() 的结构化结果，用字典保留兼容弹性。
struct ProbeInfo {
    let raw: [String: Any]
    let ok: Bool
    let bridgeVersion: String?
    let entryState: String?
    let loggedIn: Bool?
    let queue: [String: Any]?
    let player: [String: Any]?
    let dialogs: [String]?
    let desktopUa: Bool?

    init(_ dict: [String: Any]) {
        self.raw = dict
        self.ok = dict["ok"] as? Bool ?? false
        self.bridgeVersion = dict["bridgeVersion"] as? String
        self.entryState = dict["entryState"] as? String
        self.loggedIn = dict["loggedIn"] as? Bool
        self.queue = dict["queue"] as? [String: Any]
        self.player = dict["player"] as? [String: Any]
        self.dialogs = dict["dialogs"] as? [String]
        self.desktopUa = dict["desktopUa"] as? Bool
    }

    var isQueuing: Bool {
        if entryState == "in_queue" { return true }
        return queue?["queuing"] as? Bool ?? false
    }

    var isGameRunning: Bool {
        entryState == "game_running" || player?["connected"] as? Bool == true
    }

    var summary: String {
        guard ok else { return "bridge 未就绪" }
        let state = entryState ?? "unknown"
        let login = loggedIn.map { $0 ? "已登录" : "未登录" } ?? "状态未知"
        let queueText = isQueuing ? " · 排队中" : ""
        return "\(state) · \(login)\(queueText)"
    }
}

/// 一帧抓帧结果（iOS 统一使用 JPEG dataUrl 通道）。
struct CloudFrame {
    let image: UIImage
    let width: Int
    let height: Int
    let sourceWidth: Int
    let sourceHeight: Int
    let frameSeq: Int64
}

/// 自动化专用原始 JPEG 帧，避免为了识别先构造 UIImage。
struct RawCloudFrame {
    let jpegData: Data
    let width: Int
    let height: Int
    let sourceWidth: Int
    let sourceHeight: Int
    let frameSeq: Int64
    let elapsedMs: Int
}

/// 可编排的任务步骤：与 m7a 的「流程编排」思路对应。
enum TaskStep: Codable, Identifiable {
    case runTask(String)
    case clickEnter
    case selectQueue(Bool)
    case dismissOverlays
    case leaveQueue
    case stopGame
    case click(x: Double, y: Double)
    case drag(fromX: Double, fromY: Double, toX: Double, toY: Double, durationMs: Int)
    case key(String)
    case wait(ms: Int)
    case waitText(String, timeoutMs: Int)
    case clickText(String, timeoutMs: Int)
    case waitState(String, timeoutMs: Int)
    case capture
    case releaseAll

    var id: String {
        switch self {
        case .runTask(let name): return "runTask_\(name)_\(UUID().uuidString)"
        case .clickEnter: return "clickEnter_\(UUID().uuidString)"
        case .selectQueue(let paid): return "selectQueue_\(paid)_\(UUID().uuidString)"
        case .dismissOverlays: return "dismissOverlays_\(UUID().uuidString)"
        case .leaveQueue: return "leaveQueue_\(UUID().uuidString)"
        case .stopGame: return "stopGame_\(UUID().uuidString)"
        case .click(let x, let y): return "click_\(x)_\(y)_\(UUID().uuidString)"
        case .drag: return "drag_\(UUID().uuidString)"
        case .key(let k): return "key_\(k)_\(UUID().uuidString)"
        case .wait(let ms): return "wait_\(ms)_\(UUID().uuidString)"
        case .waitText(let t, _): return "waitText_\(t)_\(UUID().uuidString)"
        case .clickText(let t, _): return "clickText_\(t)_\(UUID().uuidString)"
        case .waitState(let s, _): return "waitState_\(s)_\(UUID().uuidString)"
        case .capture: return "capture_\(UUID().uuidString)"
        case .releaseAll: return "releaseAll_\(UUID().uuidString)"
        }
    }

    var label: String {
        switch self {
        case .runTask(let name): return "执行任务 \(name)"
        case .clickEnter: return "点击开始进入游戏"
        case .selectQueue(let paid): return "选择排队队列（\(paid ? "星云币优先" : "免费优先")）"
        case .dismissOverlays: return "关闭弹窗与引导"
        case .leaveQueue: return "退出排队"
        case .stopGame: return "退出云游戏"
        case .click(let x, let y): return "点击 (\(Int(x)), \(Int(y)))"
        case .drag(let fx, let fy, let tx, let ty, let d):
            return "拖拽 (\(Int(fx)),\(Int(fy))) → (\(Int(tx)),\(Int(ty))) \(d)ms"
        case .key(let k): return "按键 \(k)"
        case .wait(let ms): return "等待 \(ms)ms"
        case .waitText(let t, _): return "等待文字「\(t)」"
        case .clickText(let t, _): return "识别并点击「\(t)」"
        case .waitState(let s, _): return "等待状态 \(s)"
        case .capture: return "抓帧预览"
        case .releaseAll: return "释放全部输入"
        }
    }
}

struct LogLine: Identifiable {
    let id = UUID()
    let time: Date
    let level: String
    let message: String
    /// 来源模块（host / engine / runtime / python），仅用于界面区分。
    var source: String? = nil
    /// 从历史日志文件载入的行，界面上以弱化样式显示。
    var isHistory: Bool = false

    private static let compactFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    private static let fullFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return f
    }()

    var formatted: String {
        "[\(Self.compactFormatter.string(from: time))] \(level) \(message)"
    }

    /// 写入日志文件 / 复制导出时使用的完整时间戳。
    var fullFormatted: String {
        "[\(Self.fullFormatter.string(from: time))] \(level)\(source.map { " [\($0)]" } ?? "") \(message)"
    }

    /// 解析由 fullFormatted 写出的一行历史日志。
    static func parseHistory(_ raw: String) -> LogLine? {
        let pattern = #"^\[([^\]]+)\]\s+([A-Z]+)(?:\s+\[([^\]]+)\])?\s+(.*)$"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(
                in: raw,
                range: NSRange(location: 0, length: raw.utf16.count)) else {
            return nil
        }
        func group(_ index: Int) -> String? {
            guard let range = Range(match.range(at: index), in: raw) else { return nil }
            return String(raw[range])
        }
        guard let stamp = group(1),
              let date = fullFormatter.date(from: stamp) else { return nil }
        return LogLine(
            time: date,
            level: group(2) ?? "INFO",
            message: group(4) ?? "",
            source: group(3),
            isHistory: true)
    }
}

/// 日志文件写入器：把每条日志追加到当前会话文件，并负责导出/清理。
/// 内存环形缓冲仍由 AppState 持有，这里只做落盘，避免额外的观察链路。
final class LogWriter {
    /// 日志目录最多保留的历史会话文件数。
    private let maxFiles = 12

    let directory: URL
    let fileURL: URL
    private let queue = DispatchQueue(label: "top.m7a.log.file", qos: .utility)
    private var handle: FileHandle?
    private let sessionStamp: String

    init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        directory = docs.appendingPathComponent("logs", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyyMMdd-HHmmss"
        sessionStamp = fmt.string(from: Date())
        fileURL = directory.appendingPathComponent("m7a-\(sessionStamp).log")
        FileManager.default.createFile(atPath: fileURL.path, contents: nil)
        handle = try? FileHandle(forWritingTo: fileURL)
        rotateIfNeeded()
    }

    func append(_ line: LogLine) {
        let text = line.fullFormatted + "\n"
        queue.async { [weak self] in
            guard let self, let data = text.data(using: .utf8) else { return }
            self.handle?.write(data)
        }
    }

    /// 清空当前会话文件（保留历史文件）。
    func clearFile() {
        queue.async { [weak self] in
            guard let self else { return }
            try? self.handle?.close()
            FileManager.default.createFile(atPath: self.fileURL.path, contents: nil)
            self.handle = try? FileHandle(forWritingTo: self.fileURL)
        }
    }

    /// 导出前把缓冲刷盘，并复制一份带时间戳的临时文件供系统分享。
    func exportFile() throws -> URL {
        queue.sync { try? handle?.synchronize() }
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("m7a-logs-\(sessionStamp).log")
        try? FileManager.default.removeItem(at: tmp)
        try FileManager.default.copyItem(at: fileURL, to: tmp)
        return tmp
    }

    /// 把启动早期（日志区尚未建立）的致命错误写入独立崩溃文件，
    /// 下次启动可在 logs 目录找到。
    static func appendCrash(_ message: String) {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("logs", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        let url = dir.appendingPathComponent("crash-\(fmt.string(from: Date())).log")
        let body = "[\(fmt.string(from: Date()))] FATAL \(message)\n"
        try? body.data(using: .utf8)?.write(to: url, options: .atomic)
    }

    private func rotateIfNeeded() {
        queue.async { [weak self] in
            guard let self else { return }
            let fm = FileManager.default
            let files = (try? fm.contentsOfDirectory(at: self.directory,
                                                     includingPropertiesForKeys: [.creationDateKey])) ?? []
            let logs = files.filter {
                $0.lastPathComponent.hasPrefix("m7a-") && $0.pathExtension == "log"
            }
            .sorted {
                let d0 = try? $0.resourceValues(forKeys: [.creationDateKey]).creationDate
                let d1 = try? $1.resourceValues(forKeys: [.creationDateKey]).creationDate
                return (d0 ?? .distantPast) > (d1 ?? .distantPast)
            }
            if logs.count > self.maxFiles {
                for old in logs.suffix(logs.count - self.maxFiles) {
                    try? fm.removeItem(at: old)
                }
            }
        }
    }
}

enum CloudError: LocalizedError {
    case bridgeNotReady
    case timeout(String)
    case invalidResponse(String)
    case jsError(String)
    case cancelled

    var errorDescription: String? {
        switch self {
        case .bridgeNotReady: return "bridge.js 未就绪，请等待页面加载完成或重新进入游戏页"
        case .timeout(let what): return "超时：\(what)"
        case .invalidResponse(let what): return "响应异常：\(what)"
        case .jsError(let msg): return "脚本错误：\(msg)"
        case .cancelled: return "已取消"
        }
    }
}
