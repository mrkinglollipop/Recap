"""Cleanup that outlives its request (SV1 fix 4).

A worker thread cannot be stopped. When a request is cancelled while one of its workers is still running, the request
must not wait for it (a cancellation has to end the request promptly) and must not abandon it either (whatever the
worker acquires afterwards, a temp file, a reservation, would then reach no one's cleanup). So the request hands its
cleanup to the app's supervisor and lets the cancellation go on at once. The supervisor owns that cleanup as a task:
the task waits for the worker, then releases what the request held.

The supervisor holds a strong reference to each task (the event loop keeps only weak ones), logs a cleanup that failed
by its class name only, and is drained when the app shuts down, for at most `shutdown_drain_seconds`. A cleanup still
unfinished then loses nothing durable: its temp file is removed by the next startup sweep, and reservations and
in-flight counts live only in this process.
"""
import asyncio
import logging

LOG = logging.getLogger(__name__)


class Supervisor:
    def __init__(self):
        self._tasks = set()

    def adopt(self, coroutine):
        """Runs `coroutine` as a task the app owns. Must be called on the event loop."""
        task = asyncio.get_running_loop().create_task(coroutine)
        self._tasks.add(task)
        task.add_done_callback(self._finished)
        return task

    def _finished(self, task):
        self._tasks.discard(task)
        if not task.cancelled() and task.exception() is not None:
            LOG.error('cleanup failed: %s', type(task.exception()).__name__)

    def pending(self):
        return len(self._tasks)

    async def drain(self, timeout):
        """Waits up to `timeout` seconds for every adopted cleanup, including any adopted meanwhile. Returns how many
        were still running."""
        loop = asyncio.get_running_loop()
        deadline = loop.time() + timeout
        while self._tasks:
            remaining = deadline - loop.time()
            if remaining <= 0:
                break
            await asyncio.wait(set(self._tasks), timeout=remaining)
        if self._tasks:
            LOG.warning('shutdown: %d cleanups unfinished', len(self._tasks))
        return len(self._tasks)
