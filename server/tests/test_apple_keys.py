"""Apple's key set (addendum 3.1 step 1, and section 11 "Apple unreachable, or the JWKS fetch fails at sign-in"): the
cache, the refetch rules, the production fetch against loopback servers this file starts, and an outage that leaves
existing sessions working, against real uvicorn."""
import asyncio
import gc
import gzip
import http.server
import json
import socket
import threading
import time
import tracemalloc
import weakref
import zlib
from concurrent.futures import ThreadPoolExecutor
from dataclasses import replace
from functools import lru_cache
from types import SimpleNamespace
from unittest.mock import Mock

import httpx
import pytest

from apple_fakes import FakeApple, bearer, counts, issue_nonce, jwk, sign_in, sign_in_body
from conftest import Harness, LiveServer, db_key, journal_key, put_headers, sha
from recap_server import apple
from recap_server.app import create_app
from recap_server.config import DAY_MS, SECOND_MS, Config

KIB = 1024
DEADLINE = 0.5
# For real loopback requests that are not testing expiry, the timeout is only a hang guard.
LOOPBACK_WATCHDOG = 15.0


def _attempt(client, harness, **token_args):
    raw = issue_nonce(client)
    return client.post('/v1/auth/apple', json=sign_in_body(harness.apple.token(raw, **token_args), raw))


def _unavailable(response):
    assert response.status_code == 503, response.text
    assert response.json() == {'error': 'apple-unavailable'} and response.headers['retry-after'] == '5'


# -- The cache. ---------------------------------------------------------------------------------------------------------

def test_nothing_is_fetched_at_startup_or_without_a_sign_in(harness, client):
    a = harness.account()
    assert client.get('/v1/health').status_code == 200 and client.get('/v1/me', headers=a.headers).status_code == 200
    issue_nonce(client)
    assert harness.apple.fetches == 0


