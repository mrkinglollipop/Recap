"""Free disk promised to the object PUTs in flight (SV1 fix 2).

The floors (free bytes and free inodes, config.py) are global, and checking free space alone is not enough when PUTs
run at once: two uploads that each fit the headroom could both be admitted and together go below the floor. So each PUT
reserves what it may still need before its body is read, and every later check (the mid-stream recheck, and again in
the commit transaction) counts what the other PUTs in flight have reserved and not written yet. The check and the
reservation happen under one lock, so two PUTs can never both take the last of the headroom.

A reservation's bytes shrink as its body is written (the file system's free count shrinks by about as much). Its
inodes are held until the PUT has made its directories and its temp file, the last inodes it takes (the rename takes
none); from then on the free count shows them. The PUT releases the reservation on every way out, answered, refused,
failed or abandoned by its client.

One process serves the API (addendum 4.1; `serve` runs one worker), so an in-process lock is the whole of it.
"""
import threading

from .errors import Failure


class Capacity:
    def __init__(self, free_bytes, free_inodes, byte_floor, inode_floor):
        self._free_bytes = free_bytes
        self._free_inodes = free_inodes
        self._byte_floor = byte_floor
        self._inode_floor = inode_floor
        self._lock = threading.Lock()
        self._held = set()

    def _short(self, more_bytes, more_inodes):
        promised_bytes = sum(r.bytes for r in self._held)
        promised_inodes = sum(r.inodes for r in self._held)
        return (self._free_bytes() - promised_bytes - more_bytes < self._byte_floor
                or self._free_inodes() - promised_inodes - more_inodes < self._inode_floor)

    def reserve(self, nbytes, ninodes):
        """A reservation, or 507 disk-low when this one would take free bytes or inodes, less what the PUTs in flight
        still hold, below a floor."""
        with self._lock:
            if self._short(nbytes, ninodes):
                raise Failure(507, 'disk-low')
            reservation = Reservation(self, nbytes, ninodes)
            self._held.add(reservation)
            return reservation

    def check(self):
        """507 disk-low when free space, less every reservation still held, is already below a floor."""
        with self._lock:
            if self._short(0, 0):
                raise Failure(507, 'disk-low')

    def held(self):
        with self._lock:
            return len(self._held)


class Reservation:
    def __init__(self, capacity, nbytes, ninodes):
        self._capacity = capacity
        self.bytes = nbytes
        self.inodes = ninodes

    def written(self, nbytes):
        """`nbytes` more of the body are on disk: free space already shows them."""
        with self._capacity._lock:
            self.bytes = max(0, self.bytes - nbytes)

    def inodes_taken(self):
        """The directories and the temp file exist: free inodes already show them."""
        with self._capacity._lock:
            self.inodes = 0

    def release(self):
        """Idempotent."""
        with self._capacity._lock:
            self._capacity._held.discard(self)


UNREPORTED_INODES = 1 << 62  # app.UNREPORTED_INODES: a file system with no inode table has no inode limit


def data_volume(config):
    """A Capacity over the data volume's own free counts and the configured floors, for work outside the API process's
    requests (the CLI's maintenance run). In the API, pass the app's Capacity so PUTs in flight count too."""
    import os
    import shutil

    def free_bytes():
        return shutil.disk_usage(config.data_dir).free

    def free_inodes():
        stats = os.statvfs(config.data_dir)
        return stats.f_favail if stats.f_files else UNREPORTED_INODES
    return Capacity(free_bytes, free_inodes, config.disk_floor, config.inode_floor)
