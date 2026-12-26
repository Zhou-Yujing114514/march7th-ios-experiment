import Foundation
import UIKit

/// 复刻 m7a tasks/reward/ 的核心领奖任务（crop 坐标与判定逻辑取自上游）。
@MainActor
final class RewardTasks {
    let nav: ScreenNavigator
    var onLog: ((String) -> Void)?

    init(host: WebCloudHost) {
        self.nav = ScreenNavigator(host: host)
    }

    private func log(_ msg: String) { onLog?(msg) }

    private func sleep(_ ms: Int) async {
        try? await Task.sleep(nanoseconds: UInt64(ms) * 1_000_000)
    }

    private func claimAndClose(_ label: String) async {
        _ = await nav.confirmItemReward(label)
        _ = await nav.closeItemReward()
        await sleep(350)
    }

    private func clickEither(_ first: @escaping () async -> Bool,
                             _ second: @escaping () async -> Bool) async -> Bool {
        if await first() { return true }
        return await second()
    }

    // MARK: - 委托（tasks/reward/dispatch.py）

    func collectDispatch() async -> Bool {
        log("→ 委托奖励")
        guard await nav.changeTo(.dispatch) else { log("委托：无法进入委托界面"); return false }
        let titleCrop = Crop.make(163, 99, 1115, 118)
        let receiveCrop = Crop.make(1194, 866, 610, 156)
        let statusCrop = Crop.make(1180, 355, 671, 670)
        for _ in 0..<10 {
            if let frame = try? await nav.capture() {
                if await VisionHelper.findText("领取奖励", in: frame, crop: receiveCrop) != nil {
                    if await nav.clickText("领取奖励", crop: receiveCrop) {
                        await claimAndClose("委托奖励")
                        return true
                    }
                }
                if await VisionHelper.findAnyText(["委托正在进行中", "委托派遣中", "每小时可持续获得奖励"],
                                                  in: frame, crop: statusCrop) != nil {
                    log("委托暂无可领取奖励")
                    return false
                }
            }
            await sleep(900)
        }
        log("委托：未确认领取状态")
        return false
    }

    // MARK: - 邮件（tasks/reward/mail.py）

    func collectMail() async -> Bool {
        log("→ 邮件奖励")
        guard await nav.changeTo(.menu) else { return false }
        // 邮件图标红点检测：crop=(0.925, 0.185, 0.075, 0.15)
        if let frame = try? await nav.capture() {
            let alertCrop = Crop(x: 0.925, y: 0.185, w: 0.075, h: 0.15)
            if let tpl = TemplateStore.image("share/menu/mail.png"),
               VisionHelper.findTemplate(tpl, in: frame, crop: alertCrop,
                                         threshold: 0.72, scales: [0.8, 0.9, 1.0, 1.1]) != nil {
                if !VisionHelper.redDotPresent(in: frame, crop: alertCrop) {
                    log("邮件图标无红点，跳过")
                    return false
                }
            }
        }
        guard await nav.changeTo(.mail) else { return false }
        await sleep(600)
        let receiveCrop = Crop.make(316, 942, 250, 76)
        var buttonRect: CGRect?
        if let frame = try? await nav.capture(),
           let tpl = TemplateStore.image("zh_CN/reward/mail/receive_all.png") {
            buttonRect = VisionHelper.findTemplate(tpl, in: frame, crop: receiveCrop,
                                                   threshold: 0.78, scales: [0.85, 0.95, 1.0, 1.1])
        }
        if buttonRect == nil, let frame = try? await nav.capture(),
           let point = await VisionHelper.findText("全部领取", in: frame, crop: receiveCrop) {
            buttonRect = CGRect(x: point.x - 0.06, y: point.y - 0.03, width: 0.12, height: 0.06)
        }
        guard let rect = buttonRect else {
            log("邮箱暂无可领取附件")
            return false
        }
        if let frame = try? await nav.capture(),
           !VisionHelper.isClaimButtonHighlighted(in: frame, rect: rect) {
            log("邮箱全部领取按钮置灰，跳过")
            return false
        }
        try? await nav.clickRect(rect)
        await claimAndClose("邮件奖励")
        return true
    }

    // MARK: - 支援礼盒（tasks/reward/assist.py）

    func collectAssist() async -> Bool {
        log("→ 支援礼盒")
        guard await nav.changeTo(.menu) else { return false }
        // 更多菜单红点
        if let frame = try? await nav.capture() {
            let crop = Crop(x: 0.87, y: 0.055, w: 0.13, h: 0.15)
            if !VisionHelper.redDotPresent(in: frame, crop: crop) {
                log("更多菜单无红点，跳过支援礼盒")
                return false
            }
        }
        guard await nav.changeTo(.visa) else { return false }
        await sleep(500)
        if await clickEither({ await self.nav.clickTemplate("share/reward/assist/gift.png", threshold: 0.75) },
                             { await self.nav.clickText("领取") }) {
            await claimAndClose("支援礼盒")
            return true
        }
        log("支援礼盒暂无可领")
        return false
    }

