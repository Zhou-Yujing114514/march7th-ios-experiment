import SwiftUI
import Foundation
import UIKit

// MARK: - 任务副标题与图标（对齐官方 TaskTexts / TaskPages 的 brief 规则）

struct InstanceCatalog {
    static let shared = InstanceCatalog()

    private(set) var namesByType: [String: [String: String]] = [:]

    private init() {
        guard let resource = Bundle.main.resourceURL else { return }
        let url = resource.appendingPathComponent("March7thCore/assets/config/instance_names.json")
        guard let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: [String: String]] else {
            return
        }
        namesByType = object
    }

    var types: [String] {
        let preferred = ["拟造花萼（金）", "拟造花萼（赤）", "凝滞虚影", "侵蚀隧洞", "饰品提取", "历战余响"]
        let known = preferred.filter { namesByType[$0] != nil || $0 == "拟造花萼（金）" }
        let rest = namesByType.keys.filter { !preferred.contains($0) }.sorted()
        return known.isEmpty ? preferred : known + rest
    }

    func label(type: String, id: String) -> String {
        guard !id.isEmpty, id != "无" else { return id }
        guard type == "拟造花萼（赤）" || type == "拟造花萼（金）" else { return id }
        if let detail = namesByType[type]?[id], !detail.isEmpty, !detail.contains("跳过"), type == "拟造花萼（赤）" {
            return "\(id) · \(detail)"
        }
        return id
    }

    func options(for type: String) -> [String] {
        let keys = Array((namesByType[type] ?? [:]).keys)
        let sorted = keys.sorted()
        return sorted.isEmpty ? ["无"] : sorted
    }
}

enum TaskBrief {
    static func routine(_ c: TaskConfiguration) -> String {
        var items: [String] = []
        let rewardOn = c["reward_enable"]?.boolValue ?? false
        if rewardOn && (c["reward_redemption_code_enable"]?.boolValue ?? false) { items.append("兑换码") }
        let activityOn = (c["activity_enable"]?.boolValue ?? false) && (
            (c["activity_dailycheckin_enable"]?.boolValue ?? false)
            || (c["activity_gardenofplenty_enable"]?.boolValue ?? false)
            || (c["activity_realmofthestrange_enable"]?.boolValue ?? false)
            || (c["activity_planarfissure_enable"]?.boolValue ?? false)
        )
        if activityOn { items.append("活动") }
        if c["power_enable"]?.boolValue ?? false { items.append("清体力") }
        if rewardOn { items.append("领取奖励") }
        if (c["daily_enable"]?.boolValue ?? false) || (rewardOn && (c["reward_quest_enable"]?.boolValue ?? false)) {
            items.append("每日实训")
        }
        guard !items.isEmpty else { return "现在什么都不会做，点开打开要做的事" }
        return "一次做完：\(items.joined(separator: "、"))"
    }

    static func main(_ c: TaskConfiguration) -> String {
        var extras: [String] = []
        if c["asset_manager_enable"]?.boolValue ?? false { extras.append("月常资产") }
        if c["currencywars_enable"]?.boolValue ?? false { extras.append("货币战争") }
        if c["weekly_divergent_enable"]?.boolValue ?? false { extras.append("差分宇宙") }
        if (c["forgottenhall_enable"]?.boolValue ?? false)
            || (c["purefiction_enable"]?.boolValue ?? false)
            || (c["apocalyptic_enable"]?.boolValue ?? false) {
            extras.append("逐光捡金")
        }
        guard !extras.isEmpty else { return "现在和日常一样，还没加入周常、月常" }
        return "日常，再加上\(extras.joined(separator: "、"))"
    }

    static func daily(_ c: TaskConfiguration) -> String {
        let dailyOn = c["daily_enable"]?.boolValue ?? false
        let collectOn = (c["reward_enable"]?.boolValue ?? false) && (c["reward_quest_enable"]?.boolValue ?? false)
        switch (dailyOn, collectOn) {
        case (true, true): return "补做还没完成的实训任务，领取活跃度和礼盒"
        case (false, true): return "只领取已经完成的实训奖励"
        case (true, false): return "补做还没完成的实训任务，不领取奖励"
        default: return "现在什么都不会做"
        }
    }

    static func power(_ c: TaskConfiguration) -> String {
        let type = c["instance_type"]?.stringValue ?? "拟造花萼（金）"
        let names = c["instance_names"]?.objectValue ?? [:]
        let id = names[type]?.stringValue ?? "无"
        let name = InstanceCatalog.shared.label(type: type, id: id)
        let plan = c["power_plan"]?.arrayValue ?? []
        let target = c["build_target_enable"]?.boolValue ?? false
        let main: String
        if plan.isEmpty && target {
            main = "按培养目标刷到开拓力不够，读不到时刷「\(name)」"
        } else if plan.isEmpty {
            main = "一直刷「\(name)」，直到开拓力不够再打一次"
        } else {
            let count = plan.count
            let keep = c["power_plan_continue"]?.boolValue ?? true
            if keep && target {
                main = "先打体力计划（\(count) 项），再按培养目标刷到开拓力不够"
            } else if keep {
                main = "先打体力计划（\(count) 项），再刷「\(name)」到开拓力不够"
            } else {
                main = "只打体力计划（\(count) 项）"
            }
        }
        let fuel = c["use_fuel"]?.boolValue ?? false
        let reserve = c["use_reserved_trailblaze_power"]?.boolValue ?? false
        if reserve && fuel { return "\(main)，会使用后备开拓力和燃料" }
        if reserve { return "\(main)，会使用后备开拓力" }
        if fuel { return "\(main)，会使用燃料" }
        return main
    }

    static func redeem(_ c: TaskConfiguration) -> String {
        let codes = (c["redemption_code"]?.arrayValue ?? []).compactMap { $0.stringValue }.filter { !$0.isEmpty }
        return codes.isEmpty ? "获取直播和活动的兑换码，一键兑换" : "一键兑换列表里的 \(codes.count) 个兑换码"
    }

    static func currencyWars(_ c: TaskConfiguration) -> String {
        let type = (c["currencywars_type"]?.stringValue ?? "overclock") == "normal" ? "标准博弈" : "超频博弈"
        let diff: String
        switch c["currencywars_rank_difficulty"]?.stringValue ?? "lowest" {
        case "lowest": diff = "最低职级"
        case "current": diff = "当前职级"
        case "highest": diff = "最高职级"
        case "promotion_cap": diff = "晋升点封顶档"
        default: diff = "最低职级"
        }
        return "\(type) · \(diff)"
    }

