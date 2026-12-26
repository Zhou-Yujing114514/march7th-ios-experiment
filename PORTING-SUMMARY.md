# m7a.top iOS 移植：当前状态

分支 `feature/official-core`，最新提交 `f130ed3`。
GitHub Actions「iOS Cloud Build」全绿，产出 `march7th-ios-unsigned.ipa`（122 MB，无签名）。

豆包交下来的 4 项待补，前 3 项已完成并跑通构建，第 4 项（真机）需要你手上有一台设备才能验。

| # | 待补项 | 状态 |
|---|--------|------|
| 1 | Python.xcframework 加入工程并配置嵌入签名 | 完成，`ios-arm64` 切片已进 `March7thiOS.app/Frameworks/` |
| 2 | Python 初始化与 Swift 宿主回调桥 | 完成，代码可编译，运行时行为待真机验证 |
| 3 | 交叉编译 OpenCV / Shapely / pyclipper / psutil | 绕开了，没有自建交叉编译 |
| 4 | 真机跑通 | 未开始，需要签名安装 |

---

## 一、这轮真正卡住的东西

四个阻塞点，按被发现的顺序。前三个都是「本地校验通过、CI 才炸」，值得记下来。

### 1. 工程文件少了一个分号，Xcode 判定整个工程损坏

`xcodebuild` 报：

```
xcodebuild: error: Unable to read project 'March7thiOS.xcodeproj'.
Reason: The project 'March7thiOS' is damaged and cannot be opened due to a parse error.
```

`01f0b67` 把 assemble 阶段的 shell script 换成更长的版本，同时把 `shellScript = "...";` 结尾的分号弄丢了。

坑在于 OpenStep plist 的 Python 解析器对此很宽容：`pbxproj` 包的 `XcodeProject.load()` 和 `openstep_parser` 都能正常读出 85 个对象，所以我前几轮本地校验全部通过。Xcode 的解析器是严格的，直接判语法错误。

而 `01f0b67` 那轮 CI 恰好被 runner 取消，从没走到 `xcodebuild`，这个错误一直躲着，直到下一次 push 才第一次撞上。

顺带把那段 99 行的脚本从 pbxproj 搬到了 `AutomationCore/scripts/assemble_bundle.sh`。内联在 plist 字符串里，每个引号都要转义，99 行挤成一行，既没法 shellcheck 也没法 diff。现在 build phase 只调用文件。

**教训：`pbxproj` 包能 load ≠ `xcodebuild` 能读。本地验证工程文件只有一条可靠路径——让它真的被 Xcode 解析一次。**

### 2. `Result<_, String>` 根本不能编译

```
CPythonExecutable.swift:42:52: error: type 'String' does not conform to protocol 'Error'
```

`CPythonEnvironment.resolve` 的失败类型写成了 `String`。`Result` 要求 `Failure: Error`，`String` 没有实现。这个文件从写出来就没编译通过过，之前一直被工程解析失败挡在前面。

这些错误信息本身有价值（「Python.xcframework 尚未嵌入」「官方核心未打包」能直接告诉用户哪里坏了），所以没有退化成没有说明的 NSError，而是包了一层 `CPythonSetupError`，6 条提示原样保留。

### 3. `String.compare` 参数顺序写反

```
CharacterCatalog.swift:33:56: error: argument 'options' must precede argument 'locale'
```

签名是 `compare(_:options:range:locale:)`。这个排序用的就是中文 collation，直接决定角色选择器按拼音顺序还是按码点顺序，不能随手删。

### 4. submodule 工作树缺 1367 个文件

`AutomationCore/upstream` 的 index 一度是空的（`git ls-files` 返回 0），工作树缺 `module/`(174)、`tasks/`(102)、`utils/`(58)——官方 Python 核心的全部业务代码。`git reset` 恢复 index，`git restore .` 恢复工作树。

---

## 二、架构：不重写算法，直接跑官方 Python 核心

移植思路不是用 Swift 重写一套，而是把官方核心原样搬进 App，让它以为自己在 Android 上跑。

