import Foundation

// MARK: - JSON values shared with the official Python settings contract

enum JSONValue: Codable, Equatable {
    case string(String)
    case int(Int)
    case double(Double)
    case bool(Bool)
    case array([JSONValue])
    case object([String: JSONValue])
    case null

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { self = .null }
        else if let value = try? container.decode(Bool.self) { self = .bool(value) }
        else if let value = try? container.decode(Int.self) { self = .int(value) }
        else if let value = try? container.decode(Double.self) { self = .double(value) }
        else if let value = try? container.decode(String.self) { self = .string(value) }
        else if let value = try? container.decode([JSONValue].self) { self = .array(value) }
        else { self = .object(try container.decode([String: JSONValue].self)) }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let value): try container.encode(value)
        case .int(let value): try container.encode(value)
        case .double(let value): try container.encode(value)
        case .bool(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        case .null: try container.encodeNil()
        }
    }

    var boolValue: Bool? { if case .bool(let value) = self { return value }; return nil }
    var stringValue: String? { if case .string(let value) = self { return value }; return nil }
    var intValue: Int? {
        switch self {
        case .int(let value): return value
        case .double(let value) where value.rounded() == value: return Int(value)
        default: return nil
        }
    }
    var doubleValue: Double? {
        switch self {
        case .int(let value): return Double(value)
        case .double(let value): return value
        default: return nil
        }
    }
    var arrayValue: [JSONValue]? { if case .array(let value) = self { return value }; return nil }
    var objectValue: [String: JSONValue]? { if case .object(let value) = self { return value }; return nil }

    private var shape: String {
        switch self {
        case .string: return "string"
        case .int, .double: return "number"
        case .bool: return "bool"
        case .array: return "array"
        case .object: return "object"
        case .null: return "null"
        }
    }

    func hasSameShape(as other: JSONValue) -> Bool {
        switch (self, other) {
        case (.int, .double), (.double, .int): return true
        case (.array, .array):
            // Arrays in the official schema include heterogeneous tuple rows and
            // nullable support slots. Their element rules are validated below by
            // the owning setting; only the top-level JSON type is generic.
            return true
        case (.object(let lhs), .object(let rhs)):
            return lhs.allSatisfy { key, value in
                guard let expected = rhs[key], value != .null else { return true }
                return value.hasSameShape(as: expected)
            }
        default: return shape == other.shape
        }
    }
}

// MARK: - Versioned generated contracts

struct SettingsContract: Decodable {
    let schemaVersion: Int
    let upstreamRevision: String
    let runMode: String
    let requiredKeys: [String]
    let defaults: [String: JSONValue]
    let fixedSettings: [String: JSONValue]
    let progressKeys: [String]
}

struct TaskDescriptor: Decodable, Identifiable {
    let id: String
    let title: String
    let symbol: String
    let order: Int
}

struct TasksContract: Decodable {
    let schemaVersion: Int
    let upstreamRevision: String
    let runMode: String
    let tasks: [TaskDescriptor]
    let handoffs: [String: String]
    let loopMaximumConsecutiveFailures: Int
}

struct CoreContractBundle {
    let settings: SettingsContract
    let tasks: TasksContract

    static func load(bundle: Bundle = .main) throws -> CoreContractBundle {
        let settings = try Self.decode(SettingsContract.self, name: "settings-v1", bundle: bundle)
        let tasks = try Self.decode(TasksContract.self, name: "tasks-v1", bundle: bundle)
        guard settings.schemaVersion == 1, tasks.schemaVersion == 1,
              settings.upstreamRevision == tasks.upstreamRevision,
              settings.runMode == "WEBVIEW_CLOUD", tasks.runMode == "WEBVIEW_CLOUD",
              Set(settings.requiredKeys) == Set(settings.defaults.keys),
              settings.requiredKeys.count == settings.defaults.count,
              tasks.tasks.map(\.id) == OfficialTask.allCases.map(\.rawValue),
              tasks.loopMaximumConsecutiveFailures == 3 else {
            throw CoreContractError.invalid("核心契约版本、任务顺序或设置键集合不一致")
        }
        return CoreContractBundle(settings: settings, tasks: tasks)
    }

    private static func decode<T: Decodable>(_ type: T.Type, name: String, bundle: Bundle) throws -> T {
        guard let url = bundle.url(forResource: name, withExtension: "json") else {
            throw CoreContractError.invalid("缺少核心契约 \(name).json")
        }
        do { return try JSONDecoder().decode(type, from: Data(contentsOf: url)) }
        catch { throw CoreContractError.invalid("核心契约 \(name).json 读取失败：\(error.localizedDescription)") }
    }
}

