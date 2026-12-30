"""Add-only Claude feed. SQLite commits precede best-effort wakeups; phones own application.

Dates in payloads are ISO 8601 UTC, or null (phone chooses its import date).
Feed cursors are increasing integer IDs; a phone persists each result before acknowledging it.
"""
import ipaddress
import json
import re
import socket
import asyncio
from datetime import datetime, timezone
from urllib.parse import urlsplit

import httpx
from fastapi import Request
from pydantic import BaseModel, ConfigDict, Field, ValidationError, field_validator
from starlette.concurrency import run_in_threadpool

from . import oauth, registry, writers
from .config import FEED_QUOTA_BYTES, FEED_QUOTA_ROWS, FEED_RETENTION_MS
from .errors import Failure, conflict, invalid, not_found, not_writer
from .objects import sessions_header

STATUS = 'Sent to Recap. It appears on your iPhone the next time Recap opens or wakes.'
TEXT_BYTES = 1024 * 1024
AUDIO_BYTES = 512 * 1024 * 1024
AUDIO_TYPES = ('audio/mpeg', 'audio/mp4', 'audio/x-m4a', 'audio/aac', 'audio/wav', 'audio/x-wav',
               'audio/flac', 'audio/x-flac', 'audio/ogg', 'audio/webm', 'video/mp4')
PAGE_SIZE = 100


class Addition(BaseModel):
    model_config = ConfigDict(extra='forbid', strict=True)
    title: str = Field(min_length=1, max_length=1000)
    date: str | None = None

    @field_validator('title')
    @classmethod
    def title_present(cls, value):
        if value is not None and not value.strip():
            raise ValueError('Title must not be blank')
        return value

    @field_validator('date')
    @classmethod
    def iso_date(cls, value):
        if value is None:
            return None
        try:
            instant = datetime.fromisoformat(value.replace('Z', '+00:00'))
            return instant.replace(tzinfo=instant.tzinfo or timezone.utc).astimezone(timezone.utc).isoformat(
                timespec='milliseconds').replace('+00:00', 'Z')
        except (ValueError, OverflowError):
            raise ValueError('Date must be an ISO 8601 date or date/time') from None


class SavedRecap(Addition):
    markdown: str = Field(min_length=1)
    people: list[str] = Field(default_factory=list, max_length=200)
    topics: list[str] = Field(default_factory=list, max_length=200)


class Transcript(Addition):
    text: str = Field(min_length=1)
    date: str
    speakers: list[str] = Field(default_factory=list, max_length=200)


class Audio(Addition):
    title: str | None = Field(default=None, min_length=1, max_length=1000)
    url: str = Field(max_length=8192)

    @field_validator('url')
    @classmethod
    def https(cls, value):
        try:
            parts = urlsplit(value)
            parts.port
            if (parts.scheme != 'https' or not parts.hostname or parts.username or parts.password
                    or parts.fragment or any(ord(c) <= 32 for c in value)):
                raise ValueError
        except ValueError:
            raise ValueError('Audio requires an HTTPS download URL without credentials or a fragment') from None
        return value


def validate(kind, values):
    try:
        payload = {'save_to_recap': SavedRecap, 'import_transcript': Transcript,
                   'import_audio': Audio}[kind].model_validate(values).model_dump()
        # Bound the decoded UTF-8 content, including the name lists, before storing it.
        encoded = json.dumps(payload, ensure_ascii=False).encode('utf-8')
        if len(encoded) > TEXT_BYTES:
            raise ValueError('Content exceeds 1 MiB')
        for name in ('markdown', 'text'):
            if name in payload and not payload[name].strip():
                raise ValueError('Content must not be blank')
        for name in ('people', 'topics', 'speakers'):
            if any(not item.strip() or len(item) > 200 for item in payload.get(name, [])):
                raise ValueError('Names must contain 1–200 characters')
        return payload
    except (ValidationError, UnicodeError):
        raise ValueError('Invalid title, content, date, URL or names') from None


def operation(value):
    if not isinstance(value, str) or not 1 <= len(value) <= 200 or not value.isascii() or not value.strip():
        raise ValueError('operation_id must be a nonblank ASCII string of at most 200 characters; reuse it on retries')
    return value


NOT_PUBLIC = 'Audio URL must point to a public internet address'


def _public(address):
    """True only for a globally routable address; unwraps IPv4 embedded in IPv6 forms."""
    try:
        ip = ipaddress.ip_address(address.split('%', 1)[0] if isinstance(address, str) else address)
    except ValueError:
        return False
    if isinstance(ip, ipaddress.IPv6Address):
        if '%' in str(address):
            return False
        embedded = ip.ipv4_mapped
        if embedded is None and ip in ipaddress.ip_network('64:ff9b::/96'):
            embedded = ipaddress.IPv4Address(ip.packed[-4:])
        if embedded is None and ip in ipaddress.ip_network('2002::/16'):
            embedded = ipaddress.IPv4Address(ip.packed[2:6])
        if embedded is not None:
            return embedded.is_global
    return ip.is_global