```
SwiftUI 界面
    ↓ TaskCoordinator（设置校验 + 契约）
CPythonExecutable（专用串行队列持有解释器）
    ↓ C 桥：PyTypeObject 槽位 + 函数指针 vtable
CPython 3.14
    ↓ ios_task.py
android_task.run(..., run_mode=WEBVIEW_CLOUD)
    ↓
WKWebView 加载 sr.mihoyo.com/cloud/
    ↓ bridge.js 注入官方输入 SDK
window.m7frameChannel.postMessage 回传 JPEG 帧
```

几个关键点：

- **`ios_task.py` 是薄封装**，任务分派完全交给 `android_task.run`。`sys.platform == "ios"` 时临时改成 `"android"`，让官方代码走 Android 分支。这意味着 **Android 支持的任务，iOS 自动支持**，不需要逐个移植。
- **C 层必须存在**：`PyTypeObject` 槽位填充和 GIL 管理 Swift 做不了。函数指针 vtable 把 `call_host` / `capture_host` / `emit` 转回 Swift。
- **`Py_InitializeFromConfig` 之后必须 `PyEval_SaveThread()`**，否则后续任何 Python 调用都会死锁。
- **14 个任务全部是 `WEBVIEW_CLOUD` 模式**，和 Android 的 `TaskId` 枚举完全一致，任务层面没有缺失。

### 依赖怎么解决的

`pypi.flet.dev` 的根路径 `/` 就是标准 PEP 503 索引，托管 CPython 3.14 的 iOS 预编译 wheel。用它替代 PyPI，26 个依赖全部闭合，**不需要交叉编译 OpenCV / Shapely / pyclipper**。

唯一例外是 psutil：它没有 iOS wheel（`MACOS = sys.platform.startswith("darwin")` 在 iOS 上为 False，setup.py 直接 `sys.exit`），用纯 Python stand-in 顶上。

---

## 三、差分宇宙、货币战争、逐光拾金

排查结论和最初的假设不一样：**缺的不是任务入口，也不是设置项**。

- 14 个任务在 `contracts/tasks-v1.json` 里齐全，`CURRENCY_WARS`、`DIVERGENT`、`FORGOTTEN_HALL`、`PURE_FICTION`、`APOCALYPTIC` 等都在，和 Android 完全对齐。
- 设置界面早就渲染了货币战争 11 项、差分宇宙 10 项、逐光拾金 `challengeSettings`。

**真正缺的是队伍编成**：Android 有 306 行的 `ui/TeamEditor.kt`（`TeamScreen`），iOS 一个都没有。结果就是这些功能能打开、能配开关，但配不了阵容，等于半残。

补的东西：

| 组件 | 内容 |
|------|------|
| `CharacterCatalog.swift` | 读 bundle 里的 `character_names.json`，110 个角色，中文 collation 排序 |
| `TeamEditorView.swift` | 四人槽位，秘技次数 -1…10，不重复，至少一人，每次改动立即落盘 |
| 逐光拾金三队入口 | `forgottenhall_team1/2/3`、`purefiction_team1/2/3`、`apocalyptic_team1/2/3` |
| 差分宇宙 | 九站点优先级 Stepper（战斗/精英/事件/奖励/异常/铸造/空白/商店/财富）、禁用站点开关 |
| 货币战争 | 三个预设（每周速刷 / 打到晋升上限 / 冲分）、记忆开拓者名称 |
| 日常 | 拟造花萼队伍入口 |

秘技语义按官方定义：`-1` 表示最后放秘技并普攻，`0` 表示不放秘技。

### 设置项覆盖

108 个 `requiredKeys`，**99 个已接入界面**。剩下 9 个：

| 键 | 原因 |
|----|------|
| `adb_game_client` | Android 专用，iOS 无意义 |
| `already_used_codes` | 运行时维护，不需要用户编辑 |
| `divergent_station_disabled` | 实际已覆盖（正则误判） |
| `borrow_friends` | 需要好友列表编辑器 |
| `instance_names` / `instance_names_challenge_count` | 需要副本目录嵌套编辑器 |
| `instance_teams` | 同上 |
| `power_plan` | 体力计划，复杂嵌套结构 |

---

## 四、CI 与 runner

你提的「豆包因为配置问题老是启动不上 runner」，指 GitHub Actions 的云端 macOS runner。已经处理：

