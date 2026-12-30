"""MCP6s: resumable, encrypted mirror audio. Each chunk is independently playable.

The writer exports contiguous media segments, not arbitrary slices of a container.
Each atomic PUT can be retried after a disconnect; status survives server restarts.
Time reads select overlapping segments and return exact playback offsets within them.
No transcoder, plaintext staging files, or changes to the sealed object store.
"""
import json
import re
import uuid
from datetime import datetime, timezone
from typing import Any
from urllib.parse import urlencode

from cryptography.fernet import InvalidToken
from fastapi import Request
from fastapi.responses import Response
from mcp.server.auth.middleware.auth_context import get_access_token
from mcp.server.mcpserver.exceptions import ToolError
from mcp.types import ToolAnnotations
from starlette.concurrency import run_in_threadpool

from . import mcp_cards, mcp_links, mirror, mirror_audio_bucket, oauth, server_audio, writers
from .errors import Failure, conflict, invalid, not_found, not_writer, signed_out
from .objects import _usage, sessions_header

CHUNK_BYTES = 4 * 1024 * 1024
MAX_CHUNKS = 10_000
MAX_DURATION_MS = 31 * 24 * 3600 * 1000
DOWNLOAD_MS = 5 * 60 * 1000
CONTENT_TYPES = {'audio/mpeg', 'audio/mp4', 'audio/x-m4a', 'audio/aac', 'audio/wav',
                 'audio/x-wav', 'audio/flac', 'audio/x-flac', 'audio/ogg', 'audio/webm', 'video/mp4'}
BASE = '/v1/mirror/conversations/{id}/audio'
DOWNLOAD = '/v1/mirror/audio/download'
# PLAY1: a tap-to-play link for one moment, trimmed to it, meant to sit in a chat answer. It lives longer than a
# download URL (a person taps it minutes or hours after the assistant writes it), and is void as soon as the connector
# is revoked or the conversation's audio changes (Forget, new bounds, removal), exactly as a download URL is.
CLIP = '/v1/mirror/audio/clip'
CLIP_LINK_MS = 24 * 3600 * 1000
CLIP_LEAD_MS = 2_000        # start a little before the moment, so the first word is not cut
CLIP_DEFAULT_MS = 45_000    # from the moment, when no end is given
CLIP_MAX_MS = server_audio.WINDOW_MS


class _Fetch(Failure):
    """A replayed chunk PUT needs a moved chunk's ciphertext (mirror_audio_bucket), fetched outside the transaction.
    A Failure, so `ctx.run` passes it through (committing only what any refusal commits, the session's use)."""

    def __init__(self, where):
        super().__init__(503, 'unavailable')
        self.where = where


def _pack(cipher, value):
    return cipher.encrypt(json.dumps(value, separators=(',', ':')).encode())


def _unpack(cipher, value):
    return json.loads(cipher.decrypt(value))


def _integer(value, field, *, maximum=MAX_DURATION_MS, minimum=0):
    if type(value) is not int or not minimum <= value <= maximum:
        raise invalid(field)
    return value


def _header_int(request, name, maximum):
    value = request.headers.get(name, '')
    if not re.fullmatch(r'[0-9]{1,12}', value):
        raise invalid(name)
    return _integer(int(value), name, maximum=maximum)


def _manifest(raw):
    try:
        value = json.loads(raw)
    except (ValueError, UnicodeError):
        raise invalid('body') from None
    if (not isinstance(value, dict)
            or not {'upload_id', 'content_type', 'duration_ms', 'chunk_count'} <= set(value)
            or set(value) - {'upload_id', 'content_type', 'duration_ms', 'chunk_count', 'created_ms'}):
        raise invalid('body')
    try:
        if str(uuid.UUID(value['upload_id'])) != value['upload_id']:
            raise ValueError
    except (ValueError, TypeError, AttributeError):
        raise invalid('upload_id') from None
    if not isinstance(value['content_type'], str) or value['content_type'] not in CONTENT_TYPES:
        raise invalid('content_type')
    _integer(value['duration_ms'], 'duration_ms', minimum=1)
    _integer(value['chunk_count'], 'chunk_count', maximum=MAX_CHUNKS, minimum=1)
    if 'created_ms' in value:
        _integer(value['created_ms'], 'created_ms', maximum=253402300799999)
    return value


