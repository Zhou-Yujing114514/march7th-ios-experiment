import Foundation
import SwiftUI
import UIKit

// MARK: - Runtime boundary

struct OfficialRunRequest {
    let id: String
    let task: OfficialTask
    let settings: Data
    let language: String
    let workspace: URL
}

struct OfficialRunResult {
    let code: String
    let summary: String
}

enum OfficialRuntimeEvent {
    case log(level: String, message: String)
    case pythonLog(level: String, channel: String, message: String, heading: Bool, timeMs: Double)
    case phase(String)
    case step(name: String, state: String, detail: String?)
    case progress([String: JSONValue])
    case summary(String)
    case cloudState(stage: String, progress: String?)
    case ocrStarting
    case ocrReady(milliseconds: Int)
}

enum OfficialRuntimeError: LocalizedError {
    case unavailable(String)
    case alreadyRunning
    case invalidResponse(String)

    var errorDescription: String? {
        switch self {
        case .unavailable(let reason), .invalidResponse(let reason): return reason
        case .alreadyRunning: return "已有官方任务正在运行"
        }
    }
}

struct RuntimeAvailability {
    let isAvailable: Bool
    let detail: String
    static func unavailable(_ detail: String) -> RuntimeAvailability {
        RuntimeAvailability(isAvailable: false, detail: detail)
    }
}

protocol PythonExecutable: AnyObject {
    var availability: RuntimeAvailability { get }
    func run(_ request: OfficialRunRequest,
             host: MobileWebCloudHostAdapter,
             onEvent: @escaping (OfficialRuntimeEvent) -> Void) async throws -> OfficialRunResult
    func requestStop()
    func requestPause()
    func requestResume()
}

protocol OfficialTaskRuntime: AnyObject {
    var availability: RuntimeAvailability { get }
    func run(_ request: OfficialRunRequest,
             onEvent: @escaping (OfficialRuntimeEvent) -> Void) async throws -> OfficialRunResult
    func requestStop()
    func requestPause()
    func requestResume()
}

final class EmbeddedPythonRuntime: OfficialTaskRuntime {
    private let executable: PythonExecutable?
    private let host: MobileWebCloudHostAdapter

    init(host: MobileWebCloudHostAdapter, executable: PythonExecutable? = nil) {
        self.host = host
        self.executable = executable
    }

    var availability: RuntimeAvailability {
        executable?.availability ?? .unavailable("Python.xcframework 与 iOS 原生桥尚未打包；当前只能使用旧版领奖调试")
    }

    func run(_ request: OfficialRunRequest,
             onEvent: @escaping (OfficialRuntimeEvent) -> Void) async throws -> OfficialRunResult {
        guard let executable else { throw OfficialRuntimeError.unavailable(availability.detail) }
        return try await executable.run(request, host: host, onEvent: onEvent)
    }
    func requestStop() { executable?.requestStop() }
    func requestPause() { executable?.requestPause() }
    func requestResume() { executable?.requestResume() }
}

// MARK: - Durable state

struct StepResult: Codable, Identifiable, Equatable {
    var id: String { name }
    var name: String
    var status: StepStatus
    var detail: String?
}

enum StepStatus: String, Codable {
    case pending = "PENDING"
    case running = "RUNNING"
    case done = "DONE"
    case failed = "FAILED"
    case stopped = "STOPPED"
    case disabled = "DISABLED"

    init(pythonName: String) {
        switch pythonName.uppercased() {
        case "RUNNING": self = .running
        case "DONE", "SUCCEEDED": self = .done
        case "FAILED": self = .failed
        case "STOPPED": self = .stopped
        case "DISABLED", "SKIPPED": self = .disabled
        default: self = .pending
        }
    }
}

struct RunRecord: Codable, Identifiable {
    let id: String
    let task: OfficialTask
    let startedAt: Date
    var finishedAt: Date?
    var result: String?
    var summary: String?
    var steps: [StepResult]
    var failure: String?
    var coreRevision: String
    var interrupted: Bool
}

private struct StoredConfiguration: Codable {
    let schemaVersion: Int
    let selectedTask: OfficialTask
    let configuration: TaskConfiguration
}