    static func divergent(_ c: TaskConfiguration) -> String {
        let type = (c["weekly_divergent_type"]?.stringValue ?? "cycle") == "normal" ? "常规演算" : "周期演算"
        let level = c["weekly_divergent_level"]?.intValue ?? 5
        return "\(type) · 难度 \(level)"
    }

    static func unknowable(_ c: TaskConfiguration) -> String {
        let mode = c["unknowable_mode"]?.stringValue ?? "分形档案"
        if mode == "庸众集" { return "庸众集 · 按顺序挑战六关" }
        let diff = c["unknowable_difficulty"]?.intValue ?? 0
        let count = c["unknowable_count"]?.intValue ?? 1
        return "分形档案 · 难题 \(diff) · 通关 \(count) 次"
    }

    static func challenge(_ prefix: String, _ c: TaskConfiguration) -> String {
        let levels = (c["\(prefix)_level"]?.arrayValue ?? []).compactMap { $0.intValue }
        let base = levels.count >= 2 ? "第 \(levels[0])–\(levels[1]) 关" : "按配置关卡挑战"
        return (c["\(prefix)_stellar_enable"]?.boolValue ?? false) ? "\(base) · 补星" : base
    }

    static func summary(for task: OfficialTask, config: TaskConfiguration) -> String {
        switch task {
        case .routine: return routine(config)
        case .main: return main(config)
        case .daily: return daily(config)
        case .power: return power(config)
        case .redeem: return redeem(config)
        case .currencyWars, .currencyWarsLoop: return currencyWars(config)
        case .divergent, .divergentLoop: return divergent(config)
        case .forgottenHall: return challenge("forgottenhall", config)
        case .pureFiction: return challenge("purefiction", config)
        case .apocalyptic: return challenge("apocalyptic", config)
        case .unknowable: return unknowable(config)
        case .dreamland: return "推剧情、打无尽，做完自动领奖"
        }
    }

    static func symbol(for task: OfficialTask) -> String {
        switch task {
        case .routine: return "checklist"
        case .main: return "play.circle.fill"
        case .daily: return "checkmark.square"
        case .power: return "bolt.fill"
        case .redeem: return "ticket.fill"
        case .currencyWars, .currencyWarsLoop: return "circle.circle"
        case .divergent, .divergentLoop: return "globe"
        case .forgottenHall, .pureFiction, .apocalyptic: return "trophy.fill"
        case .unknowable: return "sparkles"
        case .dreamland: return "waveform"
        }
    }

    /// 官方「周一 4:00 刷新」周常判定：时间戳落在本周一 4:00 之后视为本周已完成。
    static func doneThisWeek(_ timestampKey: String, timestamps: [String: Int64]) -> Bool {
        guard let ms = timestamps[timestampKey], ms > 0 else { return false }
        let now = Date()
        let cal = Calendar.current
        let weekday = cal.component(.weekday, from: now) // 周日=1，周一=2
        let daysSinceMonday = (weekday + 5) % 7
        guard let thisMonday = cal.date(byAdding: .day, value: -daysSinceMonday, to: cal.startOfDay(for: now)) else { return false }
        let candidate = cal.date(byAdding: .hour, value: 4, to: thisMonday) ?? thisMonday
        let weekStart = now >= candidate ? candidate : (cal.date(byAdding: .day, value: -7, to: candidate) ?? candidate)
        return Date(timeIntervalSince1970: Double(ms) / 1000.0) >= weekStart
    }
}

// MARK: - 任务列表页（对齐截图 4：常规任务 / 专项任务）

struct OfficialTasksView: View {
    @ObservedObject var coordinator: TaskCoordinator
    var homeTask: OfficialTask
    let onSelectTask: (OfficialTask) -> Void
    let onOpenChallengeHub: () -> Void

    @Environment(\.m7Palette) private var theme
    @State private var segment = 0