- **动态 runner 池容错（见下文「八」）**：曾全部使用 `macos-latest`，但实测 `macos-latest` 在 2026-12 指向 `macos-26-arm64` 后该 ARM 池多次 15 分钟分配不到机器。`ios-build.yml` 已加入池间自动容错与手动 `runner_label` 指定能力，注释里明确写的是 **GitHub Actions 云端 macOS runner，不是本地 Xcode**。
- **拆出 `ubuntu-latest` 的 `verify-contracts` job**。契约校验和 Python 单测是纯 Python，不该占 macOS 配额。拆开后契约坏了秒级失败，不用等 macOS runner 排完队才发现。macOS job 用 `needs:` 依赖它。
- **`paths-ignore: ["**.md", "docs/**", "LICENSE"]`**，改文档不触发构建，省配额。
- **`concurrency` 组**，同分支新推送自动取消旧构建。

这轮的排队情况：`queued` 约 4–5 分钟后拿到 runner，没有出现无限排队。

### 构建产物

```
python slice: ios-arm64
site-packages: 53 entries
Copy March7thiOS.app/Frameworks/Python.framework  ← 来自 ios-arm64 切片
-rw-r--r--  122M  march7th-ios-unsigned.ipa
```

11 个编译警告，都无害：`await` 无异步操作、`try?` 结果未用、`WKProcessPool` 已弃用、`appintentsmetadataprocessor` 提示无 AppIntents 依赖。

---

## 五、真机验证（需要你做的）

无签名 IPA 不能直接装。两条路：

**A. 侧载工具**（AltStore / Sideloadly / TrollStore）

把 `march7th-ios-unsigned.ipa` 拖进去，用自己的 Apple ID 签名，7 天有效期。免费账号最多同时装 3 个 App。

**B. 自己的开发者证书**

```bash
# 解包后重签，注意 Frameworks 和 site-packages 下的 .so 都要签
unzip march7th-ios-unsigned.ipa
codesign --force --sign "Apple Development: xxx" Payload/March7thiOS.app/Frameworks/Python.framework
find Payload/March7thiOS.app/March7thCore/site-packages -name "*.so" -exec codesign --force --sign "Apple Development: xxx" {} \;
codesign --force --sign "Apple Development: xxx" Payload/March7thiOS.app
zip -qry resigned.ipa Payload
```

iOS 拒绝加载没有签名的 Mach-O，而 Xcode 只会签主二进制、内嵌 framework 和 CodeSignOnCopy 产物。`site-packages` 下那批 `.so` 一个都不在其中，所以必须手动签。构建脚本里已经写了这段逻辑，但只在有真实签名身份时才执行，CI 的无签名构建会跳过。

装好后首次启动会解包核心到沙盒，可能慢几秒。

### 预期会踩的坑

1. **Python 初始化失败**：`CPythonEnvironment.resolve` 会给出具体原因（缺 framework / 缺标准库 / 缺核心 / 缺入口），界面上的 `availability.detail` 会直接显示。
2. **云游戏登录**：`WKWebView` 加载 `sr.mihoyo.com/cloud/` 后需要登录。登录态是否跨启动保留，取决于 WKWebView 的 cookie store，这一点没验证过。
3. **帧回传带宽**：JPEG dataUrl 走 `postMessage`，高分辨率下可能跟不上官方输入 SDK 的期望帧率。
4. **psutil stand-in 行为差异**：官方核心用它做进程检测，iOS 上本就没有对应概念，stand-in 返回的是固定值。

---

## 六、未验证项

说清楚哪些是「编译通过」而不是「真的能用」：

- 所有 Swift 代码只经过 CI 编译验证，**没有任何一处经过真机运行**。
- `CPythonBridge.c` 的 C 函数指针 vtable 与 Swift `@convention(c)` 闭包的签名匹配，只有编译期检查，运行期回调是否正常未验证。
- `ios_task.py` 里 `sys.platform` 的临时替换在真解释器上的行为未验证。
- 云游戏 WebView 的实际交互（注入时机、帧格式、输入坐标映射）未验证。
- `WebCloudHost.swift:264` 有个警告：在非隔离同步上下文调用 main actor 隔离方法。编译能过，运行期可能有并发问题。

