"""First-recap request envelopes. The phone supplies the exact body and Authorization for each call.

An envelope is a four-byte big-endian metadata length, a JSON metadata object and the original
provider body bytes. Neither the API nor the sender interprets or re-encodes the body.
"""
import asyncio
import hashlib
import json
import re
import secrets
import struct
from dataclasses import dataclass, field, replace

import httpx

from .. import db
from ..config import ANTHROPIC_BATCH_CREATE, DAY_MS, FIRST_RECAP_ENDPOINTS as ENDPOINTS
from ..errors import Failure, conflict, invalid, not_found
from . import keys, store

PREFIX = '/v1/processing/first-recaps'
PART_UPLOAD = re.compile(rf'{PREFIX}/[^/]+/requests/[^/]+\Z')
MAX_METADATA = 8192
MAX_ENVELOPE = 16 * 1024 * 1024
# A request part (up to 16 MiB with photos) may take this long in all while its bytes keep arriving.
PART_SECONDS = 15 * 60.0
MAX_REPLY = 768 * 1024  # A base64 reply and its metadata must fit the 1 MiB result envelope.
MAX_PARTS = 64
DRAFT_AGE_MS = 60 * 60_000
MAX_QUEUE_AGE_MS = 3 * DAY_MS
DIRECTORY = 'first-recap-requests'
_NAMED_PROVIDERS = {'anthropic', 'openai', 'google'}
_RETAINED_HEADERS = ('retry-after', 'x-request-id', 'request-id', 'x-generation-id')


class SendUnconfirmed(Exception):
    """The provider may have received the request. Never retry automatically."""


class NotSent(Exception):
    """Connection setup failed before a provider request could be written."""


@dataclass(frozen=True)
class Prepared:
    provider: str
    endpoint: str
    account: str | None
    headers: dict = field(repr=False)
    body: bytes = field(repr=False)
    alternates: tuple = field(default=(), repr=False)

    def for_attempt(self, index):
        if index == 0:
            return self
        account, headers = self.alternates[index - 1]
        return replace(self, account=account, headers=headers)


@dataclass(frozen=True)
class Reply:
    status: int
    headers: dict = field(repr=False)
    body: bytes = field(repr=False)


_TEXT_BLOCKS = frozenset({'text', 'input_text', 'output_text'})
_IMAGE_KEYS = frozenset({'image_url', 'inline_data', 'inlineData', 'file_data', 'fileData'})


def _text(value):
    """A message's content as the app writes it: a string, or text blocks only."""
    if isinstance(value, str):
        return True
    return isinstance(value, list) and all(
        isinstance(block, dict) and isinstance(block.get('type'), str) and block['type'] in _TEXT_BLOCKS
        and isinstance(block.get('text'), str) and set(block) <= {'type', 'text', 'cache_control'} for block in value)


def _messages(value):
    return isinstance(value, list) and all(
        isinstance(m, dict) and set(m) <= {'role', 'content', 'type', 'name'} and m.get('type', 'message') == 'message'
        and isinstance(m.get('role'), str) and _text(m.get('content')) for m in value)


def _parts(value):
    return isinstance(value, list) and all(isinstance(p, dict) and set(p) == {'text'} and isinstance(p['text'], str) for p in value)


def _contents(value):
    return isinstance(value, list) and all(
        isinstance(c, dict) and set(c) <= {'role', 'parts'} and _parts(c.get('parts')) for c in value)


def _no_attachment(document):
    """No key or string anywhere that carries a picture or file (a second line behind the allow-list)."""
    pending = [document]
    while pending:
        value = pending.pop()
        if isinstance(value, dict):
            if not _IMAGE_KEYS.isdisjoint(value):
                return False
            pending.extend(value.values())
        elif isinstance(value, list):
            pending.extend(value)
        elif isinstance(value, str) and value[:11].lower() in ('data:image/', 'data:applic'):
            return False
    return True


def _request(document):
    if not isinstance(document, dict):
        return False
    if 'requests' in document:  # Anthropic Message Batches create: every member is a text request.
        members = document['requests']
        return (set(document) == {'requests'} and isinstance(members, list) and bool(members)
                and all(isinstance(m, dict) and set(m) <= {'custom_id', 'params'} and _request(m.get('params')) for m in members))
    checks = {
        'system': lambda v: _text(v),
        'instructions': lambda v: isinstance(v, str),
        'messages': _messages,
        'input': lambda v: isinstance(v, str) or _messages(v),
        'contents': _contents,
        'system_instruction': lambda v: isinstance(v, dict) and set(v) == {'parts'} and _parts(v['parts']),
        'systemInstruction': lambda v: isinstance(v, dict) and set(v) == {'parts'} and _parts(v['parts']),
    }
    return all(check(document[key]) for key, check in checks.items() if key in document)


