#!/usr/bin/env python3
"""Generate the iOS runtime contract from the pinned official checkout.

The upstream repository is read-only. Run this script again after deliberately
updating the submodule; CI fails if the committed contract is stale.
"""
from __future__ import annotations

import argparse
import hashlib
import importlib.util
import json
from pathlib import Path
import re
import subprocess
import sys

import yaml

ROOT = Path(__file__).resolve().parents[2]
UPSTREAM = ROOT / "AutomationCore" / "upstream"
CONTRACTS = ROOT / "AutomationCore" / "contracts"
ENTRY = UPSTREAM / "Android/app/src/main/python/android_task.py"
TASK_MODEL = UPSTREAM / "Android/app/src/main/kotlin/top/m7a/TaskModel.kt"
BRIDGE = UPSTREAM / "Android/app/src/main/assets/webcloud/bridge.js"

TASK_LABELS = {
    "MAIN": ("完整运行", "play.circle.fill"),
    "ROUTINE": ("日常", "sun.max.fill"),
    "DAILY": ("每日实训", "checklist"),
    "POWER": ("清体力", "bolt.fill"),
    "REDEEM": ("兑换码", "ticket.fill"),
    "CURRENCY_WARS": ("货币战争", "dollarsign.circle.fill"),
    "CURRENCY_WARS_LOOP": ("货币战争 · 循环", "repeat.circle.fill"),
    "DIVERGENT": ("差分宇宙", "sparkles.rectangle.stack.fill"),
    "DIVERGENT_LOOP": ("差分宇宙 · 循环", "repeat.circle.fill"),
    "FORGOTTEN_HALL": ("混沌回忆", "moon.stars.fill"),
    "PURE_FICTION": ("虚构叙事", "book.fill"),
    "APOCALYPTIC": ("末日幻影", "flame.fill"),
    "UNKNOWABLE": ("模拟宇宙·不可知域", "cube.transparent.fill"),
    "DREAMLAND": ("二相乐园游梦记", "gamecontroller.fill"),
}


def load_official_entry():
    spec = importlib.util.spec_from_file_location("m7a_official_android_task", ENTRY)
    if spec is None or spec.loader is None:
        raise RuntimeError("Unable to load the official Android task entry")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def write_json(path: Path, value) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(value, ensure_ascii=False, indent=2, sort_keys=True) + "\n", encoding="utf-8")


def generate() -> None:
    official = load_official_entry()
    setting_keys = sorted(official.SETTING_KEYS)
    webcloud_tasks = set(official.WEBCLOUD_TASKS)
    fixed_settings = official.WEBCLOUD_FIXED_SETTINGS
    progress_keys = list(official.WEBCLOUD_PROGRESS_KEYS)
    handoffs = official.WEBCLOUD_HANDOFFS

    kotlin = TASK_MODEL.read_text(encoding="utf-8")
    task_block = re.search(r"enum class TaskId\s*\{(.*?)\}", kotlin, re.S)
    mapping_block = re.search(
        r"fun TaskConfig\.toSettings\(catalog: Catalog\): Map<String, Any> = linkedMapOf\((.*?)\n\)", kotlin, re.S
    )
    if not task_block or not mapping_block:
        raise RuntimeError("Unable to read the official TaskId/toSettings contract")
    task_order = re.findall(r"^\s*([A-Z][A-Z0-9_]+),\s*$", task_block[1], re.M)
    kotlin_keys = sorted(set(re.findall(r'^\s+"([a-z0-9_]+)"\s+to\s+', mapping_block[1], re.M)))
    if task_order != list(webcloud_tasks) and set(task_order) != webcloud_tasks:
        raise RuntimeError("Official TaskId and WEBCLOUD_TASKS disagree")
    if kotlin_keys != setting_keys:
        raise RuntimeError("Official Kotlin and Python setting keys disagree")
    if set(TASK_LABELS) != webcloud_tasks:
        raise RuntimeError("iOS task metadata does not cover every official task")

    defaults = yaml.safe_load((UPSTREAM / "assets/config/config.example.yaml").read_text(encoding="utf-8"))
    missing_defaults = [key for key in setting_keys if key not in defaults]
    if missing_defaults:
        raise RuntimeError(f"Missing official defaults: {missing_defaults}")
    revision = subprocess.check_output(["git", "-C", str(UPSTREAM), "rev-parse", "HEAD"], text=True).strip()
    version_path = UPSTREAM / "assets/config/version.txt"
    version = version_path.read_text(encoding="utf-8").strip() if version_path.is_file() else "unknown"
    ios_bridge = ROOT / "March7thiOS/Resources/bridge.js"
    bridge_digest = sha256(BRIDGE)
    if not ios_bridge.is_file() or sha256(ios_bridge) != bridge_digest:
        raise RuntimeError("March7thiOS/Resources/bridge.js is not identical to the pinned official bridge")

    write_json(CONTRACTS / "settings-v1.json", {
        "schemaVersion": 1,
        "upstreamRevision": revision,
        "runMode": "WEBVIEW_CLOUD",
        "requiredKeys": setting_keys,
        "defaults": {key: defaults[key] for key in setting_keys},
        "fixedSettings": fixed_settings,
        "progressKeys": progress_keys,
    })
    write_json(CONTRACTS / "tasks-v1.json", {
        "schemaVersion": 1,
        "upstreamRevision": revision,
        "runMode": "WEBVIEW_CLOUD",
        "tasks": [
            {"id": task_id, "title": TASK_LABELS[task_id][0], "symbol": TASK_LABELS[task_id][1], "order": index}
            for index, task_id in enumerate(task_order)
        ],
        "handoffs": handoffs,
        "loopMaximumConsecutiveFailures": 3,
    })
    write_json(CONTRACTS / "upstream.lock.json", {
        "repository": "https://github.com/moesnow/March7thAssistant.git",
        "revision": revision,
        "version": version,
        "python": "3.14",
        "entry": "Android/app/src/main/python/android_task.py",
        "bridge": {
            "path": "Android/app/src/main/assets/webcloud/bridge.js",
            "sha256": bridge_digest,
        },
        "settingsSha256": hashlib.sha256("\n".join(setting_keys).encode()).hexdigest(),
    })
    print(f"Generated {len(setting_keys)} settings and {len(task_order)} tasks for {revision}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.parse_args()
    try:
        generate()
    except Exception as error:
        print(f"contract generation failed: {error}", file=sys.stderr)
        raise