def _row(conn, account, cid):
    return conn.execute('SELECT upload_id, metadata FROM mirror_audio '
                        'WHERE account_id = ? AND conversation_id = ?', (account, cid)).fetchone()


def _status(conn, cipher, account, cid, row=None):
    row = _row(conn, account, cid) if row is None else row
    if row is None:
        return None
    meta = _unpack(cipher, row[1])
    last = conn.execute('SELECT idx, bounds FROM mirror_audio_chunks '
                        'WHERE account_id = ? AND conversation_id = ? ORDER BY idx DESC LIMIT 1',
                        (account, cid)).fetchone()
    count = last[0] + 1 if last else 0
    end = _unpack(cipher, last[1])['end_ms'] if last else 0
    return {**meta, 'upload_id': row[0], 'uploaded_chunks': count, 'next_index': count,
            'next_start_ms': end, 'complete': count == meta['chunk_count'], 'max_chunk_bytes': CHUNK_BYTES}


def _quota(conn, config, account, extra, *, credit=0):
    charged, _ = _usage(conn, account, config)
    if charged - credit + extra > config.account_quota:
        raise Failure(507, 'quota')


def register(app, ctx):
    def writer(conn, request):
        session, account = ctx.authenticate(conn, sessions_header(request))
        if not writers.is_writer(conn, account, session):
            raise not_writer()
        return account

    @app.post(BASE)
    async def begin(request: Request):
        raw = await request.body()

        def work(conn):
            account = writer(conn, request)
            cid = request.path_params['id']
            if conn.execute('SELECT 1 FROM mirror_conversations WHERE account_id = ? AND id = ?',
                            (account, cid)).fetchone() is None:
                raise not_found()
            meta = _manifest(raw)
            cipher = mirror.account_cipher(conn, ctx.config, account, create=True)
            old = _row(conn, account, cid)
            if old and old[0] == meta['upload_id']:
                if _unpack(cipher, old[1]) != meta:
                    raise conflict()
                return _status(conn, cipher, account, cid, old)
            credit = 0
            if old:
                credit = ctx.config.footprint(len(old[1]))
                credit += sum(ctx.config.footprint(n) for (n,) in conn.execute(
                    'SELECT length(data) + length(bounds) FROM mirror_audio_chunks '
                    'WHERE account_id = ? AND conversation_id = ?', (account, cid)))
            encrypted = _pack(cipher, meta)
            _quota(conn, ctx.config, account, ctx.config.footprint(len(encrypted)), credit=credit)
            reservation = ctx.capacity.reserve(2 * ctx.config.footprint(len(encrypted)), 0)
            try:
                conn.execute('DELETE FROM mirror_audio WHERE account_id = ? AND conversation_id = ?', (account, cid))
                # A new upload is a copy the phone tracks again (handed_off 0, Hunt 3 SYNC-2).
                conn.execute('INSERT INTO mirror_audio(account_id, conversation_id, upload_id, metadata) '
                             'VALUES (?, ?, ?, ?)', (account, cid, meta['upload_id'], encrypted))
                return _status(conn, cipher, account, cid)
            finally:
                reservation.release()
        return await run_in_threadpool(ctx.run, work)

    @app.get(BASE)
    async def status(request: Request):
        def work(conn):
            account = writer(conn, request)
            return {'audio': _status(conn, mirror.account_cipher(conn, ctx.config, account), account,
                                     request.path_params['id'])}
        return await run_in_threadpool(ctx.run, work)

    @app.put(BASE + '/chunks/{index}')
    async def put_chunk(request: Request):
        raw = await request.body()  # BodyLimit gives this route the bounded chunk allowance.
        fetched = {}

        def work(conn):
            account = writer(conn, request)
            cid = request.path_params['id']
            row = _row(conn, account, cid)
            if row is None:
                raise not_found()
            if request.headers.get('x-upload-id') != row[0]:
                raise conflict()
            index = request.path_params['index']
            if not re.fullmatch(r'[0-9]{1,5}', index):
                raise invalid('index')
            index = int(index)
            bounds = {'start_ms': _header_int(request, 'x-start-ms', MAX_DURATION_MS),
                      'end_ms': _header_int(request, 'x-end-ms', MAX_DURATION_MS)}
            if not raw or len(raw) > CHUNK_BYTES:
                raise invalid('body')
            cipher = mirror.account_cipher(conn, ctx.config, account, create=True)
            info = _status(conn, cipher, account, cid, row)
            if index < info['uploaded_chunks']:
                existing = conn.execute('SELECT bounds, data, object, object_sha256 FROM mirror_audio_chunks '
                                        'WHERE account_id = ? AND conversation_id = ? AND idx = ?',
                                        (account, cid, index)).fetchone()
                if _unpack(cipher, existing[0]) != bounds:
                    raise conflict()
                kept = mirror_audio_bucket.stored(*existing[1:])
                if isinstance(kept, mirror_audio_bucket.Remote):
                    # A moved chunk is compared with the bucket's copy, fetched outside the write transaction.
                    if kept not in fetched:
                        raise _Fetch(kept)
                    kept = fetched[kept]
                if cipher.decrypt(kept) != raw:
                    raise conflict()
                return info
            if index != info['next_index'] or index >= info['chunk_count']:
                raise conflict()
            if (bounds['start_ms'] != info['next_start_ms'] or bounds['end_ms'] <= bounds['start_ms']
                    or bounds['end_ms'] > info['duration_ms']
                    or (bounds['end_ms'] == info['duration_ms']) != (index == info['chunk_count'] - 1)):
                raise invalid('x-start-ms', 'x-end-ms')
            data, timing = cipher.encrypt(raw), _pack(cipher, bounds)
            charge = ctx.config.footprint(len(data) + len(timing))
            _quota(conn, ctx.config, account, charge)
            reservation = ctx.capacity.reserve(2 * charge, 0)  # SQLite data plus WAL, no plaintext file.
            try:
                conn.execute('INSERT INTO mirror_audio_chunks(account_id, conversation_id, idx, bounds, data) '
                             'VALUES (?, ?, ?, ?, ?)',
                             (account, cid, index, timing, data))
                return _status(conn, cipher, account, cid, row)
            finally:
                reservation.release()
        for _attempt in range(3):
            try:
                return await run_in_threadpool(ctx.run, work)
            except _Fetch as needed:  # rolled back; fetch with no transaction open, then answer again
                try:
                    fetched[needed.where] = await run_in_threadpool(mirror_audio_bucket.read, needed.where)
                except mirror_audio_bucket.Missing:
                    raise Failure(503, 'unavailable') from None
        raise Failure(503, 'unavailable')

    def open_ticket(conn, token, kinds):
        """The ticket's fields once it is genuine, unexpired, of one of `kinds`, and its connector grant is live."""
        if not token or len(token) > 4096:
            raise signed_out()
        tickets = mirror.ensure_key(ctx.config)  # server-wide, not account data (mirror.account_cipher)
        try:
            ticket = _unpack(tickets, token.encode('ascii'))
            if ticket['kind'] not in kinds or ticket['expires_at'] <= ctx.now():
                raise ValueError
            account, connection, _ = ticket['account'], ticket['connection'], ticket['conversation']
        except (InvalidToken, ValueError, UnicodeError, KeyError, TypeError):
            raise signed_out() from None
        grant = conn.execute('SELECT 1 FROM oauth_connection WHERE id = ? AND account_id = ? '
                             'AND revoked_at IS NULL AND resource = ?',
                             (connection, account, oauth.resource(ctx.config))).fetchone()
        if grant is None:
            raise signed_out()
        return ticket

    def server_plan(conn, ticket):
        """SRVAUD1: a changed descriptor (Forget, new bounds, removal) voids the URL; the decode runs after commit."""
        try:
            account, cid, digest = ticket['account'], ticket['conversation'], ticket['digest']
            start, end = int(ticket['start_ms']), int(ticket['end_ms'])
        except (KeyError, TypeError, ValueError):
            raise signed_out() from None
        cipher = mirror.account_cipher(conn, ctx.config, account)
        descriptor = server_audio.load(conn, cipher, account, cid)
        if descriptor is None or server_audio.digest(descriptor) != digest:
            raise not_found()
        try:
            return server_audio.plan(conn, ctx.config, account, descriptor, start, end)
        except server_audio.Unavailable:
            raise not_found() from None

    async def rendered(plan_):
        try:
            async with server_audio.renders():  # wait here, not in a threadpool worker other routes need
                return await run_in_threadpool(server_audio.render, ctx.config, plan_)
        except server_audio.Unavailable:
            raise not_found() from None

    @app.get(DOWNLOAD)
    async def download(request: Request):
        token = request.query_params.get('ticket', '')

        def work(conn):
            ticket = open_ticket(conn, token, ('mirror-audio', 'server-audio'))
            if ticket['kind'] == 'server-audio':
                return server_plan(conn, ticket), None
            try:
                account, cid, upload, index = (ticket[k] for k in ('account', 'conversation', 'upload', 'index'))
            except KeyError:
                raise signed_out() from None
            row = conn.execute('SELECT a.metadata, c.data, c.object, c.object_sha256 FROM mirror_audio a '
                               'JOIN mirror_audio_chunks c '
                               'ON c.account_id = a.account_id AND c.conversation_id = a.conversation_id '
                               'WHERE a.account_id = ? AND a.conversation_id = ? AND a.upload_id = ? AND c.idx = ?',
                               (account, cid, upload, index)).fetchone()
            if row is None:
                raise not_found()
            cipher = mirror.account_cipher(conn, ctx.config, account)
            # Hunt 3 SYNC-2: a link issued earlier stops once Claude may no longer play this copy.
            if not server_audio.phone_copy_playable(conn, account, cid, server_audio.load(conn, cipher, account, cid)):
                raise not_found()
            return (cipher, mirror_audio_bucket.stored(*row[1:])), _unpack(cipher, row[0])['content_type']
        data, content_type = await run_in_threadpool(ctx.run, work)
        if isinstance(data, server_audio.Plan):
            data, content_type = await rendered(data), server_audio.CONTENT_TYPE
        else:  # after commit: a moved chunk is fetched from the bucket into memory, then opened
            cipher, kept = data
            try:
                data = cipher.decrypt(await run_in_threadpool(mirror_audio_bucket.data_of, kept))
            except mirror_audio_bucket.Missing:
                raise not_found() from None
        return Response(data, media_type=content_type, headers={
            'Cache-Control': 'no-store', 'Content-Disposition': 'attachment', 'X-Content-Type-Options': 'nosniff'})

    @app.get(CLIP)
    async def clip(request: Request):
        """PLAY1: the moment's audio, trimmed, for a browser or an in-chat player to play in place.

        Byte ranges are served because iOS Safari fetches media in ranges and will not play a file served whole."""
        token = request.query_params.get('ticket', '')
        plan_ = await run_in_threadpool(ctx.run, lambda conn: server_plan(conn, open_ticket(conn, token, ('server-clip',))))
        data = await rendered(plan_)
        headers = {'Cache-Control': 'private, no-store', 'Content-Disposition': 'inline; filename="recap-moment.wav"',
                   'X-Content-Type-Options': 'nosniff', 'Referrer-Policy': 'no-referrer', 'Accept-Ranges': 'bytes'}
        wanted = _byte_range(request.headers.get('range'), len(data))
        if wanted is None:
            return Response(data, media_type=server_audio.CONTENT_TYPE, headers=headers)
        if wanted is False:
            return Response(b'', status_code=416, headers={**headers, 'Content-Range': f'bytes */{len(data)}'})
        first, last = wanted
        return Response(data[first:last + 1], status_code=206, media_type=server_audio.CONTENT_TYPE,
                        headers={**headers, 'Content-Range': f'bytes {first}-{last}/{len(data)}'})


