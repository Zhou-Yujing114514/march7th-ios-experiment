from __future__ import annotations

import importlib.util
import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
UPSTREAM = ROOT / "AutomationCore" / "upstream"
ENTRY = ROOT / "AutomationCore" / "ios" / "ios_task.py"
spec = importlib.util.spec_from_file_location("ios_task_test", ENTRY)
ios_task = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ios_task)


class NativeHost:
    def __init__(self): self.calls = []

    def call_host(self, method, payload):
        self.calls.append((method, json.loads(payload)))
        return json.dumps({"ok": True})

    def capture_host(self, payload):
        self.calls.append(("captureFrame", json.loads(payload)))
        return {"ok": True, "format": "jpeg", "width": 1920, "height": 1080,
                "sourceWidth": 1920, "sourceHeight": 1080, "frameSeq": 7}, b"jpeg"


class NativeBridge:
    def __init__(self): self.events = []

    def emit(self, event, payload):
        self.events.append((event, json.loads(payload)))
        return None


class IOSEntryTests(unittest.TestCase):
    def test_host_method_and_frame_shape(self):
        native = NativeHost()
        host = ios_task.IOSWebHost(native)
        self.assertEqual(host.probePage(1234), '{"ok": true}')
        result = host.captureFrame(cropLeft=0.1, cropWidth=0.5)
        self.assertTrue(result.ok)
        self.assertEqual(result.bytes, b"jpeg")
        self.assertEqual(result.frameSeq, 7)
        self.assertEqual(native.calls[0], ("probePage", {"timeoutMs": 1234}))
        self.assertEqual(native.calls[1][1]["cropWidth"], 0.5)

    def test_workspace_is_idempotent_and_config_is_writable(self):
        with tempfile.TemporaryDirectory() as directory:
            workspace = Path(directory) / "runtime"
            ios_task.prepare_workspace(UPSTREAM, workspace)
            config = workspace / "assets/config/config.example.yaml"
            self.assertFalse(config.is_symlink())
            self.assertTrue((workspace / "module").is_symlink())
            config.write_text("user-owned-change", encoding="utf-8")
            ios_task.prepare_workspace(UPSTREAM, workspace)
            self.assertEqual(config.read_text(encoding="utf-8"), "user-owned-change")

    def test_progress_and_pause_are_run_scoped(self):
        native = NativeBridge()
        bridge = ios_task.IOSBridge(native, "run-A")
        bridge.reportProgress('{"weekly_divergent_timestamp": 123.5}')
        self.assertEqual(native.events[-1][0], "progress")
        self.assertEqual(native.events[-1][1]["runID"], "run-A")

        class Pause:
            stopped = False
            def request_stop(self): self.stopped = True

        pause = Pause()
        bridge.registerPauseController(pause)
        bridge.request_stop()
        self.assertTrue(bridge.isCancelled())
        self.assertTrue(pause.stopped)

    def test_run_uses_official_webcloud_entry_and_mobile_controller(self):
        calls = {}

        class Official:
            RUN_MODE_WEBVIEW_CLOUD = "WEBVIEW_CLOUD"

            @staticmethod
            def run(workdir, token, sdk, version, model, emulator, task, settings,
                    panel, mute, language, bridge, **kwargs):
                calls.update(workdir=workdir, task=task, settings=settings,
                             language=language, platform=sys.platform, kwargs=kwargs)
                return "success"

        with tempfile.TemporaryDirectory() as directory, \
             patch.object(ios_task, "load_official", return_value=Official), \
             patch.object(sys, "platform", "ios"):
            result = ios_task.run(UPSTREAM, Path(directory), "run-B", "DIVERGENT", "{}",
                                  "zh_CN", NativeBridge(), NativeHost())
            self.assertEqual(result, "success")
            self.assertEqual(calls["task"], "DIVERGENT")
            self.assertEqual(calls["platform"], "android")
            self.assertEqual(calls["kwargs"]["run_mode"], "WEBVIEW_CLOUD")
            self.assertIsInstance(calls["kwargs"]["web_host"], ios_task.IOSWebHost)
            self.assertEqual(sys.platform, "ios")

    def test_settings_dict_is_serialised_for_official_json_loads(self):
        """官方 build_settings 里是 json.loads(payload)，字典必须先序列化。"""
        calls = {}

        class Official:
            RUN_MODE_WEBVIEW_CLOUD = "WEBVIEW_CLOUD"

            @staticmethod
            def run(workdir, token, sdk, version, model, emulator, task, settings,
                    panel, mute, language, bridge, **kwargs):
                calls.update(settings=settings)
                # 复刻官方第一步：必须是 JSON 字符串才能解开。
                json.loads(settings)
                return "success"

        settings = {"LINEUP": {"character": "player"}, "NOTE": "中文"}
        with tempfile.TemporaryDirectory() as directory, \
             patch.object(ios_task, "load_official", return_value=Official), \
             patch.object(sys, "platform", "ios"):
            result = ios_task.run(UPSTREAM, Path(directory), "run-C", "ROUTINE", settings,
                                  "zh_CN", NativeBridge(), NativeHost())
            self.assertEqual(result, "success")
            self.assertIsInstance(calls["settings"], str)
            self.assertEqual(json.loads(calls["settings"]), settings)

    def test_working_directory_is_workspace_before_core_imports(self):
        """官方 module.config 用相对路径 ./assets/config/version.txt，必须先切 CWD。"""
        import os

        seen = {}

        class Official:
            RUN_MODE_WEBVIEW_CLOUD = "WEBVIEW_CLOUD"

            @staticmethod
            def run(workdir, *args, **kwargs):
                seen["cwd"] = os.getcwd()
                seen["version"] = Path("./assets/config/version.txt").exists()
                return "success"

        native = NativeBridge()
        with tempfile.TemporaryDirectory() as directory:
            workspace = Path(directory) / "runtime"
            with patch.object(ios_task, "load_official", return_value=Official), \
                 patch.object(sys, "platform", "ios"):
                ios_task.run(UPSTREAM, workspace, "run-E", "ROUTINE", {}, "zh_CN",
                             native, NativeHost())
            self.assertEqual(Path(seen["cwd"]).resolve(), workspace.resolve())
            # prepare_workspace 必须把 assets/config 的版本文件带到工作区。
            self.assertTrue(seen["version"])

    def test_posix_subprocess_shim_injects_when_extension_missing(self):
        """iOS 没有 _posixsubprocess 时，注入桩让 module.game 的导入链通过。"""
        import importlib.util

        saved = sys.modules.pop("_posixsubprocess", None)
        try:
            with patch.object(importlib.util, "find_spec", return_value=None):
                changed = ios_task._install_posix_subprocess_shim()
            self.assertTrue(changed)
            self.assertIn("_posixsubprocess", sys.modules)
            # 真正调用子进程时必须给出明确错误，而不是静默成功。
            with self.assertRaises(RuntimeError):
                sys.modules["_posixsubprocess"].fork_exec()
        finally:
            if saved is not None:
                sys.modules["_posixsubprocess"] = saved
            else:
                sys.modules.pop("_posixsubprocess", None)

    def test_posix_subprocess_shim_noop_when_present(self):
        """扩展已存在（桌面端）时不应替换真实模块。"""
        self.assertFalse(ios_task._install_posix_subprocess_shim())

    def test_official_log_channel_failure_becomes_visible(self):
        """官方日志通道自身抛错时，界面必须能看到失败原因而不是只剩返回码。"""
        import logging

        class FakeTaskLog(logging.Handler):
            def emit(self, record):
                raise RuntimeError("官方 ERROR 通道自身失败")

        class Official:
            RUN_MODE_WEBVIEW_CLOUD = "WEBVIEW_CLOUD"
            _TaskLog = FakeTaskLog

            @staticmethod
            def run(*args, **kwargs):
                record = logging.LogRecord("official", logging.ERROR, __file__, 1,
                                           "真正的原因：OCR 初始化失败", None, None)
                Official._TaskLog().emit(record)
                return "runtime_error"

        native = NativeBridge()
        with tempfile.TemporaryDirectory() as directory, \
             patch.object(ios_task, "load_official", return_value=Official), \
             patch.object(sys, "platform", "ios"):
            result = ios_task.run(UPSTREAM, Path(directory), "run-D", "ROUTINE", {},
                                  "zh_CN", native, NativeHost())
        self.assertEqual(result, "runtime_error")
        messages = [payload["args"][3] for event, payload in native.events
                    if event == "log" and payload.get("args")]
        self.assertTrue(any("官方日志通道自身异常" in text for text in messages), messages)


if __name__ == "__main__":
    unittest.main()