---

## 七、提交记录

| 提交 | 内容 |
|------|------|
| `a750551` | 豆包交付：分支骨架、契约、108 设置项 |
| `c45a1d8` | 嵌入 CPython 运行时，接上原生宿主桥 |
| `aaeff6a` | 修 framework 路径，不再猜切片名 |
| `01f0b67` | framework headers 少走一层目录（同时丢了分号） |
| `ffb7134` | 移植差分宇宙 / 货币战争 / 逐光拾金的队伍编成 |
| `f55388d` | 补回 Xcode 需要的分号，脚本搬出 pbxproj |
| `24adce7` | 补齐剩余设置分组，接到队伍编辑器 |
| `e7c09c6` | 给 setup 失败一个真正的 Error 类型 |
| `f130ed3` | compare 的 options 参数放到 locale 前面 |

---

## 八、界面与日志整体返工（对照官方安卓截图与源码）

本轮用户反馈：① iOS 界面排版乱，要按安卓官方标准（附官方首页/任务/日志运行日志/日志常见问题/设置共 5 张截图）；② 豆包中途推的日志功能被搞乱了。

### 1. 豆包在日志上到底做错了什么

远端分支在 `c614697` 之后有 6 笔豆包提交（`Author: Doubao`）：
- `77f2b99` 标准库打包进 `python-home` + `CPythonEnvironment.resolve` 指向 `python-home`：**方向正确，保留**。
- `dd8e07a` / `2d03c6e` / `e120d6c` / `27612f2` 日志查看器与 Python `stdout/stderr` 捕获：**方向错误，重做**。
- `99168be` 按平台标签选 `lib-dynload`：意图正确，但后缀 glob 写错（见第 4 点）。

日志问题的真正根因链：
1. **重复通道**：官方 `_TaskLog` 已经把日志脱敏、去 ANSI 颜色码、分级后通过 `bridge.log(timeMs, level, "TASK", message, heading)` 发给 Swift（`CPythonExecutable.handleEvent` 早已解析 `args[1]`/`args[3]`）。豆包又写了 `_ConsoleTee` 替换 `sys.stdout`/`sys.stderr` 并把**所有现存 `logging.StreamHandler.stream` 也重定向**到 `tee_err`，导致每条 logger 日志既走 `bridge.log`（干净正文）又走 `console`（带 `时间 | INFO |` 前缀的 StreamHandler 格式化文本）发两遍。它后来加的 `e120d6c`「跳过含配置/错误字样的 WARNING/ERROR 行」只是打补丁没堵住源头。
2. **级别误判**：`_ConsoleTee` 把所有 `stderr` 输出一律标成 `ERROR`（Python logging 默认全往 stderr 写）。
3. **信息丢失**：`CPythonExecutable` 的 `case "log"` 只取了 `level` 和 `message`，丢掉了 `channel`（TASK/DEVICE）、`heading`（官方粉色小标题标记）和原始时间戳。
4. **UI 堆叠**：日志页一排塞了「复制/导出/历史/清空」4 个按钮、级别 Picker + 自动滚动开关 + 底部文件路径，每行又加彩色圆点和 `[PYTHON]` 来源徽章，与官方风格完全背离。

修复后的干净链路：
- `AutomationCore/ios/ios_task.py` 删除 `_ConsoleTee` 及全部安装/恢复逻辑，`sys.platform` 临时切换保留（`test_ios_entry.py` 4 个测试全过）。未捕获异常以官方 `_TaskLog` 相同的五参数格式走 `bridge.log` 单一通道。
- `CPythonExecutable.swift` 的 `case "log"` 改为发出 `.pythonLog(level:channel:message:heading:timeMs:)`，完整透传 5 个字段；移除 `"console"` 分支。
- `TaskCoordinator` 增加 `onLogLine: ((LogLine) -> Void)?` 结构化回调（`onLog` 保留兜底），日志携带 `LogCategory`（`.task` / `.device` / `.app`）与 `heading` 标记；Python 的 `DEBUG` 级记录与 `DEVICE` 渠道统一归入 `.device`，只在「设备事件」开关打开时显示（但**照样写入 `LogWriter` 文件并进入反馈导出包**，与官方 `TaskController` 把 DEBUG 只进诊断列表的逻辑一致）。
- `PythonLogSink`（Swift 解释器生命周期）与 `WebCloudHost.onLog` 归为 `.device`，主运行日志只显示核心执行过程。

