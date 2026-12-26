import Foundation
import UIKit
import WebKit

/// iOS 云游戏 WebView 宿主：对应 m7a Android 的 WebCloudHost.kt。
/// 核心差异：输入统一走 bridge.js 的 DOM 模式（m7cloud.key / m7cloud.mouse），
/// 不需要 Shizuku / Root / 系统级触控注入；抓帧统一走 JPEG dataUrl 通道。
@MainActor
final class WebCloudHost: NSObject, WKNavigationDelegate, WKUIDelegate {
    let webView: WKWebView
    let channel = M7FrameChannel()

    private(set) var mode: CloudMode = .loginPortrait
    private(set) var bridgeReady = false
    private(set) var renderAlive = true
    private(set) var bridgeVersion: String?
    private(set) var currentURL = ""
    private(set) var lastError: String?

    var onLog: ((String, String) -> Void)?
    var onBridgeStateChanged: ((Bool) -> Void)?

    private let allowedDomains = [
        "mihoyo.com", "miyoushe.com", "mihoyogift.com", "mihoyocdn.com",
        "bhsr.com", "geetest.com", "gtimg.com", "captcha.qq.com", "captcha.qcloud.com"
    ]

    override init() {
        let config = WKWebViewConfiguration()
        config.processPool = WKProcessPool()
        config.preferences.javaScriptEnabled = true
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        config.userContentController.add(M7FrameChannelBridge.shared, name: "m7frameChannel")
        // 适配器在文档起始注入主 frame；必须在创建 WKWebView 之前加入 configuration
        if !M7FrameChannel.adapterScript.isEmpty {
            let script = WKUserScript(source: M7FrameChannel.adapterScript,
                                      injectionTime: .atDocumentStart,
                                      forMainFrameOnly: true)
            config.userContentController.addUserScript(script)
        }

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.allowsBackForwardNavigationGestures = false
        webView.allowsLinkPreview = false
        self.webView = webView
        super.init()

        // 关键：把本实例的 channel 挂到共享的 WKScriptMessageHandler 上
        M7FrameChannelBridge.shared.target = self.channel

        webView.navigationDelegate = self
        webView.uiDelegate = self
        applyMode(.loginPortrait, reload: true)
    }

    private func log(_ message: String, _ level: String = "INFO") {
        onLog?(level, message)
    }

    // MARK: - 模式与加载

    func applyMode(_ newMode: CloudMode, reload: Bool = true) {
        mode = newMode
        bridgeReady = false
        channel.failPending(CloudError.cancelled)
        webView.customUserAgent = newMode.userAgent
        onBridgeStateChanged?(false)
        if reload {
            log("切换到 \(newMode.displayName)")
            webView.load(URLRequest(url: newMode.url))
        }
    }

    func loadLogin() { applyMode(.loginPortrait) }
    func loadGame() { applyMode(.game1080) }

    func reload() {
        resetSessionState()
        webView.reload()
    }

    func resetSessionState() {
        bridgeReady = false
        renderAlive = true
        onBridgeStateChanged?(false)
        channel.failPending(CloudError.bridgeNotReady)
    }