def test_one_fetch_serves_many_sign_ins_for_a_day_then_it_is_fetched_again(harness, client):
    for _ in range(5):
        sign_in(client, harness)
        harness.clock.advance(DAY_MS // 10)
    assert harness.apple.fetches == 1
    harness.clock.advance(DAY_MS)
    sign_in(client, harness)
    assert harness.apple.fetches == 2
    url, timeout, max_bytes = harness.apple.calls[0]
    assert (url, timeout, max_bytes) == (harness.config.apple_jwks_url, 5.0, 64 * KIB)


def test_a_stale_set_whose_refetch_fails_is_not_used(harness, client):
    sign_in(client, harness)
    harness.clock.advance(DAY_MS)
    harness.apple.failing = True
    _unavailable(_attempt(client, harness))
    assert harness.apple.fetches == 2
    harness.apple.failing = False
    _unavailable(_attempt(client, harness))  # within 60 s of the failed attempt: no fetch, and the old set is stale
    assert harness.apple.fetches == 2
    harness.clock.advance(60 * SECOND_MS)
    assert _attempt(client, harness).status_code == 200
    assert harness.apple.fetches == 3


def test_an_outage_burst_makes_one_attempt_then_one_more_after_a_minute(harness, client):
    harness.apple.failing = True
    for _ in range(20):
        _unavailable(_attempt(client, harness))
    assert harness.apple.fetches == 1
    harness.clock.advance(60 * SECOND_MS - 1)
    _unavailable(_attempt(client, harness))
    assert harness.apple.fetches == 1
    harness.clock.advance(1)
    _unavailable(_attempt(client, harness))
    assert harness.apple.fetches == 2
    assert counts(harness) == (0, 0, 0)


def test_an_unknown_kid_refetches_once_and_finds_a_rotated_key(harness, client):
    sign_in(client, harness)
    harness.apple.served = ['rsa2']  # Apple rotated: the old key is gone, a new one is published
    harness.clock.advance(60 * SECOND_MS)
    assert _attempt(client, harness, key='rsa2').status_code == 200
    assert harness.apple.fetches == 2
    refused = _attempt(client, harness, key='rsa')  # the retired kid: unknown now, and no fetch allowed yet
    assert refused.status_code == 401 and refused.json() == {'error': 'apple-refused'}
    assert harness.apple.fetches == 2


def test_a_second_unknown_kid_within_a_minute_fetches_nothing_and_is_refused(harness, client):
    sign_in(client, harness)
    harness.clock.advance(60 * SECOND_MS)
    for kid in ('made-up-1', 'made-up-2', 'made-up-3'):
        response = _attempt(client, harness, header={'alg': 'RS256', 'kid': kid})
        assert response.status_code == 401 and response.json() == {'error': 'apple-refused'}
    assert harness.apple.fetches == 2  # the first made-up kid fetched; the others did not
    harness.apple.served = ['rsa', 'ec', 'rsa2']
    harness.clock.advance(60 * SECOND_MS)
    assert _attempt(client, harness, key='rsa2').status_code == 200
    assert harness.apple.fetches == 3


def test_a_refetch_for_an_unknown_kid_that_fails_keeps_the_fresh_set(harness, client):
    sign_in(client, harness)
    harness.clock.advance(60 * SECOND_MS)
    harness.apple.failing = True
    _unavailable(_attempt(client, harness, key='rsa2'))  # the key might exist: try again later, not "refused"
    assert _attempt(client, harness).status_code == 200  # known kids still verify from the fresh set
    assert harness.apple.fetches == 2


def test_parallel_first_sign_ins_fetch_once(tmp_path):
    harness = Harness(tmp_path)
    with LiveServer(harness.app) as server, httpx.Client(base_url=server.url, timeout=30) as http:
        bodies = []
        for i in range(12):
            raw = http.post('/v1/auth/apple/nonce').json()['nonce']
            bodies.append(sign_in_body(harness.apple.token(raw, sub=f'person-{i}'), raw))
        gate = threading.Barrier(len(bodies))
        answers = []
        lock = threading.Lock()

        def go(body):
            gate.wait()
            with httpx.Client(base_url=server.url, timeout=30) as own:
                status = own.post('/v1/auth/apple', json=body).status_code
            with lock:
                answers.append(status)
        threads = [threading.Thread(target=go, args=(b,)) for b in bodies]
        for t in threads:
            t.start()
        for t in threads:
            t.join(30)
    assert answers == [200] * len(bodies)
    assert harness.apple.fetches == 1


@pytest.mark.parametrize('body', [
    {'keys': [jwk('weak')]},
    {'keys': [jwk('rsa', alg='ES256')]},
    {'keys': [jwk('rsa', use='enc')]},
    {'keys': [jwk('ec', crv='P-384')]},
    {'keys': [jwk('rsa'), jwk('rsa')]},  # a kid that appears twice is dropped, leaving nothing
    {'keys': [jwk('rsa', kty='oct')]},
    {'keys': []},
    {'keys': [jwk('ec')] * 0 + [{'kid': 'x'}] * 21},
    {'keys': 'none'},
    [],
])
def test_a_set_with_no_usable_key_is_a_failed_fetch(harness, client, body):
    harness.apple.body = json.dumps(body).encode()
    _unavailable(_attempt(client, harness))


def test_a_set_over_twenty_keys_is_a_failed_fetch_and_bad_keys_beside_good_ones_are_skipped(harness, client):
    harness.apple.body = json.dumps({'keys': [jwk('rsa')] + [{'kty': 'RSA', 'kid': f'k{i}'} for i in range(20)]}).encode()
    _unavailable(_attempt(client, harness))
    harness.apple.body = json.dumps({'keys': [jwk('rsa'), {'kty': 'RSA', 'kid': 'bad'}, 'junk', jwk('weak'),
                                              jwk('ec', x='AAAA')]}).encode()
    harness.clock.advance(60 * SECOND_MS)
    assert _attempt(client, harness).status_code == 200


def test_a_set_that_is_not_strict_json_or_too_large_is_a_failed_fetch(harness, client):
    for body in (b'{"keys": [], "keys": []}', b'{"keys": NaN}', b'\xff', b'not json',
                 json.dumps({'keys': [jwk('rsa')], 'pad': 'x' * 70_000}).encode()):
        harness.apple.body = body
        _unavailable(_attempt(client, harness))
        harness.clock.advance(60 * SECOND_MS)


def test_the_lock_wait_is_bounded(tmp_path):
    """A waiter supplies the lock deadline and refuses without fetching if acquisition times out."""
    fake = FakeApple()
    keys = apple.AppleKeys(fake.fetch, clock=type('C', (), {'now_ms': lambda s: 1})(),
                           config=Config(data_dir=tmp_path, apple_fetch_seconds=0.2))
    keys._lock = Mock()
    keys._lock.acquire.return_value = False
    with pytest.raises(apple.AppleUnavailable):
        keys.get('k')
    keys._lock.acquire.assert_called_once_with(timeout=1.2)
    keys._lock.release.assert_not_called()
    assert fake.fetches == 0


# -- An outage leaves existing sessions working. ------------------------------------------------------------------------

def test_a_failing_fetch_answers_503_while_existing_sessions_work(harness, client):
    a = harness.account()
    harness.apple.failing = True
    _unavailable(_attempt(client, harness))
    data = b'still backing up'
    assert client.get('/v1/me', headers=a.headers).status_code == 200
    assert client.put('/v1/objects/' + db_key(), content=data, headers=put_headers(a, data)).status_code == 201
    assert client.head('/v1/objects/' + db_key(), headers=a.headers).status_code == 200
    assert client.get('/v1/objects', headers=a.headers).json()['items'][0]['key'] == db_key()


def test_a_blocked_fetch_holds_no_lock_and_starves_nothing(tmp_path, monkeypatch):
    """Real uvicorn. A saturated Apple thread pool must not block an existing session's reads or writes."""
    fake = FakeApple()
    fetch_entered, release, at_capacity = (threading.Event() for _ in range(3))
    calls, lock = 0, threading.Lock()
    real_fetch = fake.fetch

    def blocked_fetch(*args, **kwargs):
        fetch_entered.set()
        assert release.wait(30), 'the test did not release the Apple fetch'
        return real_fetch(*args, **kwargs)

    fake.failing = True
    monkeypatch.setattr(fake, 'fetch', blocked_fetch)
    harness = Harness(tmp_path, apple=fake, apple_fetch_seconds=30.0)
    keys = harness.app.state.context.apple_keys
    real_get = keys.get

    def track_sign_in(*args, **kwargs):
        nonlocal calls
        with lock:
            calls += 1
            if calls == harness.config.apple_threads:
                at_capacity.set()
        return real_get(*args, **kwargs)

    monkeypatch.setattr(keys, 'get', track_sign_in)
    a = harness.account()
    with LiveServer(harness.app) as server, httpx.Client(base_url=server.url, timeout=30) as http:
        nonces = [issue_nonce(http) for _ in range(60)]
        bodies = [sign_in_body(fake.token(raw), raw) for raw in nonces]

        def go(body):
            with httpx.Client(base_url=server.url, timeout=30) as own:
                return own.post('/v1/auth/apple', json=body)

        with ThreadPoolExecutor(max_workers=len(bodies)) as pool:
            sign_ins = [pool.submit(go, body) for body in bodies]
            try:
                assert fetch_entered.wait(20) and at_capacity.wait(20)
                for _ in range(5):
                    assert http.get('/v1/me', headers=a.headers).status_code == 200
                data = b'during the outage'
                assert http.put('/v1/objects/' + journal_key(), content=data,
                                headers=put_headers(a, data)).status_code == 201
                assert http.head('/v1/objects/' + journal_key(),
                                 headers=a.headers).headers['x-recap-sha256'] == sha(data)
                assert http.get('/v1/objects', headers=a.headers).status_code == 200
                assert not any(request.done() for request in sign_ins)
            finally:
                release.set()
            for request in sign_ins:
                _unavailable(request.result(timeout=30))
    assert fake.fetches == 1
    assert counts(harness)[0] == 1  # only the account made directly


# -- The production fetch, against loopback servers. --------------------------------------------------------------------

class JwksServer:
    """A loopback HTTP server this test controls. `mode` picks the behaviour of every GET."""

    def __init__(self, body):
        self.body = body
        self.mode = 'ok'
        self.release = threading.Event()
        owner = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def do_GET(self):
                owner.handle(self)
        self.server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Handler)
        self.server.daemon_threads = True
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)

    @property
    def url(self):
        return self.url_for('127.0.0.1')

    def url_for(self, host):
        return f'http://{host}:{self.server.server_address[1]}/auth/keys'

    def __enter__(self):
        self.thread.start()
        return self

    def __exit__(self, *exc):
        self.release.set()
        self.server.shutdown()
        self.server.server_close()

    def _send(self, handler, status, body, **headers):
        handler.send_response(status)
        for name, value in {'Content-Type': 'application/json', 'Content-Length': str(len(body)), **headers}.items():
            handler.send_header(name, value)
        handler.end_headers()
        handler.wfile.write(body)

    def handle(self, handler):
        mode = self.mode
        if mode == 'ok':
            self._send(handler, 200, self.body)
        elif mode == '500':
            self._send(handler, 500, b'{}')
        elif mode == '302':
            self._send(handler, 302, b'', Location=self.url)
        elif mode == 'big':
            self._send(handler, 200, self.body[:-1] + b', "pad": "' + b'x' * (65 * KIB) + b'"}')
        elif mode == 'invalid-json':
            self._send(handler, 200, b'{"keys": [')
        elif mode == 'gzip-bomb':
            self._send(handler, 200, _bomb(), **{'Content-Encoding': 'gzip'})
        elif mode == 'nested-gzip':
            self._send(handler, 200, gzip.compress(_bomb()), **{'Content-Encoding': 'gzip, gzip'})
        elif mode == 'gzip-keys':  # the real key set, compressed: small, and valid once decoded
            self._send(handler, 200, gzip.compress(self.body), **{'Content-Encoding': 'gzip'})
        elif mode.startswith('encoding:'):
            self._send(handler, 200, self.body, **{'Content-Encoding': mode.split(':', 1)[1]})
        elif mode == 'chunked-big':  # no Content-Length: only the raw count stops it
            handler.send_response(200)
            handler.send_header('Transfer-Encoding', 'chunked')
            handler.end_headers()
            for _ in range(70):
                handler.wfile.write(b'400\r\n' + b'x' * KIB + b'\r\n')
            handler.wfile.write(b'0\r\n\r\n')
        elif mode == 'header-drip':  # the status line, then header bytes one at a time, never finishing in time
            handler.wfile.write(b'HTTP/1.1 200 OK\r\nX-Slow: ')
            handler.wfile.flush()
            for _ in range(2000):
                if self.release.wait(0.05):
                    return
                handler.wfile.write(b'a')
                handler.wfile.flush()
        elif mode == '100-continue':  # interim answers forever: httpcore keeps waiting for a final one
            for _ in range(2000):
                handler.wfile.write(b'HTTP/1.1 100 Continue\r\n\r\n')
                handler.wfile.flush()
                if self.release.wait(0.1):
                    return
        elif mode == 'never':
            self.release.wait(10)
        elif mode == 'drip':
            handler.send_response(200)
            handler.send_header('Content-Length', str(len(self.body)))
            handler.end_headers()
            for i in range(len(self.body)):
                if self.release.wait(0.05):
                    return
                handler.wfile.write(self.body[i:i + 1])
                handler.wfile.flush()


