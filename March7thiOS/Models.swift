import Foundation
import SwiftUI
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


// MARK: - 日志模型（与官方 RunLog / LogsScreen 对齐）

enum LogLevel: String {
    case debug = "DEBUG"
    case info = "INFO"
    case warning = "WARNING"
    case error = "ERROR"

    static func parse(_ raw: String) -> LogLevel {
        switch raw.uppercased() {
        case "WARN", "WARNING": return .warning
        case "ERROR", "ERR": return .error
        case "DEBUG", "TRACE", "VERBOSE": return .debug
        default: return .info
        }
    }

    var label: String {
        switch self {
        case .debug: return "调试"
        case .info: return "信息"
        case .warning: return "警告"
        case .error: return "错误"
        }
    }

    var exportLabel: String {
        switch self {
        case .debug: return "DBG"
        case .info: return "INFO"
        case .warning: return "WARN"
        case .error: return "ERR"
        }
    }
}

enum LogCategory: String {
    case task = "TASK"
    case device = "DEVICE"
    case app = "APP"
}

struct LogLine: Identifiable {
    let id: UUID
    let time: Date
    let level: LogLevel
    let category: LogCategory
    let message: String
    let heading: Bool

    init(id: UUID = UUID(), time: Date = Date(), level: LogLevel, category: LogCategory = .task,
         message: String, heading: Bool = false) {
        self.id = id
        self.time = time
        self.level = level
        self.category = category
        self.message = message
        self.heading = heading
    }

    var timeText: String {
        let parts = Calendar.current.dateComponents([.hour, .minute, .second], from: time)
        return String(format: "%02d:%02d:%02d", parts.hour ?? 0, parts.minute ?? 0, parts.second ?? 0)
    }

    /// 与官方 LogLine.toLogText() 一致的导出格式。
    var exportText: String {
        let flat = message.replacingOccurrences(of: "\n", with: "\n  ")
        let tag = heading ? " H " : "   "
        return "\(timeText) \(level.exportLabel) \(category.rawValue)\(tag)\(flat)"
    }

    /// 超长异常堆栈折叠显示最后一行，点击整行可展开全文。
    var previewMessage: String {
        guard level == .error, message.contains("Traceback (most recent call last):") else { return message }
        let parts = message.split(separator: "\n").map { String($0).trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return parts.last ?? message
    }
}

final class LogWriter {
    let directory: URL
    var fileURL: URL { directory.appendingPathComponent("current.log") }

    private let queue = DispatchQueue(label: "top.m7a.logwriter", qos: .utility)

    init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        directory = base.appendingPathComponent("m7logs", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    func append(_ line: LogLine) {
        let text = line.exportText + "\n"
        guard let data = text.data(using: .utf8) else { return }
        queue.async { [self] in
            rotateIfNeeded()
            if let handle = try? FileHandle(forWritingTo: fileURL) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
            } else {
                try? data.write(to: fileURL, options: .atomic)
            }
        }
    }

    private func rotateIfNeeded() {
        let fm = FileManager.default
        guard let attrs = try? fm.attributesOfItem(atPath: fileURL.path),
              let size = attrs[.size] as? NSNumber, size.intValue > 2_000_000 else { return }
        for i in stride(from: 3, through: 1, by: -1) {
            let src = directory.appendingPathComponent(i == 1 ? "current.log" : "current.\(i - 1).log")
            let dst = directory.appendingPathComponent("current.\(i).log")
            if fm.fileExists(atPath: src.path) {
                try? fm.removeItem(at: dst)
                try? fm.moveItem(at: src, to: dst)
            }
        }
        try? fm.removeItem(at: fileURL)
    }

    func clearFile() {
        queue.async { [self] in
            try? FileManager.default.removeItem(at: fileURL)
        }
    }

    func exportFile() throws -> URL {
        try queue.sync {
            let data = (try? Data(contentsOf: fileURL)) ?? Data()
            let out = FileManager.default.temporaryDirectory
                .appendingPathComponent("m7a-logs-\(Int(Date().timeIntervalSince1970)).log")
            try data.write(to: out, options: .atomic)
            return out
        }
    }

    /// 打包诊断信息 + 当前持久化日志，供「反馈 / 上报问题」使用。
    func exportDiagnosticFile(header: String) throws -> URL {
        try queue.sync {
            let logData = (try? Data(contentsOf: fileURL)) ?? Data()
            let logText = String(data: logData, encoding: .utf8) ?? ""
            let full = header + "\n\n---- 运行日志文件 ----\n" + logText
            let out = FileManager.default.temporaryDirectory
                .appendingPathComponent("m7a-feedback-\(Int(Date().timeIntervalSince1970)).log")
            try Data(full.utf8).write(to: out, options: .atomic)
            return out
        }
    }

