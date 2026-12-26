//
//  CPythonExecutable.swift
//  March7thiOS
//
//  The real PythonExecutable. It owns the embedded CPython 3.14 interpreter,
//  hands the official core a native object it can call back into, and turns the
//  official event stream into OfficialRuntimeEvent values for the coordinator.
//
//  Threading: the interpreter is started and every run happens on a single
//  dedicated serial queue. WebKit work is still marshalled to the main actor by
//  MobileWebCloudHostAdapter, so this queue only ever blocks on Python and on
//  the adapter's bounded waits — never on the UI thread itself.
//

import Foundation

// MARK: - Python stdout/stderr sink

/// C 层把 Python 的 print、logging、警告和 traceback 逐行回调到这里。
/// 回调可能发生在 Python 工作线程，因此统一切回主线程写入日志区。
enum PythonLogSink {
    static var handler: ((Int32, String) -> Void)?

    static func install(_ handler: @escaping (Int32, String) -> Void) {
        PythonLogSink.handler = handler
        M7ASetLogCallback(m7aPythonLogCallback, nil)
    }
}

@_cdecl("m7a_python_log_callback")
func m7aPythonLogCallback(_ context: UnsafeMutableRawPointer?,
                          _ level: Int32,
                          _ message: UnsafePointer<CChar>?) {
    guard let message else { return }
    let text = String(cString: message)
    DispatchQueue.main.async {
        PythonLogSink.handler?(level, text)
    }
}

// MARK: - Locating the runtime inside the app bundle

/// Where the embedded interpreter, the pinned official core and the iOS shim
/// live on disk. Resolving this once keeps the failure message specific: a
/// missing framework and a missing core are different problems and should not
/// collapse into "runtime unavailable".
/// A setup problem with a message meant for the person holding the phone.
/// `Result` only accepts an `Error` failure, and a bare `String` cannot conform
/// to it, so the detail is wrapped instead of silently losing it.
struct CPythonSetupError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

struct CPythonEnvironment {
    /// Directory that contains `lib/python3.14`; passed to PyConfig.home.
    let home: URL
    /// Directory that contains `Python.framework`.
    let framework: URL
    /// Where the build phase unpacked the wheelhouse. It lives beside the core
    /// rather than inside Python.framework so the embedded framework stays a
    /// pristine, separately signed artifact.
    let sitePackages: URL
    /// Root of the pinned March7thAssistant checkout (`module`, `tasks`, `utils`).
    let coreRoot: URL
    /// Directory holding `ios_task.py`.
    let shimDirectory: URL

    static let pythonVersion = "3.14"

    /// The interpreter's home is not always the framework root: the BeeWare
    /// support package keeps `lib/python3.14` *outside* Python.framework, so the
    /// build phase copies it to `March7thCore/python-home` and that location is
    /// what a correctly packaged app resolves to. Probe the framework-internal
    /// layouts too, and report every concrete path that was checked on failure.
    static func resolve(bundle: Bundle = .main) -> Result<CPythonEnvironment, CPythonSetupError> {
        guard let frameworksURL = bundle.privateFrameworksURL else {
            return .failure(CPythonSetupError("无法定位 App 的 Frameworks 目录"))
        }
        guard let resourceURL = bundle.resourceURL else {
            return .failure(CPythonSetupError("无法定位 App 的 Resources 目录"))
        }
        let framework = frameworksURL.appendingPathComponent("Python.framework", isDirectory: true)
        let fileManager = FileManager.default

        let bundledHome = resourceURL.appendingPathComponent("March7thCore/python-home", isDirectory: true)
        let homeCandidates = [
            bundledHome,
            framework,
            framework.appendingPathComponent("Resources", isDirectory: true),
            framework.appendingPathComponent("Versions/Current", isDirectory: true),
        ]
        guard let home = homeCandidates.first(where: {
            fileManager.fileExists(atPath: $0.appendingPathComponent("lib/python\(pythonVersion)/os.py").path)
        }) else {
            let checked = homeCandidates.map(\.path).joined(separator: "、")
            return .failure(CPythonSetupError("找不到 CPython 标准库（lib/python\(pythonVersion)/os.py），已检查：\(checked)"))
        }

        let coreRoot = resourceURL.appendingPathComponent("March7thCore", isDirectory: true)
        guard fileManager.fileExists(atPath: coreRoot.appendingPathComponent("module").path) else {
            return .failure(CPythonSetupError("官方核心未打包（缺少 March7thCore/module）"))
        }
        // `_asyncio`, `_json`, `zlib` … are device extensions; without them the
        // interpreter starts and then fails on the first stdlib import.
        guard fileManager.fileExists(atPath: home.appendingPathComponent("lib/python\(pythonVersion)/lib-dynload").path) else {
            return .failure(CPythonSetupError("标准库缺少 lib-dynload（\(home.path)/lib/python\(pythonVersion)/lib-dynload）"))
        }
        let shimDirectory = coreRoot.appendingPathComponent("ios", isDirectory: true)
        guard fileManager.fileExists(atPath: shimDirectory.appendingPathComponent("ios_task.py").path) else {
            return .failure(CPythonSetupError("iOS 入口未打包（缺少 March7thCore/ios/ios_task.py）"))
        }

        // A missing site-packages directory is not fatal: the official core only
        // needs the standard library plus whatever the wheelhouse provided, and
        // an empty directory still lets the interpreter start so the failure
        // surfaces as an ImportError naming the missing module.
        let sitePackages = coreRoot.appendingPathComponent("site-packages", isDirectory: true)

        return .success(CPythonEnvironment(home: home,
                                          framework: framework,
                                          sitePackages: sitePackages,
                                          coreRoot: coreRoot,
                                          shimDirectory: shimDirectory))
    }
}