    func clearLoginData() async {
        let types = WKWebsiteDataStore.allWebsiteDataTypes()
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            WKWebsiteDataStore.default().removeData(ofTypes: types,
                                                    modifiedSince: .distantPast) {
                cont.resume()
            }
        }
        log("已清空登录 Cookie 与站点数据", "WARN")
    }

    /// 与 m7a 的 gameViewportContent 一致：固定 1920×1080 排版并缩放到铺满 WebView。
    private func injectGameViewport() async {
        guard mode == .game1080 else { return }
        let width = webView.bounds.width
        guard width > 0 else { return }
        let fit = String(format: "%.6f", Double(width) / CloudLayout.logicalWidth)
        let content = "width=1920,height=1080,initial-scale=\(fit),minimum-scale=\(fit),maximum-scale=\(fit)"
        let script = """
        (()=>{var m=document.querySelector('meta[name=viewport]');
        if(!m){m=document.createElement('meta');m.name='viewport';
        (document.head||document.documentElement).appendChild(m);}
        m.content='\(content)';})()
        """
        _ = try? await evalJS(script)
    }

    /// 幂等注入 bridge.js；页面跳转或渲染进程重建后可重复调用。
    func ensureBridge(timeoutMs: Int = 12_000) async throws {
        guard !M7FrameChannel.bridgeScript.isEmpty else {
            throw CloudError.invalidResponse("Bundle 中缺少 bridge.js")
        }
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000.0)
        while Date() < deadline {
            await injectGameViewport()
            let ready = (try? await evalJS(
                "!!(window.m7cloud && typeof window.m7cloud.probe === 'function')"
            )) as? Bool ?? false
            if ready {
                if !bridgeReady {
                    bridgeReady = true
                    renderAlive = true
                    bridgeVersion = (try? await evalJS("window.m7cloud.version")) as? String
                    onBridgeStateChanged?(true)
                    log("bridge.js 已就绪 v\(bridgeVersion ?? "?")")
                }
                return
            }
            _ = try? await evalJS(M7FrameChannel.bridgeScript)
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        throw CloudError.timeout("等待 bridge.js 注入")
    }

    // MARK: - JS 调用基础

    func evalJS(_ expression: String) async throws -> Any? {
        try await withCheckedThrowingContinuation { continuation in
            webView.evaluateJavaScript(expression) { result, error in
                if let error {
                    continuation.resume(throwing: CloudError.jsError(error.localizedDescription))
                } else {
                    continuation.resume(returning: result)
                }
            }
        }
    }

    func callBridge(_ expression: String) async throws -> [String: Any] {
        guard bridgeReady else { throw CloudError.bridgeNotReady }
        let raw = try await evalJS(expression)
        guard let dict = raw as? [String: Any] else {
            throw CloudError.invalidResponse("bridge 返回值不是对象")
        }
        if let ok = dict["ok"] as? Bool, !ok {
            let msg = dict["error"] as? String
                ?? dict["detail"] as? String
                ?? dict["code"] as? String
                ?? "未知错误"
            throw CloudError.invalidResponse(msg)
        }
        return dict
    }

    // MARK: - 页面探测与流程控制

    func probe() async throws -> ProbeInfo {
        let dict = try await callBridge("window.m7cloud.probe()")
        return ProbeInfo(dict)
    }

    func clickEnter() async throws -> [String: Any] {
        try await callBridge("window.m7cloud.clickEnter({})")
    }

    func selectQueue(preferPaid: Bool = false) async throws -> [String: Any] {
        try await callBridge("window.m7cloud.selectQueue(\(preferPaid ? "true" : "false"))")
    }

    func dismissOverlays() async throws -> [String: Any] {
        try await callBridge("window.m7cloud.dismissOverlays()")
    }

    func leaveQueue() async throws -> [String: Any] {
        try await callBridge("window.m7cloud.leaveQueue()")
    }

    func stopGame() async throws -> [String: Any] {
        try await callBridge("window.m7cloud.stopGame()")
    }

    func releaseAll() async throws -> [String: Any] {
        try await callBridge("window.m7cloud.releaseAll()")
    }

    func setClipboard(_ text: String) async throws -> [String: Any] {
        let escaped = text.replacingOccurrences(of: "\\", with: "\\\\")
                          .replacingOccurrences(of: "\"", with: "\\\"")
                          .replacingOccurrences(of: "\n", with: "\\n")
        return try await callBridge("window.m7cloud.setClipboard(\"\(escaped)\")")
    }

    // MARK: - 输入（DOM 模式，坐标 1920×1080）

    func sendKey(_ key: String, down: Bool) async throws -> [String: Any] {
        let escaped = key.replacingOccurrences(of: "\"", with: "\\\"")
        return try await callBridge("window.m7cloud.key(\"\(escaped)\", \(down ? "true" : "false"))")
    }

    func tapKey(_ key: String, holdMs: Int = 80) async throws {
        _ = try await sendKey(key, down: true)
        try? await Task.sleep(nanoseconds: UInt64(max(30, min(2000, holdMs))) * 1_000_000)
        _ = try await sendKey(key, down: false)
    }

    func sendMouse(action: String, x: Double, y: Double,
                   endX: Double? = nil, endY: Double? = nil,
                   durationMs: Int? = nil, wheelDeltaY: Double? = nil) async throws -> [String: Any] {
        var extra: [String: Any] = [:]
        if let endX { extra["endX"] = endX }
        if let endY { extra["endY"] = endY }
        if let durationMs { extra["durationMs"] = durationMs }
        if let wheelDeltaY { extra["deltaY"] = wheelDeltaY }
        let extraJSON = (try? JSONSerialization.data(withJSONObject: extra))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        return try await callBridge(
            "window.m7cloud.mouse(\"\(action)\", \(x), \(y), \(extraJSON))"
        )
    }

    func click(x: Double, y: Double) async throws {
        _ = try await sendMouse(action: "click", x: x, y: y)
    }

    func drag(fromX: Double, fromY: Double, toX: Double, toY: Double,
              durationMs: Int = 300) async throws {
        _ = try await sendMouse(action: "drag", x: fromX, y: fromY,
                                endX: toX, endY: toY, durationMs: durationMs)
    }

    // MARK: - 抓帧（JPEG dataUrl 通道）

    func captureRawFrame(quality: Int = 92,
                         cropLeft: Double = 0, cropTop: Double = 0,
                         cropWidth: Double = 1, cropHeight: Double = 1,
                         timeoutMs: Int = 4000) async throws -> RawCloudFrame {
        guard bridgeReady else { throw CloudError.bridgeNotReady }
        let reqId = channel.allocateReqId()
        let frameChannel = channel
        let crop = "[\(cropLeft),\(cropTop),\(cropWidth),\(cropHeight)]"
        let expr = "window.m7cloud.captureFrame(\(reqId), 'jpeg', \(quality), \(crop), false)"

        return try await withThrowingTaskGroup(of: RawCloudFrame.self) { group in
            group.addTask {
                try await withCheckedThrowingContinuation { continuation in
                    frameChannel.register(continuation, for: reqId)
                    Task { @MainActor in
                        do {
                            _ = try await self.evalJS(expr)
                        } catch {
                            frameChannel.fail(reqId, error)
                        }
                    }
                }
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(timeoutMs) * 1_000_000)
                throw CloudError.timeout("抓帧")
            }
            do {
                let frame = try await group.next()!
                group.cancelAll()
                return frame
            } catch {
                group.cancelAll()
                frameChannel.fail(reqId, error)
                throw error
            }
        }
    }

    func captureFrame(quality: Int = 88,
                      cropLeft: Double = 0, cropTop: Double = 0,
                      cropWidth: Double = 1, cropHeight: Double = 1,
                      timeoutMs: Int = 6000) async throws -> CloudFrame {
        let raw = try await captureRawFrame(quality: quality, cropLeft: cropLeft, cropTop: cropTop,
                                            cropWidth: cropWidth, cropHeight: cropHeight, timeoutMs: timeoutMs)
        guard let image = UIImage(data: raw.jpegData) else {
            throw CloudError.invalidResponse("抓帧图片无法解码")
        }
        return CloudFrame(image: image,
                          width: raw.width > 0 ? raw.width : Int(image.size.width),
                          height: raw.height > 0 ? raw.height : Int(image.size.height),
                          sourceWidth: raw.sourceWidth > 0 ? raw.sourceWidth : Int(image.size.width),
                          sourceHeight: raw.sourceHeight > 0 ? raw.sourceHeight : Int(image.size.height),
                          frameSeq: raw.frameSeq)
    }

    /// 退出云游戏，避免继续消耗云游戏时长。
    func exitCloudGame() async {
        do {
            try await ensureBridge(timeoutMs: 3000)
            _ = try await releaseAll()
            _ = try await stopGame()
            log("已请求退出云游戏")
        } catch {
            log("退出云游戏失败：\(error.localizedDescription)", "WARN")
        }
    }

    // MARK: - WKNavigationDelegate

    func webView(_ webView: WKWebView,
                 decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url,
              let host = url.host?.lowercased() else {
            decisionHandler(.allow)
            return
        }
        let allowed = allowedDomains.contains { host == $0 || host.hasSuffix(".\($0)") }
        if allowed || url.scheme == "about" {
            decisionHandler(.allow)
        } else if navigationAction.targetFrame == nil {
            UIApplication.shared.open(url)
            decisionHandler(.cancel)
        } else {
            decisionHandler(.cancel)
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        currentURL = webView.url?.absoluteString ?? ""
        onLog?("INFO", "页面加载完成：\(currentURL)")
        Task { @MainActor in
            try? await ensureBridge()
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        lastError = error.localizedDescription
        log("页面加载失败：\(error.localizedDescription)", "ERROR")
        bridgeReady = false
        onBridgeStateChanged?(false)
    }

    func webView(_ webView: WKWebView,
                 didFailProvisionalNavigation navigation: WKNavigation!,
                 withError error: Error) {
        lastError = error.localizedDescription
        log("页面导航失败：\(error.localizedDescription)", "ERROR")
        bridgeReady = false
        onBridgeStateChanged?(false)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        log("WebView 渲染进程被系统回收，正在重建", "WARN")
        renderAlive = false
        bridgeReady = false
        onBridgeStateChanged?(false)
        channel.failPending(CloudError.invalidResponse("渲染进程已终止"))
    }

    // MARK: - WKUIDelegate（登录弹窗需要）

    func webView(_ webView: WKWebView,
                 runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping () -> Void) {
        presentSimpleAlert(title: "提示", message: message) { _ in completionHandler() }
    }

    func webView(_ webView: WKWebView,
                 runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping (Bool) -> Void) {
        presentSimpleAlert(title: "确认", message: message, cancelable: true) { ok in
            completionHandler(ok)
        }
    }

    private func presentSimpleAlert(title: String, message: String,
                                    cancelable: Bool = false,
                                    completion: @escaping (Bool) -> Void) {
        guard let vc = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .flatMap({ $0.windows })
            .first(where: { $0.isKeyWindow })?.rootViewController else {
            completion(!cancelable)
            return
        }
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        if cancelable {
            alert.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in completion(false) })
        }
        alert.addAction(UIAlertAction(title: "确定", style: .default) { _ in completion(true) })
        vc.present(alert, animated: true)
    }
}

/// WKScriptMessageHandler 由 WKWebViewConfiguration 强持有，需要固定实例转发到当前宿主。
final class M7FrameChannelBridge: NSObject, WKScriptMessageHandler {
    static let shared = M7FrameChannelBridge()
    weak var target: M7FrameChannel?

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        target?.userContentController(userContentController, didReceive: message)
    }
}