    var body: some View {
        VStack(spacing: 0) {
            ScreenTitle(title: "任务", subtitle: "点开看会做什么、改设置，也能在里面直接开始")
                .padding(.horizontal, 16)
            OfficialSegmented(options: ["常规任务", "专项任务"], selected: segment) { index in
                segment = index
            }
            .padding(.horizontal, 16)

            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if segment == 0 {
                        regularContent
                    } else {
                        specialContent
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 24)
            }
            .background(theme.background)
        }
        .background(theme.background)
    }

    private var regularContent: some View {
        VStack(alignment: .leading, spacing: 0) {
            SectionLabel(text: "常用")
            PanelBox {
                VStack(spacing: 0) {
                    taskButtonRow(.routine, badges: routineBadges())
                    divider
                    taskButtonRow(.main, badges: homeBadges(.main))
                    divider
                    taskButtonRow(.daily, badges: homeBadges(.daily))
                    divider
                    taskButtonRow(.power, badges: homeBadges(.power))
                    divider
                    taskButtonRow(.redeem, badges: homeBadges(.redeem))
                }
            }

            SectionLabel(text: "每周", trailing: "周一 4:00 刷新")
            PanelBox {
                VStack(spacing: 0) {
                    taskButtonRow(.currencyWars,
                                  badges: weeklyBadges(homeTask: homeTask == .currencyWars, doneKey: "currencywars_timestamp"))
                    divider
                    taskButtonRow(.divergent,
                                  badges: weeklyBadges(homeTask: homeTask == .divergent, doneKey: "weekly_divergent_timestamp"))
                    divider
                    Button { onOpenChallengeHub() } label: {
                        M7Row(symbol: "trophy.fill", iconTone: .active, title: "逐光捡金",
                              badges: homeBadgesForGroup(["FORGOTTEN_HALL", "PURE_FICTION", "APOCALYPTIC"]),
                              summary: "混沌回忆、虚构叙事、末日幻影") {
                            chevron
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var specialContent: some View {
        VStack(alignment: .leading, spacing: 0) {
            SectionLabel(text: "专项任务", trailing: "不并进日常，单独运行")
            PanelBox {
                VStack(spacing: 0) {
                    taskButtonRow(.unknowable, badges: homeBadges(.unknowable))
                    divider
                    taskButtonRow(.dreamland, badges: homeBadges(.dreamland))
                    divider
                    taskButtonRow(.currencyWarsLoop, badges: homeBadges(.currencyWarsLoop))
                    divider
                    taskButtonRow(.divergentLoop, badges: homeBadges(.divergentLoop))
                }
            }
            Text("专项任务直接在页内按任务详情里的设置运行，适合单独补打或调试某个玩法。")
                .font(.system(size: 12))
                .foregroundStyle(theme.onSurfaceVariant)
                .padding(.horizontal, 16)
                .padding(.top, 10)
        }
    }

    private var chevron: some View {
        Image(systemName: "chevron.right")
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(theme.outline)
    }

    private var divider: some View { RowDivider() }

    private func taskButtonRow(_ task: OfficialTask, badges: [BrandBadge]) -> some View {
        Button { onSelectTask(task) } label: {
            M7Row(symbol: TaskBrief.symbol(for: task), iconTone: .active, title: task.title,
                  badges: badges, summary: TaskBrief.summary(for: task, config: coordinator.configuration)) {
                chevron
            }
        }
        .buttonStyle(.plain)
    }

    private func homeBadges(_ task: OfficialTask) -> [BrandBadge] {
        homeTask == task ? [BrandBadge(text: "首页", kind: .neutral)] : []
    }

    private func homeBadgesForGroup(_ rawIDs: [String]) -> [BrandBadge] {
        let selected = coordinator.selectedTask.rawValue
        return rawIDs.contains(selected) ? [BrandBadge(text: "当前选中", kind: .neutral)] : []
    }

    private func routineBadges() -> [BrandBadge] {
        var list = [BrandBadge(text: "推荐", kind: .pink)]
        if homeTask == .routine { list.append(BrandBadge(text: "首页", kind: .neutral)) }
        return list
    }

    private func weeklyBadges(homeTask: Bool, doneKey: String) -> [BrandBadge] {
        var list: [BrandBadge] = []
        if homeTask { list.append(BrandBadge(text: "首页", kind: .neutral)) }
        if TaskBrief.doneThisWeek(doneKey, timestamps: coordinator.timestamps) {
            list.append(BrandBadge(text: "本周已完成", kind: .green))
        }
        return list
    }
}

// MARK: - 逐光捡金汇总页（混沌回忆、虚构叙事、末日幻影）

struct ChallengeHubView: View {
    @ObservedObject var coordinator: TaskCoordinator
    let onSelect: (OfficialTask) -> Void

    @Environment(\.m7Palette) private var theme

    var body: some View {
        VStack(spacing: 0) {
            SectionLabel(text: "逐光捡金")
                .padding(.horizontal, 16)
            ScrollView {
                VStack(spacing: 12) {
                    PanelBox {
                        VStack(spacing: 0) {
                            hubRow(.forgottenHall, doneKey: "forgottenhall_timestamp")
                            RowDivider()
                            hubRow(.pureFiction, doneKey: "purefiction_timestamp")
                            RowDivider()
                            hubRow(.apocalyptic, doneKey: "apocalyptic_timestamp")
                        }
                    }
                    NoticeText(text: "点进任意一项可以编辑三支队伍、关卡区间和星琼设置，然后在页内直接开始。")
                        .padding(.horizontal, 4)
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 24)
            }
        }
        .background(theme.background)
    }

    private func hubRow(_ task: OfficialTask, doneKey: String) -> some View {
        var badges: [BrandBadge] = []
        if TaskBrief.doneThisWeek(doneKey, timestamps: coordinator.timestamps) {
            badges.append(BrandBadge(text: "本周已完成", kind: .green))
        }
        return Button { onSelect(task) } label: {
            M7Row(symbol: TaskBrief.symbol(for: task), iconTone: .active, title: task.title,
                  badges: badges, summary: TaskBrief.summary(for: task, config: coordinator.configuration)) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(theme.outline)
            }
        }
        .buttonStyle(.plain)
    }
}

// MARK: - 单个任务详情页（说明、步骤、设置、队伍、页内开始）

private struct TeamSheetItem: Identifiable {
    let key: String
    let title: String
    var id: String { key }
}

struct OfficialTaskDetailView: View {
    @ObservedObject var coordinator: TaskCoordinator
    let task: OfficialTask
    var isHomeTask: Bool
    let onSetHomeTask: () -> Void
    let onStart: (OfficialTask) -> Void
    let onStop: () -> Void
    let onPause: () -> Void
    let onResume: () -> Void
    let onShowLive: () -> Void

    @Environment(\.m7Palette) private var theme
    @State private var teamSheet: TeamSheetItem?

    private var config: TaskConfiguration { coordinator.configuration }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    headerCard
                    stepsCard
                    settingsGroups
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 20)
            }
            .background(theme.background)
            actionBar
        }
        .background(theme.background)
        .sheet(item: $teamSheet) { item in
            TeamEditorView(coordinator: coordinator, teamKey: item.key, title: item.title)
        }
    }

    private var headerCard: some View {
        PanelBox(padding: 16) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 12) {
                    IconBadge(symbol: TaskBrief.symbol(for: task), tone: .active, size: 44)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(task.title)
                            .font(.system(size: 18, weight: .bold))
                            .foregroundStyle(theme.onSurface)
                        Text(isHomeTask ? "当前首页默认任务" : "网页云游戏运行")
                            .font(.system(size: 12))
                            .foregroundStyle(theme.onSurfaceVariant)
                    }
                    Spacer(minLength: 4)
                    if !isHomeTask {
                        Button("设为首页") { onSetHomeTask() }
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(theme.primary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .overlay(Capsule().stroke(theme.primary.opacity(0.5), lineWidth: 1))
                    }
                }
                Text(TaskBrief.summary(for: task, config: config))
                    .font(.system(size: 14))
                    .foregroundStyle(theme.onSurfaceVariant)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.top, 8)
    }

    private var stepsCard: some View {
        let names = TaskCoordinator.plannedSteps(for: task, configuration: config).map(\.name)
        return VStack(alignment: .leading, spacing: 0) {
            SectionLabel(text: "这一轮会做什么", trailing: "\(names.count) 步")
            PanelBox(padding: 14) {
                if names.isEmpty {
                    Text("没有启用任何步骤，点开下方设置勾选要做的事。")
                        .font(.system(size: 13))
                        .foregroundStyle(theme.warning)
                } else {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(Array(names.enumerated()), id: \.offset) { index, name in
                            HStack(spacing: 10) {
                                Text("\(index + 1)")
                                    .font(.system(size: 11, weight: .bold))
                                    .foregroundStyle(theme.primary)
                                    .frame(width: 20, height: 20)
                                    .background(Circle().fill(theme.primaryContainer))
                                Text(name)
                                    .font(.system(size: 14))
                                    .foregroundStyle(theme.onSurface)
                                Spacer(minLength: 0)
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: 各任务的设置组

    @ViewBuilder
    private var settingsGroups: some View {
        switch task {
        case .routine, .main:
            powerGroup
            rewardGroup
            activityGroup
            assetGroup
            redeemGroup
            teamGroupRows([("daily_memory_one_team", "忆庭一队")], extra: [])
        case .daily:
            SettingGroup("每日实训") {
                ToggleSettingRow(coordinator: coordinator, title: "补做未完成的实训", summary: "补做今天还没完成的每日实训项目", key: "daily_enable")
                RowDivider()
                ToggleSettingRow(coordinator: coordinator, title: "领取活跃度奖励", summary: "领取每日实训活跃度和礼盒", key: "reward_quest_enable")
                RowDivider()
                ToggleSettingRow(coordinator: coordinator, title: "领取奖励总开关", summary: "关闭后不会进入奖励领取流程", key: "reward_enable")
            }
            rewardGroup
        case .power:
            powerGroup
        case .redeem:
            redeemGroup
        case .currencyWars, .currencyWarsLoop:
            currencyWarsGroup
        case .divergent, .divergentLoop:
            divergentGroup
        case .forgottenHall:
            challengeGroup(prefix: "forgottenhall", title: "混沌回忆", maxStage: 12)
        case .pureFiction:
            challengeGroup(prefix: "purefiction", title: "虚构叙事", maxStage: 4)
        case .apocalyptic:
            challengeGroup(prefix: "apocalyptic", title: "末日幻影", maxStage: 4)
        case .unknowable:
            unknowableGroup
        case .dreamland:
            SettingGroup("二相乐园游梦记") {
                M7Row(symbol: "checkmark.seal", iconTone: .success, title: "自动跳过剧情",
                      summary: "跟随官方核心固定策略：推剧情、打无尽关卡，做完自动领取奖励") {
                    Image(systemName: "checkmark")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(theme.success)
                }
            }
        }
    }

    private var powerGroup: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingGroup("清体力") {
                ToggleSettingRow(coordinator: coordinator, title: "启用清体力", summary: "关闭后日常不会消耗开拓力", key: "power_enable")
                RowDivider()
                OptionSettingRow(coordinator: coordinator, title: "副本类型", summary: "开拓力会用来刷选中的副本类型", key: "instance_type",
                                 options: InstanceCatalog.shared.types.map { ($0, $0) })
                RowDivider()
                instanceNameRow
                RowDivider()
                instanceCountRow
                RowDivider()
                ToggleSettingRow(coordinator: coordinator, title: "按培养目标选副本", summary: "优先刷当前培养目标需要的遗器/材料", key: "build_target_enable")
                RowDivider()
                ToggleSettingRow(coordinator: coordinator, title: "遗器拆解清理", summary: "体力清理与四星遗器分解联动", key: "break_down_level_four_relicset")
            }
            if task == .power || task == .routine || task == .main {
                fuelGroup
            }
        }
    }

    private var fuelGroup: some View {
        SettingGroup("开拓力补充") {
            ToggleSettingRow(coordinator: coordinator, title: "使用燃料", summary: "开拓力不足时消耗燃料继续刷副本", key: "use_fuel")
            RowDivider()
            ToggleSettingRow(coordinator: coordinator, title: "使用后备开拓力", summary: "优先使用后备开拓力池中的体力", key: "use_reserved_trailblaze_power")
            RowDivider()
            ToggleSettingRow(coordinator: coordinator, title: "优先用燃料票券", summary: "多种补充道具时优先用票券类道具", key: "prefer_fuel_tickets")
            RowDivider()
            ToggleSettingRow(coordinator: coordinator, title: "体力计划打完后继续", summary: "体力计划清空后继续刷默认副本", key: "power_plan_continue")
        }
    }

    private var rewardGroup: some View {
        SettingGroup("领取奖励与每日实训") {
            ToggleSettingRow(coordinator: coordinator, title: "启用奖励领取", summary: "领取游戏内各类日常奖励", key: "reward_enable")
            RowDivider()
            ToggleSettingRow(coordinator: coordinator, title: "每日实训", summary: "补做每日实训并领奖", key: "daily_enable")
            RowDivider()
            ToggleSettingRow(coordinator: coordinator, title: "实训活跃度", summary: "领取实训活跃度与礼盒", key: "reward_quest_enable")
            RowDivider()
            ToggleSettingRow(coordinator: coordinator, title: "邮件奖励", summary: "领取邮件附件", key: "reward_mail_enable")
            RowDivider()
            ToggleSettingRow(coordinator: coordinator, title: "派遣委托", summary: "收取并重新派遣委托", key: "reward_dispatch_enable")
            RowDivider()
            ToggleSettingRow(coordinator: coordinator, title: "支援奖励", summary: "领取好友支援使用奖励", key: "reward_assist_enable")
            RowDivider()
            ToggleSettingRow(coordinator: coordinator, title: "无名勋礼", summary: "领取纪行/勋礼经验与奖励", key: "reward_srpass_enable")
            RowDivider()
            ToggleSettingRow(coordinator: coordinator, title: "成就奖励", summary: "领取未领取的成就奖励", key: "reward_achievement_enable")
            RowDivider()
            ToggleSettingRow(coordinator: coordinator, title: "兑换码开关", summary: "日常中兑换兑换码列表", key: "reward_redemption_code_enable")
        }
    }

    private var activityGroup: some View {
        SettingGroup("活动与历战余响") {
            ToggleSettingRow(coordinator: coordinator, title: "日常签到与活动", summary: "处理网页版支持的活动签到", key: "activity_enable")
            RowDivider()
            ToggleSettingRow(coordinator: coordinator, title: "花园双倍活动", summary: "开启后参与拟造花萼双倍活动", key: "activity_gardenofplenty_enable")
            RowDivider()
            ToggleSettingRow(coordinator: coordinator, title: "位面分裂（遗器双倍）", summary: "开启后参与饰品提取双倍", key: "activity_planarfissure_enable")
            RowDivider()
            ToggleSettingRow(coordinator: coordinator, title: "异器盈界（隧洞双倍）", summary: "开启后参与侵蚀隧洞双倍", key: "activity_realmofthestrange_enable")
            RowDivider()
            ToggleSettingRow(coordinator: coordinator, title: "历战余响（周本）", summary: "每周刷取周本奖励", key: "echo_of_war_enable")
            RowDivider()
            StepperSettingRow(coordinator: coordinator, title: "周本刷新日", summary: "周几开始刷历战余响（周一 = 1）", key: "echo_of_war_start_day_of_week", range: 1...7)
        }
    }

    private var assetGroup: some View {
        SettingGroup("月度资产") {
            ToggleSettingRow(coordinator: coordinator, title: "启用资产管理", summary: "月度余烬兑换与自塑尘脂合成", key: "asset_manager_enable")
            RowDivider()
            ToggleSettingRow(coordinator: coordinator, title: "合成自塑尘脂", summary: "月初自动合成自塑尘脂", key: "asset_self_molding_resin_enable")
            RowDivider()
            ToggleSettingRow(coordinator: coordinator, title: "余烬兑换：专票", summary: "每月用余烬兑换星轨专票", key: "asset_ember_special_pass_enable")
            RowDivider()
            ToggleSettingRow(coordinator: coordinator, title: "余烬兑换：通票", summary: "每月用余烬兑换星轨通票", key: "asset_ember_regular_pass_enable")
            RowDivider()
            ToggleSettingRow(coordinator: coordinator, title: "余烬兑换：命运足迹", summary: "每月用余烬兑换命运的足迹", key: "asset_ember_tracks_of_destiny_enable")
        }
    }

    private var redeemGroup: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingGroup("兑换码列表") {
                ToggleSettingRow(coordinator: coordinator, title: "自动兑换开关", summary: "日常或兑换码任务中兑换列表内兑换码", key: "reward_redemption_code_enable")
            }
            PanelBox(padding: 14) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("兑换码（每行一个）")
                        .font(.system(size: 12))
                        .foregroundStyle(theme.onSurfaceVariant)
                    MonospacedTextArea(text: coordinator.listBinding(for: "redemption_code"))
                        .frame(minHeight: 100)
                        .background(RoundedRectangle(cornerRadius: 12).fill(theme.surfaceContainerLow))
                }
            }
            .padding(.bottom, 8)
        }
    }

    private var currencyWarsGroup: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingGroup("货币战争") {
                OptionSettingRow(coordinator: coordinator, title: "博弈类别", summary: "标准博弈或超频博弈", key: "currencywars_type",
                                 options: [("normal", "标准博弈"), ("overclock", "超频博弈")])
                RowDivider()
                OptionSettingRow(coordinator: coordinator, title: "职级难度", summary: "选择挑战的职级档位", key: "currencywars_rank_difficulty",
                                 options: [("lowest", "最低职级"), ("current", "当前职级"), ("highest", "最高职级"), ("promotion_cap", "晋升点封顶档")])
                RowDivider()
                OptionSettingRow(coordinator: coordinator, title: "阵容策略", summary: "对局内选用的运营策略", key: "currencywars_strategy",
                                 options: [("default", "默认"), ("s2_anaxa_high", "连击那刻夏"), ("s2_anaxa_a820", "那刻夏（A820）")])
                RowDivider()
                OptionSettingRow(coordinator: coordinator, title: "未打完的对局", summary: "进去时上次对局还没打完怎么办", key: "currencywars_unfinished_match",
                                 options: [("restart", "结算后重新开局"), ("resume", "继续进度")])
                RowDivider()
                OptionSettingRow(coordinator: coordinator, title: "投资环境优先级", summary: "投资环境和投资策略按哪个优先选", key: "currencywars_investment_priority",
                                 options: [("strategy", "策略优先"), ("catalog", "图鉴优先")])
                RowDivider()
                ToggleSettingRow(coordinator: coordinator, title: "快速模式", summary: "缩短对局内不必要的等待", key: "currencywars_fast_mode")
                RowDivider()
                ToggleSettingRow(coordinator: coordinator, title: "积分奖励", summary: "对局结束后顺手领取积分奖励", key: "currencywars_bonus_enable")
                RowDivider()
                ToggleSettingRow(coordinator: coordinator, title: "局内引导", summary: "开启对局内指引识别", key: "currencywars_inmatch_guide")
                RowDivider()
                StepperSettingRow(coordinator: coordinator, title: "单局超时", summary: "超过该时长仍未结束会尝试重开", key: "currencywars_time_limit", range: 30...600, suffix: " 分")
                RowDivider()
                TextSettingRow(coordinator: coordinator, title: "记忆开拓者名字", summary: "记忆命途开拓者昵称（留空默认）", key: "currencywars_remembrance_trailblazer_name")
            }
            SectionLabel(text: "常用预设")
            PanelBox(padding: 14) {
                HStack(spacing: 10) {
                    presetButton("标准刷分", values: ["currencywars_type": .string("normal"), "currencywars_rank_difficulty": .string("lowest")])
                    presetButton("晋升上分", values: ["currencywars_type": .string("normal"), "currencywars_rank_difficulty": .string("highest")])
                    presetButton("快速模式", values: ["currencywars_fast_mode": .bool(true)])
                }
            }
        }
    }

    private var divergentGroup: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingGroup("差分宇宙") {
                OptionSettingRow(coordinator: coordinator, title: "演算模式", summary: "常规演算或周期演算", key: "weekly_divergent_type",
                                 options: [("normal", "常规演算"), ("cycle", "周期演算")])
                RowDivider()
                StepperSettingRow(coordinator: coordinator, title: "难度等级", summary: "选择的常规难度（默认 5）", key: "weekly_divergent_level", range: 1...12)
                RowDivider()
                ToggleSettingRow(coordinator: coordinator, title: "额外积分/奖励", summary: "顺手完成拟合值与积分奖励", key: "weekly_divergent_bonus_enable")
                RowDivider()
                ToggleSettingRow(coordinator: coordinator, title: "自定义站点优先级", summary: "开启后按优先级与禁走站点选路", key: "divergent_station_priority_enable")
            }
            if coordinator.configuration["divergent_station_priority_enable"]?.boolValue == true {
                SectionLabel(text: "站点优先级与禁走站点")
                PanelBox {
                    VStack(spacing: 0) {
                        DivergentStationRows(coordinator: coordinator)
                        DisabledStationsRow(coordinator: coordinator)
                    }
                }
            }
        }
    }

    private func challengeGroup(prefix: String, title: String, maxStage: Int) -> some View {
        SettingGroup(title) {
            LevelRangeRow(coordinator: coordinator, prefix: prefix, maxStage: maxStage)
            RowDivider()
            ToggleSettingRow(coordinator: coordinator, title: "补星/星琼模式", summary: "优先补拿满星与星琼奖励", key: "\(prefix)_stellar_enable")
            RowDivider()
            groupTeamButton("\(prefix)_team1", "\(title) · 队伍 1")
            RowDivider()
            groupTeamButton("\(prefix)_team2", "\(title) · 队伍 2")
            RowDivider()
            groupTeamButton("\(prefix)_team3", "\(title) · 队伍 3")
        }
    }

    private var unknowableGroup: some View {
        SettingGroup("模拟宇宙·不可知域") {
            OptionSettingRow(coordinator: coordinator, title: "玩法模式", summary: "选择分形档案或庸众集", key: "unknowable_mode",
                             options: [("分形档案", "分形档案"), ("庸众集", "庸众集")])
            RowDivider()
            OptionSettingRow(coordinator: coordinator, title: "演算倾向", summary: "新开局时选择的流派倾向", key: "unknowable_tendency",
                             options: [("终结技", "终结技"), ("持续伤害", "持续伤害"), ("追加攻击", "追加攻击"), ("击破", "击破")])
            RowDivider()
            StepperSettingRow(coordinator: coordinator, title: "难题等级", summary: "分形档案难题等级（0 起）", key: "unknowable_difficulty", range: 0...20)
            RowDivider()
            StepperSettingRow(coordinator: coordinator, title: "通关次数", summary: "达到目标通关次数后结束", key: "unknowable_count", range: 1...20, suffix: " 次")
            RowDivider()
            StepperSettingRow(coordinator: coordinator, title: "队伍编号", summary: "使用预设队伍序号", key: "unknowable_team_number", range: 1...12, suffix: " 队")
            RowDivider()
            StepperSettingRow(coordinator: coordinator, title: "重写上限", summary: "单局内祝福/方程重写次数上限", key: "unknowable_rewrite_limit", range: 0...100, suffix: " 次")
            RowDivider()
            StepperSettingRow(coordinator: coordinator, title: "重开上限", summary: "单局最多重开次数", key: "unknowable_max_restarts", range: 0...20, suffix: " 次")
            RowDivider()
            StepperSettingRow(coordinator: coordinator, title: "单局超时", summary: "超时保护，避免卡死", key: "unknowable_time_limit", range: 30...600, suffix: " 分")
            RowDivider()
            ToggleSettingRow(coordinator: coordinator, title: "战败自动重试", summary: "失败后自动重新挑战当前关", key: "unknowable_retry_defeat")
            RowDivider()
            ToggleSettingRow(coordinator: coordinator, title: "工作台合成", summary: "允许使用工作台进行组件合成", key: "unknowable_workbench")
            RowDivider()
            ToggleSettingRow(coordinator: coordinator, title: "第四面墙", summary: "额外特殊层设置", key: "unknowable_fourth_plane")
        }
    }

    private func teamGroupRows(_ items: [(String, String)], extra: [(String, String)]) -> some View {
        let all = items + extra
        return VStack(alignment: .leading, spacing: 0) {
            if !all.isEmpty {
                SectionLabel(text: "队伍编成")
                PanelBox {
                    VStack(spacing: 0) {
                        ForEach(Array(all.enumerated()), id: \.offset) { index, item in
                            if index > 0 { RowDivider() }
                            groupTeamButton(item.0, item.1)
                        }
                    }
                }
            }
        }
    }

    private func groupTeamButton(_ key: String, _ title: String) -> some View {
        Button {
            teamSheet = TeamSheetItem(key: key, title: title)
        } label: {
            M7Row(symbol: "person.3.fill", iconTone: .active, title: title, summary: teamSummary(key)) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(theme.outline)
            }
        }
        .buttonStyle(.plain)
    }

    private func teamSummary(_ key: String) -> String {
        let members = coordinator.team(key)
        if members.isEmpty { return "尚未编成，点击设置角色与秘技" }
        let names = members.map { coordinator.characterCatalog.displayName($0.key) }.joined(separator: "、")
        return "\(members.count) 人：\(names)"
    }

    private var instanceNameRow: some View {
        let type = config["instance_type"]?.stringValue ?? "拟造花萼（金）"
        let names = config["instance_names"]?.objectValue ?? [:]
        let current = names[type]?.stringValue ?? "无"
        let label = InstanceCatalog.shared.label(type: type, id: current)
        return InstancePickerRow(coordinator: coordinator, type: type, label: label, summary: "副本名称")
    }

    private var instanceCountRow: some View {
        let type = config["instance_type"]?.stringValue ?? "拟造花萼（金）"
        let counts = config["instance_names_challenge_count"]?.objectValue ?? [:]
        let count = counts[type]?.intValue ?? 6
        return InstanceCountStepperRow(coordinator: coordinator, type: type, count: count)
    }

    private func presetButton(_ title: String, values: [String: JSONValue]) -> some View {
        Button {
            coordinator.setValues(values)
        } label: {
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(theme.primary)
                .frame(maxWidth: .infinity)
                .frame(minHeight: 36)
                .background(Capsule().fill(theme.primaryContainer.opacity(0.55)))
        }
        .buttonStyle(.plain)
    }

    // MARK: 底部开始/停止栏（与首页同风格的大胶囊按钮）

    private var actionBar: some View {
        let isThisRunning = coordinator.isBusy && coordinator.selectedTask == task
        return HStack(spacing: 10) {
            if coordinator.isBusy {
                Button(action: onShowLive) {
                    Image(systemName: "play.rectangle")
                        .font(.system(size: 18))
                        .foregroundStyle(theme.primary)
                        .frame(width: 48, height: 56)
                        .background(Capsule().fill(theme.card))
                        .overlay(Capsule().stroke(theme.outlineVariant, lineWidth: 1))
                }
                .buttonStyle(.plain)
                if isThisRunning && coordinator.phase != .paused && coordinator.phase != .stopping {
                    Button(action: onPause) {
                        Text("暂停")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(theme.primary)
                            .frame(width: 60, height: 56)
                            .background(Capsule().fill(theme.card))
                            .overlay(Capsule().stroke(theme.outlineVariant, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                } else if isThisRunning && coordinator.phase == .paused {
                    Button(action: onResume) {
                        Text("继续")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(theme.primary)
                            .frame(width: 60, height: 56)
                            .background(Capsule().fill(theme.card))
                            .overlay(Capsule().stroke(theme.outlineVariant, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                }
            }
            Button {
                if coordinator.isBusy { onStop() } else { onStart(task) }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: coordinator.isBusy ? "stop.fill" : "play.fill")
                        .font(.system(size: 15, weight: .bold))
                    Text(coordinator.isBusy ? (isThisRunning ? "停止本轮" : "其他任务运行中") : "开始\(task.title)")
                        .font(.system(size: 17, weight: .bold))
                }
                .foregroundStyle(coordinator.isBusy ? theme.inverseOnSurface : theme.onAction)
                .frame(maxWidth: .infinity)
                .frame(height: 56)
                .background(
                    Capsule().fill(coordinator.isBusy
                        ? AnyShapeStyle(theme.inverseSurface)
                        : AnyShapeStyle(LinearGradient(colors: [theme.actionStart, theme.actionEnd], startPoint: .leading, endPoint: .trailing)))
                )
            }
            .buttonStyle(.plain)
            .disabled(coordinator.isBusy && !isThisRunning)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(theme.background)
    }
}

// MARK: - 设置小组件（全部只操作契约内真实存在的键）

struct PanelBox<Content: View>: View {
    var padding: CGFloat = 0
    let content: () -> Content
    @Environment(\.m7Palette) private var theme

    init(padding: CGFloat = 0, @ViewBuilder content: @escaping () -> Content) {
        self.padding = padding
        self.content = content
    }

    var body: some View {
        content()
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 22).fill(theme.card))
            .overlay(RoundedRectangle(cornerRadius: 22).stroke(theme.outlineVariant, lineWidth: 1))
    }
}

struct NoticeText: View {
    let text: String
    @Environment(\.m7Palette) private var theme
    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "info.circle")
                .font(.system(size: 13))
                .foregroundStyle(theme.primary)
                .padding(.top, 1)
            Text(text)
                .font(.system(size: 12))
                .foregroundStyle(theme.onSurfaceVariant)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
    }
}