    // MARK: - 无名勋礼（tasks/reward/srpass.py）

    func collectSRPass() async -> Bool {
        log("→ 无名勋礼")
        guard await nav.changeTo(.pass) else { return false }
        await sleep(500)
        if await clickEither({ await self.nav.clickTemplate("zh_CN/reward/pass/one_key_receive.png", threshold: 0.75) },
                             { await self.nav.clickText("一键领取") }) {
            await claimAndClose("无名勋礼")
            return true
        }
        log("无名勋礼暂无可领")
        return false
    }

    // MARK: - 成就（tasks/reward/achievement.py）

    func collectAchievement() async -> Bool {
        log("→ 成就奖励")
        guard await nav.changeTo(.achievement) else { return false }
        await sleep(500)
        if await clickEither({ await self.nav.clickTemplate("zh_CN/reward/achievement/one_key_receive.png", threshold: 0.75) },
                             { await self.nav.clickText("一键领取") }) {
            await claimAndClose("成就奖励")
            return true
        }
        log("成就暂无可领")
        return false
    }

    // MARK: - 短信（tasks/reward/message.py）

    func collectMessage() async -> Bool {
        log("→ 短信奖励")
        guard await nav.changeTo(.menu) else { return false }
        if let frame = try? await nav.capture(),
           let tpl = TemplateStore.image("share/menu/message_reward.png"),
           VisionHelper.findTemplate(tpl, in: frame, crop: Crop.make(1263, 52, 642, 982),
                                     threshold: 0.72, scales: [0.8, 0.9, 1.0, 1.1]) == nil {
            log("短信图标无可领标记，跳过")
            return false
        }
        try? await hostTapMenuMessage()
        await sleep(600)
        if await clickEither({ await self.nav.clickText("领取") },
                             { await self.nav.clickTemplate("share/reward/message/unread_incoming_message_icon.png", threshold: 0.72) }) {
            await claimAndClose("短信奖励")
            return true
        }
        log("短信暂无可领")
        return false
    }

    private func hostTapMenuMessage() async {
        // 短信图标在手机菜单右侧，先按 m7a screens.json 的 hotkey_message='p' 兜底
        try? await nav.host.tapKey("p")
    }

    // MARK: - 每日实训（tasks/reward/quest.py）

    func collectTraining() async -> Bool {
        log("→ 每日实训")
        guard await nav.changeTo(.guide2) else { log("实训：无法进入每日实训"); return false }
        let cardCrop = Crop.make(277, 775, 1378, 112)
        let milestoneCrop = Crop.make(415, 270, 1252, 114)
        let activityCrop = Crop.make(304, 333, 78, 46)

        var claimed = 0
        for _ in 0..<12 {
            if await nav.clickTemplate("zh_CN/reward/quest/receive.png",
                                       crop: cardCrop, threshold: 0.78,
                                       scales: [0.85, 0.95, 1.0, 1.1]) {
                claimed += 1
                await sleep(450)
            } else {
                break
            }
        }
        if claimed > 0 { log("已领取 \(claimed) 张实训任务卡片") }

        var milestones = 0
        for _ in 0..<6 {
            if await nav.clickTemplate("share/reward/quest/gift.png",
                                       crop: milestoneCrop, threshold: 0.75,
                                       scales: [0.85, 0.95, 1.0, 1.1]) {
                await claimAndClose("实训档位奖励")
                milestones += 1
            } else {
                break
            }
        }
        if milestones > 0 { log("已领取 \(milestones) 个实训档位礼盒") }

        if let frame = try? await nav.capture() {
            let hits = await VisionHelper.recognizeText(in: frame, crop: activityCrop)
            let nums = hits.compactMap { Int($0.text.trimmingCharacters(in: .whitespaces)) }
            if let activity = nums.first { log("实训活跃度：\(activity)/500") }
        }
        return claimed > 0 || milestones > 0
    }

    // MARK: - 汇总入口

    /// 对应 tasks/reward/__init__.py 的 RewardManager.check_and_collect_rewards
    func collectAll() async {
        log("=== 开始日常领奖（m7a 移植）===")
        _ = await nav.closeItemReward()
        let tasks: [() async -> Bool] = [
            { await self.collectDispatch() },
            { await self.collectMail() },
            { await self.collectAssist() },
            { await self.collectSRPass() },
            { await self.collectMessage() },
            { await self.collectAchievement() },
            { await self.collectTraining() }
        ]
        for task in tasks {
            _ = await task()
            _ = await nav.closeItemReward()
        }
        try? await nav.host.releaseAll()
        log("=== 日常领奖完成 ===")
    }
}
