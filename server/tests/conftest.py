"""Real SQLite and real files in `tmp_path`, the real app. Fakes only for time, free disk, the file system seam (a
recording storage) and the network. Accounts and sessions are minted by `Harness.account`, which inserts the account
row directly (SV2 owns account creation) and starts the session with production `sessions.start`."""
import asyncio
import hashlib
import secrets
import socket
import sqlite3
import threading
import time
import uuid
from dataclasses import dataclass, field
from pathlib import Path

import httpx
import pytest
import uvicorn
from fastapi.testclient import TestClient

from apple_fakes import FakeApple
from recap_server import db, registry, sessions, writers
from recap_server.app import create_app
from recap_server.config import DAY_MS, HOUR_MS, Config
from recap_server.migrate import migrate
from recap_server.storage import Storage

# 2026-01-10T01:00:00Z: an hour into a UTC day, so snapshots an hour apart share the day.
T0 = 1768006800000
assert T0 % DAY_MS == HOUR_MS


class FakeClock:
    def __init__(self, now=T0):
        self.now = now

    def now_ms(self):
        return self.now

    def advance(self, ms):
        self.now += ms


class FakeDisk:
    """Free bytes when called; `free_inodes` for the inode seam."""

    def __init__(self, free=1 << 50, inodes=1 << 40):
        self.free = free
        self.inodes = inodes
        self.calls = 0

    def __call__(self):
        self.calls += 1
        return self.free

    def free_inodes(self):
        return self.inodes


class RecordingStorage(Storage):
    """Records every file system step and checkpoint in order. `hooks[name]` runs at that checkpoint (to pause)."""

    def __init__(self, root):
        super().__init__(root)
        self.events = []
        self.hooks = {}
        self.lock = threading.Lock()

    def note(self, *event):
        with self.lock:
            self.events.append(event)

    def checkpoint(self, name):
        self.note('checkpoint', name)
        hook = self.hooks.get(name)
        if hook is not None:
            hook()

    def mkdir(self, path):
        self.note('mkdir', Path(path).name)
        super().mkdir(path)

    def open_temp(self, directory):
        path, file = super().open_temp(directory)
        self.note('open_temp', path.name)
        return path, file

    def write(self, file, data):
        self.note('write', len(data))
        super().write(file, data)

    def fsync(self, file):
        self.note('fsync')
        super().fsync(file)

    def rename(self, source, target):
        self.note('rename', Path(source).name, Path(target).name)
        super().rename(source, target)

    def fsync_dir(self, directory):
        self.note('fsync_dir', Path(directory).name)
        super().fsync_dir(directory)

    def unlink(self, path):
        self.note('unlink', Path(path).name)
        super().unlink(path)

    def names(self):
        return [e[1] if e[0] == 'checkpoint' else e[0] for e in self.events]


@dataclass
class Person:
    """One signed-in session of an account."""
    account_id: str
    session_id: str
    token: str = field(repr=False)
    key_id: str | None = None

    @property
    def headers(self):
        return {'Authorization': f'Bearer {self.token}'}


class Harness:
    def __init__(self, root, *, storage_class=RecordingStorage, apple=None, apple_post=None, **overrides):
        self.root = Path(root)
        self.data_dir = self.root / 'data'
        self.data_dir.mkdir(parents=True, exist_ok=True)
        self.clock = FakeClock()
        self.disk = FakeDisk()
        # Most fixtures send a few readable bytes, below the 44-byte sealed-RCA1 minimum the server enforces in
        # production. Only that rule's own tests (test_footprint.py) run with the production minimum.
        overrides.setdefault('min_object_bytes', 0)
        self.config = Config(data_dir=self.data_dir, **overrides)
        migrate(self.config.database_path, clock=self.clock)
        self.storage = storage_class(self.config.objects_dir)
        # A fake Apple by default, so no test can ever reach Apple. It generates no key until a fetch or a token.
        self.apple = apple if apple is not None else FakeApple()
        if self.apple.clock is None:
            self.apple.clock = self.clock
        def no_apple_post(*args, **kwargs):
            raise AssertionError('Apple POST must be mocked')
        self.app = create_app(self.config, clock=self.clock, free_bytes=self.disk,
                              free_inodes=self.disk.free_inodes, storage=self.storage, apple_fetch=self.apple.fetch,
                              apple_post=apple_post or no_apple_post)

    def connect(self):
        return db.connect(self.config.database_path)

    def account(self, *, writer=True, method='apple', label='iPhone 17 Pro Max', key=True, account_id=None):
        account_id = account_id or str(uuid.uuid4())
        key_id = secrets.token_hex(16) if key else None
        with db.transaction(self.config.database_path) as conn:
            conn.execute('INSERT INTO account(id, created_at) VALUES (?, ?)', (account_id, self.clock.now_ms()))
            started = sessions.start(conn, account_id, method, label, now_ms=self.clock.now_ms())
            if writer:
                writers.assign(conn, account_id, started.session_id, now_ms=self.clock.now_ms())
            if key_id is not None:
                registry.register(conn, account_id, bytes.fromhex(key_id), now_ms=self.clock.now_ms(), config=self.config)
        return Person(account_id, started.session_id, started.token, key_id)

    def session(self, person, *, method='passkey', label='iPhone 16'):
        """Another session of the same account (not the writer)."""
        with db.transaction(self.config.database_path) as conn:
            started = sessions.start(conn, person.account_id, method, label, now_ms=self.clock.now_ms())
        return Person(person.account_id, started.session_id, started.token, person.key_id)

    def make_writer(self, person):
        with db.transaction(self.config.database_path) as conn:
            writers.assign(conn, person.account_id, person.session_id, now_ms=self.clock.now_ms())

    def rows(self, sql, args=()):
        conn = self.connect()
        try:
            return conn.execute(sql, args).fetchall()
        finally:
            conn.close()

    def object_files(self):
        root = self.config.objects_dir
        return sorted(p for p in root.rglob('*') if p.is_file()) if root.is_dir() else []

    def quarantined_files(self):
        root = self.config.quarantine_dir
        return sorted(p for p in root.rglob('*') if p.is_file()) if root.is_dir() else []

    def temp_files(self):
        return [p for p in self.object_files() if p.name.startswith('.tmp-')]

    def file_of(self, person, key):
        """The file name the object's row records (each stored version has its own, storage.py)."""
        rows = self.rows('SELECT file FROM object WHERE account_id = ? AND key = ?', (person.account_id, key))
        assert len(rows) == 1, rows
        return rows[0][0]

    def path_of(self, person, key):
        return self.storage.location_of(person.account_id, self.file_of(person, key)).path

    def client(self):
        return TestClient(self.app)


