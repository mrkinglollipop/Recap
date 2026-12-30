"""Sign in with Apple's identity token (addendum 3.1 "On the server", steps 1 to 5), Apple's signing keys, and the hook
for SV4's code exchange.

The verifier is written here, on `cryptography` alone (no JWT library, addendum 4.1).

**The checks.** `verify_identity_token` refuses everything that can be refused from the token alone before it asks for a
key, so a garbage token never causes a fetch: its size and shape, strict base64url parts, strict JSON objects, a header
naming no key source of its own (`jku`, `jwk`, `x5u`, `x5c`, `x5t`, `crit`), an `alg` in {RS256, ES256}, then the
claims: `iss`, `aud` (a string, never an array), `exp`, `iat`, `sub` and `nonce`. Then the key is chosen by `kid`
alone, its own `alg` must equal the header's, and the signature must verify. Every refusal is the one `Refused`, which
carries no text; any other exception inside becomes that refusal too. Only `AppleUnavailable` passes through.

**The keys.** `AppleKeys` caches Apple's key set. Nothing is fetched at startup. A set is used while younger than
`apple_jwks_max_age_ms`; older, it is fetched again before use, and a failed fetch is never answered from the old set
(fail closed). An unknown `kid` refetches once. No fetch of any kind happens within `apple_jwks_refetch_ms` of the last
attempt, successful or not, so made-up kids or an outage cannot make the server hammer Apple.

**What is never kept.** `email`, `email_verified`, `is_private_email`, `real_user_status`, `nonce_supported` and every
other claim are ignored. Nothing here logs, and nothing here touches the database: callers run it in a worker thread,
never inside a write transaction, so no network call ever holds the write lock.
"""
import asyncio
import base64
import binascii
import hmac
import ipaddress
import json
import logging
import queue
import re
import socket
import threading
import weakref
from dataclasses import dataclass, field

import httpx
from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.asymmetric import ec, padding, rsa
from cryptography.hazmat.primitives.asymmetric.utils import encode_dss_signature

from . import tokens

# httpx logs every URL at INFO.
logging.getLogger('httpx').setLevel(logging.WARNING)
logging.getLogger('httpcore').setLevel(logging.WARNING)

TOKEN_MAX = 2048  # Characters. Real identity tokens are about 1,000; a larger one could not fit the 4 KiB body anyway.
ALGORITHMS = {'RS256': 'RSA', 'ES256': 'EC'}  # Exact and case-sensitive: `none`, `HS*` and the rest cannot pass.
# The key is chosen by `kid` alone, never from the token, and no extension is understood.
FORBIDDEN_HEADER = frozenset({'crit', 'jku', 'jwk', 'x5u', 'x5c', 'x5t', 'x5t#S256'})
KEYS_MAX = 20
KID_MAX = 255
SUB_MAX = 255
RSA_MIN_BITS = 2048
ES256_SIGNATURE = 64  # Raw r || s, 32 bytes each.
_BASE64URL = re.compile(r'[A-Za-z0-9_-]+\Z')


class Refused(Exception):
    """The token is not accepted. It carries no text, so nothing from the token can reach a log."""


class AppleUnavailable(Exception):
    """Apple's keys could not be had. It carries no text from any response."""


@dataclass(frozen=True)
class Identity:
    """What a verified token gives: the `sub` only. Kept out of `repr`, so it cannot reach a log by accident."""
    sub: str = field(repr=False)


@dataclass(frozen=True)
class Jwk:
    kid: str
    alg: str
    key: object = field(repr=False)


def nonce_claim_for(raw_nonce):
    """What the token's `nonce` claim must equal for the raw nonce the server issued: the lowercase hex SHA-256 of its
    ASCII bytes, the same value stored as `apple_nonce.nonce_hash` (addendum 3.1: the phone puts SHA-256(nonce) in the
    request). This is the only place that says so.

    **Not verified:** whether Apple passes the hashed value through unchanged, and in which text form (lowercase hex, or
    something else). K1's device check records it; if it differs, this one line changes."""
    return tokens.hash_token(raw_nonce)


# -- Strict decoding. ---------------------------------------------------------------------------------------------------

def decoded(value):
    """Strict base64url: no padding, no characters the standard decoder would skip, and only
    the one canonical spelling. None when it is not."""
    if not isinstance(value, str) or not _BASE64URL.fullmatch(value):
        return None
    try:
        raw = base64.urlsafe_b64decode(value + '=' * (-len(value) % 4))
    except (ValueError, binascii.Error):
        return None
    return raw if base64.urlsafe_b64encode(raw).rstrip(b'=').decode() == value else None


