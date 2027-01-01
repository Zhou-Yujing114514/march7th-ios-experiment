"""Thin iOS entry into the pinned official WEBVIEW_CLOUD Python core.

Only host, lifecycle and filesystem code lives here. Gameplay state machines stay in
AutomationCore/upstream and are never translated into a second iOS implementation.
"""
from __future__ import annotations

import importlib.util
import json
import logging
import os
from pathlib import Path
import shutil
import sys
import threading
import time
import traceback
import types


def _install_posix_subprocess_shim():
    """iOS 沙箱不允许 fork/exec，BeeWare 的 iOS Python 不提供 _posixsubprocess。

    官方 module.game 在导入期无条件加载 ADB 传输层，而 adb_transport 顶部
    ``import subprocess`` 会立刻 ``from _posixsubprocess import fork_exec``，
    导致整个游戏模块在任务开始前就 ImportError。云游戏路径永远不会真正启动
    子进程，因此这里只在扩展确实缺失时注入一个桩，让导入链通过；真正调用
    Popen/fork_exec 时仍会抛出明确的 RuntimeError，而不是静默失败。
    """
    if sys.modules.get("_posixsubprocess") is not None:
        return False
    try:
        if importlib.util.find_spec("_posixsubprocess") is not None:
            return False
    except (ImportError, ValueError):
        pass

    stub = types.ModuleType("_posixsubprocess")

    def fork_exec(*args, **kwargs):
        raise RuntimeError(
            "iOS 沙箱不支持 fork/exec，ADB 子进程无法在本机运行；"
            "云游戏任务不应走到这里"
        )

    stub.fork_exec = fork_exec
    sys.modules["_posixsubprocess"] = stub
    return True


def _install_ios_libc_shim():
    """把 Linux/Android 风格的 libc  soname 重定向到 iOS 系统库。

    现象：OCR 初始化阶段有代码（常见于 ``ctypes.util.find_library("c")``
    失败后回退到字面量 ``"libc.so"``，或某个 Android 专用依赖直接
    ``ctypes.CDLL("libc.so")``）调用 ``dlopen("libc.so", 0x6)``。iOS 是
    硬化运行时：不允许相对路径，且系统里没有 ``/usr/lib/libc.so``，于是
    直接抛 ``dlopen(libc.so, 0x0006): relative path not allowed``。

    iOS 上 libc/libm/libdl/librt/libpthread 的符号都由
    ``/usr/lib/libSystem.B.dylib`` 统一导出，因此这里只改写“裸 soname”，
    不影响带真实路径的加载。每次命中都打印调用栈，便于在日志区定位真正的
    调用方；若调用方随后请求 Android 专有符号，会在下一步报缺符号。
    """
    try:
        import ctypes
        import ctypes.util
    except Exception:
        return False

    if getattr(ctypes.CDLL, "_ios_libc_shim", False):
        return False

    # 仅当名字是裸文件名（不含目录分隔符）且属于 Linux 标准 C 库家族时改写。
    _SONAME_PREFIXES = (
        "libc.so",
        "libm.so",
        "libdl.so",
        "librt.so",
        "libpthread.so",
        "libresolv.so",
        "libutil.so",
    )
    _SYSTEM_LIB = "/usr/lib/libSystem.B.dylib"

    def _redirect(name):
        if not isinstance(name, str) or "/" in name:
            return None
        base = name.split("/")[-1]
        if base == "libc.so" or base.startswith("libc.so."):
            return _SYSTEM_LIB
        if base == "libm.so" or base.startswith("libm.so."):
            return _SYSTEM_LIB
        if base == "libdl.so" or base.startswith("libdl.so."):
            return _SYSTEM_LIB
        if base == "librt.so" or base.startswith("librt.so."):
            return _SYSTEM_LIB
        if base == "libpthread.so" or base.startswith("libpthread.so."):
            return _SYSTEM_LIB
        if base == "libresolv.so" or base.startswith("libresolv.so."):
            return _SYSTEM_LIB
        if base == "libutil.so" or base.startswith("libutil.so."):
            return _SYSTEM_LIB
        return None

    _orig_cdll_init = ctypes.CDLL.__init__

    def _patched_cdll_init(self, *args, **kwargs):
        name = args[0] if args else kwargs.get("name")
        target = _redirect(name)
        if target is not None:
            try:
                import logging as _logging
                import traceback as _tb
                stack = "".join(_tb.format_stack(limit=12))
                msg = f"[ios-libc-shim] 重定向 dlopen({name!r}) -> {target}\n{stack}"
                sys.stderr.write(msg + "\n")
                # ErrorRelay 只转发 ERROR 级，这里用 error 保证能进 App 日志区。
                _logging.getLogger("ios-libc-shim").error(msg)
            except Exception:
                pass
            if args:
                args = (target,) + args[1:]
            else:
                kwargs["name"] = target
        return _orig_cdll_init(self, *args, **kwargs)

    ctypes.CDLL.__init__ = _patched_cdll_init
    ctypes.CDLL._ios_libc_shim = True

    # 同时修正 find_library，避免调用方拿到 None 后再回退到 "libc.so"。
    try:
        _orig_find_library = ctypes.util.find_library

        def _patched_find_library(name):
            if name in ("c", "m", "dl", "rt", "pthread", "resolv", "util"):
                return _SYSTEM_LIB
            try:
                return _orig_find_library(name)
            except Exception:
                return None

        ctypes.util.find_library = _patched_find_library
    except Exception:
        pass

    return True