// MARK: - The executable

final class CPythonExecutable: PythonExecutable, @unchecked Sendable {
    private let adapter: MobileWebCloudHostAdapter
    private let queue = DispatchQueue(label: "top.m7a.ios.python", qos: .userInitiated)

    private let stateLock = NSLock()
    private var interpreterStarted = false
    private var runInFlight = false
    private var lastSummary = ""
    private var eventSink: ((OfficialRuntimeEvent) -> Void)?
    private var activeRequestID: String?

    /// Backing store for the frame handed to Python. CPython copies the bytes
    /// out immediately, but the pointer must stay valid for the duration of the
    /// call, so it lives here rather than in a local `withUnsafeBytes` scope.
    private var frameStorage: UnsafeMutableRawPointer?
    private var frameStorageSize = 0

    init(adapter: MobileWebCloudHostAdapter) {
        self.adapter = adapter
    }

    deinit {
        frameStorage?.deallocate()
    }

    // MARK: Availability

    var availability: RuntimeAvailability {
        switch CPythonEnvironment.resolve() {
        case .success:
            return RuntimeAvailability(isAvailable: true, detail: "CPython \(CPythonEnvironment.pythonVersion) 已嵌入")
        case .failure(let reason):
            return .unavailable(reason.description)
        }
    }

    // MARK: Running

    func run(_ request: OfficialRunRequest,
             host: MobileWebCloudHostAdapter,
             onEvent: @escaping (OfficialRuntimeEvent) -> Void) async throws -> OfficialRunResult {
        let environment: CPythonEnvironment
        switch CPythonEnvironment.resolve() {
        case .success(let resolved):
            environment = resolved
        case .failure(let reason):
            throw OfficialRuntimeError.unavailable(reason.description)
        }

        guard claimRun(requestID: request.id, sink: onEvent) else {
            throw OfficialRuntimeError.alreadyRunning
        }

        do {
            let code = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, Error>) in
                queue.async { [self] in
                    do {
                        try startInterpreterIfNeeded(environment)
                        let result = try execute(request, environment: environment)
                        continuation.resume(returning: result)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
            let summary = takeSummary()
            return OfficialRunResult(code: code, summary: summary)
        } catch {
            releaseRun()
            throw error
        }
    }

    func requestStop() {
        queue.async { M7APythonRequestStop() }
    }

    func requestPause() {
        queue.async { M7APythonRequestPause() }
    }

    func requestResume() {
        queue.async { M7APythonRequestResume() }
    }

    // MARK: Run bookkeeping

    private func claimRun(requestID: String, sink: @escaping (OfficialRuntimeEvent) -> Void) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard !runInFlight else { return false }
        runInFlight = true
        activeRequestID = requestID
        lastSummary = ""
        eventSink = sink
        return true
    }

    private func releaseRun() {
        stateLock.lock()
        defer { stateLock.unlock() }
        runInFlight = false
        activeRequestID = nil
        eventSink = nil
    }

    private func takeSummary() -> String {
        stateLock.lock()
        defer { stateLock.unlock() }
        let summary = lastSummary
        runInFlight = false
        activeRequestID = nil
        eventSink = nil
        return summary
    }