def _pairs(items):
    found = {}
    for key, value in items:
        if key in found:
            raise ValueError('duplicate key')
        found[key] = value
    return found


def _no_constant(_name):
    raise ValueError('NaN and Infinity are not JSON')


def strict_json(raw):
    """Strict UTF-8 and JSON with no duplicate keys and no NaN or Infinity. Raises ValueError (or RecursionError for
    deep nesting) otherwise; callers turn any of these into one refusal."""
    text = raw.decode('utf-8') if isinstance(raw, (bytes, bytearray)) else raw
    return json.loads(text, object_pairs_hook=_pairs, parse_constant=_no_constant)


def _uint(value):
    raw = decoded(value)
    if raw is None:
        raise ValueError('not base64url')
    return int.from_bytes(raw, 'big')


# -- Apple's key set. ---------------------------------------------------------------------------------------------------

def _usable(entry):
    """A Jwk for a key that may verify Apple tokens, or None. RSA with RS256 and at least 2048 bits, or EC P-256 with
    ES256; a `kid`; `use` absent or `sig`."""
    if not isinstance(entry, dict):
        return None
    kid, alg, kty = entry.get('kid'), entry.get('alg'), entry.get('kty')
    if not isinstance(kid, str) or not 0 < len(kid) <= KID_MAX or entry.get('use', 'sig') != 'sig':
        return None
    try:
        if (kty, alg) == ('RSA', 'RS256'):
            key = rsa.RSAPublicNumbers(_uint(entry.get('e')), _uint(entry.get('n'))).public_key()
            if key.key_size < RSA_MIN_BITS:
                return None
        elif (kty, alg) == ('EC', 'ES256') and entry.get('crv') == 'P-256':
            x, y = decoded(entry.get('x')), decoded(entry.get('y'))
            if x is None or y is None or len(x) != 32 or len(y) != 32:
                return None
            key = ec.EllipticCurvePublicNumbers(int.from_bytes(x, 'big'), int.from_bytes(y, 'big'),
                                                ec.SECP256R1()).public_key()
        else:
            return None
    except Exception:  # noqa: BLE001 - a key that will not load is simply not usable
        return None
    return Jwk(kid, alg, key)


def parse_key_set(body, max_bytes):
    """{kid: Jwk} from the key set's bytes. A kid that appears twice is dropped. Raises ValueError for anything that is
    not a usable set: too large, not strict JSON, more than 20 keys, or no usable key at all."""
    if len(body) > max_bytes:
        raise ValueError('too large')
    document = strict_json(body)
    entries = document.get('keys') if isinstance(document, dict) else None
    if not isinstance(entries, list) or len(entries) > KEYS_MAX:
        raise ValueError('not a key set')
    found, seen = {}, set()
    for entry in entries:
        kid = entry.get('kid') if isinstance(entry, dict) else None
        if isinstance(kid, str) and kid in seen:
            found.pop(kid, None)
            continue
        if isinstance(kid, str):
            seen.add(kid)
        jwk = _usable(entry)
        if jwk is not None:
            found[jwk.kid] = jwk
    if not found:
        raise ValueError('no usable key')
    return found


IDENTITY = 'identity'


def _identity_only(response):
    """True when the body comes as sent: no Content-Encoding, or only `identity`. The request asks for identity, so
    anything else is refused before a byte of the body is read, and nothing is ever decompressed."""
    return all(value.strip().lower() == IDENTITY for value in response.headers.get_list('content-encoding'))


async def _fetch_within(url, timeout, max_bytes):
    """The body, or None. One deadline covers the whole call: the DNS lookup, the connection, the TLS handshake, the
    status line and headers (however slowly they drip, and however many 1xx answers come first) and the body. When it
    passes, the task is cancelled, which closes the socket; httpcore starts TLS with `standard_compatible=False`, so
    closing never waits on the peer."""
    async with asyncio.timeout(timeout):
        async with httpx.AsyncClient(follow_redirects=False, trust_env=False, timeout=timeout) as client:
            request = client.build_request('GET', url, headers={'Accept': 'application/json',
                                                                 'Accept-Encoding': IDENTITY})
            response = await client.send(request, stream=True)
            try:
                if response.status_code != 200 or not _identity_only(response):
                    return None
                declared = response.headers.get('content-length')
                if declared is not None and (not declared.strip().isdigit() or int(declared) > max_bytes):
                    return None
                collected = bytearray()
                # Raw bytes as they arrive, each piece at most one socket read (64 KiB in httpcore), never decoded.
                async for piece in response.aiter_raw():
                    collected += piece
                    if len(collected) > max_bytes:
                        return None
                return bytes(collected)
            finally:
                await response.aclose()