@lru_cache(maxsize=1)
def _bomb():
    """50 MiB of zeros, gzipped to about 50 KiB: under the 64 KiB cap compressed, far over it decoded."""
    return gzip.compress(bytes(50 * 1024 * KIB), compresslevel=9)


def _real_fetch_harness(root, url, *, timeout=LOOPBACK_WATCHDOG):
    harness = Harness(root, apple_jwks_url=url, apple_fetch_seconds=timeout)
    harness.app = create_app(harness.config, clock=harness.clock, free_bytes=harness.disk,
                             free_inodes=harness.disk.free_inodes, storage=harness.storage,
                             apple_fetch=apple.http_fetch)
    return harness


def test_http_fetch_works_and_refuses_everything_but_a_small_200(tmp_path):
    body = FakeApple().jwks_bytes()
    with JwksServer(body) as server:
        assert apple.http_fetch(server.url, timeout=LOOPBACK_WATCHDOG, max_bytes=64 * KIB) == body
        for mode in ('500', '302', 'big', 'gzip-bomb', 'never', 'drip'):
            server.mode = mode
            timeout = DEADLINE if mode in ('never', 'drip') else LOOPBACK_WATCHDOG
            with pytest.raises(apple.AppleUnavailable) as caught:
                apple.http_fetch(server.url, timeout=timeout, max_bytes=64 * KIB)
            assert str(caught.value) == '' and caught.value.__context__ is None, mode
        with pytest.raises(apple.AppleUnavailable):
            apple.http_fetch('http://127.0.0.1:1/auth/keys', timeout=0.5, max_bytes=64 * KIB)  # nobody listening