def _unique(pairs):
    document = dict(pairs)
    if len(document) != len(pairs):
        raise ValueError('duplicate key')
    return document


def transcript_only(body):
    """True only for a provider request in the text shapes the app writes: Anthropic Messages (and each Message
    Batches member), OpenAI/OpenRouter/Google-compatible chat, OpenAI/xAI Responses and Gemini contents, whose
    message content is strings or text blocks, with no picture or file anywhere. Anything else, including JSON
    that can't be read, is refused. The server writes recaps from transcripts only."""
    try:
        # A repeated key is refused: this check and the provider could otherwise read different values.
        document = json.loads(body, object_pairs_hook=_unique)
    except (ValueError, UnicodeDecodeError, RecursionError):
        return False
    try:
        return _request(document) and _no_attachment(document)
    except RecursionError:
        return False


def parse(envelope, *, include_body=True):
    if len(envelope) > MAX_ENVELOPE:
        raise Failure(413, 'too-large')
    if len(envelope) < 5:
        raise invalid('request')
    (size,) = struct.unpack_from('>I', envelope)
    if not 0 < size <= MAX_METADATA or len(envelope) <= size + 4:
        raise invalid('request')
    try:
        meta = json.loads(envelope[4:4 + size])
    except (ValueError, UnicodeError):
        raise invalid('request') from None
    required = {'provider', 'endpoint', 'account', 'headers'}
    if not isinstance(meta, dict) or not required <= meta.keys() <= (required | {'alternates'}):
        raise invalid('request')
    provider, endpoint, account, headers = (meta[k] for k in ('provider', 'endpoint', 'account', 'headers'))
    if not isinstance(provider, str) or not _allowed_endpoint(provider, endpoint):
        raise invalid('endpoint')
    is_batch = endpoint == ANTHROPIC_BATCH_CREATE
    if is_batch and account is None:
        raise invalid('account')
    if account is not None:
        _check_account(account)
    _check_headers(provider, headers, is_batch=is_batch)
    alternates = []
    if 'alternates' in meta:
        raw = meta['alternates']
        if is_batch or provider not in _NAMED_PROVIDERS or account is None or not isinstance(raw, list) or not raw:
            raise invalid('accounts')
        seen = {account}
        for alternate in raw:
            if not isinstance(alternate, dict) or alternate.keys() != {'account', 'headers'}:
                raise invalid('accounts')
            name, wire_headers = alternate['account'], alternate['headers']
            _check_account(name)
            if name in seen:
                raise invalid('accounts')
            _check_headers(provider, wire_headers)
            seen.add(name)
            alternates.append((name, wire_headers))
    return Prepared(provider, endpoint, account, headers, envelope[4 + size:] if include_body else b'', tuple(alternates))


def _check_account(account):
    if not isinstance(account, str) or not re.fullmatch(r'[A-Za-z0-9._-]{1,128}', account):
        raise invalid('account')


def _allowed_endpoint(provider, endpoint):
    return (provider in ENDPOINTS and endpoint == ENDPOINTS[provider]) or (
        provider == 'anthropic' and endpoint == ANTHROPIC_BATCH_CREATE)


def _check_headers(provider, headers, *, is_batch=False):
    if not isinstance(headers, dict) or any(not isinstance(value, str) or not 0 < len(value) <= 4096
                                            or not value.isascii() or not value.isprintable() for value in headers.values()):
        raise invalid('headers')
    normalized = {name.lower(): value for name, value in headers.items()}
    allowed = {'content-type', 'x-api-key', 'anthropic-version', 'anthropic-beta'} if provider == 'anthropic' else {
        'content-type', 'authorization'}
    if is_batch:
        allowed.remove('anthropic-beta')  # This is the Batch API wire, where Messages betas are not sent.
    if len(normalized) != len(headers) or normalized.keys() != allowed or normalized.get('content-type') != 'application/json':
        raise invalid('headers')
    if provider != 'anthropic' and not re.fullmatch(r'Bearer [!-~]+', normalized['authorization']):
        raise invalid('headers')