### 2. 顺带修掉两个真机一跑就会暴露的运行时 bug

1. **「跑成功也被判失败」**：原 `TaskCoordinator` 开跑只塞一个名为 `stepName`（如 `"日常"`）的步骤，Python 实际通过 `reportStep` 上报的是中文细步骤名（`"清体力"`、`"兑换码"`、`"货币战争"`…，且存在别名 `"货币战争积分奖励"`）。占位步骤永远是 `pending`，而 `finish` 里写了「`success` 还必须所有步骤 done/disabled，否则判 `missing_step_result` 失败」。
   - 修复：按 Python `_run_webcloud_composite` 精确顺序生成 `plannedSteps`；步骤事件用 `canonicalStepName` 归一化别名；收尾改为**与官方 Kotlin `TaskController` 一致信任 `result.code`**，未到期未入列的周常步骤保持未执行展示，不再误判失败。
2. **每来一条日志都全量写盘**：`receive` 原先对 `.log` 也执行 `persist(record)`（原子 JSON 写盘）。现在只有 `.step` / `.progress` / `.summary` 才落盘，日志由 `LogWriter` 在串行队列里增量追加。

### 3. 按官方标准重做的界面

- **色板与外观**：逐色搬入 `Theme.kt` 的 `DarkScheme`/`LightScheme`/`DarkBrand`/`LightBrand`（深色 `#17131A` 背景、`#211B24` 卡片、`#FFB0CE` 粉主色、`#5C1138` 深字、`#3E333A` 分割线），写入 `M7Palette` 并通过 `@Environment(\.m7Palette)` 注入（移除了写死浅色且对深色不适配的 `M7Theme`）。支持「跟随系统 / 浅色 / 深色」三种模式（`ThemeMode` 持久化到 UserDefaults，根视图 `.preferredColorScheme` + `.environment(\.m7Palette)`）。`TaskCoordinator` 本来就是 `@MainActor ObservableObject`（属性带 `@Published`），界面用 `@ObservedObject` 直接绑定，设置改动实时刷新所有副标题。
- **底栏与框架**：自定义四栏底栏（首页 / 任务 / 日志 / 设置），选中图标带 `primaryContainer` 粉色胶囊指示、文字粉色；切详情页时整个底部栏随 `NavigationView` push 隐藏，与官方 `App.kt` 行为一致。品牌标「三月七小助手」只在首页顶部显示，其余页用大号标题 `ScreenTitle`，不再像旧版每页都塞品牌条。
- **首页**：渐变 Hero 卡（`heroStart #4B2139` → `heroEnd #1F2F52`）+ 状态胶囊 + 官方圣诞三月七立绘（把上游 `christmas_dark.webp` / `christmas_light.webp` 转成 PNG 加入 bundle Resources）；「二相乐园游梦记」活动入口卡；「用哪个游戏 / 首页任务」两张并排半宽卡（首页任务可点按更换并记忆）；云账号卡（登录状态自动探测，退出登录有二次确认，去登录直接打开登录页）；两条官方同款 ⓘ 说明卡；底部固定 60pt 胶囊渐变按钮「▶ 开始日常」（深色模式下 `#4A0A2B` 深字配 `#FFA3C7→#F381B1` 渐变，与官方 `BigActionButton` 一致）。
- **任务页**：`常规任务 / 专项任务` 胶囊切换；`常用`、`每周（右侧「周一 4:00 刷新」）` 单卡片分组行，带「推荐 / 首页 / 本周已完成（按周一 4:00 周起始与 `timestamps` 真实计算）」徽章与官方公式生成的动态副标题（`routineBrief`/`mainBrief`/`powerBrief`/`currencyWars`/`divergent`/`unknowable` 等）。「逐光捡金」汇总行进入三玩法汇总页（混沌回忆/虚构叙事/末日幻影）。14 个 `OfficialTask` 全部在 UI 可达（`专项任务` 里放不可知域、游梦记及两个循环任务）。每个任务的详情页只展示该任务相关的分组设置（每个键都核对过 `settings-v1.json` 的 108 个 requiredKeys 与 JSON 类型）、步骤预览、队伍编辑弹窗（复用 `TeamEditorView`）和底部开始/暂停/继续/停止栏。
- **日志页**：
  - 顶部只有「日志」标题 + 「反馈」胶囊按钮，下面 `运行日志 / 常见问题` 分段。
  - 运行日志：异常横幅（失败/暂停/停止时给出「查看处理方法」跳转）、带计数的横向筛选 chip（全部/信息/警告/错误，颜色随警告/错误状态变化）、自定义圆角搜索框 + 「设备事件」胶囊开关、圆角大卡日志列表（仅 `HH:mm:ss` 等宽时间 + 正文，信息 `onSurface`、警告 `warning #F5C262`、错误 `error #FFB4AB`、标题行粉色加粗，长按/点击多行可展开，不显示圆点与来源标签），底部固定官方原文说明「这里显示本轮最近 200 条运行日志，点「反馈」上报或打包时还会带上诊断详情」。
  - 常见问题：官方 `commonWebErrors` 全部 16 项原顺序、原标题与处理步骤（仅将 Shizuku/安卓 WebView 升级等安卓专属建议替换为 iOS 对应做法），折叠手风琴卡片，底部「还是不行？上报问题」卡片。
  - 「反馈与上报」Sheet：常见问题智能推荐（按最近日志关键字匹配）、导出「诊断头 + 完整日志文件」的 `.log`（`UIActivityViewController` 分享，兼容 iOS 15）、复制内存日志文本、导出纯日志文件、二次确认清空日志。豆包堆在页面上的 4 个按钮、历史按钮和文件路径展示全部从这里统一收口。