@pytest.mark.parametrize('mode', ['500', '302', 'big', 'invalid-json', 'gzip-bomb', 'never', 'drip'])
def test_a_bad_key_set_server_is_503_at_sign_in(tmp_path, mode):
    fake = FakeApple()
    with JwksServer(fake.jwks_bytes()) as server:
        server.mode = mode
        timeout = DEADLINE if mode in ('never', 'drip') else LOOPBACK_WATCHDOG
        harness = _real_fetch_harness(tmp_path, server.url, timeout=timeout)
        with harness.client() as client:
            _unavailable(_attempt(client, harness))
        assert counts(harness) == (0, 0, 0)


def test_a_sign_in_through_the_real_fetch(tmp_path):
    fake = FakeApple()
    with JwksServer(fake.jwks_bytes()) as server:
        harness = _real_fetch_harness(tmp_path, server.url)
        with harness.client() as client:
            answer = sign_in(client, harness)
            assert answer['created'] is True
            assert client.get('/v1/me', headers=bearer(answer['token'])).json()['writer'] is True


def test_the_fetch_ignores_proxy_settings_in_the_environment(tmp_path, monkeypatch):
    for name in ('HTTP_PROXY', 'HTTPS_PROXY', 'ALL_PROXY', 'http_proxy', 'https_proxy', 'all_proxy'):
        monkeypatch.setenv(name, 'http://127.0.0.1:9')  # a proxy that would refuse everything
    monkeypatch.delenv('NO_PROXY', raising=False)
    monkeypatch.delenv('no_proxy', raising=False)
    body = FakeApple().jwks_bytes()
    with JwksServer(body) as server:
        assert apple.http_fetch(server.url, timeout=LOOPBACK_WATCHDOG, max_bytes=64 * KIB) == body