# 必须在官方核心（及其 module.game 导入链）之前完成。
_install_posix_subprocess_shim()
_install_ios_libc_shim()


class ErrorRelay(logging.Handler):
    """把 ERROR 级记录独立转到日志区，绕开官方 _TaskLog。

    官方的 _TaskLog.emit 在 ERROR 时会先尝试留存出错画面；那条路径一旦抛出
    异常，logging.Handler.handleError 会把它吞掉（只写 stderr），于是页面上
    只剩下 "runtime_error" 这个兜底返回码，看不到真正的堆栈。这个 handler 不
    做任何耗时操作，只把文本转发出去，保证异常原因一定能被看到。
    """

    def __init__(self, bridge):
        super().__init__(level=logging.ERROR)
        self.bridge = bridge
        self.last_text = None
        # 已经格式化但没能通过 bridge 投递出去的错误，任务结束时补发。
        self.pending = []
        self.formatter = logging.Formatter("%(message)s")

    def emit(self, record):
        try:
            text = self.format(record)
        except Exception:
            try:
                text = record.getMessage()
            except Exception:
                text = "<无法格式化日志记录>"
        self.last_text = text
        try:
            self.bridge.log(int(record.created * 1000), "ERROR", "DEVICE", text, False)
        except Exception:
            self.pending.append(text)

    def flush_pending(self):
        """把投递失败的错误再试一次；返回本次补发的条数。"""
        if not self.pending:
            return 0
        remaining = []
        for text in self.pending:
            try:
                self.bridge.log(int(time.time() * 1000), "ERROR", "DEVICE", text, False)
            except Exception:
                remaining.append(text)
        self.pending = remaining
        return len(self.pending) == 0


class IOSHostResult:
    """Attribute-compatible counterpart of Android WebCloudHost.WebFrameResult."""

    def __init__(self, metadata, data=None):
        metadata = metadata if isinstance(metadata, dict) else {}
        self.ok = metadata.get("ok") is True
        self.errorCode = metadata.get("code")
        self.errorMessage = metadata.get("message")
        self.bytes = data
        self.format = metadata.get("format", "")
        self.width = metadata.get("width", 0)
        self.height = metadata.get("height", 0)
        self.sourceWidth = metadata.get("sourceWidth", 0)
        self.sourceHeight = metadata.get("sourceHeight", 0)
        self.frameSeq = metadata.get("frameSeq", 0)