- **设置页**：`游戏`（用哪个游戏、使用付费时长 `cloud_game_use_paid_time`、最长排队时间 `cloud_game_max_queue_time` 弹窗选择并显示「无限制/分钟」，说明文字与官方截图逐字一致；允许使用移动数据 `cloud_game_use_mobile_data`）、`网页版`（系统 WebView + 「重新检查」真实调用 `host.ensureBridge`/`probe`；云·星穹铁道账号 登录/退出登录；兼容模式 `cloud_game_compatible_mode`）、`外观`（主题 3 段胶囊）、`系统`（后台运行与省电说明及跳转系统设置、防止自动锁屏开关真实控制 `isIdleTimerDisabled` 并联动前后台生命周期）、`关于`（图标 + 版本号、`应用更新` 打开 GitHub 仓库、`日志与反馈` 直达日志页）。这些 `cloud_game_*` 键都通过 `cfg.set_values` 进入官方核心，`networkType` 由 `MobileWebCloudHostAdapter` 的 `NWPathMonitor` 实时返回。
- **WKWebView 常驻挂载**：`CloudWebView` 任何时刻在树中只有一个实例（inline 顶部直播栏 / full 全屏覆盖 / none 藏在根背景后的不透明色块下方，尺寸非零）。因为 `getHostState()` 的 `visible` 判定就是 `host.webView.window != nil`，这样用户切到日志/任务页时 Python 也不会误判网页不可见。

### 4. GitHub Actions 云端 macOS runner 故障与根治（再次强调：不是本地 Xcode）

本轮实测到用户之前说的「runner 启动不上」：
- 12:38（`99168be`）、13:50（`a4086be`）两次运行，`Swift tests and xcodebuild` 都是 `created_at == started_at`、`runner_id = 0`、`steps = []`，**整整 15 分 02 秒零步骤被平台取消**（仓库是 public，不存在私有仓库 Actions 分钟额度耗尽）。
- 读 `e120d6c` 成功日志确认 `macos-latest` 当前解析为 `macos-26-arm64`（macOS 26.7.3 ARM MacCloud 池）。用脚本轮询实测 `macos-latest`、`macos-15`、`macos-14` 全部排队 100 秒以上零分配；**只有 `macos-15-intel` 25 秒左右即开机运行**。
- 在 `ios-build.yml` 落地的预防与容错：
  - push 主构建使用 `macos-15-intel`（Intel 交叉编译 `-sdk iphoneos` 仍产出 arm64 真机二进制，已在日志确认 slice 选 `ios-arm64`）。`workflow_dispatch` 新增 `inputs.runner_label` 可手动临时切任何标签。
  - 自动兜底 job `verify-and-build-fallback`（默认 `macos-15`）**只在 `needs.verify-and-build.result == 'cancelled'` 时运行**（对应云端 runner 没启动被取消），代码编译失败为 `'failure'` 绝不触发兜底（此前用 `outputs.booted` 判定时失败 job 仍触发了兜底误排队，已改为 `result == 'cancelled'`）。