# -- Fix 1: one deadline over the whole fetch, which ends the I/O and frees the lock. ------------------------------------

class TlsDripServer:
    """Accepts, reads the ClientHello, then sends a TLS record header announcing 16 KiB and drips its bytes one at a
    time, so the handshake never completes and no single read ever waits long."""

    def __init__(self):
        self.release = threading.Event()
        self.listener = socket.socket()
        self.listener.bind(('127.0.0.1', 0))
        self.listener.listen()
        self.thread = threading.Thread(target=self._serve, daemon=True)

    @property
    def url(self):
        return f'https://127.0.0.1:{self.listener.getsockname()[1]}/auth/keys'

    def _serve(self):
        while not self.release.is_set():
            try:
                connection, _ = self.listener.accept()
            except OSError:
                return
            threading.Thread(target=self._drip, args=(connection,), daemon=True).start()

    def _drip(self, connection):
        with connection:
            try:
                connection.recv(4096)
                connection.sendall(b'\x16\x03\x03\x40\x00')
                for _ in range(2000):
                    if self.release.wait(0.05):
                        return
                    connection.sendall(b'\x02')
            except OSError:
                return

    def __enter__(self):
        self.thread.start()
        return self

    def __exit__(self, *exc):
        self.release.set()
        self.listener.close()