def account_failure(provider, reply):
    """Mirror the phone's named-account rules. A transport loss is never a refusal."""
    if provider not in _NAMED_PROVIDERS:
        return None
    try:
        root = json.loads(reply.body)
    except (ValueError, UnicodeError):
        root = {}
    if provider == 'google' and isinstance(root, list):
        root = root[0] if root else {}
    if isinstance(root, dict) and (root.get('usage') or root.get('output') or root.get('content')):
        return None
    error = root.get('error') if isinstance(root, dict) else None
    error = error if isinstance(error, dict) else {}
    choices = root.get('choices') if not error and isinstance(root, dict) and provider != 'google' else None
    if isinstance(choices, list) and choices and isinstance(choices[0], dict):
        wrapped = choices[0].get('error')
        if isinstance(wrapped, dict):
            error = wrapped
    status = reply.status
    embedded = error.get('code')
    if 200 <= status < 300 and not error:
        return None
    if provider == 'anthropic':
        if status == 402 or error.get('type') == 'billing_error' or (200 <= status < 300 and embedded == 402):
            return 'credits'
    elif provider == 'openai':
        code = embedded if isinstance(embedded, str) else error.get('type')
        if status == 402 or code in ('insufficient_quota', 'billing_hard_limit_reached') or (200 <= status < 300 and embedded == 402):
            return 'credits'
    else:
        message = error.get('message')
        message = message.lower() if isinstance(message, str) else ''
        details = error.get('details')
        reasons = [d.get('reason') for d in details if isinstance(d, dict)] if isinstance(details, list) else []
        auth = ('API_KEY_INVALID' in reasons or 'api key not valid' in message
                or error.get('status') in ('UNAUTHENTICATED', 'PERMISSION_DENIED') or status in (401, 403))
        if auth:
            return 'rejected'
        if status == 402 or any(word in message for word in ('billing', 'prepay', 'credits')):
            return 'credits'
    return 'rejected' if status in (401, 403) else None


def provider_client(proxy, *, transport=None):
    """The live client has no direct or environment-configured route out. Tests can inject a mock transport."""
    if transport is not None:
        return httpx.Client(transport=transport, trust_env=False, follow_redirects=False)
    if not isinstance(proxy, str) or not re.fullmatch(r'[A-Za-z0-9.-]+:[0-9]{1,5}', proxy):
        raise ValueError('first-recap egress requires a CONNECT proxy')
    return httpx.Client(proxy='http://' + proxy, trust_env=False, follow_redirects=False,
                        timeout=httpx.Timeout(900, connect=15))


def send(client, prepared):
    """Exactly one POST through the allow-listed proxy. No redirect or automatic provider retry."""
    if not _allowed_endpoint(prepared.provider, prepared.endpoint):
        raise ValueError('first-recap endpoint is not allowed')
    try:
        with client.stream('POST', prepared.endpoint, headers=prepared.headers, content=prepared.body) as response:
            data = bytearray()
            for chunk in response.iter_bytes():
                if len(data) + len(chunk) > MAX_REPLY:
                    raise SendUnconfirmed()
                data.extend(chunk)
            headers = {name: response.headers[name] for name in _RETAINED_HEADERS if name in response.headers}
            key = next(value for name, value in prepared.headers.items() if name.lower() in ('x-api-key', 'authorization'))
            if prepared.provider != 'anthropic':
                key = key.removeprefix('Bearer ')
            if len(key) >= 8:
                # A provider can echo a rejected key in a diagnostic. Never put
                # it into the durable reply, including its retained response headers.
                headers = {name: value for name, value in headers.items() if key not in value}
                for form in {key.encode(), json.dumps(key)[1:-1].encode()}:
                    if form in data:
                        if 200 <= response.status_code < 300:
                            raise SendUnconfirmed()
                        data = data.replace(form, b'[redacted]')
            if prepared.account is not None:
                headers['X-Recap-Account'] = prepared.account
                headers['X-Recap-Provider'] = prepared.provider
            return Reply(response.status_code, headers, bytes(data))
    except (httpx.ConnectError, httpx.ConnectTimeout, httpx.ProxyError, httpx.PoolTimeout):
        raise NotSent() from None
    except httpx.HTTPError:
        raise SendUnconfirmed() from None


def _ident(account, job, part):
    return {'v': 1, 'account_id': account, 'kind': 'first_recap_request', 'job_id': job, 'part': part}


def _writable(conn, account, writer, job, now):
    row = conn.execute('SELECT state, request_parts, created_at FROM first_recap_job WHERE account_id=? AND job_id=? '
                       'AND writer_session=? AND writer_claimed_at=?', (account, job, *writer)).fetchone()
    if row is None:
        raise not_found()
    state, sealed, created_at = row
    if state in ('queued', 'claimed') and created_at <= now - MAX_QUEUE_AGE_MS:
        raise conflict()
    return state, sealed