class ResolverBusy(Exception):
    """A native lookup from an earlier attempt has not returned yet, so this attempt starts none."""


class Resolver:
    """The one place a host name is resolved for the key-set fetch: one long-lived daemon thread, fed by a queue, and at
    most one native `getaddrinfo` outstanding across all attempts. CPython cannot interrupt a lookup, so one that is
    still running when an attempt's deadline passes keeps its slot until the native call really returns; while it is
    outstanding, a new lookup is refused at once (ResolverBusy) instead of starting a second thread or queuing behind
    it. The thread holds no strong reference to the event loop that asked: the answer goes back through a weak
    reference to that loop's waiting future, so a closed loop is never kept alive by a stuck lookup. The thread is a
    daemon, so a stuck lookup never delays the process's exit."""

    def __init__(self):
        self._lock = threading.Lock()
        self._outstanding = 0
        self._calls = queue.SimpleQueue()
        self._thread = None

    @property
    def outstanding(self):
        """Native lookups submitted and not yet returned: 0 or 1."""
        with self._lock:
            return self._outstanding

    def _work(self):
        while True:
            args, deliver = self._calls.get()
            outcome, failure = None, None
            try:
                outcome = socket.getaddrinfo(*args)
            except BaseException as error:  # noqa: BLE001 - handed to the waiting side, if any is left
                failure = error
            finally:
                with self._lock:
                    self._outstanding -= 1
            deliver(outcome, failure)
            del deliver, outcome, failure

    def _submit(self, args, deliver):
        with self._lock:
            if self._outstanding:
                raise ResolverBusy()
            self._outstanding += 1
            if self._thread is None:
                self._thread = threading.Thread(target=self._work, name='apple-dns', daemon=True)
                self._thread.start()
        self._calls.put((args, deliver))

    async def resolve(self, host, port, family, type_, proto, flags):
        if isinstance(host, bytes):
            host = host.decode('ascii')
        try:
            ipaddress.ip_address(host)
        except ValueError:
            pass
        else:  # A numeric host needs no lookup and cannot block.
            return socket.getaddrinfo(host, port, family, type_, proto, flags | socket.AI_NUMERICHOST)
        loop = asyncio.get_running_loop()
        waiter = loop.create_future()
        weak_waiter = weakref.ref(waiter)
        del loop

        def deliver(outcome, failure):
            found = weak_waiter()
            if found is None:
                return
            try:
                found.get_loop().call_soon_threadsafe(_settle, found, outcome, failure)
            except RuntimeError:  # the loop has closed
                pass
        self._submit((host, port, family, type_, proto, flags), deliver)
        return await waiter


def _settle(waiter, outcome, failure):
    if waiter.done():
        return
    if failure is not None:
        waiter.set_exception(failure)
    else:
        waiter.set_result(outcome)


RESOLVER = Resolver()


class _ResolvingLoop(asyncio.SelectorEventLoop):
    """A private loop whose lookups go to RESOLVER, never to the loop's own executor."""

    async def getaddrinfo(self, host, port, *, family=0, type=0, proto=0, flags=0):  # noqa: A002 - asyncio's names
        return await RESOLVER.resolve(host, port, family, type, proto, flags)


def _new_loop():
    return _ResolvingLoop()


def _run_on_own_loop(coroutine):
    """Runs the coroutine on a private event loop in the calling thread (a worker thread; never the server's loop).
    Host names are resolved by RESOLVER (one outstanding native lookup at most), so nothing of this loop outlives the
    call: closing it leaves no executor work behind."""
    loop = _new_loop()
    try:
        return loop.run_until_complete(coroutine)
    finally:
        try:
            pending = asyncio.all_tasks(loop)
            for task in pending:
                task.cancel()
            if pending:
                loop.run_until_complete(asyncio.gather(*pending, return_exceptions=True))
            loop.run_until_complete(loop.shutdown_asyncgens())
        finally:
            loop.close()