struct SettingGroup<Content: View>: View {
    let title: String
    let content: () -> Content
    @Environment(\.m7Palette) private var theme

    init(_ title: String, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SectionLabel(text: title)
            PanelBox {
                VStack(spacing: 0) {
                    content()
                }
            }
        }
    }
}

struct ToggleSettingRow: View {
    @ObservedObject var coordinator: TaskCoordinator
    let title: String
    var summary: String? = nil
    let key: String
    var symbol: String? = nil

    var body: some View {
        M7Row(symbol: symbol, iconTone: .active, title: title, summary: summary) {
            BrandSwitch(isOn: coordinator.binding(for: key))
        }
    }
}

struct OptionSettingRow: View {
    @ObservedObject var coordinator: TaskCoordinator
    let title: String
    var summary: String? = nil
    let key: String
    let options: [(String, String)]
    @State private var showing = false

    @Environment(\.m7Palette) private var theme

    private var currentValue: String {
        coordinator.configuration[key]?.stringValue ?? options.first?.0 ?? ""
    }

    private var currentLabel: String {
        options.first(where: { $0.0 == currentValue })?.1 ?? currentValue
    }

    var body: some View {
        Button { showing = true } label: {
            M7Row(symbol: nil, iconTone: .active, title: title, summary: summary) {
                HStack(spacing: 6) {
                    Text(currentLabel)
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(theme.primary)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(theme.outline)
                }
            }
        }
        .buttonStyle(.plain)
        .confirmationDialog(title, isPresented: $showing, titleVisibility: .visible) {
            ForEach(Array(options.enumerated()), id: \.offset) { _, item in
                Button(item.1) {
                    coordinator.stringBinding(for: key).wrappedValue = item.0
                }
            }
            Button("取消", role: .cancel) {}
        }
    }
}

