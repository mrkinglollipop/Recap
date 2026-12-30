"""Peak memory per stage: a sampler thread reads this process's resident set every 20 ms.

`peak_rss` is the kernel's own high-water mark (VmHWM), so a spike between samples still counts.
Inside a container `cgroup_peak` (cgroup v2 `memory.peak`) is what the 3 GB limit is enforced against.
"""
from __future__ import annotations

import contextlib
import os
import resource
import threading
import time
from pathlib import Path
from typing import Iterator

_PAGE = os.sysconf('SC_PAGE_SIZE') if hasattr(os, 'sysconf') else 4096
MB = 1024 * 1024


def rss_bytes() -> int:
    try:
        with open('/proc/self/statm') as f:
            return int(f.read().split()[1]) * _PAGE
    except OSError:
        return resource.getrusage(resource.RUSAGE_SELF).ru_maxrss * 1024


def high_water_bytes() -> int:
    try:
        for line in Path('/proc/self/status').read_text().splitlines():
            if line.startswith('VmHWM:'):
                return int(line.split()[1]) * 1024
    except OSError:
        pass
    return resource.getrusage(resource.RUSAGE_SELF).ru_maxrss * 1024


def cgroup_peak_bytes() -> int | None:
    if os.environ.get("RECAP_WORKER_IN_CONTAINER") != "1":
        return None  # outside the worker container this would be some other group's number
    for path in ('/sys/fs/cgroup/memory.peak', '/sys/fs/cgroup/memory/memory.max_usage_in_bytes'):
        try:
            return int(Path(path).read_text().strip())
        except (OSError, ValueError):
            continue
    return None


class MemoryMonitor:
    def __init__(self, interval: float = 0.02) -> None:
        self.interval = interval
        self.peaks: dict[str, int] = {}
        self.timings: dict[str, float] = {}
        self._stage: str | None = None
        self._lock = threading.Lock()
        self._stop = threading.Event()
        self._thread = threading.Thread(target=self._run, name='rss-sampler', daemon=True)

    def __enter__(self) -> 'MemoryMonitor':
        self._thread.start()
        return self

    def __exit__(self, *exc: object) -> None:
        self._stop.set()
        self._thread.join()

    def _note(self) -> None:
        value = rss_bytes()
        with self._lock:
            if self._stage is not None and value > self.peaks.get(self._stage, 0):
                self.peaks[self._stage] = value

    def _run(self) -> None:
        while not self._stop.wait(self.interval):
            self._note()

    @contextlib.contextmanager
    def stage(self, name: str) -> Iterator[None]:
        """Times a stage and records its peak. Re-entering a name adds to its time (per-window stages)."""
        with self._lock:
            outer, self._stage = self._stage, name
        self._note()
        t0 = time.perf_counter()
        try:
            yield
        finally:
            self._note()
            elapsed = time.perf_counter() - t0
            with self._lock:
                self.timings[name] = self.timings.get(name, 0.0) + elapsed
                self._stage = outer

    def report_mb(self) -> dict[str, float]:
        out = {'peak_rss': round(high_water_bytes() / MB, 1)}
        for name, value in self.peaks.items():
            out[f'peak_rss.{name}'] = round(value / MB, 1)
        cg = cgroup_peak_bytes()
        if cg is not None:
            out['cgroup_peak'] = round(cg / MB, 1)
        return out