class StalledDns:
    """`socket.getaddrinfo` for the made-up host `stall.invalid`: it blocks until released, or, once `resolve` is set,
    answers with loopback at once. Every other name goes to the real resolver (only loopback is ever asked)."""

    def __init__(self, monkeypatch):
        self.release = threading.Event()
        self.resolve = False
        self.calls = 0
        self.on_stuck = lambda: None
        real = socket.getaddrinfo

        def getaddrinfo(host, port, *args, **kwargs):
            if host in ('stall.invalid', b'stall.invalid'):
                self.calls += 1
                if not self.resolve:
                    self.on_stuck()
                    self.release.wait(30)
                return real('127.0.0.1', port, *args, **kwargs)
            return real(host, port, *args, **kwargs)
        monkeypatch.setattr(socket, 'getaddrinfo', getaddrinfo)

    def unblock(self):
        """Lets the blocked lookup return and later ones resolve, then waits until the resolver has no lookup left."""
        self.resolve = True
        self.release.set()
        deadline = time.monotonic() + 5
        while apple.RESOLVER.outstanding and time.monotonic() < deadline:
            time.sleep(0.01)
        assert apple.RESOLVER.outstanding == 0


class FetchDeadlines(list):
    """Each fetch's overall deadline, as `(seconds asked for, the real timeout scope)`. With `expire_when_stuck_in` set to
    a StalledDns, the first one passes once that lookup is stuck: a busy machine can take longer than DEADLINE just to
    get as far as the lookup, so until then the scope is only a hang guard."""
    expire_when_stuck_in = None

    def timeout(self, seconds):
        dns = self.expire_when_stuck_in
        if dns and not self:
            loop, scope = asyncio.get_running_loop(), asyncio.timeout(LOOPBACK_WATCHDOG)

            def expire():
                dns.on_stuck = lambda: None  # once, and keeps no reference to this loop
                loop.call_soon_threadsafe(scope.reschedule, loop.time())
            dns.on_stuck = expire
        else:
            scope = asyncio.timeout(seconds)
        self.append((seconds, scope))
        return scope


@pytest.fixture
def fetch_deadlines(monkeypatch):
    scopes = FetchDeadlines()
    # Observe the real timeout context in the fetch without replacing the event loop's clock
    # or instrumenting the HTTP transport's per-operation timeouts.
    # A plain namespace: a Mock would record call arguments, and keep the fetch's event loop alive.
    monkeypatch.setattr(apple, 'asyncio', SimpleNamespace(**{**vars(asyncio), 'timeout': scopes.timeout}))
    return scopes


def _expired_deadline(scopes):
    [(seconds, scope)] = scopes
    assert seconds == DEADLINE and scope.expired()


@pytest.mark.parametrize('mode', ['header-drip', '100-continue', 'never', 'drip'])
def test_the_deadline_ends_a_fetch_that_stalls_or_drips_at_any_stage(mode, fetch_deadlines):
    with JwksServer(FakeApple().jwks_bytes()) as server:
        server.mode = mode
        with pytest.raises(apple.AppleUnavailable):
            apple.http_fetch(server.url, timeout=DEADLINE, max_bytes=64 * KIB)
        _expired_deadline(fetch_deadlines)


def test_the_deadline_ends_a_tls_handshake_that_drips(fetch_deadlines):
    with TlsDripServer() as server:
        with pytest.raises(apple.AppleUnavailable):
            apple.http_fetch(server.url, timeout=DEADLINE, max_bytes=64 * KIB)
        _expired_deadline(fetch_deadlines)


def test_the_deadline_ends_a_dns_lookup_that_stalls(monkeypatch, fetch_deadlines):
    dns = fetch_deadlines.expire_when_stuck_in = StalledDns(monkeypatch)
    try:
        with JwksServer(FakeApple().jwks_bytes()) as server:
            with pytest.raises(apple.AppleUnavailable):
                apple.http_fetch(server.url_for('stall.invalid'), timeout=DEADLINE, max_bytes=64 * KIB)
            _expired_deadline(fetch_deadlines)
            assert dns.calls == 1
            dns.unblock()  # Fix 2: a retry while that lookup is still blocked is refused, so it is released first
            assert apple.http_fetch(server.url_for('stall.invalid'), timeout=LOOPBACK_WATCHDOG, max_bytes=64 * KIB)
            assert dns.calls == 2
    finally:
        dns.release.set()


