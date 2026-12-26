import Foundation
import Network
import WebKit

struct PythonHostFrame {
    let metadata: [String: Any]
    let jpegData: Data?
}

private final class LockedOutcome<T> {
    private let lock = NSLock()
    private var outcome: Result<T, Error>?
    func set(_ value: Result<T, Error>) { lock.withLock { outcome = value } }
    func get() -> Result<T, Error>? { lock.withLock { outcome } }
}

/// Synchronous host surface consumed by the official Python AndroidWebCloudController.
/// Python calls arrive on its dedicated worker thread; every WebKit action is marshalled
/// to the main actor and bounded by a timeout. No method may block the UI thread.
final class MobileWebCloudHostAdapter: @unchecked Sendable {
    private let host: WebCloudHost
    private let networkMonitor = NWPathMonitor()
    private let networkLock = NSLock()
    private var currentNetworkType = "unknown"

    @MainActor
    init(host: WebCloudHost) {
        self.host = host
        networkMonitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let value: String
            if path.status != .satisfied { value = "none" }
            else if path.usesInterfaceType(.cellular) { value = "cellular" }
            else if path.usesInterfaceType(.wifi) { value = "wifi" }
            else if path.usesInterfaceType(.wiredEthernet) { value = "ethernet" }
            else { value = "unknown" }
            self.networkLock.withLock { self.currentNetworkType = value }
        }
        networkMonitor.start(queue: DispatchQueue(label: "top.m7a.ios.network"))
    }

    deinit { networkMonitor.cancel() }

    private func perform<T>(timeoutMs: Int,
                            operation: @escaping @MainActor () async throws -> T) throws -> T {
        guard !Thread.isMainThread else {
            throw CloudError.invalidResponse("invalid_thread: Python 宿主调用不得阻塞主线程")
        }
        let semaphore = DispatchSemaphore(value: 0)
        let outcome = LockedOutcome<T>()
        Task { @MainActor in
            do { outcome.set(.success(try await operation())) }
            catch { outcome.set(.failure(error)) }
            semaphore.signal()
        }
        let timeout = max(0.5, Double(timeoutMs) / 1000.0)
        guard semaphore.wait(timeout: .now() + timeout) == .success,
              let result = outcome.get() else {
            throw CloudError.timeout("宿主调用 \(timeoutMs)ms")
        }
        return try result.get()
    }

    private func json(_ object: [String: Any]) -> String {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else {
            return #"{"ok":false,"code":"invalid_response","message":"宿主返回无法序列化"}"#
        }
        return text
    }

    private func errorJSON(_ error: Error) -> String {
        let text = error.localizedDescription
        let code: String
        if text.contains("invalid_thread") { code = "invalid_thread" }
        else if text.contains("渲染进程") { code = "webview_render_gone" }
        else { code = (error as? CloudError).map(mapError) ?? "webview_bridge_mismatch" }
        return json(["ok": false, "code": code, "message": text])
    }

    private func mapError(_ error: CloudError) -> String {
        switch error {
        case .bridgeNotReady: return "webview_page_not_ready"
        case .timeout: return "webview_timeout"
        case .cancelled: return "webview_call_cancelled"
        case .jsError: return "webview_eval_error"
        case .invalidResponse: return "webview_bridge_mismatch"
        }
    }

    private func callJSON(timeoutMs: Int,
                          operation: @escaping @MainActor () async throws -> [String: Any]) -> String {
        do { return json(try perform(timeoutMs: timeoutMs, operation: operation)) }
        catch { return errorJSON(error) }
    }

    // MARK: - Official 13-method host contract

    func getHostState() -> String {
        callJSON(timeoutMs: 1000) { [host, networkLock] in
            let network = networkLock.withLock { self.currentNetworkType }
            return [
                "ok": true,
                "attached": true,
                "visible": host.webView.window != nil,
                "url": host.webView.url?.absoluteString ?? host.currentURL,
                "renderAlive": host.renderAlive,
                "bridgeReady": host.bridgeReady,
                "bridgeVersion": host.bridgeVersion as Any,
                "webviewProvider": "WKWebView",
                "webviewVersion": ProcessInfo.processInfo.operatingSystemVersionString,
                "networkType": network,
                "viewportMode": host.mode.rawValue,
                "paused": false,
            ]
        }
    }

    func ensurePageReady(url: String = "", viewportMode: String = "game_1080", timeoutMs: Int = 30_000) -> String {
        callJSON(timeoutMs: timeoutMs + 1000) { [host] in
            guard let mode = CloudMode(rawValue: viewportMode) else {
                return ["ok": false, "code": "invalid_argument", "message": "Unsupported viewportMode"]
            }
            let target = url.trimmingCharacters(in: .whitespacesAndNewlines)
            if !target.isEmpty {
                guard let parsed = URL(string: target), parsed.scheme == "https",
                      parsed.host == "sr.mihoyo.com", parsed.path.hasPrefix("/cloud") else {
                    return ["ok": false, "code": "invalid_argument", "message": "URL is outside official allowlist"]
                }
            }
            if host.mode != mode || host.webView.url == nil || !host.renderAlive {
                host.resetSessionState()
                host.applyMode(mode, reload: true)
            }
            try await host.ensureBridge(timeoutMs: timeoutMs)
            return ["ok": true, "url": host.webView.url?.absoluteString ?? mode.url.absoluteString,
                    "bridgeVersion": host.bridgeVersion as Any]
        }
    }

    func setViewportMode(_ viewportMode: String, timeoutMs: Int = 10_000) -> String {
        callJSON(timeoutMs: timeoutMs + 1000) { [host] in
            guard let mode = CloudMode(rawValue: viewportMode) else {
                return ["ok": false, "code": "invalid_argument", "message": "Unsupported viewportMode"]
            }
            host.resetSessionState()
            host.applyMode(mode, reload: true)
            try await host.ensureBridge(timeoutMs: timeoutMs)
            return ["ok": true]
        }
    }

    func probePage(timeoutMs: Int = 4000) -> String {
        callJSON(timeoutMs: timeoutMs + 500) { [host] in
            guard host.renderAlive else {
                return ["ok": false, "code": "webview_render_gone", "message": "WebView render process unavailable"]
            }
            return try await host.probe().raw
        }
    }

    func evalScript(_ expression: String, timeoutMs: Int = 5000) -> String {
        callJSON(timeoutMs: timeoutMs + 500) { [host] in
            guard !expression.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return ["ok": false, "code": "invalid_argument", "message": "evalScript expression is empty"]
            }
            let value = try await host.evalJS(expression)
            if let value, JSONSerialization.isValidJSONObject(value) {
                return ["ok": true, "value": value]
            }
            return ["ok": true, "value": value ?? NSNull()]
        }
    }

    func captureFrame(format: String = "auto", quality: Int = 92,
                      cropLeft: Double = 0, cropTop: Double = 0,
                      cropWidth: Double = 1, cropHeight: Double = 1,
                      preferSource: Bool = true, timeoutMs: Int = 4000) -> PythonHostFrame {
        do {
            guard ["auto", "jpeg"].contains(format.lowercased()) else {
                return PythonHostFrame(metadata: ["ok": false, "code": "invalid_argument",
                                                  "message": "iOS 当前仅支持 JPEG 帧通道"], jpegData: nil)
            }
            guard cropLeft >= 0, cropTop >= 0, cropWidth > 0, cropHeight > 0,
                  cropLeft + cropWidth <= 1, cropTop + cropHeight <= 1 else {
                return PythonHostFrame(metadata: ["ok": false, "code": "invalid_argument",
                                                  "message": "Invalid crop rectangle"], jpegData: nil)
            }
            let frame = try perform(timeoutMs: timeoutMs + 500) { [host] in
                try await host.captureRawFrame(quality: min(max(quality, 1), 100),
                                               cropLeft: cropLeft, cropTop: cropTop,
                                               cropWidth: cropWidth, cropHeight: cropHeight,
                                               timeoutMs: timeoutMs)
            }
            return PythonHostFrame(metadata: [
                "ok": true, "format": "jpeg", "width": frame.width, "height": frame.height,
                "sourceWidth": frame.sourceWidth, "sourceHeight": frame.sourceHeight,
                "frameSeq": frame.frameSeq, "elapsedMs": frame.elapsedMs,
            ], jpegData: frame.jpegData)
        } catch {
            let response = errorJSON(error)
            let data = response.data(using: .utf8)
            let object = (try? JSONSerialization.jsonObject(with: data ?? Data())) as? [String: Any]
            return PythonHostFrame(metadata: object ?? ["ok": false, "code": "webview_frame_failed"], jpegData: nil)
        }
    }

    func sendKey(_ key: String, action: String = "tap", holdMs: Int = 100,
                 mode: String = "native", timeoutMs: Int = 3000) -> String {
        callJSON(timeoutMs: timeoutMs + 1000) { [host] in
            guard ["native", "dom"].contains(mode.lowercased()) else {
                return ["ok": false, "code": "invalid_argument", "message": "Unsupported key mode"]
            }
            // iOS has no Android KeyEvent injection. The platform backend is explicitly DOM.
            switch action.lowercased() {
            case "down": _ = try await host.sendKey(key, down: true)
            case "up": _ = try await host.sendKey(key, down: false)
            case "tap": try await host.tapKey(key, holdMs: min(max(holdMs, 30), 2000))
            default: return ["ok": false, "code": "invalid_argument", "message": "Unsupported key action"]
            }
            return ["ok": true, "backend": "dom", "requestedBackend": mode]
        }
    }

    func sendMouse(action: String, x: Double, y: Double, endX: Double, endY: Double,
                   durationMs: Int = 0, deltaY: Double = 0,
                   mode: String = "dom", timeoutMs: Int = 3000) -> String {
        callJSON(timeoutMs: timeoutMs + 1000) { [host] in
            guard mode.lowercased() == "dom" else {
                return ["ok": false, "code": "invalid_argument", "message": "iOS 鼠标仅支持 DOM 模式"]
            }
            _ = try await host.sendMouse(action: action, x: x, y: y,
                                         endX: endX, endY: endY,
                                         durationMs: durationMs > 0 ? durationMs : nil,
                                         wheelDeltaY: deltaY != 0 ? deltaY : nil)
            return ["ok": true, "backend": "dom"]
        }
    }

    func sendRelativeMove(dx: Double, dy: Double, timeoutMs: Int = 3000) -> String {
        callJSON(timeoutMs: timeoutMs + 500) { [host] in
            guard dx.isFinite, dy.isFinite, abs(dx) <= 2000, abs(dy) <= 2000 else {
                return ["ok": false, "code": "invalid_argument", "message": "Relative move is invalid"]
            }
            return try await host.callBridge("window.m7cloud.relative(\(dx),\(dy))")
        }
    }

    func releaseAllInputs() -> String {
        callJSON(timeoutMs: 2500) { [host] in
            _ = try await host.releaseAll()
            return ["ok": true]
        }
    }

    func exitCloudGame(timeoutMs: Int = 8000) -> String {
        callJSON(timeoutMs: timeoutMs + 1500) { [host] in
            _ = try? await host.releaseAll()
            let wasQueuing = (try? await host.probe().isQueuing) == true
            if wasQueuing { _ = try await host.leaveQueue() }
            else { _ = try await host.stopGame() }
            let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000)
            while Date() < deadline {
                if let probe = try? await host.probe(), !probe.isGameRunning {
                    host.resetSessionState()
                    return ["ok": true, "disconnected": true, "leftQueue": wasQueuing]
                }
                try await Task.sleep(nanoseconds: 200_000_000)
            }
            host.resetSessionState()
            return ["ok": true, "disconnected": false, "leftQueue": wasQueuing]
        }
    }

    func setClipboard(_ text: String) -> String {
        callJSON(timeoutMs: 3500) { [host] in try await host.setClipboard(text) }
    }

    func resetSessionState() -> String {
        callJSON(timeoutMs: 1000) { [host] in
            host.resetSessionState()
            return ["ok": true]
        }
    }
}