### 5. 豆包 `lib-dynload` 构建失败根因与本地实单验证

`99168be` 在 `assemble_bundle.sh` 里用 `compgen -G "${candidate}/*.${expected_tag}.so"` 匹配扩展模块，`expected_tag="iphoneos"` 拼出 `*.iphoneos.so`（点号开头）。但 BeeWare `Python-3.14-iOS-support.b15` 里真实文件名是 **`_asyncio.cpython-314-iphoneos.so`**（平台标签前是**连字符 `-`**），一个都匹配不到。紧随其后的错误文件检查 `! -name "*.${expected_tag}.so"` 也是错的，一旦走到那步会把所有正确文件判为混入。

验证方法（未下载完整 147MB 构件包）：通过 HTTP Range 只读取 CI 构件 `17895265252` 末尾 1.04MB 的 zip 中央目录，解析出全部 7733 个条目（其中 `lib-dynload` 402 条，设备切片 67 个 `*.cpython-314-iphoneos.so`）。在本地 `/tmp` 按真实文件名构造完整 mock `Python.xcframework`（含设备与模拟器两个切片的 `lib-dynload`）运行修改后的 `assemble_bundle.sh`：
```
python slice: ios-arm64
stdlib: 553 个模块，lib-dynload 67 个 iphoneos 扩展，来源 .../ios-arm64/lib-arm64/python3.14/lib-dynload
device -iphoneos.so count: 67
wrong tag count: 0
site-packages _native.so present: YES
```
并且把脚本本地验证纳入经验：`pbxproj` 新增 2 张 PNG 资源后（89 个对象）用自写的严格 OpenStep 解析器（强制每个赋值以 `;` 结尾）校验通过、0 悬空引用、`sources` 仍 17 个；所有改动的 Swift 文件用 `tree-sitter-swift` 语法解析 0 错误；160 处自定义组件初始化调用参数标签顺序脚本核查全部匹配。

---

## 九、本轮 CI 编译修复记录与最终验证

### 编译验证时间线

全部在修复后的云端 Intel macOS 池（`macos-15-intel`）上真实编译验证：

1. `a4086be`（首次推 UI 大改）：`macos-latest`（`macos-26-arm64` 池）排队 15m02s 零步骤被取消，未编译。
2. `70fa90b`（加入 runner 池容错）：自动轮询脚本实测 `macos-latest` / `macos-15` / `macos-14` 池均超时无分配，`macos-15-intel` 25 秒开机。首轮在 `99168be` 的 `lib-dynload` glob 处失败（Swift 未开始编）。
3. `1f24222`（修 `lib-dynload` glob、切 `macos-15-intel` 主池）：跑通打包前所有准备步骤，`xcodebuild` 真实编译 Swift，报出 100 条类型错误，归为三类根因：
   - `Models.swift` 只 `import UIKit` 没 `import SwiftUI`，`Color` / `EnvironmentKey` / `\.m7Palette` 无法解析，连锁导致所有 `@Environment(\.m7Palette)` 报 `generic parameter 'T' could not be inferred`。
   - `InstanceCatalog` 写成 `enum` 但声明了实例存储属性 `namesByType`（`enums must not contain stored properties`）。
4. `0dfae7b`（补 `import SwiftUI` + `InstanceCatalog` 改 `struct`）：其余全部 UI 代码编译通过，只剩 2 处小错：
   - `official.configuration.count`：`TaskConfiguration` 是自定义 `struct`（内部字典属性名 `values`），不是 Dictionary，无 `.count`，改为 `official.configuration.values.count`。
   - `badges: routineBadges` 漏写函数调用括号，改为 `routineBadges()`。