final class TaskPersistentStore {
    private let directory: URL
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    init(directory: URL? = nil) throws {
        if let directory {
            self.directory = directory
        } else {
            let base = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                   appropriateFor: nil, create: true)
            self.directory = base.appendingPathComponent("March7thiOS", isDirectory: true)
        }
        try FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true)
        encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
    }

    var workspace: URL { directory }

    func load(contract: SettingsContract) -> (configuration: TaskConfiguration, selected: OfficialTask, warning: String?) {
        let url = directory.appendingPathComponent("settings-v2.json")
        guard FileManager.default.fileExists(atPath: url.path) else {
            return (TaskConfiguration(contract: contract), .routine, nil)
        }
        do {
            let stored = try decoder.decode(StoredConfiguration.self, from: Data(contentsOf: url))
            guard stored.schemaVersion == 2 else { throw CoreContractError.invalid("设置版本不受支持") }
            try stored.configuration.validate(against: contract)
            return (stored.configuration, stored.selectedTask, nil)
        } catch {
            let warning = "旧设置未能恢复，已使用官方默认值：\(error.localizedDescription)"
            if FileManager.default.fileExists(atPath: url.path) { preserveCorrupted(url) }
            return (TaskConfiguration(contract: contract), .routine, warning)
        }
    }

    func save(configuration: TaskConfiguration, selected: OfficialTask, against contract: SettingsContract) throws {
        try configuration.validate(against: contract)
        try atomicWrite(try encoder.encode(StoredConfiguration(schemaVersion: 2, selectedTask: selected,
                                                               configuration: configuration)),
                        to: directory.appendingPathComponent("settings-v2.json"))
    }

    func loadRecord() -> RunRecord? {
        let url = directory.appendingPathComponent("last-run.json")
        do {
            var record = try decoder.decode(RunRecord.self, from: Data(contentsOf: url))
            if record.finishedAt == nil {
                record.interrupted = true
                record.result = "interrupted"
                record.summary = "App 上次退出时任务尚未结束；未自动重跑"
                record.finishedAt = Date()
                try? saveRecord(record)
            }
            return record
        } catch {
            if FileManager.default.fileExists(atPath: url.path) { preserveCorrupted(url) }
            return nil
        }
    }

    func saveRecord(_ record: RunRecord) throws {
        try atomicWrite(try encoder.encode(record), to: directory.appendingPathComponent("last-run.json"))
    }

    func loadTimestamps() -> [String: Int64] {
        let url = directory.appendingPathComponent("task-timestamps.json")
        guard let data = try? Data(contentsOf: url),
              let values = try? decoder.decode([String: Int64].self, from: data) else { return [:] }
        return values
    }

    func saveTimestamps(_ values: [String: Int64]) throws {
        try atomicWrite(try encoder.encode(values), to: directory.appendingPathComponent("task-timestamps.json"))
    }

    private func preserveCorrupted(_ url: URL) {
        let backup = url.appendingPathExtension("corrupted-\(UUID().uuidString)")
        try? FileManager.default.moveItem(at: url, to: backup)
    }

    private func atomicWrite(_ data: Data, to url: URL) throws {
        let temporary = url.appendingPathExtension("tmp-\(UUID().uuidString)")
        try data.write(to: temporary, options: .atomic)
        if FileManager.default.fileExists(atPath: url.path) {
            _ = try FileManager.default.replaceItemAt(url, withItemAt: temporary)
        } else {
            try FileManager.default.moveItem(at: temporary, to: url)
        }
    }
}

// MARK: - Challenge teams

/// One slot of an official challenge team. The key is a character identifier
/// from character_names.json; the technique count is what the core expects,
/// where -1 means "cast the technique last, then attack normally".
struct TeamMember: Equatable, Hashable {
    var key: String
    var technique: Int

    /// The official contract accepts -1…10; anything outside that is rejected
    /// by the run validator, so editors clamp to this range.
    static let techniqueRange = -1...10
    static let maximumCount = 4
}

// Official contracts are injected into every save; no global mutable contract is used.
// MARK: - Single-writer task coordinator

