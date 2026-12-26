import Foundation
import UIKit

/// 从 m7a assets/images 迁移的模板资源加载器（保留原相对路径，避免同名冲突）。
enum TemplateStore {
    private static let cache = NSCache<NSString, UIImage>()
    private static var didDiagnose = false
    static var onDiagnostic: ((String) -> Void)?

    static func image(_ relative: String) -> UIImage? {
        let clean = relative.hasPrefix("./assets/images/")
            ? String(relative.dropFirst("./assets/images/".count)) : relative
        if let cached = cache.object(forKey: clean as NSString) { return cached }

        let dir = (clean as NSString).deletingLastPathComponent
        let name = (clean as NSString).deletingPathExtension
        let ext = (clean as NSString).pathExtension
        let sub = dir.isEmpty ? "Templates" : "Templates/\(dir)"
        let suffix = "Templates/\(clean)"

        var candidates: [String] = []
        // 1) 直接按 Bundle 内真实相对路径拼接（folder reference 保留目录结构）
        if let root = Bundle.main.resourceURL {
            candidates.append(root.appendingPathComponent(suffix).path)
        }
        candidates.append(Bundle.main.bundleURL.appendingPathComponent(suffix).path)
        // 2) Foundation 资源索引查找（单层目录有效）
        if let url = Bundle.main.url(forResource: name, withExtension: ext, subdirectory: sub) {
            candidates.append(url.path)
        }
        // 3) 扁平兜底：重签名或某些打包方式可能把资源平铺到根目录
        candidates.append(Bundle.main.bundleURL.appendingPathComponent("\(name).\(ext)").path)

        for path in candidates where FileManager.default.fileExists(atPath: path) {
            if let image = UIImage(contentsOfFile: path) {
                cache.setObject(image, forKey: clean as NSString)
                return image
            }
        }

        // 4) 递归兜底：按相对路径后缀在 Bundle 内找一次，并缓存目录树
        if let found = findBySuffix(suffix) {
            if let image = UIImage(contentsOfFile: found) {
                cache.setObject(image, forKey: clean as NSString)
                return image
            }
        }

        if !didDiagnose {
            didDiagnose = true
            let root = Bundle.main.resourceURL?.appendingPathComponent("Templates").path ?? "nil"
            let count = (try? FileManager.default.subpathsOfDirectory(atPath: root))?.count ?? 0
            onDiagnostic?("模板目录：\(root)（\(count) 个文件），加载 \(clean) 失败")
        }
        return nil
    }

    private static var bundledTemplatePaths: [String]?
    private static func findBySuffix(_ suffix: String) -> String? {
        if bundledTemplatePaths == nil {
            let root = Bundle.main.bundleURL.path
            bundledTemplatePaths = try? FileManager.default.subpathsOfDirectory(atPath: root)
        }
        guard let paths = bundledTemplatePaths else { return nil }
        return paths.first { $0.hasSuffix("/\(suffix)") || $0 == suffix }
            .map { Bundle.main.bundleURL.appendingPathComponent($0).path }
    }
}

/// 复刻 m7a module/screen/screen.py 的核心导航逻辑（1920×1080 逻辑坐标系）。
@MainActor
final class ScreenNavigator {
    let host: WebCloudHost
    var onLog: ((String) -> Void)?

    enum ScreenID: String {
        case unknown, main, menu, guide2, dispatch, mail, visa, pass,
             achievement, redemption, itemPopup
    }

    /// m7a screens.json 中的关键 crop（像素坐标，1920×1080）
    private static let menuIconsCrop = Crop.make(1264, 286, 546, 746)
    private static let moreMenuCrop = Crop.make(1261, 1, 552, 420)
    private static let itemPopupCrop = Crop.make(730, 59, 460, 221)
    private static let mailIconCrop = Crop.make(1846, 253, 43, 37)

    init(host: WebCloudHost) { self.host = host }

    private func log(_ msg: String) { onLog?(msg) }

    private func sleep(_ ms: Int) async {
        try? await Task.sleep(nanoseconds: UInt64(ms) * 1_000_000)
    }

    /// 抓帧并缓存到 TaskEngine 供界面预览
    @discardableResult
    func capture() async throws -> UIImage {
        let frame = try await host.captureFrame(quality: 88)
        return frame.image
    }

    func clickLogical(x: Double, y: Double) async throws {
        try await host.click(x: x, y: y)
    }

    /// 点击归一化矩形中心
    func clickRect(_ rect: CGRect) async throws {
        try await host.click(x: rect.midX * CloudLayout.logicalWidth,
                             y: rect.midY * CloudLayout.logicalHeight)
    }

    /// 多尺度模板匹配并点击（对应 m7a auto.click_element(..., 'image', ...)）
    @discardableResult
    func clickTemplate(_ relative: String, crop: Crop? = nil,
                       threshold: Float = 0.80,
                       scales: [Float] = [0.85, 0.95, 1.0, 1.05, 1.15]) async -> Bool {
        guard let tpl = TemplateStore.image(relative) else {
            log("缺少模板 \(relative)")
            return false
        }
        guard let frame = try? await capture(),
              let rect = VisionHelper.findTemplate(tpl, in: frame, crop: crop,
                                                   threshold: threshold, scales: scales) else {
            return false
        }
        try? await clickRect(rect)
        return true
    }