def http_fetch(url, *, timeout, max_bytes):
    """The production fetch: one GET, no redirects, no proxy from the environment, certificates verified. `timeout` is
    a deadline for the whole call, from the DNS lookup to the last body byte, and it ends the network I/O when it
    passes (httpx's own timeouts apply per read, so a peer that drips bytes would never trip them). Only a 200 with no
    content encoding (or `identity`) is accepted, read raw and refused past `max_bytes`, so nothing is ever
    decompressed. A lookup still outstanding from an earlier attempt makes this one fail at once (Resolver). Anything
    else raises AppleUnavailable with no text from the response."""
    body = None
    try:
        body = _run_on_own_loop(_fetch_within(url, timeout, max_bytes))
    except Exception:  # noqa: BLE001 - every failure is the one answer, outside this handler
        body = None
    if body is None:
        raise AppleUnavailable()
    return body


class AppleKeys:
    """Apple's key set, cached in this process (one worker, addendum 4.1). `fetch(url, *, timeout, max_bytes) -> bytes`
    is the network seam. A `threading.Lock` makes parallel sign-ins fetch once; waiting for it is bounded by
    `apple_fetch_seconds` plus a second, after which the waiter answers AppleUnavailable."""

    def __init__(self, fetch, clock, config):
        self._fetch = fetch
        self._clock = clock
        self._config = config
        self._lock = threading.Lock()
        self._state = (None, None)  # (keys, fetched_at), replaced whole, so a read without the lock sees one pair.
        self._attempted_at = None

    def _fresh(self, state, now):
        keys, fetched_at = state
        return keys is not None and 0 <= now - fetched_at < self._config.apple_jwks_max_age_ms

    def _may_fetch(self, now):
        last = self._attempted_at
        return last is None or not 0 <= now - last < self._config.apple_jwks_refetch_ms

    def _refresh(self, now):
        """One attempt. The attempt is recorded whatever happens, so the throttle covers failures too."""
        self._attempted_at = now
        config = self._config
        keys = None
        try:
            body = self._fetch(config.apple_jwks_url, timeout=config.apple_fetch_seconds,
                               max_bytes=config.apple_jwks_max_bytes)
            keys = parse_key_set(body, config.apple_jwks_max_bytes)
        except Exception:  # noqa: BLE001 - a failed fetch, whatever the reason
            keys = None
        if keys is None:
            raise AppleUnavailable()
        self._state = (keys, now)
        return keys

    def get(self, kid):
        """The usable key named `kid`, or None (the token is refused). Raises AppleUnavailable when a usable set cannot
        be had: a stale or empty cache whose fetch failed or is not allowed yet, or a lock wait that ran out."""
        state = self._state
        if self._fresh(state, self._clock.now_ms()) and kid in state[0]:
            return state[0][kid]
        if not self._lock.acquire(timeout=self._config.apple_fetch_seconds + 1):
            raise AppleUnavailable()
        try:
            now = self._clock.now_ms()
            state = self._state  # Again, under the lock: another thread may have fetched meanwhile.
            if self._fresh(state, now):
                keys = state[0]
                if kid in keys:
                    return keys[kid]
                if not self._may_fetch(now):
                    return None  # An unknown kid, with a fresh set and no fetch allowed yet.
                return self._refresh(now).get(kid)
            if not self._may_fetch(now):
                raise AppleUnavailable()
            return self._refresh(now).get(kid)
        finally:
            self._lock.release()


# -- The identity token. ------------------------------------------------------------------------------------------------

def _refuse():
    raise Refused()


def _int_claim(claims, name):
    value = claims.get(name)
    if type(value) is not int:  # A bool is an int to isinstance; it is refused here.
        _refuse()
    return value


def _check_claims(claims, raw_nonce, *, audience, now_ms, config, check_nonce=True):
    issuer = claims.get('iss')
    if not isinstance(issuer, str) or issuer != config.apple_issuer:
        _refuse()
    aud = claims.get('aud')
    if not isinstance(aud, str) or aud != audience:  # An array is refused, even one holding the audience.
        _refuse()
    if _int_claim(claims, 'exp') * 1000 <= now_ms:
        _refuse()
    issued_ms = _int_claim(claims, 'iat') * 1000
    if now_ms - issued_ms > config.apple_token_max_age_ms or issued_ms - now_ms > config.apple_clock_skew_ms:
        _refuse()
    sub = claims.get('sub')
    if not isinstance(sub, str) or not 0 < len(sub) <= SUB_MAX:
        _refuse()
    if not check_nonce:
        return sub
    nonce = claims.get('nonce')
    if not isinstance(nonce, str) or not tokens.well_formed(raw_nonce):
        _refuse()
    # Bytes, not str: compare_digest raises TypeError for a non-ASCII str, which would be a 500.
    if not hmac.compare_digest(nonce.encode('utf-8'), nonce_claim_for(raw_nonce).encode('utf-8')):
        _refuse()
    return sub