@pytest.fixture
def harness(tmp_path):
    return Harness(tmp_path)


@pytest.fixture
def client(harness):
    with harness.client() as c:
        yield c


def sha(data):
    return hashlib.sha256(data).hexdigest()


KEY_ID = '00112233445566778899aabbccddeeff'


def put_headers(person, data=None, *, digest=None, length=None, key_id=None, extra=None):
    headers = dict(person.headers) if person is not None else {}
    headers['If-None-Match'] = '*'
    headers['X-Recap-SHA256'] = digest if digest is not None else sha(data)
    headers['X-Recap-Key-Id'] = key_id if key_id is not None else (getattr(person, 'key_id', None) or KEY_ID)
    if length is not None:
        headers['Content-Length'] = str(length)
    headers.update(extra or {})
    return headers


def put(client, person, key, data, **kwargs):
    return client.put('/v1/objects/' + key, content=data, headers=put_headers(person, data, **kwargs))


def journal_key(n=1):
    return f'journal/2026/01/10/20260110T010000Z-{n}-{n}.rcj'


def db_key(n=1, day='20260110'):
    return f'db/{day[:4]}/{day[4:6]}/{day}T0{n % 10}0000Z-accounts-and-stores.rcdb'


# -- No network but loopback. ------------------------------------------------------------------------------------------

_real_connect = socket.socket.connect
_real_connect_ex = socket.socket.connect_ex


@pytest.fixture(autouse=True)
def fake_data_volume(monkeypatch):
    """`capacity.data_volume` reads the runner's real free disk, so a full or oddly reported runner (a Mac whose plain
    free space is low while macOS can reclaim hundreds of GB) failed tests that never meant to test the floor. Here it
    reads a roomy fake disk against the config's real floors; tests of the floor pass their own Capacity or set
    `harness.disk.free`."""
    from recap_server import capacity

    def roomy(config):
        disk = FakeDisk()
        return capacity.Capacity(disk, disk.free_inodes, config.disk_floor, config.inode_floor)
    monkeypatch.setattr(capacity, 'data_volume', roomy)


@pytest.fixture(autouse=True)
def only_loopback(monkeypatch):
    local_sockets = set()

    def allowed(sock, address):
        if isinstance(address, str):
            return sock.family == socket.AF_UNIX and address in local_sockets
        return isinstance(address, tuple) and address[0] == '127.0.0.1'

    def connect(self, address):
        if not allowed(self, address):
            raise OSError('tests reach only loopback and registered local fixtures')
        return _real_connect(self, address)

    def connect_ex(self, address):
        if not allowed(self, address):
            raise OSError('tests reach only loopback and registered local fixtures')
        return _real_connect_ex(self, address)
    monkeypatch.setattr(socket.socket, 'connect', connect)
    monkeypatch.setattr(socket.socket, 'connect_ex', connect_ex)
    return local_sockets


# -- Real uvicorn on 127.0.0.1 in a thread. ------------------------------------------------------------------------------

def free_port():
    with socket.socket() as s:
        s.bind(('127.0.0.1', 0))
        return s.getsockname()[1]


class LiveServer:
    def __init__(self, app):
        self.port = free_port()
        self.server = uvicorn.Server(uvicorn.Config(app, host='127.0.0.1', port=self.port, access_log=False,
                                                    log_level='warning', lifespan='on'))
        self.thread = threading.Thread(target=self.server.run, daemon=True)

    @property
    def url(self):
        return f'http://127.0.0.1:{self.port}'

    def __enter__(self):
        self.thread.start()
        deadline = time.monotonic() + 20
        while not self.server.started:
            if time.monotonic() > deadline or not self.thread.is_alive():
                raise RuntimeError('uvicorn did not start')
            time.sleep(0.02)
        return self

    def __exit__(self, *exc):
        self.server.should_exit = True
        self.thread.join(timeout=20)


@pytest.fixture
def live(harness):
    with LiveServer(harness.app) as server:
        yield server


def asgi_client(harness):
    """Streams request bodies chunk by chunk (and sends whatever Content-Length it is given). The lifespan does not run
    here; tests that need the startup sweep use TestClient or call it."""
    return httpx.AsyncClient(transport=httpx.ASGITransport(app=harness.app), base_url='http://127.0.0.1')


def run(coro):
    return asyncio.run(coro)


def server_log(caplog):
    """What the server and its web server logged (the tests' own httpx client logs URLs; it is not the server)."""
    return '\n'.join(record.getMessage() for record in caplog.records
                     if record.name.startswith(('recap_server', 'uvicorn', 'fastapi', 'starlette')))


def footprint(size, block=4096, overhead=1024):
    """The quota charge of one object, computed here independently of the server's own code."""
    blocks = max(1, (size + block - 1) // block)
    return blocks * block + overhead