    /// OCR 找文字并点击（对应 m7a auto.click_element(text, 'text', ...)）
    @discardableResult
    func clickText(_ text: String, crop: Crop? = nil, contains: Bool = true) async -> Bool {
        guard let frame = try? await capture(),
              let point = await VisionHelper.findText(text, in: frame, crop: crop, contains: contains) else {
            return false
        }
        try? await host.click(x: point.x * CloudLayout.logicalWidth,
                              y: point.y * CloudLayout.logicalHeight)
        return true
    }

    func hasText(_ targets: [String], crop: Crop? = nil,
                 frame: UIImage? = nil) async -> Bool {
        let actual: UIImage
        if let frame { actual = frame }
        else { actual = (try? await capture()) ?? UIImage() }
        return (await VisionHelper.findAnyText(targets, in: actual, crop: crop)) != nil
    }

    /// 识别当前界面（先看弹窗，再按关键字与模板）
    func currentScreen() async -> ScreenID {
        guard let frame = try? await capture() else { return .unknown }
        let hits = await VisionHelper.recognizeText(in: frame)
        let texts = hits.map { $0.text }.joined(separator: " ")

        if texts.contains("获得物品") { return .itemPopup }
        if texts.contains("兑换码") && texts.contains("兑换") { return .redemption }
        if texts.contains("每日实训") || texts.contains("活跃度") { return .guide2 }
        if texts.contains("委托") && texts.contains("领取") { return .dispatch }
        if texts.contains("星际和平指南") || texts.contains("漫游签证") || texts.contains("兑换码") {
            return .menu
        }
        if let tpl = TemplateStore.image("share/menu/more.png"),
           VisionHelper.findTemplate(tpl, in: frame, crop: Crop.make(1740, 20, 180, 140),
                                     threshold: 0.78, scales: [0.8, 0.9, 1.0, 1.1]) != nil {
            return .main
        }
        return .unknown
    }

    /// 关闭「获得物品」到账弹窗（对应 close_item_reward）
    func closeItemReward() async -> Bool {
        for _ in 0..<3 {
            let frame = (try? await capture()) ?? UIImage()
            if (await VisionHelper.findAnyText(["获得物品"], in: frame)) == nil { return true }
            if await clickTemplate("zh_CN/base/click_close.png",
                                   threshold: 0.75, scales: [0.8, 0.9, 1.0, 1.1]) {
                await sleep(350)
                return true
            }
            // 兜底：点弹窗右上角关闭区域
            try? await host.click(x: 1490, y: 190)
            await sleep(350)
        }
        return false
    }

    /// 等待到账弹窗出现并确认（对应 confirm_item_reward）
    func confirmItemReward(_ label: String) async -> Bool {
        for _ in 0..<8 {
            if let frame = try? await capture(),
               await VisionHelper.findAnyText(["获得物品"], in: frame, crop: Self.itemPopupCrop) != nil {
                log("已领取\(label)")
                return true
            }
            await sleep(300)
        }
        log("\(label)到账弹窗未确认")
        return false
    }

    /// 确保回到「手机菜单」（对应 screen.change_to('menu')）
    func ensureMenu() async -> Bool {
        for _ in 0..<7 {
            let frame = (try? await capture()) ?? UIImage()
            let hits = await VisionHelper.recognizeText(in: frame)
            let texts = hits.map { $0.text }.joined(separator: " ")
            let menuKeywords = ["星际和平指南", "委托", "邮件", "兑换码", "漫游签证", "成就", "无名勋礼"]
            if menuKeywords.contains(where: { texts.contains($0) }) &&
               !texts.contains("获得物品") {
                return true
            }
            if await clickTemplate("zh_CN/base/click_close.png",
                                   threshold: 0.75, scales: [0.8, 0.9, 1.0, 1.1]) {
                await sleep(300)
                continue
            }
            try? await host.tapKey("esc")
            await sleep(700)
        }
        return false
    }

    /// 复刻 screens.json 的导航路径
    func changeTo(_ target: ScreenID) async -> Bool {
        if target == .menu { return await ensureMenu() }
        guard await ensureMenu() else { return false }
        let icons = Self.menuIconsCrop

        switch target {
        case .guide2:
            if await clickTemplate("share/menu/guide.png", crop: icons, threshold: 0.75) {
                await sleep(1600)
                if await clickTemplate("screen/guide/enter_guide2.png", threshold: 0.80) {
                    await sleep(800)
                    return true
                }
                return await clickText("每日实训")
            }
            return await clickText("星际和平指南", crop: icons)

        case .dispatch:
            if await clickTemplate("share/menu/dispatch.png", crop: icons, threshold: 0.75) { return true }
            return await clickText("委托", crop: icons)

        case .mail:
            try? await host.click(x: 1867, y: 271)
            await sleep(600)
            return true

        case .visa:
            if await clickTemplate("share/menu/more.png", threshold: 0.78, scales: [0.8, 0.9, 1.0, 1.1]) {
                await sleep(1200)
                return await clickText("漫游签证", crop: Self.moreMenuCrop)
            }
            return false

        case .pass:
            if await clickTemplate("share/menu/pass.png", crop: icons, threshold: 0.75) { return true }
            return await clickText("无名勋礼", crop: icons)

        case .achievement:
            if await clickTemplate("share/menu/achievement.png", crop: icons, threshold: 0.75) { return true }
            return await clickText("成就", crop: icons)

        case .redemption:
            if await clickTemplate("share/menu/more.png", threshold: 0.78, scales: [0.8, 0.9, 1.0, 1.1]) {
                await sleep(1200)
                return await clickText("兑换码", crop: Self.moreMenuCrop)
            }
            return await clickText("兑换码", crop: icons)

        default:
            return false
        }
    }
}
