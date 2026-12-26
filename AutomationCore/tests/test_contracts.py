from __future__ import annotations

import copy
import hashlib
import importlib.util
import json
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[2]
UPSTREAM = ROOT / "AutomationCore" / "upstream"
CONTRACTS = ROOT / "AutomationCore" / "contracts"
ENTRY = UPSTREAM / "Android/app/src/main/python/android_task.py"


def load_json(name: str):
    return json.loads((CONTRACTS / name).read_text(encoding="utf-8"))


class OfficialContractTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        spec = importlib.util.spec_from_file_location("android_task_contract_test", ENTRY)
        cls.official = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(cls.official)
        cls.settings = load_json("settings-v1.json")
        cls.tasks = load_json("tasks-v1.json")

    def payload(self):
        return json.dumps(copy.deepcopy(self.settings["defaults"]), ensure_ascii=False)

    def test_official_python_accepts_every_default(self):
        result = self.official.build_settings(self.payload(), run_mode=self.official.RUN_MODE_WEBVIEW_CLOUD)
        self.assertTrue(set(self.settings["requiredKeys"]).issubset(result))
        for key, value in self.settings["fixedSettings"].items():
            self.assertEqual(result[key], value)

    def test_missing_and_extra_keys_are_rejected(self):
        missing = copy.deepcopy(self.settings["defaults"])
        missing.pop(next(iter(missing)))
        with self.assertRaises(ValueError):
            self.official.build_settings(json.dumps(missing))
        extra = copy.deepcopy(self.settings["defaults"])
        extra["ios_unofficial_key"] = True
        with self.assertRaises(ValueError):
            self.official.build_settings(json.dumps(extra))

    def test_task_inventory_matches_official_order(self):
        expected = [
            "MAIN", "ROUTINE", "DAILY", "POWER", "REDEEM",
            "CURRENCY_WARS", "CURRENCY_WARS_LOOP", "DIVERGENT", "DIVERGENT_LOOP",
            "FORGOTTEN_HALL", "PURE_FICTION", "APOCALYPTIC", "UNKNOWABLE", "DREAMLAND",
        ]
        self.assertEqual([item["id"] for item in self.tasks["tasks"]], expected)
        self.assertEqual(set(expected), self.official.WEBCLOUD_TASKS)

    def test_three_consecutive_loop_failures_stop(self):
        import sys
        import types
        from unittest.mock import patch

        attempts = []
        fake_pause = types.ModuleType("utils.pause")
        fake_pause.RunStopRequested = RuntimeError
        fake_pause.pause_ctl = types.SimpleNamespace(checkpoint=lambda: None)

        class Bridge:
            def isCancelled(self): return False

        class Log:
            def info(self, _message): pass
            def warning(self, _message): pass
            def error(self, _message): pass

        def failed_run():
            attempts.append("run")
            return False

        with patch.dict(sys.modules, {"utils.pause": fake_pause}):
            result = self.official._run_webcloud_loop("test", failed_run, Bridge(), Log())
        self.assertFalse(result)
        self.assertEqual(len(attempts), 3)

    def test_ios_bridge_is_byte_identical_to_official(self):
        official = UPSTREAM / "Android/app/src/main/assets/webcloud/bridge.js"
        ios = ROOT / "March7thiOS/Resources/bridge.js"
        self.assertEqual(hashlib.sha256(official.read_bytes()).hexdigest(),
                         hashlib.sha256(ios.read_bytes()).hexdigest())

    def test_contract_is_pinned_to_checked_out_submodule(self):
        lock = load_json("upstream.lock.json")
        self.assertEqual(self.settings["upstreamRevision"], lock["revision"])
        self.assertEqual(self.tasks["upstreamRevision"], lock["revision"])
        self.assertEqual(lock["python"], "3.14")


if __name__ == "__main__":
    unittest.main()