struct TextSettingRow: View {
    @ObservedObject var coordinator: TaskCoordinator
    let title: String
    var summary: String? = nil
    let key: String

    var body: some View {
        M7Row(symbol: nil, iconTone: .active, title: title, summary: summary) {
            TextField("留空默认", text: coordinator.stringBinding(for: key))
                .multilineTextAlignment(.trailing)
                .font(.system(size: 13))
                .frame(maxWidth: 140)
        }
    }
}

struct StepperSettingRow: View {
    @ObservedObject var coordinator: TaskCoordinator
    let title: String
    var summary: String? = nil
    let key: String
    let range: ClosedRange<Int>
    var suffix: String = ""

    var body: some View {
        let value = coordinator.configuration[key]?.intValue ?? range.lowerBound
        return M7Row(symbol: nil, iconTone: .active, title: title, summary: summary) {
            StepperControl(value: value, range: range, onChange: { next in
                coordinator.intBinding(for: key, range: range).wrappedValue = next })
        }
    }
}

struct StepperControl: View {
    let value: Int
    let range: ClosedRange<Int>
    var suffix: String = ""
    let onChange: (Int) -> Void

    @Environment(\.m7Palette) private var theme

    var body: some View {
        HStack(spacing: 10) {
            Button { onChange(max(range.lowerBound, value - 1)) } label: {
                Image(systemName: "minus")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(theme.primary)
                    .frame(width: 30, height: 30)
                    .background(Circle().fill(theme.surfaceContainerHigh))
            }
            .buttonStyle(.plain)
            .disabled(value <= range.lowerBound)

            Text("\(value)\(suffix)")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(theme.onSurface)
                .frame(minWidth: 30)

            Button { onChange(min(range.upperBound, value + 1)) } label: {
                Image(systemName: "plus")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(theme.primary)
                    .frame(width: 30, height: 30)
                    .background(Circle().fill(theme.surfaceContainerHigh))
            }
            .buttonStyle(.plain)
            .disabled(value >= range.upperBound)
        }
    }
}

