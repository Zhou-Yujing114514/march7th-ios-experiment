"""Thin iOS entry into the pinned official WEBVIEW_CLOUD Python core.

Only host, lifecycle and filesystem code lives here. Gameplay state machines stay in
AutomationCore/upstream and are never translated into a second iOS implementation.
"""
from __future__ import annotations

import json
import logging
import os
from pathlib import Path
import shutil
import sys
import threading
import traceback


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


class _ConsoleTee:
    """按行把 stdout/stderr 转发到 iOS 日志区，同时透传到原始流。

    覆盖 print、logging（经 StreamHandler 重定向）以及未捕获异常的
    traceback。C 扩展直接写文件描述符的输出无法在此捕获。
    """

    def __init__(self, bridge, stream_name, original):
        self._bridge = bridge
        self._stream_name = stream_name
        self._original = original
        self._buffer = ""
        self._lock = threading.Lock()

    def write(self, text):
        if not text:
            return 0
        with self._lock:
            self._buffer += text
            while "\n" in self._buffer:
                line, self._buffer = self._buffer.split("\n", 1)
                self._emit_line(line)
        try:
            self._original.write(text)
        except Exception:
            pass
        return len(text)

    def flush(self):
        with self._lock:
            if self._buffer:
                self._emit_line(self._buffer)
                self._buffer = ""
        try:
            self._original.flush()
        except Exception:
            pass

    def _emit_line(self, line):
        line = line.rstrip("\r")
        if not line.strip():
            return
        level = "ERROR" if self._stream_name == "stderr" else "INFO"
        try:
            self._bridge._emit(
                "console", level=level, text=line, stream=self._stream_name)
        except Exception:
            pass

    def isatty(self):
        try:
            return self._original.isatty()
        except Exception:
            return False

    def fileno(self):
        return self._original.fileno()

    def __getattr__(self, name):
        # encoding / errors / closed 等属性透传给原始流。
        return getattr(self._original, name)


def _install_console_capture(bridge):
    """替换 sys.stdout/stderr，并把已有 logging.StreamHandler 重定向到 tee。"""
    orig_out, orig_err = sys.stdout, sys.stderr
    tee_out = _ConsoleTee(bridge, "stdout", orig_out)
    tee_err = _ConsoleTee(bridge, "stderr", orig_err)

    restored = []
    loggers = [logging.getLogger()]
    for logger in list(logging.Logger.manager.loggerDict.values()):
        if isinstance(logger, logging.Logger):
            loggers.append(logger)
    for logger in loggers:
        for handler in list(logger.handlers):
            if isinstance(handler, logging.StreamHandler):
                restored.append((handler, handler.stream))
                handler.stream = tee_err

    sys.stdout = tee_out
    sys.stderr = tee_err
    return orig_out, orig_err, restored


def _restore_console_capture(state):
    orig_out, orig_err, restored = state
    sys.stdout = orig_out
    sys.stderr = orig_err
    for handler, stream in restored:
        try:
            handler.stream = stream
        except Exception:
            pass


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


def run(core_root, workspace, run_id, task, settings, language, native_bridge, native_host):
    core_root = Path(core_root)
    runtime_root = prepare_workspace(core_root, Path(workspace))
    bridge = IOSBridge(native_bridge, str(run_id))
    host = IOSWebHost(native_host)
    official = load_official(core_root)
    original_platform = sys.platform
    # The official Android cloud controller is the shared mobile WebView
    # implementation. Without this compatibility mode it imports desktop-only
    # CloudGameController/LocalGameController modules on iOS.
    if original_platform == "ios":
        sys.platform = "android"
    console_state = _install_console_capture(bridge)
    try:
        return official.run(
            str(runtime_root), "", -1, "iOS", "iPhone", False,
            task, settings, False, True, language, bridge,
            frames_dir=str(runtime_root / "frames" / str(run_id)),
            run_mode=official.RUN_MODE_WEBVIEW_CLOUD,
            web_host=host,
        )
    except Exception:
        # 未被官方内部吞掉的异常，把完整堆栈送进 iOS 日志区。
        try:
            bridge._emit(
                "console", level="ERROR",
                text=traceback.format_exc(), stream="stderr")
        except Exception:
            pass
        raise
    finally:
        sys.platform = original_platform
        _restore_console_capture(console_state)