    static func appendCrash(_ message: String) {
        let text = "\(Date()) CRASH \(message)\n"
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("m7logs", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("crash.log")
        guard let data = text.data(using: .utf8) else { return }
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: url)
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


// MARK: - 官方主题色板（逐色取自 ui/Theme.kt 的 LightScheme / DarkScheme / LightBrand / DarkBrand）

extension Color {
    init(hex: UInt32) {
        let r = Double((hex >> 16) & 0xFF) / 255.0
        let g = Double((hex >> 8) & 0xFF) / 255.0
        let b = Double(hex & 0xFF) / 255.0
        self.init(red: r, green: g, blue: b)
    }
}

enum ThemeMode: String, CaseIterable, Identifiable {
    case system
    case light
    case dark

    var id: String { rawValue }
    var title: String {
        switch self {
        case .system: return "跟随系统"
        case .light: return "浅色"
        case .dark: return "深色"
        }
    }

    var preferredColorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}

struct M7Palette {
    let isDark: Bool
    let primary: Color
    let onPrimary: Color
    let primaryContainer: Color
    let onPrimaryContainer: Color
    let error: Color
    let errorContainer: Color
    let onErrorContainer: Color
    let background: Color
    let onSurface: Color
    let surfaceVariant: Color
    let onSurfaceVariant: Color
    let inverseSurface: Color
    let inverseOnSurface: Color
    let outline: Color
    let outlineVariant: Color
    let surfaceContainerLowest: Color
    let surfaceContainerLow: Color
    let surfaceContainer: Color
    let surfaceContainerHigh: Color
    let surfaceContainerHighest: Color

    let card: Color
    let heroStart: Color
    let heroEnd: Color
    let actionStart: Color
    let actionEnd: Color
    let onAction: Color
    let success: Color
    let successContainer: Color
    let onSuccessContainer: Color
    let warning: Color
    let warningContainer: Color
    let onWarningContainer: Color

    static func make(dark: Bool) -> M7Palette {
        if dark {
            return M7Palette(
                isDark: true,
                primary: Color(hex: 0xFFB0CE),
                onPrimary: Color(hex: 0x5C1138),
                primaryContainer: Color(hex: 0x7B2850),
                onPrimaryContainer: Color(hex: 0xFFD9E7),
                error: Color(hex: 0xFFB4AB),
                errorContainer: Color(hex: 0x93000A),
                onErrorContainer: Color(hex: 0xFFDAD6),
                background: Color(hex: 0x17131A),
                onSurface: Color(hex: 0xF0DFE5),
                surfaceVariant: Color(hex: 0x3A3037),
                onSurfaceVariant: Color(hex: 0xD3BFC8),
                inverseSurface: Color(hex: 0xF0DFE5),
                inverseOnSurface: Color(hex: 0x382E32),
                outline: Color(hex: 0x9C8A92),
                outlineVariant: Color(hex: 0x3E333A),
                surfaceContainerLowest: Color(hex: 0x120E14),
                surfaceContainerLow: Color(hex: 0x1E1921),
                surfaceContainer: Color(hex: 0x231D26),
                surfaceContainerHigh: Color(hex: 0x2D2730),
                surfaceContainerHighest: Color(hex: 0x38313B),
                card: Color(hex: 0x211B24),
                heroStart: Color(hex: 0x4B2139),
                heroEnd: Color(hex: 0x1F2F52),
                actionStart: Color(hex: 0xFFA3C7),
                actionEnd: Color(hex: 0xF381B1),
                onAction: Color(hex: 0x4A0A2B),
                success: Color(hex: 0x7FDBA6),
                successContainer: Color(hex: 0x12492D),
                onSuccessContainer: Color(hex: 0xC5F2D6),
                warning: Color(hex: 0xF5C262),
                warningContainer: Color(hex: 0x574000),
                onWarningContainer: Color(hex: 0xFFE2A8)
            )
        }
        return M7Palette(
            isDark: false,
            primary: Color(hex: 0xC93A76),
            onPrimary: Color(hex: 0xFFFFFF),
            primaryContainer: Color(hex: 0xFFD9E7),
            onPrimaryContainer: Color(hex: 0x3E0424),
            error: Color(hex: 0xBA1A1A),
            errorContainer: Color(hex: 0xFFDAD6),
            onErrorContainer: Color(hex: 0x410002),
            background: Color(hex: 0xFFF8FA),
            onSurface: Color(hex: 0x221A1E),
            surfaceVariant: Color(hex: 0xF6E1E8),
            onSurfaceVariant: Color(hex: 0x5A474F),
            inverseSurface: Color(hex: 0x382E32),
            inverseOnSurface: Color(hex: 0xFFECF1),
            outline: Color(hex: 0x8A747D),
            outlineVariant: Color(hex: 0xEFD9E0),
            surfaceContainerLowest: Color(hex: 0xFFFFFF),
            surfaceContainerLow: Color(hex: 0xFFF1F5),
            surfaceContainer: Color(hex: 0xFCEBF0),
            surfaceContainerHigh: Color(hex: 0xF8E4EA),
            surfaceContainerHighest: Color(hex: 0xF2DEE4),
            card: Color(hex: 0xFFFFFF),
            heroStart: Color(hex: 0xFFE0EB),
            heroEnd: Color(hex: 0xE2EDFF),
            actionStart: Color(hex: 0xC93A76),
            actionEnd: Color(hex: 0xB8336B),
            onAction: Color(hex: 0xFFFFFF),
            success: Color(hex: 0x1E7B4B),
            successContainer: Color(hex: 0xD5F3E0),
            onSuccessContainer: Color(hex: 0x0B3A22),
            warning: Color(hex: 0x8A5A00),
            warningContainer: Color(hex: 0xFFE9BF),
            onWarningContainer: Color(hex: 0x2C1B00)
        )
    }

    func chipContainer(selected: Bool, tone: Tone = .neutral) -> Color {
        if selected {
            switch tone {
            case .warning: return warningContainer
            case .error: return errorContainer
            default: return surfaceContainerHighest
            }
        }
        return surfaceContainerHigh
    }

    func chipContent(selected: Bool, tone: Tone = .neutral) -> Color {
        if selected {
            switch tone {
            case .warning: return warning
            case .error: return error
            default: return primary
            }
        }
        return onSurfaceVariant
    }
}

enum Tone {
    case neutral, active, success, warning, error

    func container(in theme: M7Palette) -> Color {
        switch self {
        case .neutral: return theme.surfaceVariant
        case .active: return theme.primaryContainer
        case .success: return theme.successContainer
        case .warning: return theme.warningContainer
        case .error: return theme.errorContainer
        }
    }

    func content(in theme: M7Palette) -> Color {
        switch self {
        case .neutral: return theme.onSurfaceVariant
        case .active: return theme.primary
        case .success: return theme.success
        case .warning: return theme.warning
        case .error: return theme.error
        }
    }

    func accent(in theme: M7Palette) -> Color {
        switch self {
        case .neutral: return theme.outline
        case .active: return theme.primary
        case .success: return theme.success
        case .warning: return theme.warning
        case .error: return theme.error
        }
    }
}

private struct M7PaletteKey: EnvironmentKey {
    static let defaultValue = M7Palette.make(dark: true)
}

extension EnvironmentValues {
    var m7Palette: M7Palette {
        get { self[M7PaletteKey.self] }
        set { self[M7PaletteKey.self] = newValue }
    }
}

// MARK: - 常见问题（与官方 commonWebErrors 完全相同的顺序与文案，仅把安卓专属操作替换为 iOS 对应操作）

struct FAQItem: Identifiable {
    let code: String
    let title: String
    let advice: String

    var id: String { code }

    let keywords: [String]
}

enum FAQBank {
    static let commonWebErrors: [FAQItem] = [
        FAQItem(
            code: "webview_not_logged_in",
            title: "需要登录云·星穹铁道",
            advice: "云·星穹铁道网页版还没登录，或者登录已经过期。点「云·星穹铁道账号」或首页「用哪个游戏」打开登录页，登录一次后再开始。",
            keywords: ["未登录", "登录已过期", "need_login", "not_logged_in", "登录云"]
        ),
        FAQItem(
            code: "webview_compatible_mode_required",
            title: "需要开启兼容模式",
            advice: "云·星穹铁道提示当前画面渲染不稳定，需要开启兼容模式。可在「设置 → 网页版 → 兼容模式」保持开启后重新开始。",
            keywords: ["compatible_mode_required", "渲染不稳定", "兼容模式"]
        ),
        FAQItem(
            code: "webview_render_failed",
            title: "云游戏画面渲染失败",
            advice: "已开启兼容模式，但系统仍未稳定播放云游戏画面。可以先把 iOS 升级到最新版本再试；反复出现的话，点右上角「反馈」把这一轮的记录发给我们。",
            keywords: ["render_failed", "画面渲染失败", "渲染失败"]
        ),
        FAQItem(
            code: "webview_disconnected",
            title: "云游戏连接断开了",
            advice: "可能是网络不稳定，或者这个账号在别处登录了云游戏。本轮已停止，检查网络后可以重新开始。",
            keywords: ["disconnected", "连接断开", "串流中断", "流断开"]
        ),
        FAQItem(
            code: "webview_pause_timeout",
            title: "离开太久，已自动结束",
            advice: "任务暂停后长时间没有回来，小助手结束了本轮，免得白白用掉时长。iOS 上切走或锁屏后网页会被系统限制，回来后重新开始即可。",
            keywords: ["pause_timeout", "离开太久", "后台停留", "BACKGROUNDED"]
        ),
        FAQItem(
            code: "webview_render_gone",
            title: "网页意外退出了",
            advice: "手机内存紧张时，系统可能会关掉网页或 WKWebView 内容进程。本轮已停止，清理一下后台应用再开始。",
            keywords: ["render_gone", "进程终止", "内容进程", "webcontent", "Terminated"]
        ),
        FAQItem(
            code: "webview_no_frame",
            title: "云游戏没有出画面",
            advice: "进入游戏后一直没有画面，可能是网络不稳定，或者兼容模式未开启。检查网络、开启兼容模式后再试。",
            keywords: ["no_frame", "没有出画面", "抓帧超时", "黑屏", "no frame"]
        ),
        FAQItem(
            code: "webview_page_not_ready",
            title: "云·星穹铁道网页没能打开",
            advice: "网页一直没有加载出来。检查网络后再开始；一直打不开的话，点右上角「反馈」把这一轮的记录发给我们。",
            keywords: ["page_not_ready", "网页没能打开", "页面未就绪", "timeout", "超时"]
        ),
        FAQItem(
            code: "webview_version_low",
            title: "系统 WebView 版本过低",
            advice: "iOS 上的 WKWebView 随系统一起更新。如果系统版本过低导致网页组件不支持云游戏，请到系统设置里升级 iOS 后再试。",
            keywords: ["version_low", "版本过低"]
        ),
        FAQItem(
            code: "webview_unsupported",
            title: "这台手机跑不了网页版",
            advice: "设备缺少云游戏需要的解码或通信能力。可以先在「设置 → 网页版」点「重新检查」确认 bridge 状态，或升级系统后再试。",
            keywords: ["unsupported", "跑不了网页版"]
        ),
        FAQItem(
            code: "webview_bridge_mismatch",
            title: "云·星穹铁道网页改版了",
            advice: "官方网页更新后，小助手暂时认不出页面，本轮已停止。请先更新小助手；已经是最新版的话，点「反馈」把这一轮的记录发给我们。",
            keywords: ["bridge_mismatch", "网页改版", "bridge", "m7cloud", "找不到入口"]
        ),
        FAQItem(
            code: "keyguard_locked",
            title: "手机处于锁屏状态",
            advice: "解锁手机后再开始。网页版运行时要保持亮屏，锁屏后任务会暂停。可以在「设置 → 系统」里打开「防止自动锁屏」。",
            keywords: ["keyguard", "锁屏"]
        ),
        FAQItem(
            code: "cloud_mobile_data_disabled",
            title: "正在使用移动数据",
            advice: "手机现在用的是移动数据，本轮已停止。连上 Wi-Fi 后再开始；确定要用流量的话，在「设置 → 游戏」里打开「允许使用移动数据」。",
            keywords: ["mobile_data", "移动数据", "cellular"]
        ),
        FAQItem(
            code: "interrupted",
            title: "无法确认上次运行是否正常结束",
            advice: "请先查看本轮日志，确认游戏状态后再重新开始。\n经常出现的话：\n1. 运行时保持小助手在前台，并打开「防止自动锁屏」。\n2. 不要在运行中划掉小助手卡片。",
            keywords: ["interrupted", "异常退出", "中断"]
        ),
        FAQItem(
            code: "task_failed",
            title: "任务没有做完",
            advice: "请在「日志」页查看本轮错误记录。需要反馈时，点右上角「反馈」或下方「上报问题」，把这一轮的记录导出来发给开发者，再重试。",
            keywords: ["task_failed", "任务没有做完", "失败", "failed", "missing"]
        ),
        FAQItem(
            code: "runtime_error",
            title: "运行时出错",
            advice: "Python 核心或运行环境异常中断。重试前，请点「上报问题」，把这一轮的记录发给我们（包含设备和运行诊断信息）。",
            keywords: ["runtime_error", "traceback", "python", "异常", "exception"]
        ),
    ]

    static func recommend(logs: [LogLine], errorMessage: String?) -> (item: FAQItem?, explanation: String) {
        var haystack = ""
        if let err = errorMessage, !err.isEmpty { haystack += err + "\n" }
        haystack += logs.suffix(120).map { $0.message }.joined(separator: "\n")
        if haystack.isEmpty {
            return (nil, "查看上方日志或点「反馈」导出本轮记录。")
        }
        let lower = haystack.lowercased()
        for item in commonWebErrors where item.code != "task_failed" && item.code != "runtime_error" {
            if item.keywords.contains(where: { lower.contains($0.lowercased()) }) {
                return (item, "查看「\(item.title)」的处理方法。")
            }
        }
        return (commonWebErrors.first { $0.code == "task_failed" }, "未匹配到特定原因，可先按「任务没有做完」排查或上报问题。")
    }
}
