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

- **4 个 workflow 全部 `macos-latest`**，没有一个固定标签。GitHub 会提前退役编号镜像，退役后 job 无限排队而不是明确失败，`macos-latest` 是唯一免维护的值。两处 `runs-on` 上方加了注释说明原因，防止以后被改回去。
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