private struct InstancePickerRow: View {
    @ObservedObject var coordinator: TaskCoordinator
    let type: String
    let label: String
    let summary: String
    @State private var showing = false
    @Environment(\.m7Palette) private var theme

    var body: some View {
        Button { showing = true } label: {
            M7Row(symbol: nil, iconTone: .active, title: summary, summary: "当前：\(label)") {
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(theme.outline)
            }
        }
        .buttonStyle(.plain)
        .confirmationDialog("选择副本名称", isPresented: $showing, titleVisibility: .visible) {
            ForEach(InstanceCatalog.shared.options(for: type), id: \.self) { option in
                Button(InstanceCatalog.shared.label(type: type, id: option)) {
                    var names = coordinator.configuration["instance_names"]?.objectValue ?? [:]
                    names[type] = .string(option)
                    coordinator.setValues(["instance_names": .object(names)])
                }
            }
            Button("取消", role: .cancel) {}
        }
    }
}

private struct InstanceCountStepperRow: View {
    @ObservedObject var coordinator: TaskCoordinator
    let type: String
    let count: Int

    var body: some View {
        M7Row(symbol: nil, iconTone: .active, title: "单次挑战次数", summary: "按开拓力与剩余体力自动补刷") {
            StepperControl(value: count, range: 1...99, onChange: { next in
                var counts = coordinator.configuration["instance_names_challenge_count"]?.objectValue ?? [:]
                counts[type] = .int(next)
                coordinator.setValues(["instance_names_challenge_count": .object(counts)]) })
        }
    }
}