enum CoreContractError: LocalizedError {
    case invalid(String)
    var errorDescription: String? {
        switch self { case .invalid(let message): return message }
    }
}

// MARK: - Official WEBVIEW_CLOUD task IDs; order mirrors TaskModel.kt

enum OfficialTask: String, CaseIterable, Identifiable, Codable {
    case main = "MAIN"
    case routine = "ROUTINE"
    case daily = "DAILY"
    case power = "POWER"
    case redeem = "REDEEM"
    case currencyWars = "CURRENCY_WARS"
    case currencyWarsLoop = "CURRENCY_WARS_LOOP"
    case divergent = "DIVERGENT"
    case divergentLoop = "DIVERGENT_LOOP"
    case forgottenHall = "FORGOTTEN_HALL"
    case pureFiction = "PURE_FICTION"
    case apocalyptic = "APOCALYPTIC"
    case unknowable = "UNKNOWABLE"
    case dreamland = "DREAMLAND"

    var id: String { rawValue }
    var title: String {
        switch self {
        case .main: return "完整运行"
        case .routine: return "日常"
        case .daily: return "每日实训"
        case .power: return "清体力"
        case .redeem: return "兑换码"
        case .currencyWars: return "货币战争"
        case .currencyWarsLoop: return "货币战争 · 循环"
        case .divergent: return "差分宇宙"
        case .divergentLoop: return "差分宇宙 · 循环"
        case .forgottenHall: return "混沌回忆"
        case .pureFiction: return "虚构叙事"
        case .apocalyptic: return "末日幻影"
        case .unknowable: return "模拟宇宙·不可知域"
        case .dreamland: return "二相乐园游梦记"
        }
    }
    var stepName: String {
        switch self {
        case .main, .routine: return title
        case .currencyWars, .currencyWarsLoop: return "货币战争"
        case .divergent, .divergentLoop: return "差分宇宙"
        case .unknowable: return "模拟宇宙·不可知域"
        default: return title
        }
    }
    var symbol: String {
        switch self {
        case .main: return "play.circle.fill"
        case .routine: return "sun.max.fill"
        case .daily: return "checklist"
        case .power: return "bolt.fill"
        case .redeem: return "ticket.fill"
        case .currencyWars, .currencyWarsLoop: return "dollarsign.circle.fill"
        case .divergent, .divergentLoop: return "sparkles.rectangle.stack.fill"
        case .forgottenHall: return "moon.stars.fill"
        case .pureFiction: return "book.fill"
        case .apocalyptic: return "flame.fill"
        case .unknowable: return "cube.transparent.fill"
        case .dreamland: return "gamecontroller.fill"
        }
    }
}

// MARK: - Validated mutable settings

struct TaskConfiguration: Codable, Equatable {
    private(set) var values: [String: JSONValue]

    init(contract: SettingsContract) { values = contract.defaults }
    init(values: [String: JSONValue]) { self.values = values }

    subscript(key: String) -> JSONValue? {
        get { values[key] }
        set { values[key] = newValue }
    }

    func payloadData(against contract: SettingsContract) throws -> Data {
        let checked = try validatedValues(against: contract)
        return try JSONEncoder().encode(checked)
    }

    func validate(against contract: SettingsContract) throws {
        _ = try validatedValues(against: contract)
    }

    private func validatedValues(against contract: SettingsContract) throws -> [String: JSONValue] {
        guard Set(values.keys) == Set(contract.requiredKeys) else {
            let missing = Set(contract.requiredKeys).subtracting(values.keys).sorted()
            let extra = Set(values.keys).subtracting(contract.requiredKeys).sorted()
            throw CoreContractError.invalid("设置键不匹配，缺少 \(missing)，多出 \(extra)")
        }
        for key in contract.requiredKeys {
            guard let value = values[key], let expected = contract.defaults[key], value.hasSameShape(as: expected) else {
                throw CoreContractError.invalid("设置 \(key) 的类型与官方契约不一致")
            }
        }
        try validateRanges()
        return values
    }