class IOSWebHost:
    """Convert official positional host calls into one versioned JSON boundary."""

    def __init__(self, native):
        self.native = native

    def _call(self, method, **arguments):
        return self.native.call_host(method, json.dumps(arguments, ensure_ascii=False))

    def getHostState(self):
        return self._call("getHostState")

    def ensurePageReady(self, url="", viewportMode="game_1080", timeoutMs=30_000):
        return self._call("ensurePageReady", url=url, viewportMode=viewportMode, timeoutMs=timeoutMs)

    def setViewportMode(self, viewportMode, timeoutMs=10_000):
        return self._call("setViewportMode", viewportMode=viewportMode, timeoutMs=timeoutMs)

    def probePage(self, timeoutMs=4_000):
        return self._call("probePage", timeoutMs=timeoutMs)

    def evalScript(self, expression, timeoutMs=5_000):
        return self._call("evalScript", expression=expression, timeoutMs=timeoutMs)

    def captureFrame(self, format="auto", quality=92, cropLeft=0.0, cropTop=0.0,
                     cropWidth=1.0, cropHeight=1.0, preferSource=True, timeoutMs=4_000):
        metadata, data = self.native.capture_host(json.dumps({
            "format": format, "quality": quality, "cropLeft": cropLeft, "cropTop": cropTop,
            "cropWidth": cropWidth, "cropHeight": cropHeight,
            "preferSource": preferSource, "timeoutMs": timeoutMs,
        }))
        if isinstance(metadata, (str, bytes, bytearray)):
            metadata = json.loads(metadata)
        return IOSHostResult(metadata, data)

    def sendKey(self, key, action="tap", holdMs=100, mode="native", timeoutMs=3_000):
        return self._call("sendKey", key=key, action=action, holdMs=holdMs, mode=mode, timeoutMs=timeoutMs)

    def sendMouse(self, action, x, y, endX=0.0, endY=0.0, durationMs=0,
                  deltaY=0.0, mode="dom", timeoutMs=3_000):
        return self._call("sendMouse", action=action, x=x, y=y, endX=endX, endY=endY,
                          durationMs=durationMs, deltaY=deltaY, mode=mode, timeoutMs=timeoutMs)

    def sendRelativeMove(self, dx, dy, timeoutMs=3_000):
        return self._call("sendRelativeMove", dx=dx, dy=dy, timeoutMs=timeoutMs)

    def releaseAllInputs(self):
        return self._call("releaseAllInputs")

    def exitCloudGame(self, timeoutMs=8_000):
        return self._call("exitCloudGame", timeoutMs=timeoutMs)

    def setClipboard(self, text):
        return self._call("setClipboard", text=text)

    def resetSessionState(self):
        return self._call("resetSessionState")


class IOSBridge:
    """Run-scoped event bridge plus the official in-memory pause controller."""

    def __init__(self, native, run_id):
        self.native = native
        self.run_id = run_id
        self._cancelled = threading.Event()
        self._paused = threading.Event()
        self._pause_controller = None
        self._resume_verifier = None

    def _emit(self, event, **payload):
        payload["runID"] = self.run_id
        return self.native.emit(event, json.dumps(payload, ensure_ascii=False))

    def isCancelled(self):
        return self._cancelled.is_set()

    def isPaused(self):
        return self._paused.is_set()

    def registerPauseController(self, controller, resume_verifier=None):
        self._pause_controller = controller
        self._resume_verifier = resume_verifier

    def request_stop(self):
        self._cancelled.set()
        if self._pause_controller is not None:
            self._pause_controller.request_stop()
        else:
            from utils.pause import pause_ctl
            pause_ctl.request_stop()

    def request_pause(self):
        self._paused.set()
        if self._pause_controller is not None:
            self._pause_controller.request_pause()
        else:
            from utils.pause import pause_ctl
            pause_ctl.request_pause()

    def request_resume(self):
        self._paused.clear()
        if self._pause_controller is not None:
            self._pause_controller.request_resume()
        else:
            from utils.pause import pause_ctl
            pause_ctl.request_resume()
        if callable(self._resume_verifier):
            return self._resume_verifier()
        return True

    def onPauseStateChanged(self, state):
        self._emit("phase", name=str(state).upper())

    def reportProgress(self, payload):
        values = json.loads(payload) if isinstance(payload, str) else payload
        self._emit("progress", values=values)

    def reportStep(self, name, state, detail=None):
        self._emit("step", name=name, state=state, detail=detail)

    def reportSummary(self, summary):
        self._emit("summary", text=summary)

    def __getattr__(self, name):
        # Official bridge notifications use positional arguments. Keep one generic
        # event path so a new notification does not require gameplay-side edits.
        if name.startswith("_"):
            raise AttributeError(name)

        def callback(*args):
            return self._emit(name, args=list(args))

        return callback


def _link_or_validate(source: Path, destination: Path):
    if destination.is_symlink():
        if destination.resolve() == source.resolve():
            return
        # The app bundle path carries a per-install UUID, so every update moves
        # the core and leaves the workspace pointing at a directory that no
        # longer exists. A dangling link is therefore a stale link, not a
        # conflict: rebuild it instead of refusing to start the task.
        if not destination.exists():
            destination.unlink()
        else:
            raise RuntimeError(f"工作区链接指向其他核心：{destination}")
    if destination.exists():
        raise RuntimeError(f"工作区路径已被普通文件占用：{destination}")
    destination.symlink_to(source, target_is_directory=source.is_dir())