private struct LevelRangeRow: View {
    @ObservedObject var coordinator: TaskCoordinator
    let prefix: String
    let maxStage: Int
    @Environment(\.m7Palette) private var theme

    var body: some View {
        let levels = (coordinator.configuration["\(prefix)_level"]?.arrayValue ?? []).compactMap { $0.intValue }
        let lo = levels.first ?? 1
        let hi = levels.count > 1 ? levels[1] : maxStage
        return VStack(spacing: 0) {
            M7Row(symbol: nil, iconTone: .active, title: "起始关卡", summary: nil) {
                StepperControl(value: lo, range: 1...maxStage, onChange: { next in
                    let newHi = max(next, hi)
                    coordinator.setValues(["\(prefix)_level": .array([.int(next), .int(newHi)])]) })
            }
            RowDivider()
            M7Row(symbol: nil, iconTone: .active, title: "结束关卡", summary: nil) {
                StepperControl(value: hi, range: 1...maxStage, onChange: { next in
                    let newLo = min(next, lo)
                    coordinator.setValues(["\(prefix)_level": .array([.int(newLo), .int(next)])]) })
            }
        }
    }
}

private struct DivergentStationRows: View {
    @ObservedObject var coordinator: TaskCoordinator

    var body: some View {
        VStack(spacing: 0) {
            ForEach(Array(pairs.enumerated()), id: \.offset) { _, pair in
                M7Row(symbol: nil, iconTone: .active, title: pair.station, summary: "数值越小越优先") {
                    StepperControl(value: pair.priority, range: 1...9, onChange: { next in
                        coordinator.setStationPriority("divergent_station_priority", station: pair.station, priority: next) })
                }
            }
        }
    }

