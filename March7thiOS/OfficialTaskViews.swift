import SwiftUI

struct OfficialTaskConfigView: View {
    @ObservedObject var coordinator: TaskCoordinator
    @State private var editingTeam: TeamSelection?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("\(coordinator.selectedTask.title)配置", systemImage: "slider.horizontal.3")
                    .font(.subheadline.weight(.bold))
                Spacer()
                Circle().fill(coordinator.runtime.availability.isAvailable ? M7Theme.success : Color.orange)
                    .frame(width: 8, height: 8)
            }
            if !coordinator.runtime.availability.isAvailable {
                Text(coordinator.runtime.availability.detail)
                    .font(.caption2).foregroundStyle(M7Theme.onSurfaceVariant)
            }
            taskSpecific
            DisclosureGroup("云游戏") {
                VStack(spacing: 8) {
                    toggle("允许使用移动数据", key: "cloud_game_use_mobile_data")
                    toggle("优先使用付费时长/畅玩卡", key: "cloud_game_use_paid_time")
                    toggle("低资源兼容模式", key: "cloud_game_compatible_mode")
                    stepper("排队上限（0 为不限）", key: "cloud_game_max_queue_time", range: 0...120, unit: "分钟")
                }
                .padding(.top, 8)
            }
            .tint(M7Theme.primary)
            if let error = coordinator.errorMessage {
                Text(error).font(.caption).foregroundStyle(.red)
            }
        }
        .padding(14)
        .background(M7Theme.card)
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .disabled(coordinator.isBusy)
        .sheet(item: $editingTeam) { selection in
            TeamEditorView(coordinator: coordinator, teamKey: selection.id, title: selection.title)
        }
    }

    @ViewBuilder
    private var taskSpecific: some View {
        switch coordinator.selectedTask {
        case .main, .routine:
            toggle("清体力", key: "power_enable")
            toggle("活跃度奖励", key: "activity_enable")
            toggle("每日实训", key: "daily_enable")
            toggle("日常领奖", key: "reward_enable")
            toggle("实训中使用一次合成", key: "daily_material_enable")
            toggle("实训中完成一次拟造花萼", key: "daily_memory_one_enable")
        case .daily:
            toggle("启用每日实训", key: "daily_enable")
            toggle("使用一次合成", key: "daily_material_enable")
            toggle("完成一次拟造花萼", key: "daily_memory_one_enable")
            toggle("领取委托", key: "reward_dispatch_enable")
            toggle("领取邮件", key: "reward_mail_enable")
            toggle("领取支援奖励", key: "reward_assist_enable")
            teamButton(key: "daily_memory_one_team", title: "拟造花萼队伍")
        case .power:
            powerSettings
        case .redeem:
            toggle("启用兑换码", key: "reward_redemption_code_enable")
            Text("每行一个兑换码；已成功使用的代码会写回已使用列表")
                .font(.caption2).foregroundStyle(M7Theme.onSurfaceVariant)
            TextEditor(text: coordinator.listBinding(for: "redemption_code"))
                .frame(minHeight: 90)
                .padding(6)
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(M7Theme.outlineVariant))
        case .currencyWars, .currencyWarsLoop:
            toggle("启用货币战争", key: "currencywars_enable")
            toggle("周期积分与每周奖励", key: "currencywars_bonus_enable")
            toggle("速刷模式", key: "currencywars_fast_mode")
            toggle("攻略指南", key: "currencywars_inmatch_guide")
            picker("对局类型", key: "currencywars_type", options: [("常规", "normal"), ("超频", "overclock")])
            picker("难度", key: "currencywars_rank_difficulty", options: [("最低", "lowest"), ("当前", "current"), ("最高", "highest"), ("晋升上限", "promotion_cap")])
            picker("未完成对局", key: "currencywars_unfinished_match", options: [("重新开始", "restart"), ("继续对局", "resume")])
            picker("阵容策略", key: "currencywars_strategy", options: [("默认", "default"), ("大黑塔高频", "s2_anaxa_high"), ("大黑塔 A820", "s2_anaxa_a820")])
            picker("投资优先级", key: "currencywars_investment_priority", options: [("策略优先", "strategy"), ("图鉴优先", "catalog")])
            stepper("单局限时（0 为不限）", key: "currencywars_time_limit", range: 0...1440, unit: "分钟")
            Text("记忆开拓者名称").font(.caption).foregroundStyle(M7Theme.onSurfaceVariant)
            TextField("留空则使用默认名称",
                      text: coordinator.stringBinding(for: "currencywars_remembrance_trailblazer_name"))
                .textFieldStyle(.roundedBorder)
                .autocapitalization(.none)
        case .divergent, .divergentLoop:
            toggle("启用差分宇宙", key: "weekly_divergent_enable")
            toggle("领取周期积分/奖励", key: "weekly_divergent_bonus_enable")
            toggle("自动保存周期挑战存档", key: "divergent_auto_save_enable")
            toggle("培养目标与位面饰品", key: "build_target_enable")
            toggle("按站点优先级行动", key: "divergent_station_priority_enable")
            picker("挑战类型", key: "weekly_divergent_type", options: [("普通", "normal"), ("周期", "cycle")])
            picker("培养目标识别", key: "build_target_scheme", options: [("副本", "instance"), ("掉落", "drop")])
            stepper("挑战难度", key: "weekly_divergent_level", range: 1...6)
            stepper("每周饰品次数", key: "build_target_ornament_weekly_count", range: 0...7)
            toggle("只剩侵蚀隧洞和饰品提取时改刷指定副本",
                   key: "build_target_use_user_instance_when_only_erosion_and_ornament")
            DisclosureGroup("站点优先级") {
                VStack(spacing: 6) {
                    ForEach(coordinator.stationPriority("divergent_station_priority"), id: \.station) { item in
                        Stepper("\(item.station)：\(item.priority)", value: Binding(
                            get: { item.priority },
                            set: { coordinator.setStationPriority("divergent_station_priority",
                                                                  station: item.station, priority: $0) }
                        ), in: 1...TaskCoordinator.divergentStations.count)
                    }
                    Text("数字越小越优先；1 表示最先去。")
                        .font(.caption2).foregroundStyle(M7Theme.onSurfaceVariant)
                }
                .padding(.top, 8)
            }
            .tint(M7Theme.primary)
            DisclosureGroup("禁用站点") {
                VStack(spacing: 6) {
                    ForEach(TaskCoordinator.divergentStations, id: \.self) { name in
                        Toggle(name, isOn: Binding(
                            get: { coordinator.containsName("divergent_station_disabled", name) },
                            set: { _ in coordinator.toggleName("divergent_station_disabled", name) }
                        )).tint(M7Theme.primary)
                    }
                }
                .padding(.top, 8)
            }
            .tint(M7Theme.primary)
        case .forgottenHall, .pureFiction, .apocalyptic:
            challengeSettings
        case .unknowable:
            picker("模式", key: "unknowable_mode", options: [("庸众集", "庸众集"), ("分形档案", "分形档案")])
            picker("演算倾向", key: "unknowable_tendency", options: [("终结技", "终结技"), ("持续伤害", "持续伤害"), ("追加攻击", "追加攻击"), ("击破", "击破")])
            picker("权杖工作台", key: "unknowable_workbench", options: [("置换", "置换"), ("合成", "合成")])
            stepper("难度", key: "unknowable_difficulty", range: 0...6)
            stepper("队伍编号", key: "unknowable_team_number", range: 1...19)
            stepper("重写次数", key: "unknowable_rewrite_limit", range: 0...999)
            stepper("通关次数", key: "unknowable_count", range: 1...99)
            stepper("时限（0 为不限）", key: "unknowable_time_limit", range: 0...1440, unit: "分钟")
            stepper("最大重开次数", key: "unknowable_max_restarts", range: 0...20)
            toggle("第四平面", key: "unknowable_fourth_plane")
            toggle("战败后重试", key: "unknowable_retry_defeat")
        case .dreamland:
            Label("使用官方二相乐园游梦记流程；活动未开放时会明确交接，不会标记完成", systemImage: "info.circle")
                .font(.caption).foregroundStyle(M7Theme.onSurfaceVariant)
        }
    }

    private var powerSettings: some View {
        VStack(spacing: 8) {
            toggle("启用清体力", key: "power_enable")
            toggle("保留今日计划", key: "power_plan_keep")
            toggle("完成后继续计划", key: "power_plan_continue")
            toggle("使用后备开拓力", key: "use_reserved_trailblaze_power")
            toggle("使用燃料", key: "use_fuel")
            toggle("优先燃料兑换票", key: "prefer_fuel_tickets")
            toggle("先传送到副本", key: "tp_before_instance")
            toggle("清理遗器背包", key: "relic_bag_cleanup_enable")
            toggle("周常分解四星遗器", key: "break_down_level_four_relicset")
            toggle("周常智能筛选遗器", key: "weekly_relic_smart_discard_enable")
            toggle("副本使用指定队伍", key: "instance_team_enable")
            toggle("启用借用支援", key: "borrow_enable")
            toggle("始终借用角色", key: "borrow_character_enable")
            stepper("查找好友页数", key: "borrow_scroll_times", range: 1...10)
        }
    }

    private var challengeSettings: some View {
        let prefix: String
        let enableKey: String
        let maxLevel: Int
        switch coordinator.selectedTask {
        case .forgottenHall: prefix = "forgottenhall"; enableKey = "forgottenhall_enable"; maxLevel = 12
        case .pureFiction: prefix = "purefiction"; enableKey = "purefiction_enable"; maxLevel = 4
        default: prefix = "apocalyptic"; enableKey = "apocalyptic_enable"; maxLevel = 4
        }
        return VStack(spacing: 8) {
            toggle("启用\(coordinator.selectedTask.title)", key: enableKey)
            toggle("优先满星", key: "\(prefix)_stellar_enable")
            Stepper("起始层：\(coordinator.configuration["\(prefix)_level"]?.arrayValue?.first?.intValue ?? 1)",
                    value: coordinator.intArrayBinding(for: "\(prefix)_level", index: 0, range: 1...maxLevel))
            Stepper("结束层：\(coordinator.configuration["\(prefix)_level"]?.arrayValue?.last?.intValue ?? maxLevel)",
                    value: coordinator.intArrayBinding(for: "\(prefix)_level", index: 1, range: 1...maxLevel))
            ForEach(1...3, id: \.self) { index in
                teamButton(key: "\(prefix)_team\(index)", title: "第 \(index) 队")
            }
            Text("三队角色、站位与秘技次数使用同一官方设置契约；启动前会再次校验")
                .font(.caption2).foregroundStyle(M7Theme.onSurfaceVariant)
        }
    }

    /// One row that opens the team editor and previews the current line-up, so a
    /// team never has to be opened just to see who is in it.
    private func teamButton(key: String, title: String) -> some View {
        let members = coordinator.team(key)
        return Button {
            editingTeam = TeamSelection(id: key, title: "\(coordinator.selectedTask.title) · \(title)")
        } label: {
            HStack {
                Text(title).font(.subheadline).foregroundStyle(.primary)
                Spacer()
                Text(members.isEmpty
                     ? "未设置"
                     : members.map { coordinator.characterCatalog.displayName($0.key) }.joined(separator: "、"))
                    .font(.caption2)
                    .foregroundStyle(M7Theme.onSurfaceVariant)
                    .lineLimit(1)
                Image(systemName: "chevron.right")
                    .font(.caption2)
                    .foregroundStyle(M7Theme.onSurfaceVariant)
            }
        }
        .buttonStyle(.plain)
    }

    private func toggle(_ title: String, key: String) -> some View {
        Toggle(title, isOn: coordinator.binding(for: key)).tint(M7Theme.primary)
    }

    private func stepper(_ title: String, key: String, range: ClosedRange<Int>, unit: String? = nil) -> some View {
        Stepper("\(title)：\(coordinator.configuration[key]?.intValue ?? range.lowerBound)\(unit.map { " \($0)" } ?? "")",
                value: coordinator.intBinding(for: key, range: range))
    }

    private func picker(_ title: String, key: String, options: [(String, String)]) -> some View {
        Picker(title, selection: coordinator.stringBinding(for: key)) {
            ForEach(options.indices, id: \.self) { index in
                Text(options[index].0).tag(options[index].1)
            }
        }
    }
}

/// Identifies which team a sheet is editing. The id is the settings key so two
/// rows that point at the same team can never open two different editors.
private struct TeamSelection: Identifiable {
    let id: String
    let title: String
}
