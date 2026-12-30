"""The only wall-clock source. Every time the server stores is integer milliseconds since 1970 UTC (R10).

Tests hand `create_app` a fake with the same `now_ms()`.
"""
import time


class Clock:
    def now_ms(self) -> int:
        return time.time_ns() // 1_000_000


SYSTEM = Clock()
