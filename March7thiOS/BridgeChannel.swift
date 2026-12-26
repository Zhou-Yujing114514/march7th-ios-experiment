import Foundation
import UIKit
import WebKit

/// 把 bridge.js 的 window.m7frameChannel.postMessage 接到 WKWebView 的 WKScriptMessageHandler。
/// 对应 m7a Android 的 FrameChannelCoordinator（只保留 iOS 可用的 JSON / dataUrl 通道）。
final class M7FrameChannel: NSObject, WKScriptMessageHandler, @unchecked Sendable {
    private let lock = NSLock()
    private var pending: [Int64: CheckedContinuation<RawCloudFrame, Error>] = [:]
    private var nextReqId: Int64 = 1

    var onEvent: ((String) -> Void)?

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        guard message.name == "m7frameChannel" else { return }
        guard let dict = message.body as? [String: Any] else { return }
        guard let reqId = (dict["reqId"] as? NSNumber)?.int64Value else { return }

        let ok = dict["ok"] as? Bool ?? (dict["error"] == nil)
        let continuation = lock.withLock { pending.removeValue(forKey: reqId) }
        guard let continuation else { return }

        guard ok else {
            let code = dict["errorCode"] as? String ?? "webview_frame_failed"
            let msg = dict["error"] as? String ?? "captureFrame failed"
            continuation.resume(throwing: CloudError.invalidResponse("\(code): \(msg)"))
            return
        }

        guard let dataUrl = dict["dataUrl"] as? String,
              let comma = dataUrl.firstIndex(of: ","),
              let data = Data(base64Encoded: String(dataUrl[dataUrl.index(after: comma)...])),
              !data.isEmpty else {
            continuation.resume(throwing: CloudError.invalidResponse("无效的 JPEG dataUrl"))
            return
        }

        let width = (dict["width"] as? NSNumber)?.intValue ?? 0
        let height = (dict["height"] as? NSNumber)?.intValue ?? 0
        let frame = RawCloudFrame(
            jpegData: data,
            width: width,
            height: height,
            sourceWidth: (dict["sourceWidth"] as? NSNumber)?.intValue ?? width,
            sourceHeight: (dict["sourceHeight"] as? NSNumber)?.intValue ?? height,
            frameSeq: (dict["frameSeq"] as? NSNumber)?.int64Value ?? 0,
            elapsedMs: (dict["elapsedMs"] as? NSNumber)?.intValue ?? 0
        )
        continuation.resume(returning: frame)
    }

    func allocateReqId() -> Int64 {
        lock.withLock {
            let id = nextReqId
            nextReqId += 1
            return id
        }
    }

    func register(_ continuation: CheckedContinuation<RawCloudFrame, Error>, for reqId: Int64) {
        lock.withLock { pending[reqId] = continuation }
    }

    func fail(_ reqId: Int64, _ error: Error) {
        let continuation = lock.withLock { pending.removeValue(forKey: reqId) }
        continuation?.resume(throwing: error)
    }

    func failPending(_ error: Error) {
        let items = lock.withLock { () -> [CheckedContinuation<RawCloudFrame, Error>] in
            let all = Array(pending.values)
            pending.removeAll()
            return all
        }
        items.forEach { $0.resume(throwing: error) }
    }

    /// iOS 通道适配脚本：在 bridge.js 之前注入主 frame。
    static let adapterScript: String = {
        guard let url = Bundle.main.url(forResource: "ios_channel_adapter", withExtension: "js"),
              let text = try? String(contentsOf: url, encoding: .utf8) else {
            return ""
        }
        return text
    }()

    /// m7a 原版 bridge.js，未改动核心逻辑。
    static let bridgeScript: String = {
        guard let url = Bundle.main.url(forResource: "bridge", withExtension: "js"),
              let text = try? String(contentsOf: url, encoding: .utf8) else {
            return ""
        }
        return text
    }()
}