def _digest(conn, account, job, part):
    row = conn.execute('SELECT sha256 FROM first_recap_request WHERE account_id=? AND job_id=? AND part=?',
                       (account, job, part)).fetchone()
    return row[0] if row else None


def check_part_upload(conn, account, writer, job, part, now):
    """Check access before an upload reads its body. A stored part can still be replayed byte for byte."""
    state, sealed_parts = _writable(conn, account, writer, job, now)
    existing = _digest(conn, account, job, part)
    if existing is None and (state != 'queued' or sealed_parts is not None):
        raise conflict()
    return existing


async def read_envelope(request, seconds, *, limit=MAX_ENVELOPE, idle_seconds=None):
    """The whole body within `seconds`. With `idle_seconds`, a body that keeps arriving may take up to `seconds`
    in all, and only a wait of `idle_seconds` for its next piece is too slow: a request part with photos is
    megabytes, and a phone on a slow uplink needs more than a small body's deadline to send it."""
    declared = request.headers.get('content-length')
    if declared is not None and (not declared.isascii() or not declared.isdigit()
                                 or len(declared) > 8 or int(declared) > limit):
        raise Failure(413, 'too-large')
    chunks = bytearray()
    stream = request.stream().__aiter__()
    try:
        async with asyncio.timeout(seconds):
            while True:
                try:
                    if idle_seconds is None:
                        chunk = await anext(stream)
                    else:
                        async with asyncio.timeout(idle_seconds):
                            chunk = await anext(stream)
                except StopAsyncIteration:
                    break
                if len(chunks) + len(chunk) > limit:
                    raise Failure(413, 'too-large')
                chunks.extend(chunk)
    except TimeoutError:
        raise Failure(408, 'too-slow') from None
    return bytes(chunks)


def upload(ctx, run, job, part, envelope):
    digest = hashlib.sha256(envelope).hexdigest()

    def preflight(conn, account, writer):
        now = ctx.now()
        existing = check_part_upload(conn, account, writer, job, part, now)
        if existing == digest:
            return None
        if existing is not None:
            raise conflict()
        # Validate routing metadata and refuse any picture, from any build or provider. Keep the original bytes.
        prepared = parse(envelope)
        if not transcript_only(prepared.body):
            raise Failure(422, 'text-only')
        batch_create = prepared.endpoint == ANTHROPIC_BATCH_CREATE
        if batch_create and part != 1:
            raise invalid('part')
        return account, keys.account_key(conn, ctx.config, account, now_ms=now), batch_create

    allowed = run(preflight)
    if allowed is None:
        return
    account, cipher, batch_create = allowed
    local = store.Store(ctx.config)
    path = f'{DIRECTORY}/{job}/{part}.{secrets.token_hex(8)}.rcp'
    reservation = ctx.capacity.reserve(2 * len(envelope) + 32 * 1024, 4)
    try:
        local.write(cipher, _ident(account, job, part), path, envelope)

        def commit(conn, account, writer):
            now = ctx.now()
            existing = check_part_upload(conn, account, writer, job, part, now)
            if existing == digest:
                return False
            if existing is not None:
                raise conflict()
            if local.size(account, path) is None:
                raise Failure(503, 'processing-unavailable')
            conn.execute('INSERT INTO first_recap_request(account_id,job_id,part,file,sha256,uploaded_at,batch_create) VALUES(?,?,?,?,?,?,?)',
                         (account, job, part, path, digest, now, batch_create))
            return True

        if not run(commit):
            local.unlink(account, path)
    finally:
        # An ambiguous commit leaves an encrypted file for the orphan sweep, which checks live references.
        reservation.release()


def finish_upload(conn, account, writer, job, parts, now):
    state, sealed = _writable(conn, account, writer, job, now)
    if sealed == parts:
        return
    if state != 'queued' or sealed is not None:
        raise conflict()
    found = conn.execute('SELECT part,batch_create FROM first_recap_request WHERE account_id=? AND job_id=? ORDER BY part',
                         (account, job)).fetchall()
    if [row[0] for row in found] != list(range(1, parts + 1)) or (parts != 1 and any(row[1] for row in found)):
        raise conflict()
    conn.execute('UPDATE first_recap_job SET request_parts=? WHERE account_id=? AND job_id=?', (parts, account, job))