def _check_signature(jwk, alg, signing_input, signature):
    if alg == 'RS256':
        if jwk.key.key_size < RSA_MIN_BITS:
            _refuse()
        jwk.key.verify(signature, signing_input, padding.PKCS1v15(), hashes.SHA256())
    else:
        if len(signature) != ES256_SIGNATURE or not isinstance(jwk.key.curve, ec.SECP256R1):
            _refuse()
        der = encode_dss_signature(int.from_bytes(signature[:32], 'big'), int.from_bytes(signature[32:], 'big'))
        jwk.key.verify(der, signing_input, ec.ECDSA(hashes.SHA256()))


def _verify(token, raw_nonce, *, keys, audience, now_ms, config, check_nonce=True):
    if not isinstance(token, str) or not 0 < len(token) <= TOKEN_MAX:
        _refuse()
    parts = token.split('.')
    if len(parts) != 3:
        _refuse()
    raw = [decoded(part) for part in parts]
    if any(piece is None for piece in raw):
        _refuse()
    header, claims = strict_json(raw[0]), strict_json(raw[1])
    if not isinstance(header, dict) or not isinstance(claims, dict) or FORBIDDEN_HEADER & header.keys():
        _refuse()
    kid, alg = header.get('kid'), header.get('alg')
    if not isinstance(kid, str) or not isinstance(alg, str) or alg not in ALGORITHMS:
        _refuse()
    sub = _check_claims(claims, raw_nonce, audience=audience, now_ms=now_ms, config=config, check_nonce=check_nonce)
    # Only now, with nothing left to refuse from the token alone, is a key asked for.
    jwk = keys.get(kid)
    if jwk is None or jwk.alg != alg:
        _refuse()
    _check_signature(jwk, alg, (parts[0] + '.' + parts[1]).encode('ascii'), raw[2])
    return Identity(sub)


def verify_identity_token(token, raw_nonce, *, keys, audience, now_ms, config):
    """Identity(sub) for a token that passes 3.1 steps 1 to 5 for this raw nonce, or Refused. AppleUnavailable when
    Apple's keys cannot be had. Does no database work. Any other exception (ValueError, UnicodeError, RecursionError,
    TypeError, InvalidSignature, UnsupportedAlgorithm, ...) is the same refusal, raised outside the handler so it
    carries no trace of the original."""
    unavailable = False
    try:
        return _verify(token, raw_nonce, keys=keys, audience=audience, now_ms=now_ms, config=config)
    except AppleUnavailable:
        unavailable = True
    except Exception:  # noqa: BLE001 - every refusal is one answer
        pass
    if unavailable:
        raise AppleUnavailable()
    raise Refused()


def _encoded(value):
    raw = json.dumps(value, separators=(',', ':')).encode() if isinstance(value, dict) else value
    return base64.urlsafe_b64encode(raw).rstrip(b'=').decode()