def _resolve(host, port):
    return [info[4][0] for info in socket.getaddrinfo(host, port, type=socket.SOCK_STREAM)]


def public_address(host, port, resolver=None):
    """Resolve once; every answer must be globally routable. Returns the address to connect to."""
    try:
        addresses = [host] if _public_literal(host) else (resolver or _resolve)(host, port)
    except (OSError, UnicodeError):
        raise ValueError(NOT_PUBLIC) from None
    if not addresses or not all(_public(a) for a in addresses):
        raise ValueError(NOT_PUBLIC)
    return addresses[0]


def _public_literal(host):
    try:
        ipaddress.ip_address(host)
        return True
    except ValueError:
        return False


def inspect_audio(url, *, transport=None, resolver=None):
    """Check metadata only; neither follow redirects nor download/retain the recording body.

    The host is resolved once, every answer must be public, and the request goes to that
    address (TLS still verified against the original hostname), so a second DNS answer
    cannot swap in an internal target. Redirects are never followed, so none is re-targeted.
    """
    try:
        parts = urlsplit(url)
        host = parts.hostname
        port = parts.port or 443
        address = public_address(host, port, resolver)
        netloc_ip = f'[{address}]' if ':' in address else address
        pinned = parts._replace(netloc=f'{netloc_ip}:{port}').geturl()
        headers = {'Host': parts.netloc.rsplit('@', 1)[-1]}
        with httpx.Client(timeout=5.0, follow_redirects=False, transport=transport) as client:
            response = client.head(pinned, headers=headers, extensions={'sni_hostname': host})
        response.raise_for_status()
        content_type = response.headers.get('content-type', '').split(';', 1)[0].strip().lower()
        length = response.headers.get('content-length', '')
        if (content_type not in AUDIO_TYPES or not length.isascii() or not length.isdigit()
                or not 0 < int(length) <= AUDIO_BYTES):
            raise ValueError
        return {'content_type': content_type, 'size_bytes': int(length), 'max_bytes': AUDIO_BYTES}
    except (httpx.HTTPError, ValueError):
        raise ValueError('Audio URL must be a public address that answers HEAD with a supported audio '
                         'Content-Type and Content-Length between 1 byte and 512 MiB; redirects are not '
                         'accepted') from None


async def inspect_audio_async(url, *, transport=None, resolver=None):
    """Production probe: cancelable async network I/O with one total elapsed deadline."""
    try:
        async with asyncio.timeout(5.0):
            parts = urlsplit(url)
            host, port = parts.hostname, parts.port or 443
            address = await asyncio.to_thread(public_address, host, port, resolver)
            netloc_ip = f'[{address}]' if ':' in address else address
            pinned = parts._replace(netloc=f'{netloc_ip}:{port}').geturl()
            headers = {'Host': parts.netloc.rsplit('@', 1)[-1]}
            async with httpx.AsyncClient(timeout=5.0, follow_redirects=False, transport=transport) as client:
                response = await client.head(pinned, headers=headers, extensions={'sni_hostname': host})
            response.raise_for_status()
            content_type = response.headers.get('content-type', '').split(';', 1)[0].strip().lower()
            length = response.headers.get('content-length', '')
            if (content_type not in AUDIO_TYPES or not length.isascii() or not length.isdigit()
                    or not 0 < int(length) <= AUDIO_BYTES):
                raise ValueError
            return {'content_type': content_type, 'size_bytes': int(length), 'max_bytes': AUDIO_BYTES}
    except (TimeoutError, httpx.HTTPError, ValueError):
        raise ValueError('Audio URL must be a public address that answers HEAD with a supported audio '
                         'Content-Type and Content-Length between 1 byte and 512 MiB; redirects are not '
                         'accepted') from None


def item(conn, account_id, ident):
    row = oauth.one(conn, 'SELECT id, kind, payload, created_at, state, reason, operation_id '
                    'FROM change_feed WHERE account_id = ? AND id = ?', (account_id, ident))
    if row is not None:
        row['payload'] = json.loads(row['payload'])
    return row


def prior(conn, account_id, operation_id, kind, payload):
    row = conn.execute('SELECT id FROM change_feed WHERE account_id = ? AND operation_id = ?',
                       (account_id, operation_id)).fetchone()
    if row is None:
        return None
    existing = item(conn, account_id, row[0])
    stored = existing['payload'].copy()
    if kind == 'import_audio':
        for field in ('content_type', 'size_bytes', 'max_bytes'):
            stored.pop(field, None)
    if kind == 'fix_transcript':
        # Server-derived target anchor (FXC); a retry keeps the first call's anchor.
        stored.pop('anchor', None)
    if kind == 'update_person':
        # PRF1: the fact revision the mirror held when the change was queued; a retry keeps the first call's.
        stored.pop('base_revision', None)
    if kind in ('update_recap', 'update_person', 'set_topics'):
        # The mirror's value of what the edit replaces when it was queued; a retry keeps the first call's.
        stored.pop('base', None)
    if existing['kind'] != kind or stored != payload:
        raise Failure(409, 'conflict', message='operation_id already used for different content; use a new operation_id')
    return existing