def load(conn, config, account, job, token, part, now, *, recovery=False):
    # The uncertain route is read only. It can decrypt only the original batch under its send lease.
    state = ("j.state='uncertain' AND r.batch_started_at IS NOT NULL" if recovery else
             "j.state='claimed' AND j.lease_until>? AND j.created_at>?")
    args = (account, job, part, token) + (() if recovery else (now, now - MAX_QUEUE_AGE_MS))
    current_writer = ("" if recovery else "AND EXISTS ("
                      "SELECT 1 FROM writer w JOIN session s ON s.id=w.session_id AND s.ended_at IS NULL "
                      "WHERE w.account_id=j.account_id AND w.session_id=j.writer_session AND w.claimed_at=j.writer_claimed_at)")
    row = conn.execute(
        "SELECT r.file FROM first_recap_request r JOIN first_recap_job j USING(account_id,job_id) "
        f"WHERE r.account_id=? AND r.job_id=? AND r.part=? AND j.lease_token=? AND {state} "
        "AND j.request_parts IS NOT NULL " + current_writer, args).fetchone()
    if row is None:
        return None
    cipher = keys.account_key(conn, config, account, create=False)
    if cipher is None:
        raise store.Unreadable('first-recap key unavailable')
    return parse(store.Store(config).read(cipher, _ident(account, job, part), row[0]))


def maintain(config, now):
    """Expire incomplete uploads and recover orphan files left across a filesystem/DB commit."""
    local = store.Store(config)
    cutoff = now - DRAFT_AGE_MS
    with db.transaction(config.database_path, busy_timeout_ms=config.busy_timeout_ms) as conn:
        conn.execute(
            "DELETE FROM first_recap_request AS r WHERE uploaded_at<? AND EXISTS ("
            "SELECT 1 FROM first_recap_job j WHERE j.account_id=r.account_id AND j.job_id=r.job_id "
            "AND j.request_parts IS NULL)", (cutoff,))
    for entry in local.root.glob(f'*/{DIRECTORY}/*/*'):
        account = entry.parents[2].name
        try:
            store.account_id_checked(account)
            if entry.stat().st_mtime * 1000 >= cutoff:
                continue
            if re.fullmatch(r'\.tmp-[0-9a-f]{32}', entry.name):
                # The atomic writer has no DB row until rename. Validate its parent as a
                # recap path, then retire only old temporary names within that directory.
                store.relative_checked(f'{DIRECTORY}/{entry.parent.name}/1.0000000000000000.rcp')
                entry.unlink(missing_ok=True)
                continue
            relative = store.relative_checked(f'{DIRECTORY}/{entry.parent.name}/{entry.name}')
        except (ValueError, FileNotFoundError):
            continue
        with db.transaction(config.database_path, busy_timeout_ms=config.busy_timeout_ms) as conn:
            if conn.execute('SELECT 1 FROM first_recap_request WHERE account_id=? AND file=?',
                            (account, relative)).fetchone() is None:
                local.unlink(account, relative)
    purge_terminal(config, now)


def purge_terminal(config, now, account=None, job=None):
    """Delete retired request files after the transaction. The same journal survives a restart."""
    conn = db.connect(config.database_path, busy_timeout_ms=config.busy_timeout_ms)
    try:
        if job is None:
            clause, arguments = "path LIKE ?", (f'%/{DIRECTORY}/%',)
        else:
            clause, arguments = "account_id=? AND path LIKE ?", (account, f'{account}/{DIRECTORY}/{job}/%')
        ids = [row[0] for row in conn.execute(
            "SELECT id FROM processing_purge WHERE location='local' AND " + clause, arguments)]
    finally:
        conn.close()
    if ids:
        store.run_purges(config, remote=False, now_ms=now, ids=ids, busy_timeout_ms=config.busy_timeout_ms, settle=False)


def _reply_id(account, job, part):
    return {'v': 1, 'account_id': account, 'kind': 'first_recap_reply', 'job_id': job, 'part': part}


def result_part(conn, config, account, job, writer, part):
    row = conn.execute(
        "SELECT r.result FROM first_recap_reply r JOIN first_recap_job j USING(account_id,job_id) "
        "WHERE j.account_id=? AND j.job_id=? AND j.state!='applied' AND r.part=?", (account, job, part)).fetchone()
    if row is None:
        return None
    cipher = keys.account_key(conn, config, account, create=False)
    if cipher is None:
        raise store.Unreadable('first-recap result key unavailable')
    return store.open_sealed(cipher, _reply_id(account, job, part), row[0])