    private func validateRanges() throws {
        func range(_ key: String, _ bounds: ClosedRange<Int>) throws {
            guard let number = values[key]?.intValue, bounds.contains(number) else {
                throw CoreContractError.invalid("设置 \(key) 超出允许范围 \(bounds)")
            }
        }
        try range("cloud_game_max_queue_time", 0...120)
        try range("build_target_ornament_weekly_count", 0...7)
        try range("borrow_scroll_times", 1...10)
        try range("echo_of_war_start_day_of_week", 1...7)
        try range("weekly_relic_cleanup_day_of_week", 1...7)
        try range("currencywars_time_limit", 0...1440)
        try range("weekly_divergent_level", 1...6)
        try range("unknowable_difficulty", 0...6)
        try range("unknowable_team_number", 1...19)
        try range("unknowable_rewrite_limit", 0...999)
        try range("unknowable_count", 1...99)
        try range("unknowable_time_limit", 0...1440)
        try range("unknowable_max_restarts", 0...20)
        if let team = values["instance_team_number"]?.stringValue,
           !(1...12).contains(Int(team) ?? -1) {
            throw CoreContractError.invalid("队伍编号必须在 1…12")
        }
        if let name = values["currencywars_remembrance_trailblazer_name"]?.stringValue,
           name.count > 24 || name.unicodeScalars.contains(where: { $0.value < 32 }) {
            throw CoreContractError.invalid("记忆开拓者名称无效")
        }
        for (prefix, maximum) in [("forgottenhall", 12), ("purefiction", 4), ("apocalyptic", 4)] {
            guard let level = values["\(prefix)_level"]?.arrayValue,
                  level.count == 2, let start = level[0].intValue, let end = level[1].intValue,
                  start >= 1, end >= start, end <= maximum else {
                throw CoreContractError.invalid("设置 \(prefix)_level 层数范围无效")
            }
            for index in 1...3 { try validateTeam(values["\(prefix)_team\(index)"]) }
        }
        try validateTeam(values["daily_memory_one_team"])
        let stations: Set<String> = ["战斗", "精英", "事件", "奖励", "异常", "铸造", "空白", "商店", "财富"]
        if let priorities = values["divergent_station_priority"]?.objectValue {
            guard Set(priorities.keys) == stations,
                  priorities.values.allSatisfy({ ($0.intValue ?? 0) >= 1 && ($0.intValue ?? 0) <= stations.count }) else {
                throw CoreContractError.invalid("差分宇宙站点优先级无效")
            }
        }
        if let disabled = values["divergent_station_disabled"]?.arrayValue {
            let names = disabled.compactMap(\.stringValue)
            guard names.count == disabled.count, Set(names).count == names.count, Set(names).isSubset(of: stations) else {
                throw CoreContractError.invalid("差分宇宙禁用站点无效")
            }
        }
        if let plan = values["power_plan"]?.arrayValue {
            guard plan.count <= 8 else { throw CoreContractError.invalid("体力计划最多 8 项") }
            for item in plan {
                guard let fields = item.arrayValue, fields.count == 3,
                      fields[0].stringValue?.isEmpty == false,
                      fields[1].stringValue?.isEmpty == false,
                      let count = fields[2].intValue, (1...999).contains(count) else {
                    throw CoreContractError.invalid("体力计划格式无效")
                }
            }
        }
        if let friends = values["borrow_friends"]?.arrayValue {
            var keys: Set<String> = []
            guard friends.count <= 6 else { throw CoreContractError.invalid("助战列表最多 6 项") }
            for entry in friends {
                guard let row = entry.arrayValue, row.count == 2,
                      let key = row[0].stringValue, !key.isEmpty,
                      row[1].stringValue != nil else {
                    throw CoreContractError.invalid("助战项必须是 [角色ID, 好友备注] 二元项")
                }
                if key != "None" && !keys.insert(key).inserted {
                    throw CoreContractError.invalid("真实助战角色不能重复；None 空位可以重复")
                }
            }
        }
        if let codes = values["redemption_code"]?.arrayValue {
            guard codes.count <= 20, codes.allSatisfy({ ($0.stringValue?.count ?? 33) <= 32 }) else {
                throw CoreContractError.invalid("兑换码数量或长度无效")
            }
        }
    }

    private func validateTeam(_ value: JSONValue?) throws {
        guard let members = value?.arrayValue, (1...4).contains(members.count) else {
            throw CoreContractError.invalid("挑战队伍必须包含 1…4 名角色")
        }
        let names = members.compactMap { $0.arrayValue?.first?.stringValue }
        guard Set(names).count == members.count else {
            throw CoreContractError.invalid("挑战队伍不能包含重复角色")
        }
        for member in members {
            guard let fields = member.arrayValue, fields.count == 2,
                  fields[0].stringValue?.isEmpty == false,
                  let technique = fields[1].intValue, (-1...10).contains(technique) else {
                throw CoreContractError.invalid("挑战队伍成员或秘技次数无效")
            }
        }
    }
}