def prepare_workspace(core_root: Path, workspace: Path):
    """Create an idempotent writable layout without copying models/templates."""
    core_root = core_root.resolve()
    workspace = workspace.resolve()
    workspace.mkdir(parents=True, exist_ok=True)
    for name in ("module", "tasks", "utils", "tools"):
        # tools/ is optional: the pinned upstream revision keeps its helper
        # scripts elsewhere, and linking a missing source would leave a dangling
        # entry in the workspace that looks like a real dependency.
        source = core_root / name
        if source.exists():
            _link_or_validate(source, workspace / name)

    assets = workspace / "assets"
    assets.mkdir(exist_ok=True)
    for child in (core_root / "assets").iterdir():
        destination = assets / child.name
        if child.name == "config":
            if not destination.exists():
                shutil.copytree(child, destination)
        else:
            _link_or_validate(child, destination)
    (workspace / "logs").mkdir(exist_ok=True)
    (workspace / "frames").mkdir(exist_ok=True)
    return workspace


def load_official(core_root: Path):
    core_root = str(core_root.resolve())
    android_python = os.path.join(core_root, "Android/app/src/main/python")
    for path in (android_python, core_root):
        if path not in sys.path:
            sys.path.insert(0, path)
    import android_task
    return android_task


def install_stage_probes(official, bridge):
    """把官方初始化链条上的每个阶段包一层，失败时能指到具体阶段。

    _run_webcloud 自己在 except 里打 traceback，但真机日志里连一条 ERROR 都
    没有，光靠返回码无法定位。这里对任务入口真正会调用的几个阶段函数做透明
    包装：进入打一条 INFO，抛出时打一条带阶段名的 traceback，然后原样再抛，
    因此不改变官方任何行为。
    """
    patched = []

    def wrap(owner, attribute, stage):
        original = getattr(owner, attribute, None)
        if original is None or not callable(original):
            return

        def wrapper(*args, **kwargs):
            bridge.log(int(time.time() * 1000), "INFO", "TASK", f"阶段开始：{stage}", False)
            try:
                return original(*args, **kwargs)
            except BaseException:
                bridge.log(int(time.time() * 1000), "ERROR", "TASK",
                           f"阶段失败：{stage}\n" + traceback.format_exc(), False)
                raise

        setattr(owner, attribute, wrapper)
        patched.append((owner, attribute, original))

    wrap(official, "build_settings", "解析设置")
    wrap(official, "_init_android_ocr", "初始化 OCR")
    try:
        from module.config import cfg as official_cfg
        wrap(official_cfg, "set_values", "写入设置")
    except Exception:
        bridge.log(int(time.time() * 1000), "ERROR", "TASK",
                   "阶段探测器：导入 module.config 失败\n" + traceback.format_exc(), False)
    try:
        from module.localization import load_language  # noqa: F401
        wrap(sys.modules["module.localization"], "load_language", "加载语言")
    except Exception:
        bridge.log(int(time.time() * 1000), "ERROR", "TASK",
                   "阶段探测器：导入 module.localization 失败\n" + traceback.format_exc(), False)
    try:
        from module.game import get_game_controller  # noqa: F401
        wrap(sys.modules["module.game"], "get_game_controller", "创建云游戏控制器")
    except Exception:
        bridge.log(int(time.time() * 1000), "ERROR", "TASK",
                   "阶段探测器：导入 module.game 失败\n" + traceback.format_exc(), False)

    # 官方 OCR 初始化在内部 catch 后只打印一行异常文本（例如
    # dlopen(libc.so...)），丢失原始调用帧。这里包一层类方法：只在抛错时
    # 补完整堆栈，不打印“阶段开始”，避免每帧识别都刷日志。
    try:
        from module.ocr.ocr import OCR as _OCR
        _orig_instance_ocr = _OCR.instance_ocr

        def _ocr_traceback_wrapper(self, *args, **kwargs):
            try:
                return _orig_instance_ocr(self, *args, **kwargs)
            except BaseException:
                bridge.log(
                    int(time.time() * 1000), "ERROR", "OCR",
                    "OCR 调用失败完整堆栈：\n" + traceback.format_exc(), False,
                )
                raise

        _OCR.instance_ocr = _ocr_traceback_wrapper
        patched.append((_OCR, "instance_ocr", _orig_instance_ocr))
    except Exception:
        bridge.log(int(time.time() * 1000), "ERROR", "TASK",
                   "阶段探测器：导入 module.ocr.ocr 失败\n" + traceback.format_exc(), False)
    return patched