@MainActor
final class TaskCoordinator: ObservableObject {
    @Published private(set) var phase: TaskPhase = .idle
    @Published private(set) var activeRunID: String?
    @Published private(set) var lastRecord: RunRecord?
    @Published private(set) var timestamps: [String: Int64] = [:]
    @Published private(set) var summary: String = ""
    @Published private(set) var errorMessage: String?
    @Published private(set) var cloudStage: String?
    @Published private(set) var cloudProgress: String?
    @Published private(set) var runtimeQuarantined = false
    @Published var selectedTask: OfficialTask
    @Published var configuration: TaskConfiguration

    let contract: CoreContractBundle
    let runtime: OfficialTaskRuntime
    /// Roster read from the pinned core, used by the challenge team editors.
    let characterCatalog: CharacterCatalog
    private let store: TaskPersistentStore
    private let onLog: (String, String) -> Void
    /// 完整日志回调：带类别、标题标记与原始时间戳。设置后优先于 onLog。
    var onLogLine: ((LogLine) -> Void)?
    private var backgroundedAt: Date?
    private var runTask: Task<Void, Never>?
    private var stopWatchdog: Task<Void, Never>?
    private var unknownSettingKeys: Set<String> = []

    var isBusy: Bool { ![.idle, .succeeded, .stopped, .failed].contains(phase) }
    var isRunning: Bool { phase == .running || phase == .preparing || phase == .waitingForGame || phase == .paused }

    init(store: TaskPersistentStore, contract: CoreContractBundle, runtime: OfficialTaskRuntime,
         onLog: @escaping (String, String) -> Void) {
        self.store = store
        self.contract = contract
        self.runtime = runtime
        self.onLog = onLog
        self.characterCatalog = CharacterCatalog.load()
        let loaded = store.load(contract: contract.settings)
        self.configuration = loaded.configuration
        self.selectedTask = loaded.selected
        self.lastRecord = store.loadRecord()
        self.timestamps = store.loadTimestamps()
        self.summary = lastRecord?.summary ?? ""
        if let warning = loaded.warning { onLog("WARN", warning) }
    }

    func select(_ task: OfficialTask) {
        guard !isBusy else { return }
        selectedTask = task
        persistSettings()
    }

    func start() {
        guard !isBusy else { return }
        guard !runtimeQuarantined else {
            errorMessage = "上一轮任务停止超时，请重新启动应用后再运行"
            return
        }
        guard unknownSettingKeys.isEmpty else {
            phase = .failed
            errorMessage = "存在未登记的设置键：\(unknownSettingKeys.sorted().joined(separator: ", "))；已阻止运行"
            return
        }
        errorMessage = nil
        do {
            let settings = try configuration.payloadData(against: contract.settings)
            try store.save(configuration: configuration, selected: selectedTask, against: contract.settings)
            let runID = UUID().uuidString
            let record = RunRecord(id: runID, task: selectedTask, startedAt: Date(), finishedAt: nil,
                                   result: nil, summary: nil,
                                   steps: Self.plannedSteps(for: selectedTask, configuration: configuration),
                                   failure: nil, coreRevision: contract.settings.upstreamRevision, interrupted: false)
            activeRunID = runID
            phase = .preparing
            UIApplication.shared.isIdleTimerDisabled = true
            summary = ""
            lastRecord = record
            try store.saveRecord(record)
            let request = OfficialRunRequest(id: runID, task: selectedTask, settings: settings,
                                             language: "zh_CN", workspace: store.workspace)
            let runtime = self.runtime
            runTask = Task { [weak self] in
                do {
                    let result = try await runtime.run(request) { [weak self] event in
                        Task { @MainActor [weak self] in self?.receive(event, runID: runID) }
                    }
                    await self?.finish(result: result, runID: runID)
                } catch {
                    await self?.finish(error: error, runID: runID)
                }
            }
        } catch {
            activeRunID = nil
            runTask = nil
            UIApplication.shared.isIdleTimerDisabled = false
            phase = .failed
            errorMessage = error.localizedDescription
            logApp("ERROR", error.localizedDescription)
        }
    }