def client_secret(config, *, now_ms):
    from cryptography.hazmat.primitives.serialization import load_pem_private_key
    from cryptography.hazmat.primitives.asymmetric.utils import decode_dss_signature
    from .server_keys import private_bytes
    if not config.apple_private_key_file or not config.apple_key_id or not config.apple_team_id:
        raise AppleUnavailable()
    key = load_pem_private_key(private_bytes(config.apple_private_key_file), password=None)
    if not isinstance(key, ec.EllipticCurvePrivateKey) or not isinstance(key.curve, ec.SECP256R1):
        raise AppleUnavailable()
    first = _encoded({'alg': 'ES256', 'kid': config.apple_key_id})
    second = _encoded({'iss': config.apple_team_id, 'iat': now_ms // 1000,
                       'exp': now_ms // 1000 + 300, 'aud': config.apple_issuer, 'sub': config.apple_audience})
    signed = (first + '.' + second).encode()
    r, s = decode_dss_signature(key.sign(signed, ec.ECDSA(hashes.SHA256())))
    return first + '.' + second + '.' + _encoded(r.to_bytes(32, 'big') + s.to_bytes(32, 'big'))


async def _post_within(url, data, timeout, max_bytes):
    async with asyncio.timeout(timeout):
        async with httpx.AsyncClient(follow_redirects=False, trust_env=False, timeout=timeout) as client:
            request = client.build_request('POST', url, data=data,
                headers={'Accept': 'application/json', 'Accept-Encoding': IDENTITY})
            response = await client.send(request, stream=True)
            try:
                if not _identity_only(response):
                    raise AppleUnavailable()
                collected = bytearray()
                async for piece in response.aiter_raw():
                    collected += piece
                    if len(collected) > max_bytes:
                        raise AppleUnavailable()
                return response.status_code, bytes(collected)
            finally:
                await response.aclose()


def http_post(url, *, data, timeout, max_bytes):
    """The POST seam: a total deadline, bounded raw body, no redirects, same resolver as JWKS."""
    try:
        return _run_on_own_loop(_post_within(url, data, timeout, max_bytes))
    except Exception:
        pass
    raise AppleUnavailable()


def exchange_code(code, *, sub, config, post=None, now_ms=None, keys=None):
    """Return a refresh token, without storing it; callers seal it after checking identity ownership again."""
    from .clock import SYSTEM
    keys = keys or AppleKeys(http_fetch, SYSTEM, config)
    now_ms = SYSTEM.now_ms() if now_ms is None else now_ms
    try:
        status, body = (post or http_post)(config.apple_token_url, data={
            'client_id': config.apple_audience, 'client_secret': client_secret(config, now_ms=now_ms),
            'code': code, 'grant_type': 'authorization_code'},
            timeout=config.apple_fetch_seconds, max_bytes=16 * 1024)
        doc = strict_json(body) if status == 200 and len(body) <= 16 * 1024 else {}
        token = doc.get('refresh_token')
        if isinstance(token, str) and 0 < len(token.encode()) <= 3500:
            # A code from a different Apple authorization must never revoke somebody else's consent.
            identity = _verify(doc.get('id_token'), None, keys=keys, audience=config.apple_audience,
                               now_ms=now_ms, config=config, check_nonce=False)
            if identity.sub == sub:
                return token
    except Exception:
        pass
    raise AppleUnavailable()


def revoke(token, *, config, post=None, now_ms):
    try:
        status, _ = (post or http_post)(config.apple_revoke_url, data={
            'client_id': config.apple_audience, 'client_secret': client_secret(config, now_ms=now_ms),
            'token': token, 'token_type_hint': 'refresh_token'},
            timeout=config.apple_fetch_seconds, max_bytes=16 * 1024)
        return status == 200
    except Exception:
        return False


def verify_notification(token, *, keys, config, now_ms):
    """Apple documents an events object; older senders encode it as JSON text. Top-level exp and sub may be absent."""
    try:
        if not isinstance(token, str) or not 0 < len(token) <= TOKEN_MAX:
            _refuse()
        parts = token.split('.')
        if len(parts) != 3:
            _refuse()
        raw = [decoded(p) for p in parts]
        if any(p is None for p in raw):
            _refuse()
        header, claims = strict_json(raw[0]), strict_json(raw[1])
        if not isinstance(header, dict) or not isinstance(claims, dict) or FORBIDDEN_HEADER & header.keys():
            _refuse()
        kid, alg = header.get('kid'), header.get('alg')
        if not isinstance(kid, str) or alg not in ALGORITHMS:
            _refuse()
        if claims.get('iss') != config.apple_issuer or claims.get('aud') != config.apple_audience:
            _refuse()
        issued = _int_claim(claims, 'iat') * 1000
        if issued > now_ms + config.apple_clock_skew_ms or issued < now_ms - 8 * 86400000:
            _refuse()
        if 'exp' in claims and _int_claim(claims, 'exp') * 1000 <= now_ms:
            _refuse()
        jti = claims.get('jti')
        event = claims.get('events')
        if isinstance(event, str):
            event = strict_json(event)
        if (not isinstance(jti, str) or not 0 < len(jti) <= 255 or not isinstance(event, dict)
                or event.get('type') not in ('consent-revoked', 'account-deleted', 'email-enabled', 'email-disabled')
                or not isinstance(event.get('sub'), str) or not 0 < len(event['sub']) <= SUB_MAX):
            _refuse()
        jwk = keys.get(kid)
        if jwk is None or jwk.alg != alg:
            _refuse()
        _check_signature(jwk, alg, (parts[0] + '.' + parts[1]).encode('ascii'), raw[2])
        return jti, event
    except AppleUnavailable:
        raise
    except Exception:
        pass
    raise Refused()