def restore_stage_probes(patched):
    for owner, attribute, original in reversed(patched):
        setattr(owner, attribute, original)


def settings_payload(settings):
    """官方 build_settings 里是 json.loads(payload)，要的是 JSON 字符串。

    Kotlin 侧传的就是 String；Swift 侧已经把 JSON 解成字典交给这里，若不
    序列化就会在任务启动第一步抛 TypeError: the JSON object must be str...。
    已经是字符串时原样透传，避免二次编码。
    """
    if isinstance(settings, (bytes, bytearray)):
        return bytes(settings).decode("utf-8")
    if isinstance(settings, str):
        return settings
    return json.dumps(settings, ensure_ascii=False)


def run(core_root, workspace, run_id, task, settings, language, native_bridge, native_host):
    core_root = Path(core_root)
    runtime_root = prepare_workspace(core_root, Path(workspace))
    # 官方 module.config 里的 VERSION_PATH/EXAMPLE_PATH 是相对路径
    # （"./assets/config/version.txt"），必须在工作目录下导入。官方 run() 自己
    # 第一句也是 os.chdir(workdir)；这里提前切，保证阶段探针等提前导入的模块
    # 在全新启动（进程 CWD 仍在 App 容器）时也能找到资源。
    os.chdir(runtime_root)
    bridge = IOSBridge(native_bridge, str(run_id))
    host = IOSWebHost(native_host)
    official = load_official(core_root)
    original_platform = sys.platform
    # The official Android cloud controller is the shared mobile WebView
    # implementation. Without this compatibility mode it imports desktop-only
    # CloudGameController/LocalGameController modules on iOS.
    if original_platform == "ios":
        sys.platform = "android"
    relay = ErrorRelay(bridge)
    relay_targets = [logging.getLogger()]
    try:
        # 官方 Logger 把 propagate 关掉了，只挂在 root 上收不到它的事件，
        # 必须直接挂到它自己的 logger 上。
        from utils.logger import log as official_log
        relay_targets += [official_log.logger, official_log.logger_title]
    except Exception:
        pass
    for target in relay_targets:
        target.addHandler(relay)
    original_task_log_emit = None
    task_log = getattr(official, "_TaskLog", None)
    if task_log is not None and hasattr(task_log, "emit"):
        original_task_log_emit = task_log.emit

        def guarded_task_log_emit(handler_self, record):
            # 官方 ERROR 通道一旦抛错，logging 只会写 stderr，页面上就只剩一个
            # 返回码。这里把它的失败也变成一条可见日志。
            try:
                return original_task_log_emit(handler_self, record)
            except Exception:
                try:
                    bridge.log(int(record.created * 1000), "ERROR", "DEVICE",
                               "官方日志通道自身异常：\n" + traceback.format_exc(), False)
                except Exception:
                    pass
                return None

        task_log.emit = guarded_task_log_emit
    patched_stages = install_stage_probes(official, bridge)
    try:
        code = official.run(
            str(runtime_root), "", -1, "iOS", "iPhone", False,
            task, settings_payload(settings), False, True, language, bridge,
            frames_dir=str(runtime_root / "frames" / str(run_id)),
            run_mode=official.RUN_MODE_WEBVIEW_CLOUD,
            web_host=host,
        )
        if code in ("runtime_error", "task_failed"):
            # 先补发之前投递失败的错误，再决定是否给出“无堆栈”兜底说明。
            relay.flush_pending()
            if not relay.last_text:
                # 官方在 except 里本该打 traceback，却一条 ERROR 都没产生：这时把
                # 事实说清楚，避免页面上只剩一个看不出原因的返回码。
                bridge.log(int(time.time() * 1000), "ERROR", "TASK",
                           f"官方核心以 {code} 结束，但运行期间没有产生任何 ERROR 日志，"
                           "失败原因未能捕获。", False)
        return code
    except Exception:
        # 与官方 _TaskLog 相同的五参数格式，走唯一 log 通道，不再单独截 stderr。
        bridge.log(int(time.time() * 1000), "ERROR", "TASK", traceback.format_exc(), False)
        raise
    finally:
        restore_stage_probes(patched_stages)
        if original_task_log_emit is not None:
            task_log.emit = original_task_log_emit
        for target in relay_targets:
            target.removeHandler(relay)
        sys.platform = original_platform