def enqueue(conn, account_id, operation_id, kind, payload, *, now_ms, extra=None, config=None):
    existing = prior(conn, account_id, operation_id, kind, payload)
    if existing is not None:
        return existing, False
    retention = config.feed_retention_ms if config else FEED_RETENTION_MS
    row_limit = config.feed_quota_rows if config else FEED_QUOTA_ROWS
    byte_limit = config.feed_quota_bytes if config else FEED_QUOTA_BYTES
    conn.execute("DELETE FROM change_feed WHERE state != 'pending' AND created_at < ?", (now_ms - retention,))
    stored = {**payload, **(extra or {})}
    encoded = json.dumps(stored, ensure_ascii=False)
    count, used = conn.execute('SELECT count(*), coalesce(sum(length(CAST(payload AS BLOB))), 0) FROM change_feed '
                               'WHERE account_id = ?', (account_id,)).fetchone()
    if count >= row_limit or used + len(encoded.encode()) > byte_limit:
        raise Failure(507, 'quota')
    cursor = conn.execute('INSERT INTO change_feed(account_id, kind, payload, created_at, operation_id) '
                          'VALUES (?, ?, ?, ?, ?)',
                          (account_id, kind, encoded, now_ms, operation_id))
    return item(conn, account_id, cursor.lastrowid), True


def receipt(row):
    return {'id': row['id'], 'operation_id': row['operation_id'], 'state': row['state'], 'status': STATUS}


def register(app, ctx):
    def writer(conn, header):
        session_id, account_id = ctx.authenticate(conn, header)
        if not writers.is_writer(conn, account_id, session_id):
            raise not_writer()
        return session_id, account_id

    @app.get('/v1/feed')
    async def pending(request: Request):
        header = sessions_header(request)

        def work(conn):
            _, account_id = writer(conn, header)
            values = request.query_params.getlist('after')
            after = values[0] if values else '0'
            if len(values) > 1 or not re.fullmatch(r'[0-9]{1,19}', after) or int(after) > 2**63 - 1:
                raise invalid('after')
            ids = conn.execute("SELECT id FROM change_feed WHERE account_id = ? AND state = 'pending' AND id > ? "
                               'ORDER BY id LIMIT ?', (account_id, int(after), PAGE_SIZE + 1)).fetchall()
            rows = [item(conn, account_id, row[0]) for row in ids[:PAGE_SIZE]]
            return {'items': rows, 'next_after': rows[-1]['id'] if rows else int(after),
                    'has_more': len(ids) > PAGE_SIZE}
        return await run_in_threadpool(ctx.run, work)

    @app.post('/v1/feed/{id}/ack')
    async def ack(request: Request):
        header, raw = sessions_header(request), await request.body()

        def work(conn):
            _, account_id = writer(conn, header)
            ident = request.path_params['id']
            if not re.fullmatch(r'[0-9]{1,19}', ident) or not 0 < int(ident) <= 2**63 - 1:
                raise invalid('id')
            body = registry.body(raw)
            registry.exact_fields(body, ('state',), ('reason',))
            state, reason = body['state'], body.get('reason')
            if not isinstance(state, str) or state not in ('applied', 'rejected'):
                raise invalid('state')
            if state == 'rejected':
                if not isinstance(reason, str) or not reason.strip() or len(reason) > 2000:
                    raise invalid('reason')
                try:
                    reason.encode('utf-8')
                except UnicodeError:
                    raise invalid('reason') from None
            elif reason is not None:
                raise invalid('reason')
            row = item(conn, account_id, int(ident))
            if row is None:
                raise not_found()
            if row['state'] != 'pending' and (row['state'] != state or row['reason'] != reason):
                raise conflict()
            conn.execute('UPDATE change_feed SET state = ?, reason = ? WHERE account_id = ? AND id = ?',
                         (state, reason, account_id, int(ident)))
            return {'id': row['id'], 'state': state, 'reason': reason}
        return await run_in_threadpool(ctx.run, work)

    @app.put('/v1/me/push-token')
    async def push_token(request: Request):
        header, raw = sessions_header(request), await request.body()

        def work(conn):
            session_id, account_id = writer(conn, header)
            body = registry.body(raw)
            registry.exact_fields(body, ('token',), ('environment',))
            token, environment = body['token'], body.get('environment', 'production')
            if not isinstance(token, str) or not re.fullmatch(r'(?:[0-9a-fA-F]{2}){1,256}', token):
                raise invalid('token')
            if not isinstance(environment, str) or environment not in ('production', 'sandbox'):
                raise invalid('environment')
            conn.execute('INSERT INTO device_push_token(account_id, session_id, token, environment, updated_at) '
                         'VALUES (?, ?, ?, ?, ?) ON CONFLICT(account_id) DO UPDATE SET '
                         'session_id = excluded.session_id, token = excluded.token, '
                         'environment = excluded.environment, updated_at = excluded.updated_at',
                         (account_id, session_id, token.lower(), environment, ctx.now()))
            return {'registered': True}
        return await run_in_threadpool(ctx.run, work)
