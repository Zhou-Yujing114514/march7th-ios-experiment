# 三月七小助手 · iOS 实验版（March7thAssistant iOS Experiment）

> ⚠️ **本仓库属于个人折腾，目前不建议用户使用。**
>
> 这是个人技术验证工程：任务库尚未完整移植，识别与操作流程未充分验证，仅支持前台亮屏运行，且自动化代肝违反游戏服务条款、存在账号封禁风险。仅供学习研究与自主实验，请勿用于正式账号。

基于开源项目 [moesnow/March7thAssistant](https://github.com/moesnow/March7thAssistant)（m7a.top）的 **安卓「网页版」机制** 移植的 iOS 技术验证工程。

沿用 GPL-3.0 协议。核心桥接脚本 `March7thiOS/Resources/bridge.js` 直接复刻自 m7a 安卓端，仅新增一层 `ios_channel_adapter.js` 适配 WKWebView 消息通道。

## 为什么能移植

m7a 安卓网页版（免授权）并不依赖 Shizuku / Root，也不依赖 Android 系统级触控注入：

1. `WKWebView` / `Android WebView` 以桌面 UA 加载官方 `https://sr.mihoyo.com/cloud/`，注入固定 `1920×1080` 的 viewport；
2. 注入 `bridge.js`，直接对接云游戏网页内部的 Vue/Pinia store 调用官方输入 SDK（`m7cloud.key` / `m7cloud.mouse`）；
3. 通过 `window.m7frameChannel.postMessage` 回传 JPEG dataUrl 画面帧，Swift 侧用 Apple Vision OCR 识别文字并决定下一步点击。

iOS 上唯一需要改动的，是把 Android 的 `WebMessageListener`（支持 ArrayBuffer）换成 WKWebView 的 `WKScriptMessageHandler`（仅支持 JSON 对象），因此抓帧统一走 JPEG dataUrl。

## 编译与安装

### 方式一：GitHub 云构建（无需本地 Mac）

- 推送到 `main` 会自动触发 `.github/workflows/ios-build.yml`，在 GitHub 的 `macos-latest` runner 上执行真实 `xcodebuild`，产出 `march7th-ios-unsigned.ipa` 并作为 Actions artifact 上传。
- **未签名 IPA 不能直接安装到 iPhone**，只用于验证编译与打包。已验证通过：GitHub Actions run `51885906923` 全绿。
- 想在纯云端产出**可直接安装的签名 IPA**：在仓库 Settings → Secrets and variables → Actions 配置三个 Secret，然后手动触发 `iOS Signed IPA (Personal Team)`：
  - `IOS_CERT_P12`：个人开发者证书导出的 `.p12` 文件 base64
  - `IOS_CERT_PASSWORD`：`.p12` 密码
  - `IOS_MOBILEPROVISION`：对应 Bundle ID 的 Development `.mobileprovision` base64

### 方式二：本地 Xcode

需要 **macOS + Xcode 15+** 与自己的 Apple 开发者账号（免费个人账号即可侧载到自己的 iPhone）：

1. 双击打开 `March7thiOS.xcodeproj`；
2. 选中 Target `March7thiOS` → Signing & Capabilities → 选择自己的 Team，可按需修改 Bundle Identifier；
3. 选择自己的 iPhone 作为运行设备，点击 Run（⌘R）安装。

## 使用步骤

1. 默认打开「登录页（竖屏）」，用官服米哈游通行证登录一次（Cookie 由 WKWebView 持久化）；
2. 在「设置 → 用哪个游戏」切到「游戏页（电脑 1920×1080）」，等待首页 Hero 卡显示 **就绪 · 准备就绪**；
3. 「任务」页可直接点「日常领奖」或任意单项领奖，首页底部大按钮默认跑日常领奖；
4. 运行时需**留在 App 内、保持亮屏**（iOS 切后台会挂起 WKWebView）。

界面仿照 m7a 安卓端：粉蓝渐变 Hero 卡 + 三月七立绘、实时画面卡（可折叠/调暗）、大号渐变主按钮、底部「首页 / 任务 / 日志 / 设置」四页签，配色与美术资源取自上游 `Theme.kt` 与 `drawable-nodpi`。

## 已移植的 m7a 任务

| 任务 | 对应上游 | 实现要点 |
|---|---|---|
| 日常领奖（汇总） | `tasks/reward/__init__.py` | 依次执行下列全部领奖项，单项失败不中断 |
| 委托奖励 | `tasks/reward/dispatch.py` | 委托面板 OCR「领取奖励」+ 到账弹窗确认 |
| 邮件奖励 | `tasks/reward/mail.py` | 邮件红点检测、模板/OCR 找「全部领取」、置灰按钮颜色判定 |
| 支援礼盒 / 无名勋礼 / 成就 / 短信 | `assist.py` / `srpass.py` / `achievement.py` / `message.py` | 更多菜单红点、一键领取模板、到账确认 |
| 每日实训 | `tasks/reward/quest.py` | 实训卡片领取（最多 12 次）、档位礼盒、活跃度 OCR |
| 界面导航 | `module/screen/screen.py` + `screens.json` | ESC 返回手机菜单、menu → guide2 / dispatch / mail / visa / pass / achievement / redemption |
| 流程与调试 | `tasks/base/task_steps.py` | `dismissOverlays` / `clickEnter` / `selectQueue` / `waitState` / 抓帧与 OCR 编排 |

迁移了上游 101 个领奖/导航模板图片到 `Resources/Templates/`（保留原目录结构）。

## 自定义流程

把 `flows.example.json` 改名为 `flows.json`，通过「文件」App 拷贝到此 App 的 **Documents** 目录后重启 App，即可在流程选择器中看到自定义流程。

步骤格式（Swift Codable 合成格式）：

```json
[
  {
    "id": "my_flow",
    "name": "我的流程",
    "steps": [
      "dismissOverlays",
      "clickEnter",
      { "selectQueue": false },
      { "waitState": ["game_running", 240000] },
      { "click": [960, 540] },
      { "drag": [960, 540, 960, 200, 300] },
      { "key": "esc" },
      { "wait": 800 },
      { "waitText": ["每日实训", 15000] },
      { "clickText": ["领取", 10000] },
      "capture",
      "releaseAll"
    ]
  }
]
```

坐标为 bridge.js 的 **1920×1080 逻辑坐标系**；`clickText` / `waitText` 的坐标为 Vision OCR 归一化坐标自动换算。

## 已实现 / 未实现

**已实现**：官方云游戏页加载与桌面 UA、1920×1080 viewport、bridge.js 注入与探测、DOM 键鼠/拖拽/滚轮输入、JPEG 抓帧、Vision OCR 文字识别、多尺度灰度模板匹配、红点检测、按钮置灰判定、界面导航、日常领奖全套任务、可编排流程引擎、仿安卓 UI、退出云游戏释放时长。

**未移植**：清体力（`tasks/power/`）、战斗与锄大地、周常（差分宇宙/货币战争/逐光捡金）、兑换码自动获取与输入、定时运行与消息推送。这些模块依赖更多模板与状态机，可继续按同一套 `ScreenNavigator` + `VisionHelper` 模式逐项迁移。

## 已知限制与风险

- **只能前台亮屏运行**：iOS 无后台虚拟屏能力，切后台会挂起 WKWebView；
- **无法上架 App Store**：此类自动化工具违反游戏服务条款，只能通过个人开发者签名安装到自己的设备；
- **账号风险**：《崩坏：星穹铁道》公平游戏宣言禁止脚本等第三方工具，可能导致扣除收益乃至封禁账号，请自行评估；
- **仅供个人技术研究**，请勿分发或商业化。