    private func currentSink() -> ((OfficialRuntimeEvent) -> Void)? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return eventSink
    }

    // MARK: Interpreter lifecycle

    private func startInterpreterIfNeeded(_ environment: CPythonEnvironment) throws {
        if interpreterStarted { return }

        PythonLogSink.handler?(0, "正在初始化 CPython 3.14，home=\(environment.home.path)")
        var message: UnsafeMutablePointer<CChar>?
        let started = environment.home.path.withCString { M7APythonStart($0, &message) }
        guard started == 0 else {
            let reason = message.map { String(cString: $0) } ?? "CPython 初始化失败"
            if let message { M7AFreeString(message) }
            PythonLogSink.handler?(2, "CPython 初始化失败：\(reason)")
            throw OfficialRuntimeError.unavailable(reason)
        }
        interpreterStarted = true

        // The official core resolves `android_task` and the gameplay packages
        // relative to these three roots, in this order of specificity.
        for path in [environment.sitePackages.path,
                     environment.shimDirectory.path,
                     environment.coreRoot.appendingPathComponent("Android/app/src/main/python").path,
                     environment.coreRoot.path] {
            var pathError: UnsafeMutablePointer<CChar>?
            let added = path.withCString { M7APythonAddSearchPath($0, &pathError) }
            if added != 0 {
                let reason = pathError.map { String(cString: $0) } ?? "无法加入搜索路径 \(path)"
                if let pathError { M7AFreeString(pathError) }
                PythonLogSink.handler?(2, "加入 Python 搜索路径失败：\(reason)")
                throw OfficialRuntimeError.unavailable(reason)
            }
        }
        PythonLogSink.handler?(0, "CPython 初始化完成，官方核心与依赖搜索路径已就绪")
    }

    private func execute(_ request: OfficialRunRequest, environment: CPythonEnvironment) throws -> String {
        guard let settingsText = String(data: request.settings, encoding: .utf8) else {
            throw OfficialRuntimeError.invalidResponse("设置无法解码为 UTF-8 JSON")
        }

        PythonLogSink.handler?(0, "开始执行任务 \(request.task.rawValue)，runID=\(request.id)")
        var callbacks = M7AHostCallbacks()
        callbacks.context = Unmanaged.passUnretained(self).toOpaque()
        callbacks.callHost = { context, method, arguments in
            guard let context, let method, let arguments else { return nil }
            let executable = Unmanaged<CPythonExecutable>.fromOpaque(context).takeUnretainedValue()
            return executable.handleHostCall(method: String(cString: method),
                                             arguments: String(cString: arguments))
        }
        callbacks.captureHost = { context, arguments, dataOut, lengthOut in
            guard let context, let arguments else { return nil }
            let executable = Unmanaged<CPythonExecutable>.fromOpaque(context).takeUnretainedValue()
            return executable.handleCapture(arguments: String(cString: arguments),
                                            dataOut: dataOut,
                                            lengthOut: lengthOut)
        }
        callbacks.emit = { context, event, payload in
            guard let context, let event, let payload else { return }
            let executable = Unmanaged<CPythonExecutable>.fromOpaque(context).takeUnretainedValue()
            executable.handleEvent(name: String(cString: event), payload: String(cString: payload))
        }

        var codePointer: UnsafeMutablePointer<CChar>?
        var errorPointer: UnsafeMutablePointer<CChar>?

        let status = environment.coreRoot.path.withCString { coreRoot in
            request.workspace.path.withCString { workspace in
                request.id.withCString { runID in
                    request.task.rawValue.withCString { task in
                        settingsText.withCString { settings in
                            request.language.withCString { language in
                                M7APythonRun(callbacks, coreRoot, workspace, runID, task,
                                             settings, language, &codePointer, &errorPointer)
                            }
                        }
                    }
                }
            }
        }

        if status != 0 {
            let reason = errorPointer.map { String(cString: $0) } ?? "官方核心运行失败"
            if let errorPointer { M7AFreeString(errorPointer) }
            if let codePointer { M7AFreeString(codePointer) }
            PythonLogSink.handler?(2, "任务 \(request.task.rawValue) 失败：\(reason)")
            throw OfficialRuntimeError.invalidResponse(reason)
        }

        let code = codePointer.map { String(cString: $0) } ?? "runtime_error"
        if let codePointer { M7AFreeString(codePointer) }
        PythonLogSink.handler?(0, "任务 \(request.task.rawValue) 返回：\(code)")
        return code
    }

    // MARK: Python -> native host calls

    /// ``method`` is one of the thirteen names IOSWebHost emits. Unknown names
    /// answer a structured error instead of crashing: a mismatch here should
    /// degrade one call, not tear down a run halfway through a battle.
    private func handleHostCall(method: String, arguments: String) -> UnsafeMutablePointer<CChar>? {
        let payload = Self.decode(arguments)
        let response: String
        switch method {
        case "getHostState":
            response = adapter.getHostState()
        case "ensurePageReady":
            response = adapter.ensurePageReady(
                url: payload["url"] as? String ?? "",
                viewportMode: payload["viewportMode"] as? String ?? "game_1080",
                timeoutMs: Self.int(payload["timeoutMs"], default: 30_000))
        case "setViewportMode":
            response = adapter.setViewportMode(
                payload["viewportMode"] as? String ?? "game_1080",
                timeoutMs: Self.int(payload["timeoutMs"], default: 10_000))
        case "probePage":
            response = adapter.probePage(timeoutMs: Self.int(payload["timeoutMs"], default: 4_000))
        case "evalScript":
            response = adapter.evalScript(
                payload["expression"] as? String ?? "",
                timeoutMs: Self.int(payload["timeoutMs"], default: 5_000))
        case "sendKey":
            response = adapter.sendKey(
                payload["key"] as? String ?? "",
                action: payload["action"] as? String ?? "tap",
                holdMs: Self.int(payload["holdMs"], default: 100),
                mode: payload["mode"] as? String ?? "native",
                timeoutMs: Self.int(payload["timeoutMs"], default: 3_000))
        case "sendMouse":
            response = adapter.sendMouse(
                action: payload["action"] as? String ?? "tap",
                x: Self.double(payload["x"]),
                y: Self.double(payload["y"]),
                endX: Self.double(payload["endX"]),
                endY: Self.double(payload["endY"]),
                durationMs: Self.int(payload["durationMs"], default: 0),
                deltaY: Self.double(payload["deltaY"]),
                mode: payload["mode"] as? String ?? "dom",
                timeoutMs: Self.int(payload["timeoutMs"], default: 3_000))
        case "sendRelativeMove":
            response = adapter.sendRelativeMove(
                dx: Self.double(payload["dx"]),
                dy: Self.double(payload["dy"]),
                timeoutMs: Self.int(payload["timeoutMs"], default: 3_000))
        case "releaseAllInputs":
            response = adapter.releaseAllInputs()
        case "exitCloudGame":
            response = adapter.exitCloudGame(timeoutMs: Self.int(payload["timeoutMs"], default: 8_000))
        case "setClipboard":
            response = adapter.setClipboard(payload["text"] as? String ?? "")
        case "resetSessionState":
            response = adapter.resetSessionState()
        case "captureFrame":
            // Routed through capture_host by IOSWebHost; answering an error keeps
            // a caller that guesses wrong from silently receiving an empty frame.
            response = Self.errorJSON(code: "wrong_channel",
                                      message: "captureFrame 必须走 capture_host 通道")
        default:
            response = Self.errorJSON(code: "unknown_host_method",
                                      message: "iOS 宿主未实现 \(method)")
        }
        return strdup(response)
    }

    private func handleCapture(arguments: String,
                               dataOut: UnsafeMutablePointer<UnsafeRawPointer?>?,
                               lengthOut: UnsafeMutablePointer<Int>?) -> UnsafeMutablePointer<CChar>? {
        let payload = Self.decode(arguments)
        let frame = adapter.captureFrame(
            format: payload["format"] as? String ?? "auto",
            quality: Self.int(payload["quality"], default: 92),
            cropLeft: Self.double(payload["cropLeft"]),
            cropTop: Self.double(payload["cropTop"]),
            cropWidth: payload["cropWidth"] == nil ? 1 : Self.double(payload["cropWidth"]),
            cropHeight: payload["cropHeight"] == nil ? 1 : Self.double(payload["cropHeight"]),
            preferSource: payload["preferSource"] as? Bool ?? true,
            timeoutMs: Self.int(payload["timeoutMs"], default: 4_000))

        let metadataText = (try? JSONSerialization.data(withJSONObject: frame.metadata))
            .flatMap { String(data: $0, encoding: .utf8) }
            ?? Self.errorJSON(code: "metadata_encoding_failed", message: "帧元数据无法序列化")

        if let jpeg = frame.jpegData, !jpeg.isEmpty {
            stateLock.lock()
            if frameStorageSize < jpeg.count {
                frameStorage?.deallocate()
                frameStorage = UnsafeMutableRawPointer.allocate(byteCount: jpeg.count, alignment: 1)
                frameStorageSize = jpeg.count
            }
            let storage = frameStorage
            stateLock.unlock()

            if let storage {
                jpeg.withUnsafeBytes { buffer in
                    if let base = buffer.baseAddress {
                        storage.copyMemory(from: base, byteCount: jpeg.count)
                    }
                }
                dataOut?.pointee = UnsafeRawPointer(storage)
                lengthOut?.pointee = jpeg.count
            } else {
                dataOut?.pointee = nil
                lengthOut?.pointee = 0
            }
        } else {
            dataOut?.pointee = nil
            lengthOut?.pointee = 0
        }
        return strdup(metadataText)
    }

    // MARK: Python -> Swift events

    private func handleEvent(name: String, payload: String) {
        let body = Self.decode(payload)
        let args = body["args"] as? [Any] ?? []
        let event: OfficialRuntimeEvent?

        switch name {
        case "log":
            // [timestampMs, level, channel, message, isTitle]
            let level = (args.count > 1 ? args[1] as? String : nil) ?? "INFO"
            let message = (args.count > 3 ? args[3] as? String : nil) ?? ""
            event = .log(level: level, message: message)
        case "console":
            // Python stdout/stderr 逐行转发：print、logging、未捕获 traceback。
            // payload: { level, text, stream }
            let level = (body["level"] as? String) ?? "INFO"
            let text = (body["text"] as? String) ?? ""
            event = .log(level: level, message: text)
        case "phase":
            event = .phase(body["name"] as? String ?? "UNKNOWN")
        case "step":
            event = .step(name: body["name"] as? String ?? "",
                          state: body["state"] as? String ?? "",
                          detail: body["detail"] as? String)
        case "progress":
            let values = body["values"] as? [String: Any] ?? [:]
            event = .progress(values.compactMapValues(Self.jsonValue))
        case "summary":
            let text = body["text"] as? String ?? ""
            stateLock.lock()
            lastSummary = text
            stateLock.unlock()
            event = .summary(text)
        case "cloudState":
            let stage = (args.count > 0 ? args[0] as? String : nil) ?? ""
            let progress = args.count > 1 ? args[1] as? String : nil
            event = .cloudState(stage: stage, progress: progress)
        case "ocrStarting":
            event = .ocrStarting
        case "ocrReady":
            event = .ocrReady(milliseconds: (args.first as? Int) ?? 0)
        case "gameReady":
            // No dedicated case; the phase is what the UI actually keys on.
            event = .phase("GAME_READY")
        case "cleaning":
            event = .phase("CLEANING")
        case "gameEvent":
            let label = (args.first as? String) ?? "game_event"
            event = .phase(label.uppercased())
        default:
            event = nil
        }

        guard let event, let sink = currentSink() else { return }
        // Events arrive on the Python worker thread; the coordinator is main-actor
        // bound and the ordering of logs and steps must survive the hop.
        DispatchQueue.main.async { sink(event) }
    }

    // MARK: Small helpers

    private static func decode(_ text: String) -> [String: Any] {
        guard let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return [:]
        }
        return object
    }

    private static func int(_ value: Any?, default fallback: Int) -> Int {
        if let value = value as? Int { return value }
        if let value = value as? Double { return Int(value) }
        if let value = value as? NSNumber { return value.intValue }
        if let value = value as? String, let parsed = Int(value) { return parsed }
        return fallback
    }

    private static func double(_ value: Any?) -> Double {
        if let value = value as? Double { return value }
        if let value = value as? Int { return Double(value) }
        if let value = value as? NSNumber { return value.doubleValue }
        if let value = value as? String, let parsed = Double(value) { return parsed }
        return 0
    }

    private static func jsonValue(_ value: Any) -> JSONValue? {
        switch value {
        case let value as Bool: return .bool(value)
        case let value as Int: return .int(value)
        case let value as Double: return .double(value)
        case let value as String: return .string(value)
        case let value as [Any]: return .array(value.compactMap(jsonValue))
        case let value as [String: Any]: return .object(value.compactMapValues(jsonValue))
        case is NSNull: return .null
        default: return nil
        }
    }

    private static func errorJSON(code: String, message: String) -> String {
        let object: [String: Any] = ["ok": false, "code": code, "message": message]
        guard let data = try? JSONSerialization.data(withJSONObject: object),
              let text = String(data: data, encoding: .utf8) else {
            return "{\"ok\":false,\"code\":\"\(code)\"}"
        }
        return text
    }
}
