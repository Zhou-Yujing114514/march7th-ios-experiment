#!/usr/bin/env python3
"""Build pure-Python stand-in wheels for requirements that ship no iPhone build.

``pypi.flet.dev`` covers every native dependency March7thAssistant needs on iOS
except ``psutil``: it has no ``cp314-*-ios_*_arm64_iphoneos`` artifact because
its OSX backend depends on ``libproc``, ``/proc`` and ``kvm``, none of which
exist inside the iOS app sandbox. Shipping the real extension is therefore not
a packaging problem but a platform impossibility.

The stand-in keeps the three call sites that reach psutil in WEBVIEW_CLOUD mode
working instead of raising ``ImportError``:

* ``module/ocr/ocr.py``           ``virtual_memory().available``
* ``utils/runs.py``               ``Process(pid).create_time()``
* ``module/game/cloud.py``        reap stray chromedriver processes

Usage:
    python ios_wheel_overrides.py --package psutil --out-dir <wheelhouse>
"""

from __future__ import annotations

import argparse
import base64
import hashlib
import io
import sys
import zipfile
from pathlib import Path

PSUTIL_VERSION = "7.2.2"

PSUTIL_INIT = '''\
"""psutil stand-in for iOS.

The real psutil extension cannot be built for iPhone. ``psutil/_common.py``
derives its platform flags from ``sys.platform`` and only recognises
``darwin``, ``linux``, ``win32``, ``freebsd``, ``openbsd``, ``netbsd``,
``sunos`` and ``aix``; on iOS ``sys.platform`` is ``ios``, so ``setup.py``
exits with "platform ios is not supported" before compiling anything. Even
with that patched the OSX backend needs ``libproc``/``/proc``/``kvm``, which
the iOS sandbox does not expose.

An iOS app can only observe itself, so process enumeration has no meaningful
answer here. This module keeps the reachable call sites working instead of
raising ``ImportError``:

* ``module/ocr/ocr.py``      -> ``virtual_memory().available``
* ``utils/runs.py``          -> ``Process(pid).create_time()``
* ``module/game/cloud.py``   -> ``process_iter()`` to reap chromedriver

Memory figures come from ``os.sysconf``; process queries answer for the
current process only. Import ``_IOS_STANDIN`` to detect this build.
"""

from __future__ import annotations

import os
import resource
import sys
import time
from collections import namedtuple

__version__ = "7.2.2"

#: Marker so callers can tell the stand-in apart from the real extension.
_IOS_STANDIN = True

STATUS_RUNNING = "running"
STATUS_SLEEPING = "sleeping"
STATUS_DISK_SLEEP = "disk-sleep"
STATUS_STOPPED = "stopped"
STATUS_TRACING_STOP = "tracing-stop"
STATUS_ZOMBIE = "zombie"
STATUS_DEAD = "dead"
STATUS_WAKE_KILL = "wake-kill"
STATUS_WAKING = "waking"
STATUS_IDLE = "idle"
STATUS_LOCKED = "locked"
STATUS_WAITING = "waiting"
STATUS_SUSPENDED = "suspended"
STATUS_PARKED = "parked"

CONN_ESTABLISHED = "ESTABLISHED"
CONN_SYN_SENT = "SYN_SENT"
CONN_SYN_RECV = "SYN_RECV"
CONN_FIN_WAIT1 = "FIN_WAIT1"
CONN_FIN_WAIT2 = "FIN_WAIT2"
CONN_TIME_WAIT = "TIME_WAIT"
CONN_CLOSE = "CLOSE"
CONN_CLOSE_WAIT = "CLOSE_WAIT"
CONN_LAST_ACK = "LAST_ACK"
CONN_LISTEN = "LISTEN"
CONN_CLOSING = "CLOSING"
CONN_NONE = "NONE"
CONN_DELETE_TCB = "DELETE_TCB"

AF_LINK = getattr(__import__("socket"), "AF_LINK", 18)

svmem = namedtuple("svmem", ["total", "available", "percent", "used", "free"])
sswap = namedtuple("sswap", ["total", "used", "free", "percent", "sin", "sout"])
pmem = namedtuple("pmem", ["rss", "vms", "shared", "text", "lib", "data", "dirty"])
pcputimes = namedtuple("pcputimes", ["user", "system", "children_user", "children_system"])
scpustats = namedtuple(
    "scpustats", ["ctx_switches", "interrupts", "soft_interrupts", "syscalls"]
)


class Error(Exception):
    """Base exception raised by this module."""


class NoSuchProcess(Error):
    """Raised when a process with the given PID does not exist."""

    def __init__(self, pid=None, name=None, msg=None):
        self.pid = pid
        self.name = name
        if msg is None:
            msg = f"process no longer exists (pid={pid})"
        super().__init__(msg)


class ZombieProcess(NoSuchProcess):
    """Raised when the process is a zombie and cannot be inspected."""


class AccessDenied(Error):
    """Raised when the operation needs privileges the sandbox does not grant."""

    def __init__(self, pid=None, name=None, msg=None):
        self.pid = pid
        self.name = name
        if msg is None:
            msg = f"access denied (pid={pid})"
        super().__init__(msg)


class TimeoutExpired(Error):
    """Raised when a timeout expires before the operation completes."""

    def __init__(self, seconds, pid=None, name=None):
        self.seconds = seconds
        self.pid = pid
        self.name = name
        super().__init__(f"timeout after {seconds} seconds (pid={pid})")


def _sysconf(name, default=0):
    """Read ``os.sysconf`` defensively: iOS rejects most of these keys."""
    try:
        value = os.sysconf(name)
    except (AttributeError, ValueError, OSError):
        return default
    if not isinstance(value, int) or value <= 0:
        return default
    return value


def _page_size():
    return _sysconf("SC_PAGE_SIZE", 4096)


def _boot_time():
    # The sandbox has no uptime interface; derive it once from the monotonic
    # clock so that boot_time() is stable for the lifetime of the process.
    global _BOOT_TIME
    if _BOOT_TIME is None:
        _BOOT_TIME = time.time() - time.monotonic()
    return _BOOT_TIME


_BOOT_TIME = None


def boot_time():
    """Return the boot timestamp derived from the monotonic clock."""
    return _boot_time()


def virtual_memory():
    """Return memory usage from ``os.sysconf``.

    iOS does not expose ``SC_AVPHYS_PAGES``, so ``available`` falls back to the
    page-derived total. Callers that only compare against a threshold (the OCR
    backend chooser) keep working.
    """
    page = _page_size()
    total = _sysconf("SC_PHYS_PAGES") * page
    if total <= 0:
        total = 4 * 1024 ** 3
    available = _sysconf("SC_AVPHYS_PAGES") * page
    if available <= 0 or available > total:
        available = total
    used = total - available
    percent = round(used / total * 100.0, 1) if total else 0.0
    return svmem(total, available, percent, used, available)


def swap_memory():
    """Return an empty swap report; iOS apps do not get a swap device."""
    return sswap(0, 0, 0, 0.0, 0, 0)


def cpu_count(logical=True):
    """Return the number of logical CPUs."""
    return os.cpu_count() or 1


def cpu_percent(interval=None, percpu=False):
    """Return 0.0; per-process CPU accounting is unavailable in the sandbox."""
    return [0.0] * cpu_count() if percpu else 0.0


def cpu_stats():
    """Return zeroed context-switch counters."""
    return scpustats(0, 0, 0, 0)


def cpu_times():
    """Return zeroed aggregate CPU times."""
    return pcputimes(0.0, 0.0, 0.0, 0.0)


def pid_exists(pid):
    """Return whether ``pid`` refers to a live process."""
    if pid is None:
        return False
    try:
        pid = int(pid)
    except (TypeError, ValueError):
        return False
    # Signal 0 to a non-positive PID targets a process group, so it would
    # succeed for reasons unrelated to this process existing.
    if pid < 0:
        return False
    if pid == 0:
        return True
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    except OSError:
        return False
    return True


def pids():
    """Return the only PID the sandbox can see: the current one."""
    return [os.getpid()]


class Process:
    """Process handle that answers for the current process only."""

    def __init__(self, pid=None):
        if pid is None:
            pid = os.getpid()
        try:
            pid = int(pid)
        except (TypeError, ValueError):
            raise TypeError(f"pid must be an integer, got {pid!r}") from None
        if pid < 0:
            raise ValueError(f"pid must be a positive integer, got {pid!r}")
        self._pid = pid
        self._create_time = None

    # -- identity ---------------------------------------------------------

    @property
    def pid(self):
        return self._pid

    def is_running(self):
        return self._pid == os.getpid() or pid_exists(self._pid)

    def create_time(self):
        if self._create_time is not None:
            return self._create_time
        if not self.is_running():
            raise NoSuchProcess(self._pid)
        self._create_time = _boot_time()
        return self._create_time

    def name(self):
        self._require_alive()
        return "Python"

    def exe(self):
        self._require_alive()
        return sys.executable or ""

    def cmdline(self):
        self._require_alive()
        return list(sys.argv)

    def cwd(self):
        self._require_alive()
        return os.getcwd()

    def username(self):
        self._require_alive()
        return "mobile"

    def status(self):
        return STATUS_RUNNING if self.is_running() else STATUS_DEAD

    def ppid(self):
        return 0

    def parent(self):
        return None

    def parents(self):
        return []

    def children(self, recursive=False):
        return []

    def threads(self):
        return []

    def open_files(self):
        return []

    def connections(self, kind="inet"):
        return []

    def net_connections(self, kind="inet"):
        return []

    # -- accounting -------------------------------------------------------

    def memory_info(self):
        self._require_alive()
        try:
            peak = resource.getrusage(resource.RUSAGE_SELF).ru_maxrss
        except (AttributeError, OSError, ValueError):
            peak = 0
        # getrusage reports bytes on Darwin/iOS.
        rss = int(peak) if peak and peak > 0 else 0
        return pmem(rss, rss, 0, 0, 0, 0, 0)

    def memory_full_info(self):
        return self.memory_info()

    def memory_percent(self, memtype="rss"):
        total = virtual_memory().total
        return round(self.memory_info().rss / total * 100.0, 2) if total else 0.0

    def cpu_times(self):
        self._require_alive()
        return pcputimes(0.0, 0.0, 0.0, 0.0)

    def cpu_percent(self, interval=None):
        self._require_alive()
        return 0.0

    def cpu_affinity(self, cpus=None):
        self._require_alive()
        return list(range(cpu_count()))

    def nice(self, value=None):
        self._require_alive()
        return 0

    def num_threads(self):
        self._require_alive()
        return 1

    def terminal(self):
        return None

    # -- signalling -------------------------------------------------------

    def _require_alive(self):
        if not self.is_running():
            raise NoSuchProcess(self._pid)

    def terminate(self):
        self._refuse_signal()

    def kill(self):
        self._refuse_signal()

    def suspend(self):
        self._refuse_signal()

    def resume(self):
        self._refuse_signal()

    def _refuse_signal(self):
        self._require_alive()
        if self._pid == os.getpid():
            raise AccessDenied(
                self._pid,
                msg="refusing to signal the host process from the psutil stand-in",
            )
        raise AccessDenied(self._pid)

    def wait(self, timeout=None):
        if self._pid == os.getpid():
            raise AccessDenied(
                self._pid,
                msg="cannot wait on the host process from the psutil stand-in",
            )
        if self.is_running():
            if timeout is not None:
                raise TimeoutExpired(timeout, self._pid)
            raise AccessDenied(self._pid)
        return 0

    def __repr__(self):
        return f"psutil.Process(pid={self._pid})"


def process_iter(attrs=None, ad_value=None):
    """Yield the current process only."""
    yield Process(os.getpid())


def wait_procs(procs, timeout=None, callback=None):
    """Return every process as gone; nothing else is observable here."""
    procs = list(procs)
    return procs, []
'''