    func stop() {
        guard let runID = activeRunID, isBusy, phase != .stopping else { return }
        phase = .stopping
        runtime.requestStop()
        markRunningStepsStopped()
        logApp("WARN", "已请求停止任务 \(runID)，等待安全收尾")
        stopWatchdog?.cancel()
        stopWatchdog = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 60_000_000_000)
            guard !Task.isCancelled else { return }
            self?.stopTimedOut(runID)
        }
    }

    func pause() {
        guard activeRunID != nil, phase == .running || phase == .waitingForGame else { return }
        phase = .paused
        runtime.requestPause()
    }

    func resume() {
        guard activeRunID != nil, phase == .paused else { return }
        phase = .running
        runtime.requestResume()
    }

    func didEnterBackground() {
        backgroundedAt = Date()
        pause()
    }

    func didEnterForeground() {
        defer { backgroundedAt = nil }
        guard phase == .paused, let backgroundedAt else { return }
        if Date().timeIntervalSince(backgroundedAt) >= 180 {
            summary = "后台停留超过 3 分钟，正在安全结束本轮"
            stop()
        } else {
            resume()
        }
    }

    func binding(for key: String) -> Binding<Bool> {
        Binding(get: { self.configuration[key]?.boolValue ?? false },
                set: {
                    guard self.isKnownSetting(key), self.configuration[key]?.boolValue != nil else {
                        self.rejectUnknownSetting(key)
                        return
                    }
                    self.configuration[key] = .bool($0)
                    self.persistSettings()
                })
    }

    func stringBinding(for key: String) -> Binding<String> {
        Binding(get: { self.configuration[key]?.stringValue ?? "" },
                set: {
                    guard self.isKnownSetting(key), self.configuration[key]?.stringValue != nil else {
                        self.rejectUnknownSetting(key)
                        return
                    }
                    self.configuration[key] = .string($0)
                    self.persistSettings()
                })
    }

    func intBinding(for key: String, range: ClosedRange<Int>) -> Binding<Int> {
        Binding(get: { self.configuration[key]?.intValue ?? range.lowerBound },
                set: {
                    guard self.isKnownSetting(key), self.configuration[key]?.intValue != nil else {
                        self.rejectUnknownSetting(key)
                        return
                    }
                    self.configuration[key] = .int(min(max($0, range.lowerBound), range.upperBound))
                    self.persistSettings()
                })
    }

    func intArrayBinding(for key: String, index: Int, range: ClosedRange<Int>) -> Binding<Int> {
        Binding(get: {
            guard let values = self.configuration[key]?.arrayValue, values.indices.contains(index) else { return range.lowerBound }
            return values[index].intValue ?? range.lowerBound
        }, set: { newValue in
            guard self.isKnownSetting(key), var values = self.configuration[key]?.arrayValue,
                  values.indices.contains(index) else {
                self.rejectUnknownSetting(key)
                return
            }
            values[index] = .int(min(max(newValue, range.lowerBound), range.upperBound))
            self.configuration[key] = .array(values)
            self.persistSettings()
        })
    }

    func listBinding(for key: String) -> Binding<String> {
        Binding(get: {
            self.configuration[key]?.arrayValue?.compactMap(\.stringValue).joined(separator: "\n") ?? ""
        }, set: {
            guard self.isKnownSetting(key), self.configuration[key]?.arrayValue != nil else {
                self.rejectUnknownSetting(key)
                return
            }
            let values = $0.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            self.configuration[key] = .array(values.map(JSONValue.string))
            self.persistSettings()
        })
    }

    // MARK: Challenge teams

    /// Current members of one official team, in the order they enter battle.
    func team(_ key: String) -> [TeamMember] {
        (configuration[key]?.arrayValue ?? []).compactMap { entry in
            guard let fields = entry.arrayValue, fields.count == 2,
                  let name = fields[0].stringValue, let technique = fields[1].intValue else { return nil }
            return TeamMember(key: name, technique: technique)
        }
    }

    /// Rewrite one team. The official validator rejects an empty team, a
    /// duplicate character and a technique outside -1…10, so the guard runs here
    /// rather than letting an invalid edit travel all the way to the run.
    func setTeam(_ key: String, _ members: [TeamMember]) {
        guard isKnownSetting(key), configuration[key]?.arrayValue != nil else {
            rejectUnknownSetting(key)
            return
        }
        let clamped = members.prefix(TeamMember.maximumCount).map {
            TeamMember(key: $0.key, technique: min(max($0.technique, TeamMember.techniqueRange.lowerBound),
                                                    TeamMember.techniqueRange.upperBound))
        }
        guard (1...TeamMember.maximumCount).contains(clamped.count),
              clamped.allSatisfy({ !$0.key.isEmpty }),
              Set(clamped.map(\.key)).count == clamped.count else { return }
        configuration[key] = .array(clamped.map { .array([.string($0.key), .int($0.technique)]) })
        persistSettings()
    }

    /// The nine divergent-universe stations in the order the core documents
    /// them. A fixed order keeps the steppers from jumping around as priorities
    /// change; the values themselves still come from the settings object.
    static let divergentStations = ["战斗", "精英", "事件", "奖励", "异常", "铸造", "空白", "商店", "财富"]

    /// Ordered station list of the divergent universe. The official setting is
    /// an object of station name to priority, which keeps the nine names in one
    /// place instead of a parallel array that could drift out of order.
    func stationPriority(_ key: String) -> [(station: String, priority: Int)] {
        let values = configuration[key]?.objectValue ?? [:]
        return Self.divergentStations.compactMap { name in
            guard let priority = values[name]?.intValue else { return nil }
            return (name, priority)
        }
    }

    func setStationPriority(_ key: String, station: String, priority: Int) {
        guard isKnownSetting(key), var values = configuration[key]?.objectValue,
              values[station]?.intValue != nil else {
            rejectUnknownSetting(key)
            return
        }
        values[station] = .int(min(max(priority, 1), values.count))
        configuration[key] = .object(values)
        persistSettings()
    }

    /// Multi-select over a fixed name list, stored as a JSON array of strings.
    func containsName(_ key: String, _ name: String) -> Bool {
        (configuration[key]?.arrayValue ?? []).contains { $0.stringValue == name }
    }

    func toggleName(_ key: String, _ name: String) {
        guard isKnownSetting(key), let existing = configuration[key]?.arrayValue else {
            rejectUnknownSetting(key)
            return
        }
        var names = existing.compactMap(\.stringValue)
        if let index = names.firstIndex(of: name) { names.remove(at: index) } else { names.append(name) }
        configuration[key] = .array(names.map(JSONValue.string))
        persistSettings()
    }

    // MARK: Bulk edits

    /// Apply several settings at once, used by the currency-wars presets where
    /// type, difficulty, strategy and fast mode only make sense together. One
    /// save at the end keeps the store from writing four times and from
    /// validating a half-applied combination.
    func setValues(_ values: [String: JSONValue]) {
        for (key, value) in values {
            guard isKnownSetting(key), configuration[key] != nil else {
                rejectUnknownSetting(key)
                continue
            }
            configuration[key] = value
        }
        persistSettings()
    }

    private func isKnownSetting(_ key: String) -> Bool {
        contract.settings.requiredKeys.contains(key)
    }

    private func rejectUnknownSetting(_ key: String) {
        unknownSettingKeys.insert(key)
        let message = "拒绝未登记或类型不符的设置键：\(key)"
        errorMessage = message
        logApp("ERROR", message)
    }

    private func persistSettings() {
        do { try store.save(configuration: configuration, selected: selectedTask, against: contract.settings) }
        catch { errorMessage = error.localizedDescription; logApp("ERROR", error.localizedDescription) }
    }

    private func receive(_ event: OfficialRuntimeEvent, runID: String) {
        guard activeRunID == runID, var record = lastRecord, record.id == runID else { return }
        switch event {
        case .log(let level, let message):
            emitLog(level: level, category: .task, message: message, heading: false, timeMs: nil)
        case .pythonLog(let level, let channel, let message, let heading, let timeMs):
            let isDiag = level.uppercased() == "DEBUG"
            emitLog(level: level, category: (channel == "DEVICE" || isDiag) ? .device : .task, message: message, heading: heading, timeMs: timeMs)
        case .phase(let name):
            if let next = TaskPhase(pythonName: name) { phase = next }
        case .step(let name, let state, let detail):
            let canonical = Self.canonicalStepName(name)
            let status = StepStatus(pythonName: state)
            if let index = record.steps.firstIndex(where: { Self.canonicalStepName($0.name) == canonical }) {
                record.steps[index].status = status
                record.steps[index].detail = detail
            } else {
                record.steps.append(StepResult(name: canonical, status: status, detail: detail))
            }
        case .progress(let values):
            for key in contract.settings.progressKeys {
                guard key != "power_plan", let seconds = values[key]?.doubleValue, seconds > 0 else { continue }
                // Python timestamps are seconds. Convert to UI milliseconds exactly once.
                timestamps[key] = Int64((seconds * 1000).rounded())
            }
            if let used = values["already_used_codes"]?.arrayValue {
                configuration["already_used_codes"] = .array(used)
                persistSettings()
            }
            persistTimestamps()
        case .summary(let text): summary = text; record.summary = text
        case .cloudState(let stage, let progress): cloudStage = stage; cloudProgress = progress
        case .ocrStarting: summary = "正在初始化 OCR"
        case .ocrReady(let milliseconds): summary = "OCR 已就绪（\(milliseconds)ms）"
        }
        lastRecord = record
        persist(record)
    }

    /// 步骤状态变化走步骤明细展示，不再刷进运行日志；其余宿主级提示归入 APP 类。
    private func logApp(_ level: String, _ message: String) {
        emitLog(level: level, category: .app, message: message, heading: false, timeMs: nil)
    }

    private func emitLog(level: String, category: LogCategory, message: String, heading: Bool, timeMs: Double?) {
        let parsed = LogLevel.parse(level)
        if parsed == .error { errorMessage = message }
        let time = timeMs.map { Date(timeIntervalSince1970: $0 / 1000.0) } ?? Date()
        let line = LogLine(time: time, level: parsed, category: category, message: message, heading: heading)
        if let onLogLine {
            onLogLine(line)
        } else {
            self.onLog(level, message)
        }
    }

    static func canonicalStepName(_ name: String) -> String {
        switch name {
        case "货币战争积分奖励": return "货币战争"
        case "差分宇宙积分奖励": return "差分宇宙"
        default: return name
        }
    }

    /// 与 android_task.py 的 _run_webcloud_composite 步骤顺序一致。是否到期由核心决定，
    /// 未入列的步骤保持 pending（界面显示「没有执行」），不再把整轮误判成失败。
    static func plannedSteps(for task: OfficialTask, configuration: TaskConfiguration) -> [StepResult] {
        func flag(_ key: String) -> Bool { configuration[key]?.boolValue ?? false }
        guard task == .routine || task == .main else {
            return [StepResult(name: task.stepName, status: .pending, detail: nil)]
        }
        var names: [String] = []
        let powerEnable = flag("power_enable")
        let rewardEnable = flag("reward_enable")
        let dailyEnable = flag("daily_enable")
        if rewardEnable && flag("reward_redemption_code_enable") { names.append("兑换码") }
        if powerEnable && flag("break_down_level_four_relicset") { names.append("每周遗器清理") }
        if powerEnable && flag("build_target_enable") { names.append("培养目标") }
        let doubleEnabled = flag("activity_enable") && (flag("activity_gardenofplenty_enable")
            || flag("activity_realmofthestrange_enable")
            || flag("activity_planarfissure_enable"))
        if powerEnable || doubleEnabled { names.append("查询支援实训") }
        let anyActivity = flag("activity_enable") && (flag("activity_dailycheckin_enable")
            || flag("activity_gardenofplenty_enable")
            || flag("activity_realmofthestrange_enable")
            || flag("activity_planarfissure_enable"))
        if anyActivity { names.append("活动") }
        if powerEnable && flag("echo_of_war_enable") { names.append("历战余响") }
        if powerEnable { names.append("清体力") }
        if task == .main {
            if flag("asset_manager_enable") && flag("asset_self_molding_resin_enable") { names.append("合成自塑尘脂") }
            if flag("asset_manager_enable") && (flag("asset_ember_special_pass_enable")
                || flag("asset_ember_regular_pass_enable")
                || flag("asset_ember_tracks_of_destiny_enable")) { names.append("余烬兑换") }
            if flag("currencywars_enable") { names.append("货币战争") }
            if flag("weekly_divergent_enable") { names.append("差分宇宙") }
            if flag("forgottenhall_enable") { names.append("混沌回忆") }
            if flag("purefiction_enable") { names.append("虚构叙事") }
            if flag("apocalyptic_enable") { names.append("末日幻影") }
        }
        if rewardEnable { names.append("日常领奖") }
        if dailyEnable || (rewardEnable && flag("reward_quest_enable")) { names.append("每日实训") }
        return names.map { StepResult(name: $0, status: .pending, detail: nil) }
    }

    private func persist(_ record: RunRecord) {
        do { try store.saveRecord(record) }
        catch { logApp("ERROR", "运行记录保存失败：\(error.localizedDescription)") }
    }

    private func persistTimestamps() {
        do { try store.saveTimestamps(timestamps) }
        catch { logApp("ERROR", "进度时间戳保存失败：\(error.localizedDescription)") }
    }

    private func stopTimedOut(_ runID: String) {
        guard activeRunID == runID else { return }
        runtimeQuarantined = true
        errorMessage = "停止超过 60 秒；已隔离当前运行时，请重新启动应用"
        summary = errorMessage ?? summary
        if var record = lastRecord, record.id == runID {
            record.failure = "stop_timeout_quarantined"
            record.summary = summary
            lastRecord = record
            persist(record)
        }
        logApp("ERROR", errorMessage ?? "停止超时")
    }

    private func finish(result: OfficialRunResult, runID: String) {
        stopWatchdog?.cancel()
        stopWatchdog = nil
        runtimeQuarantined = false
        guard activeRunID == runID, var record = lastRecord else { return }
        record.finishedAt = Date()
        record.result = result.code
        record.summary = result.summary
        summary = result.summary
        if result.code == "success" {
            // 与官方一致：信任核心返回的结果码。未到期未入列的周常步骤保持未执行，不再误判失败。
            record.steps = record.steps.map {
                if $0.status == .running { return StepResult(name: $0.name, status: .done, detail: $0.detail) }
                return $0
            }
            phase = .succeeded
        } else if result.code == "stopped" || contract.tasks.handoffs[result.code] != nil {
            phase = .stopped
            record.steps = record.steps.map { $0.status == .running || $0.status == .pending ?
                StepResult(name: $0.name, status: .stopped, detail: $0.detail) : $0 }
            if let handoff = contract.tasks.handoffs[result.code] {
                record.summary = handoff
                summary = handoff
            }
        } else {
            phase = .failed
            record.failure = result.code
            record.steps = record.steps.map {
                if $0.status == .running { return StepResult(name: $0.name, status: .failed, detail: result.summary) }
                if $0.status == .pending { return StepResult(name: $0.name, status: .stopped, detail: $0.detail) }
                return $0
            }
            errorMessage = result.summary
        }
        lastRecord = record
        persist(record)
        activeRunID = nil
        runTask = nil
        UIApplication.shared.isIdleTimerDisabled = false
    }

    private func finish(error: Error, runID: String) {
        let result = OfficialRunResult(code: (error as? OfficialRuntimeError).map { _ in "runtime_unavailable" } ?? "runtime_error",
                                       summary: error.localizedDescription)
        finish(result: result, runID: runID)
    }

    private func markRunningStepsStopped() {
        guard var record = lastRecord else { return }
        record.steps = record.steps.map { $0.status == .running || $0.status == .pending ?
            StepResult(name: $0.name, status: .stopped, detail: $0.detail) : $0 }
        lastRecord = record
        persist(record)
    }
}

enum TaskPhase: String {
    case idle, preparing, waitingForGame, running, paused, stopping, cleaning, succeeded, stopped, failed

    init?(pythonName: String) {
        switch pythonName.uppercased() {
        case "IDLE": self = .idle
        case "PREPARING": self = .preparing
        case "WAITING_FOR_GAME": self = .waitingForGame
        case "RUNNING": self = .running
        case "PAUSED": self = .paused
        case "STOPPING": self = .stopping
        case "CLEANING": self = .cleaning
        case "SUCCEEDED": self = .succeeded
        case "STOPPED": self = .stopped
        case "FAILED": self = .failed
        default: return nil
        }
    }
}