    private var pairs: [(station: String, priority: Int)] {
        let enabled = coordinator.configuration["divergent_station_priority_enable"]?.boolValue ?? false
        return enabled ? coordinator.stationPriority("divergent_station_priority") : []
    }
}

private struct DisabledStationsRow: View {
    @ObservedObject var coordinator: TaskCoordinator
    @Environment(\.m7Palette) private var theme
    private static let stations = ["战斗", "精英", "事件", "奖励", "异常", "铸造", "空白", "商店", "财富"]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("禁走站点（点选后不再主动选择）")
                .font(.system(size: 12))
                .foregroundStyle(theme.onSurfaceVariant)
            FlowChipsRow(stations: Self.stations, selected: coordinator.configuration["divergent_station_disabled"]?.arrayValue?.compactMap { $0.stringValue } ?? []) { name in
                coordinator.toggleName("divergent_station_disabled", name)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }
}

private struct FlowChipsRow: View {
    let stations: [String]
    let selected: [String]
    let onToggle: (String) -> Void
    @Environment(\.m7Palette) private var theme

    private let columns = [GridItem(.adaptive(minimum: 66), spacing: 8)]

    var body: some View {
        LazyVGrid(columns: columns, alignment: .leading, spacing: 8) {
            ForEach(stations, id: \.self) { name in
                let isOn = selected.contains(name)
                Button { onToggle(name) } label: {
                    Text(name)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(isOn ? theme.error : theme.onSurfaceVariant)
                        .frame(maxWidth: .infinity)
                        .frame(minHeight: 32)
                        .background(Capsule().fill(isOn ? theme.errorContainer.opacity(0.6) : theme.surfaceContainerHigh))
                }
                .buttonStyle(.plain)
            }
        }
    }
}


struct MonospacedTextArea: UIViewRepresentable {
    @Binding var text: String
    @Environment(\.m7Palette) private var theme

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.delegate = context.coordinator
        view.font = UIFont.monospacedSystemFont(ofSize: 14, weight: .regular)
        view.backgroundColor = .clear
        view.layer.cornerRadius = 12
        view.textContainerInset = UIEdgeInsets(top: 10, left: 8, bottom: 10, right: 8)
        return view
    }

    func updateUIView(_ uiView: UITextView, context: Context) {
        if uiView.text != text {
            uiView.text = text
        }
        uiView.textColor = UIColor(theme.onSurface)
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, UITextViewDelegate {
        let parent: MonospacedTextArea
        init(_ parent: MonospacedTextArea) { self.parent = parent }
        func textViewDidChange(_ textView: UITextView) {
            parent.text = textView.text ?? ""
        }
    }
}