@pytest.mark.parametrize('mode', ['header-drip', '100-continue', 'never', 'dns-stall'])
def test_a_stalled_fetch_answers_503_in_time_and_frees_the_lock_for_the_next_sign_in(
    tmp_path, monkeypatch, mode, fetch_deadlines
):
    dns = StalledDns(monkeypatch)
    if mode == 'dns-stall':
        fetch_deadlines.expire_when_stuck_in = dns
    try:
        with JwksServer(FakeApple().jwks_bytes()) as server:
            server.mode = 'ok' if mode == 'dns-stall' else mode
            url = server.url_for('stall.invalid') if mode == 'dns-stall' else server.url
            harness = _real_fetch_harness(tmp_path, url, timeout=DEADLINE)
            keys = harness.app.state.context.apple_keys
            with harness.client() as client:
                # Nonce issuance is a separate database request, not part of the
                # stalled key fetch's deadline. Prepare it and the signed fixture first.
                raw = issue_nonce(client)
                request = sign_in_body(harness.apple.token(raw), raw)
                _unavailable(client.post('/v1/auth/apple', json=request))
                _expired_deadline(fetch_deadlines)
                assert not keys._lock.locked(), 'the fetch must not keep the key-set lock'
                server.mode = 'ok'
                if mode == 'dns-stall':
                    dns.unblock()  # Fix 2: while the stuck lookup is outstanding, a retry is refused (tested below)
                harness.clock.advance(60 * SECOND_MS)  # the throttle allows the next attempt
                # Keep the same cache, lock and throttle. We're testing whether the retry works,
                # not whether a busy runner can serve a healthy loopback request in half a second.
                monkeypatch.setattr(keys, '_config', replace(harness.config, apple_fetch_seconds=LOOPBACK_WATCHDOG))
                raw = issue_nonce(client)
                request = sign_in_body(harness.apple.token(raw), raw)
                assert client.post('/v1/auth/apple', json=request).status_code == 200
                assert len(fetch_deadlines) == 2
                seconds, scope = fetch_deadlines[-1]
                assert seconds == LOOPBACK_WATCHDOG and not scope.expired()
    finally:
        dns.release.set()


def test_one_dns_lookup_at_most_is_outstanding_across_attempts(tmp_path, monkeypatch, fetch_deadlines):
    """Fix 2. The resolver is blocked; the first attempt times out. Past the throttle, retry after retry answers 503 at
    once without starting another lookup, and no closed loop is kept alive by the stuck one. Unblocked, the next attempt
    resolves and signs in."""
    dns = fetch_deadlines.expire_when_stuck_in = StalledDns(monkeypatch)
    loops = []
    failures = []
    real_new_loop = apple._new_loop
    real_run = apple._run_on_own_loop

    def tracking():
        loop = real_new_loop()
        loops.append(weakref.ref(loop))
        return loop
    monkeypatch.setattr(apple, '_new_loop', tracking)  # counts fetch attempts that reached the network code

    def observe_failure(coroutine):
        try:
            return real_run(coroutine)
        except (TimeoutError, apple.ResolverBusy) as error:
            failures.append(type(error))
            raise

    monkeypatch.setattr(apple, '_run_on_own_loop', observe_failure)
    try:
        with JwksServer(FakeApple().jwks_bytes()) as server:
            harness = _real_fetch_harness(tmp_path, server.url_for('stall.invalid'), timeout=DEADLINE)
            with harness.client() as client:
                _unavailable(_attempt(client, harness))
                _expired_deadline(fetch_deadlines)
                assert failures == [TimeoutError]
                assert apple.RESOLVER.outstanding == 1 and dns.calls == 1
                # A retry has no deadline to reach: it is refused at once. One that queued behind the stuck lookup
                # would run into this guard and fail below with TimeoutError instead of ResolverBusy.
                keys = harness.app.state.context.apple_keys
                monkeypatch.setattr(keys, '_config', replace(harness.config, apple_fetch_seconds=LOOPBACK_WATCHDOG))
                for _ in range(4):
                    harness.clock.advance(60 * SECOND_MS)
                    _unavailable(_attempt(client, harness))
                    assert apple.RESOLVER.outstanding == 1 and dns.calls == 1
                assert failures == [TimeoutError] + [apple.ResolverBusy] * 4  # refused, not four more timeouts
                assert len(loops) == 5
                _unavailable(_attempt(client, harness))  # within 60 s of that refused attempt: the throttle holds
                assert len(loops) == 5
                fetch_deadlines.clear()  # each recorded scope holds its task, and so its loop
                gc.collect()
                assert [ref for ref in loops if ref() is not None] == [], 'the stuck lookup must keep no loop alive'
                dns.unblock()
                harness.clock.advance(60 * SECOND_MS)
                answer = _attempt(client, harness)
                assert answer.status_code == 200, answer.text
                assert dns.calls == 2 and apple.RESOLVER.outstanding == 0
    finally:
        dns.release.set()