def _iso(milliseconds):
    """ISO 8601 UTC, as every other connector read gives its instants (mcp_endpoint._iso)."""
    seconds, remainder = divmod(milliseconds, 1000)
    instant = datetime.fromtimestamp(seconds, timezone.utc).replace(microsecond=remainder * 1000)
    return instant.isoformat(timespec='milliseconds').replace('+00:00', 'Z')


def _byte_range(header, size):
    """(first, last) for one `bytes=` range, None to send it all (no or unsupported header), False when unsatisfiable."""
    match = re.fullmatch(r'\s*bytes=(\d{0,15})-(\d{0,15})\s*', header or '')
    if match is None:
        return None
    a, b = match.groups()
    if not a and not b:
        return None
    if not a:
        first, last = max(0, size - int(b)), size - 1
    else:
        first, last = int(a), min(size - 1, int(b)) if b else size - 1
    if first >= size or first > last:
        return False
    return first, last


def register_mcp(server, ctx):
    @server.tool(annotations=ToolAnnotations(readOnlyHint=True, destructiveHint=False,
                                            idempotentHint=True, openWorldHint=False))
    async def get_audio(id: str, start_ms: int = 0, end_ms: int | None = None) -> dict[str, Any]:
        """Read your conversation's audio, or a [start_ms, end_ms) range of recording offsets.

        Returns audio:null if absent. Uploads must be complete. Audio is a chronological list of independently
        playable segments with five-minute signed download URLs; fetch each URL without Authorization.
        For a range, only overlapping segments are returned. play_from_ms/play_to_ms are offsets within each
        downloaded segment: seek to play_from_ms and stop at play_to_ms. Segments are not trimmed to the range.
        URLs stop working on expiry, connector revocation, audio replacement or mirror deletion.
        These URLs are for your own processing. To let the owner hear a moment, use play_moment instead.
        """
        access = get_access_token()
        if access is None or not access.subject:
            raise ToolError('Authentication required')

        def work(conn):
            account, cid = access.subject, id
            _integer(start_ms, 'start_ms')
            if end_ms is not None:
                _integer(end_ms, 'end_ms', minimum=1)
            cipher = mirror.account_cipher(conn, ctx.config, account)
            tickets = mirror.ensure_key(ctx.config)
            # SRVAUD1: the server's own recording first; a phone-made copy only when that is not on this host.
            descriptor = server_audio.load(conn, cipher, account, cid)
            if descriptor is not None and server_audio.available(conn, account, descriptor):
                return served(account, cid, descriptor, tickets)
            row = _row(conn, account, cid)
            if row is None or not server_audio.phone_copy_playable(conn, account, cid, descriptor):
                return {'audio': None}
            info = _status(conn, cipher, account, cid, row)
            if not info['complete']:
                raise Failure(409, 'audio-incomplete')
            end = info['duration_ms'] if end_ms is None else end_ms
            if not start_ms < end <= info['duration_ms']:
                raise invalid('start_ms', 'end_ms')
            expiry = ctx.now() + DOWNLOAD_MS
            segments = []
            for index, encrypted in conn.execute('SELECT idx, bounds FROM mirror_audio_chunks '
                    'WHERE account_id = ? AND conversation_id = ? ORDER BY idx', (account, cid)):
                bounds = _unpack(cipher, encrypted)
                if bounds['start_ms'] >= end or bounds['end_ms'] <= start_ms:
                    continue
                ticket = _pack(tickets, {'kind': 'mirror-audio', 'account': account, 'conversation': cid,
                    'upload': row[0], 'index': index, 'connection': access.claims['connection_id'], 'expires_at': expiry})
                segments.append({'index': index, **bounds,
                    'play_from_ms': max(start_ms, bounds['start_ms']) - bounds['start_ms'],
                    'play_to_ms': min(end, bounds['end_ms']) - bounds['start_ms'],
                    'url': oauth.origin(ctx.config) + DOWNLOAD + '?' + urlencode({'ticket': ticket.decode('ascii')}),
                    'expires_at': expiry})
            return {'audio': {'conversation_id': cid, 'content_type': info['content_type'],
                             'duration_ms': info['duration_ms'], 'start_ms': start_ms, 'end_ms': end,
                             'segments': segments}}

        def served(account, cid, descriptor, tickets):
            duration = descriptor['end_ms'] - descriptor['start_ms']
            end = duration if end_ms is None else end_ms
            if not start_ms < end <= duration:
                raise invalid('start_ms', 'end_ms')
            expiry = ctx.now() + DOWNLOAD_MS
            digest = server_audio.digest(descriptor)
            segments = []
            for a, b in server_audio.windows(descriptor, start_ms, end):
                ticket = _pack(tickets, {'kind': 'server-audio', 'account': account, 'conversation': cid,
                    'digest': digest, 'start_ms': a, 'end_ms': b,
                    'connection': access.claims['connection_id'], 'expires_at': expiry})
                segments.append({'index': a // server_audio.WINDOW_MS, 'start_ms': a, 'end_ms': b,
                    'play_from_ms': max(start_ms, a) - a, 'play_to_ms': min(end, b) - a,
                    'url': oauth.origin(ctx.config) + DOWNLOAD + '?' + urlencode({'ticket': ticket.decode('ascii')}),
                    'expires_at': expiry})
            return {'audio': {'conversation_id': cid, 'content_type': server_audio.CONTENT_TYPE,
                             'duration_ms': duration, 'start_ms': start_ms, 'end_ms': end, 'segments': segments}}
        try:
            return await run_in_threadpool(ctx.run, work)
        except Failure as error:
            raise ToolError(error.code) from None

    @server.tool(annotations=ToolAnnotations(readOnlyHint=True, destructiveHint=False,
                                            idempotentHint=True, openWorldHint=False),
                 meta=mcp_cards.tool_meta(mcp_cards.MOMENT_URI))  # PLAY1: an in-chat player where the app shows cards
    async def play_moment(conversation_id: str, start_ms: int, end_ms: int | None = None) -> dict[str, Any]:
        """Give the owner a tap-to-play link to hear one moment of a conversation in its own voices.

        Offer it whenever the exact words matter (an instruction, an amount, a name, who said what, a disputed
        detail), and whenever your answer rests on a recap or key detail rather than the transcript. start_ms/end_ms
        are offsets from the conversation start, as on transcript lines, key details, commitments and semantic_search
        passages; pass the moment's start_ms (playback begins 2 s earlier) and, optionally, where it ends. With no
        end_ms the clip runs 45 s; at most 2 minutes. Returns clip.play_url, a link that plays the trimmed moment in
        a browser, valid 24 hours and only while this connection is authorized and the audio is unchanged; and
        clip.lines, the transcript lines it covers. Put play_url in your answer as a link (for example "Hear it");
        never paste it anywhere else. clip is null with a reason when there is no audio to play: no-audio (none
        recorded or kept) or unavailable (the phone's own copy only, or not readable now; get_audio may still work).
        """
        access = get_access_token()
        if access is None or not access.subject:
            raise ToolError('Authentication required')
        account, cid = access.subject, conversation_id
        try:
            _integer(start_ms, 'start_ms')
            if end_ms is not None:
                _integer(end_ms, 'end_ms', minimum=start_ms + 1)  # the moment itself, not only the lead-in
        except Failure as error:
            raise ToolError(error.code + ': ' + ', '.join(error.fields)) from None

        def work(conn):
            cipher = mirror.account_cipher(conn, ctx.config, account)
            descriptor = server_audio.load(conn, cipher, account, cid)
            if descriptor is None:
                playable = server_audio.phone_copy_playable(conn, account, cid, None)  # a handed-off copy no longer counts
                return None, 'unavailable' if playable else 'no-audio'
            if not server_audio.available(conn, account, descriptor):
                return None, 'unavailable'
            duration = descriptor['end_ms'] - descriptor['start_ms']
            first = min(max(0, start_ms - CLIP_LEAD_MS), duration - 1)
            last = start_ms + CLIP_DEFAULT_MS if end_ms is None else end_ms
            last = min(duration, max(last, first + 1), first + CLIP_MAX_MS)
            expiry = ctx.now() + CLIP_LINK_MS
            ticket = _pack(mirror.ensure_key(ctx.config), {
                'kind': 'server-clip', 'account': account, 'conversation': cid,
                'digest': server_audio.digest(descriptor), 'start_ms': first, 'end_ms': last,
                'connection': access.claims['connection_id'], 'expires_at': expiry})
            return {'conversation_id': cid, 'start_ms': first, 'end_ms': last, 'duration_ms': last - first,
                    'play_url': oauth.origin(ctx.config) + CLIP + '?' + urlencode({'ticket': ticket.decode('ascii')}),
                    'content_type': server_audio.CONTENT_TYPE, 'expires_at': expiry}, None
        try:
            clip, reason = await run_in_threadpool(ctx.run, work)
        except Failure as error:
            raise ToolError(error.code) from None
        if clip is None:
            return {'clip': None, 'reason': reason}
        record = await run_in_threadpool(mirror.get_conversation, ctx.config, account, cid, True)
        if isinstance(record, dict):
            clip['title'] = record.get('title')
            started = record.get('started_at')
            clip['started_at'] = _iso(started) if isinstance(started, int) and not isinstance(started, bool) else None
            clip['transcript_timing'] = record.get('transcript_timing')
            clip['lines'] = [{k: line.get(k) for k in ('idx', 'start_ms', 'end_ms', 'speaker', 'text')}
                             for line in record.get('lines') or []
                             if line.get('start_ms', 0) < clip['end_ms'] and line.get('end_ms', 0) > clip['start_ms']]
        clip['open_url'] = mcp_links.conversation(cid)
        return {'clip': clip}