def _hash(data: bytes) -> str:
    digest = hashlib.sha256(data).digest()
    return "sha256=" + base64.urlsafe_b64encode(digest).decode().rstrip("=")


def write_wheel(path: Path, name: str, version: str, files: dict[str, bytes],
                metadata: str) -> Path:
    """Write a ``py3-none-any`` wheel containing ``files``."""
    dist_info = f"{name}-{version}.dist-info"
    entries = dict(files)
    entries[f"{dist_info}/METADATA"] = metadata.encode("utf-8")
    entries[f"{dist_info}/WHEEL"] = (
        "Wheel-Version: 1.0\n"
        "Generator: ios_wheel_overrides.py (March7thAssistant iOS)\n"
        "Root-Is-Purelib: true\n"
        "Tag: py3-none-any\n"
    ).encode("utf-8")

    buffer = io.BytesIO()
    records: list[str] = []
    with zipfile.ZipFile(buffer, "w", zipfile.ZIP_DEFLATED) as archive:
        for arcname in sorted(entries):
            data = entries[arcname]
            archive.writestr(arcname, data)
            records.append(f"{arcname},{_hash(data)},{len(data)}")
        records.append(f"{dist_info}/RECORD,,")
        archive.writestr(f"{dist_info}/RECORD", "\n".join(records) + "\n")

    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(buffer.getvalue())
    return path


def build_psutil(out_dir: Path) -> Path:
    metadata = (
        "Metadata-Version: 2.1\n"
        "Name: psutil\n"
        f"Version: {PSUTIL_VERSION}\n"
        "Summary: psutil stand-in for iOS; process and memory queries are degraded\n"
        "Requires-Python: >=3.9\n"
        "Classifier: Operating System :: iOS\n"
        "Classifier: Programming Language :: Python :: 3\n"
    )
    return write_wheel(
        out_dir / f"psutil-{PSUTIL_VERSION}-py3-none-any.whl",
        "psutil",
        PSUTIL_VERSION,
        {"psutil/__init__.py": PSUTIL_INIT.encode("utf-8")},
        metadata,
    )


BUILDERS = {"psutil": build_psutil}


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--package", required=True, choices=sorted(BUILDERS),
                        help="requirement to stand in for")
    parser.add_argument("--out-dir", required=True, type=Path,
                        help="wheelhouse to write the wheel into")
    args = parser.parse_args(argv)

    wheel = BUILDERS[args.package](args.out_dir)
    print(f"built {wheel.name} ({wheel.stat().st_size} bytes) in {wheel.parent}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