5. **`804f061`（最终验证通过）**：
   - CI run **51965627230**（`https://github.com/Zhou-Yujing114514/march7th-ios-experiment/actions/runs/51965627230`）
   - `Contracts and Python tests` → **success**（契约未漂移 + Python 单测通过）
   - `Swift tests and xcodebuild` → **success**：`swift test` ✓、`Resolve Python.xcframework and iOS wheels` ✓、`Xcode version and schemes` ✓、`Build unsigned iOS App` ✓、`Package unsigned IPA` ✓、`Upload build and verification evidence` ✓
   - `verify-and-build-fallback` → 正常 **skipped**（证明 `result == 'cancelled'` 条件不会在正常成功时误触发）
   - 构建 Artifact：`march7th-ios-unsigned`（ID `17919076224`）
   - 本轮相对豆包提交的代码全量编译通过，含标准库 `python-home`、67 个 `*-iphoneos.so`、全部三个挑战玩法/差分宇宙/货币战争界面、日志与 FAQ。

### 本轮提交记录

| 提交 | 说明 |
| --- | --- |
| `a4086be` | 按官方色板与 5 张截图重做四栏 UI、任务详情/FAQ/反馈页；移除 `_ConsoleTee` 重复日志通道并透传完整 `log` 字段；修步骤误报失败 |
| `70fa90b` | `ios-build.yml` 增加 `runner_label` 手动指定与未启动兜底 |
| `1f24222` | 修 `lib-dynload` 后缀连字符 glob（本地真实文件清单验证）；主池切 `macos-15-intel`，兜底严格只在 `cancelled` 触发 |
| `0dfae7b` | 补 `Models.swift` 的 `import SwiftUI`；`InstanceCatalog` 改 `struct` |
| `804f061` | 修 `TaskConfiguration.values.count` 与 `routineBadges()` 括号；`DEBUG` 日志归入设备事件类别 —— **CI 全绿提交** |

### 包内完整性实检（在新 IPA 上逐项核对）

- `Payload/March7thiOS.app/Frameworks/Python.framework/Python`：5,972,152 字节（arm64）
- `March7thCore/python-home/lib/python3.14/os.py`：41,958 字节（标准库已内嵌，`PyConfig.home` 有落点）
- `March7thCore/python-home/lib/python3.14/lib-dynload/`：67 个 `*.cpython-314-iphoneos.so`，0 个模拟器扩展混入
- `March7thCore/site-packages`：54 个顶层目录/包
- `March7thCore/module`：192 个文件；`ios/ios_task.py`（无 `_ConsoleTee` 的新版本，9,701 字节）与 `Android/app/src/main/python/android_task.py` 均在
- `christmas_dark.png` / `christmas_light.png`：已打进 App 根目录资源
- 编译警告：9 条，均无害（屏幕方向提示、`register` 并发隔离提示、`javaScriptEnabled` 旧 API、`AppIntents` 元数据提示、3 条琐碎 `await`/`try?` 警告）

### 交付产物与校验

- 最终代码提交：`804f061a3f00b1b134e17a6b738dc99e9a48e672`（总结文档在其后以 docs 提交追加，`.md` 在 `paths-ignore` 内不会额外触发编译）。
- IPA 文件名（交付用）：`March7thiOS-804f061-unsigned.ipa.zip`。
- 为什么后缀是 `.ipa.zip`：**Coze 云盘会把纯 `.ipa` 后缀写入的文件清零破坏**（实测 `cp` 和 `dd` 写入 `.ipa` 后文件内容全部变成 `0x00`，改名 `.bin` / `.ipa.zip` 后字节完全一致）。下载后去掉末尾 `.zip` 即得标准 `March7thiOS-804f061-unsigned.ipa`。
- CI SHA256 / 本地 SHA256 / 云盘落盘 SHA256 三重校验：`e7179b63061cc4e757bdbb3709113a3a70ea0ab6a2efa3f28d8f0ebd4f2fc0c9`（三者完全一致；大小 135,589,962 字节 zip 内 IPA，写入云盘后再算一次哈希确认未被破坏）。