def test_a_numeric_host_needs_no_lookup_slot(monkeypatch, fetch_deadlines):
    """Loopback addresses resolve inline, even while a named lookup is stuck."""
    dns = fetch_deadlines.expire_when_stuck_in = StalledDns(monkeypatch)
    try:
        with JwksServer(FakeApple().jwks_bytes()) as server:
            with pytest.raises(apple.AppleUnavailable):
                apple.http_fetch(server.url_for('stall.invalid'), timeout=DEADLINE, max_bytes=64 * KIB)
            assert apple.RESOLVER.outstanding == 1
            assert apple.http_fetch(server.url, timeout=LOOPBACK_WATCHDOG, max_bytes=64 * KIB)
            dns.unblock()
    finally:
        dns.release.set()


def test_a_tls_stall_frees_the_lock(tmp_path, fetch_deadlines):
    with TlsDripServer() as server:
        config = Config(data_dir=tmp_path, apple_jwks_url=server.url, apple_fetch_seconds=DEADLINE)
        clock = type('Clock', (), {'now_ms': lambda self: 1})()
        keys = apple.AppleKeys(apple.http_fetch, clock, config)
        with pytest.raises(apple.AppleUnavailable):
            keys.get('fake-rsa-1')
        _expired_deadline(fetch_deadlines)
        assert not keys._lock.locked()
        with pytest.raises(apple.AppleUnavailable):
            keys.get('fake-rsa-1')
        _expired_deadline(fetch_deadlines)  # throttled without another fetch


# -- Fix 2: an identity-only body, read raw, never decompressed. --------------------------------------------------------

@pytest.mark.parametrize('mode', ['gzip-bomb', 'nested-gzip', 'gzip-keys', 'encoding:deflate', 'encoding:br',
                                  'encoding:gzip, identity', 'encoding:', 'encoding:zstd'])
def test_a_compressed_body_is_refused_without_being_decoded(monkeypatch, mode):
    decompressors = []
    real = zlib.decompressobj

    def spy(*args, **kwargs):
        decompressors.append(args)
        return real(*args, **kwargs)
    monkeypatch.setattr(zlib, 'decompressobj', spy)
    _bomb()  # built before measuring
    with JwksServer(FakeApple().jwks_bytes()) as server:
        server.mode = mode
        tracemalloc.start()
        try:
            with pytest.raises(apple.AppleUnavailable):
                apple.http_fetch(server.url, timeout=2.0, max_bytes=64 * KIB)
            _, peak = tracemalloc.get_traced_memory()
        finally:
            tracemalloc.stop()
    assert decompressors == [], 'nothing may be decompressed'
    assert peak < 8 * 1024 * KIB, peak  # decoding the bomb would need 50 MiB


@pytest.mark.parametrize('mode', ['encoding:identity', 'encoding:Identity', 'ok'])
def test_an_identity_body_is_accepted(mode):
    body = FakeApple().jwks_bytes()
    with JwksServer(body) as server:
        server.mode = mode
        assert apple.http_fetch(server.url, timeout=LOOPBACK_WATCHDOG, max_bytes=64 * KIB) == body


def test_a_body_with_no_length_is_stopped_by_its_raw_size():
    with JwksServer(FakeApple().jwks_bytes()) as server:
        server.mode = 'chunked-big'
        with pytest.raises(apple.AppleUnavailable):
            apple.http_fetch(server.url, timeout=2.0, max_bytes=64 * KIB)
