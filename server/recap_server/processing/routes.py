"""Cloud processing API, stage 1: every `/v1/processing/` route of contract sections 1, 2, 6.1, 7.1, 7.5 and 9 except
the voiceprint routes (1.5).

Rules for every route (1.1): a session (`Authorization: Bearer`), then `X-Recap-Processing-Api` (422 when missing,
426 `upgrade-required` below `MIN_CLIENT_API`), then the writer check (409 `not-writer`), as the mirror routes do.
`capabilities` needs only a session; `usage` any session of the account. Every answer carries `server_time_ms`.
`X-Recap-Processing-Scope: hosted` limits a marked request to the account's isolated hosted scope (404
`not-found` without enrollment); unmarked requests keep their existing behavior. `capabilities` advertises
`hosted_audio_scope` so clients can require the marker before uploading or forgetting.
Path, query and headers are read by hand (`test_structure.py`). Every query names `account_id`; nothing here reads
another account's rows (`test_processing_isolation.py`). Logs name codes and counts only.

Uploads (1.4 to 1.6) are resumable and idempotent: a repeated begin with the same manifest answers the status, a
repeated chunk with the same bytes answers the status, a different manifest or different bytes are 409 `conflict`,
the same file under a new id is `duplicate`. Memory stays bounded: `BodyLimit` (app.py) admits at most 4 MiB for a
chunk, a chunk is encrypted in memory and written straight to its own file, and complete reads one chunk at a time.
No plaintext audio is ever written to disk.

It uses 1.2's modules directly: `keys.available` and `keys.account_key` (the master key and the account's data key,
contract 5.2), `store.Store` (`.rcp` files: `write`, `read_token`/`open_sealed`, `move`, `size`), `store.queue_purge`
and `store.queue_chunk` (purge rows), and `forget.apply` / `forget.enforce_segment` (6.1). A chunk's `.rcp` header
binds its logical id `store.audio_ident(account, segment, generation, index)`: the
generation is fixed when the upload begins and kept, flat beside the manifest's own keys, in the encrypted
`processing_upload.manifest` (`store.job_segment` reads `forgotten` and `forget_revision` from there), so complete
moves the chunks from `incoming/` to `audio/` without re-encrypting them. Incoming chunks have no `processing_chunk`
rows; the upload row names them (`next_index`), and `forget` and `abandon` purge them from there.

Kept-forever processing audio is not charged to the account's mirror quota: the disk floor
(`capacity`, 507 `disk-low`) is the safeguard.
"""
import hashlib
import json
import logging
import re
import struct

from fastapi import Request
from fastapi.responses import JSONResponse, Response
from starlette.concurrency import run_in_threadpool

from .. import server_audio, writers
from ..errors import Failure, conflict, invalid, not_found, not_writer
from ..objects import sessions_header
from . import forget, keys, queue, wake
from . import store as stores

LOG = logging.getLogger(__name__)

API = 1
MIN_CLIENT_API = 1
RESULT_FORMATS = [1]
NAMING_RULES = ['match-v1']
KIB = 1024
MIB = 1024 * KIB
CHUNK_BYTES = 1 * MIB  # The only chunk size (1.4).
CHUNK_FORMAT = 1  # The version of a chunk's logical id.
MAX_FILE_BYTES = 64 * MIB
MAX_DURATION_MS = 900_000
CHUNK_BODY = 4 * MIB  # BodyLimit (app.py): a PUT to `/chunks/{index}` or `/audio`.
BODY = 1 * MIB  # BodyLimit (app.py): any other processing body.
MAX_RANGES = 2000
MAX_FORGETS = 500
MAX_JOBS_PAGE = 100
STALE_UPLOAD_MS = 7 * 24 * 3600 * 1000
CODECS = {21}  # The pendant's codec byte (OmiGATT.swift:40).
HEADER = struct.Struct('<8sHBQ')  # RCAPOPUS, version, codec, start unix ms (CaptureStore.swift:20-22).
MAGIC = b'RCAPOPUS'
MODES = ('server_fallback', 'server_only', 'iphone')
PRIVATE_LEVELS = ('noCloudAI', 'noCloudAIOrClaude')
RECORDED_BY = ('pendant', 'phone')
ACK_OUTCOMES = ('applied', 'dropped-phone-first', 'rejected')
ACK_REASONS = ('sha-mismatch', 'forget-changed', 'clock-mismatch', 'out-of-span', 'embedding-incompatible',
               'format-unknown')
MAX_MS = 253402300799999  # 9999-12-31, as elsewhere in the server.
UID = re.compile(r'[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\Z')
SHA = re.compile(r'[0-9a-f]{64}\Z')
FORGET_ID = re.compile(r'[A-Za-z0-9._:-]{1,200}\Z')
ENROLLMENT = re.compile(r'enrollment:[A-Za-z0-9._-]{1,128}\Z')

PREFIX = '/v1/processing'
SCOPE_HEADER = 'x-recap-processing-scope'
SCOPE_HOSTED = 'hosted'
SEGMENT = PREFIX + '/segments/{segment_uid}'
UPLOAD = SEGMENT + '/uploads/{upload_id}'
JOB = PREFIX + '/jobs/{job_id}'


def unavailable():
    return Failure(503, 'processing-unavailable')


def _ready(ctx):
    """The master key is there (contract 5.2); otherwise every processing call but `capabilities` answers 503."""
    if not keys.available(ctx.config):
        raise unavailable()


def _cipher(ctx, conn, account, now_ms):
    """The account's data key, made (wrapped) at its first processing request, inside this transaction."""
    return keys.account_key(conn, ctx.config, account, now_ms=now_ms)


# -- Input. --------------------------------------------------------------------------------------------------------

def _api(request):
    value = request.headers.get('x-recap-processing-api', '')
    if not re.fullmatch(r'[0-9]{1,4}', value):
        raise invalid('x-recap-processing-api')
    if int(value) < MIN_CLIENT_API:
        raise Failure(426, 'upgrade-required')


def _hosted(request):
    """True for `X-Recap-Processing-Scope: hosted`; False when the header is absent."""
    value = request.headers.get(SCOPE_HEADER)
    if value is None:
        return False
    if value != SCOPE_HOSTED:
        raise invalid(SCOPE_HEADER)
    return True


def _account(ctx, conn, request, *, writer=True):
    session, account = ctx.authenticate(conn, sessions_header(request))
    _api(request)
    if writer and not writers.is_writer(conn, account, session):
        raise not_writer()
    from .. import hosted_delete, hosted_invites
    if _hosted(request) and hosted_invites.enrolled_at(conn, account) is None:
        raise not_found()
    return hosted_delete.processing_account(conn, account, now_ms=ctx.now())


def _targets(conn, account, *, hosted=False):
    if hosted:
        return (account,)
    from .. import hosted_invites
    owner = hosted_invites.owner_for_storage(conn, account)
    return (account,) if owner is None or owner == account else (account, owner)


def _uid(value, field):
    if not isinstance(value, str) or not UID.match(value):
        raise invalid(field)
    return value


def _path_uid(request, name):
    """A path id that is not a lowercase UUID names nothing."""
    value = request.path_params[name]
    if not UID.match(value):
        raise not_found()
    return value


def _int(value, field, *, minimum=0, maximum=MAX_MS):
    if type(value) is not int or not minimum <= value <= maximum:
        raise invalid(field)
    return value


def _object(raw):
    try:
        value = json.loads(raw or b'{}')
    except (ValueError, UnicodeError):
        raise invalid('body') from None
    if not isinstance(value, dict):
        raise invalid('body')
    return value


def _ranges(value, field, *, level=False):
    if not isinstance(value, list) or len(value) > MAX_RANGES:
        raise invalid(field)
    out = []
    for item in value:
        if not isinstance(item, dict):
            raise invalid(field)
        start, end = _int(item.get('start_ms'), field), _int(item.get('end_ms'), field)
        if end <= start:
            raise invalid(field)
        entry = {'start_ms': start, 'end_ms': end}
        if level:
            if item.get('level') not in PRIVATE_LEVELS:
                raise invalid(field)
            entry['level'] = item['level']
        out.append(entry)
    return out


def _manifest(raw):
    """The begin body (1.4), normalised to the keys this version knows (unknown keys are ignored, section 9)."""
    value = _object(raw)
    meta = {'upload_id': _uid(value.get('upload_id'), 'upload_id')}
    library = value.get('library_id')
    meta['library_id'] = None if library is None else _uid(library, 'library_id')
    if type(value.get('process')) is not bool:
        raise invalid('process')
    meta['process'] = value['process']
    if value.get('codec') not in CODECS or type(value.get('codec')) is not int:
        raise invalid('codec')
    meta['codec'] = value['codec']
    meta['start_ms'] = _int(value.get('start_ms'), 'start_ms')
    meta['end_ms'] = _int(value.get('end_ms'), 'end_ms')
    if not 0 < meta['end_ms'] - meta['start_ms'] <= MAX_DURATION_MS:
        raise invalid('end_ms')
    meta['bytes'] = _int(value.get('bytes'), 'bytes', minimum=HEADER.size, maximum=MAX_FILE_BYTES)
    if not isinstance(value.get('sha256'), str) or not SHA.match(value['sha256']):
        raise invalid('sha256')
    meta['sha256'] = value['sha256']
    if value.get('chunk_bytes') != CHUNK_BYTES or type(value.get('chunk_bytes')) is not int:
        raise invalid('chunk_bytes')
    meta['chunk_bytes'] = CHUNK_BYTES
    if value.get('chunk_count') != -(-meta['bytes'] // CHUNK_BYTES) or type(value.get('chunk_count')) is not int:
        raise invalid('chunk_count')
    meta['chunk_count'] = value['chunk_count']
    meta['forget_revision'] = _int(value.get('forget_revision'), 'forget_revision', maximum=2 ** 62)
    meta['forgotten'] = _ranges(value.get('forgotten'), 'forgotten')
    meta['private'] = _ranges(value.get('private'), 'private', level=True)
    if value.get('recorded_by') not in RECORDED_BY:
        raise invalid('recorded_by')
    meta['recorded_by'] = value['recorded_by']
    return meta


def _pack(cipher, value):
    return cipher.encrypt(json.dumps(value, separators=(',', ':'), sort_keys=True).encode())


def _unpack(cipher, value):
    return json.loads(cipher.decrypt(value))


def _answer(ctx, body):
    return {'server_time_ms': ctx.now(), **body}


# -- Rows. ---------------------------------------------------------------------------------------------------------

_SEGMENT_FIELDS = ('segment_uid', 'start_ms', 'end_ms', 'codec', 'generation', 'bytes', 'sha256', 'phone_sha256',
                   'upload_id', 'chunk_count', 'process', 'tier', 'remote_at')


def _segment(conn, account, segment_uid):
    row = conn.execute('SELECT ' + ', '.join(_SEGMENT_FIELDS) + ' FROM processing_segment '
                       'WHERE account_id = ? AND segment_uid = ?', (account, segment_uid)).fetchone()
    return None if row is None else dict(zip(_SEGMENT_FIELDS, row))


def _merge_private(conn, cipher, account, segment_uid, ranges, now):
    """Adds `ranges` to the segment's sealed No cloud AI ranges (a union: a private range is never dropped here); True
    when the set grew.
    Forgotten ranges come in as the strictest level, so they never reach a cloud transcriber or a voices relay."""
    row = conn.execute('SELECT private FROM processing_segment WHERE account_id = ? AND segment_uid = ?',
                       (account, segment_uid)).fetchone()
    stored = _unpack(cipher, row[0])  # unreadable: the request fails rather than run as if nothing were private
    have = {(int(r['start_ms']), int(r['end_ms'])) for r in stored}
    added = []
    for r in ranges:
        span = (int(r['start_ms']), int(r['end_ms']))
        if span not in have:
            have.add(span)
            added.append({'start_ms': span[0], 'end_ms': span[1], 'level': r.get('level') or PRIVATE_LEVELS[-1]})
    if added:
        conn.execute('UPDATE processing_segment SET private = ?, updated_at = ? WHERE account_id = ? '
                     'AND segment_uid = ?', (_pack(cipher, stored + added), now, account, segment_uid))
    return bool(added)


def _upload(conn, account, upload_id):
    row = conn.execute('SELECT segment_uid, manifest, state, next_index, created_at FROM processing_upload '
                       'WHERE account_id = ? AND upload_id = ?', (account, upload_id)).fetchone()
    return None if row is None else dict(zip(('segment_uid', 'manifest', 'state', 'next_index', 'created_at'), row))


def _upload_view(upload_id, state, next_index, meta):
    return {'upload_id': upload_id, 'state': state, 'next_index': next_index, 'chunk_count': meta['chunk_count'],
            'chunk_bytes': meta['chunk_bytes']}


def _tombstoned(conn, account, segment_uid, start_ms, end_ms):
    """A forget covers the whole span: deleted whole (1.4 rule 4, 6.1 step 1)."""
    return conn.execute('SELECT 1 FROM processing_forget WHERE account_id = ? AND segment_uid = ? '
                        'AND (whole = 1 OR (start_ms <= ? AND end_ms >= ?)) LIMIT 1',
                        (account, segment_uid, start_ms, end_ms)).fetchone() is not None


def _missing(conn, account, segment_uid, upload):
    """An upload the server no longer has: 409 `segment-deleted` when a whole-segment forget removed it (the phone
    marks its row deleted and stops), otherwise 404."""
    if upload is None and conn.execute('SELECT 1 FROM processing_forget WHERE account_id = ? AND segment_uid = ? '
                                       'AND whole = 1', (account, segment_uid)).fetchone() is not None:
        return Failure(409, 'segment-deleted')
    return not_found()


def _summary_job(job, hosted=False):
    out = {'job_id': job['job_id'], 'kind': job['kind'], 'state': job['state']}
    if hosted:
        out['error'] = job['error']
        out['lease_expires_at'] = job['lease_expires_at']
        if job['hosted_pause_error'] is not None:
            out['hosted_pause'] = {'error': job['hosted_pause_error'],
                                   'reset_at_ms': job['hosted_pause_reset_at']}
    return out


def segment_view(conn, account, segment_uid, *, hosted=False):
    """1.7. None when the server has never heard of the segment."""
    forgotten = [{'start_ms': s, 'end_ms': e, 'forget_id': f, 'state': st} for f, s, e, st in conn.execute(
        'SELECT forget_id, start_ms, end_ms, state FROM processing_forget WHERE account_id = ? AND segment_uid = ? '
        'ORDER BY start_ms, forget_id', (account, segment_uid))]
    jobs = [_summary_job(j, hosted) for j in queue.segment_jobs(conn, account, segment_uid)]
    seg = _segment(conn, account, segment_uid)
    if seg is None:
        if not forgotten and not jobs:
            return None
        whole = conn.execute('SELECT 1 FROM processing_forget WHERE account_id = ? AND segment_uid = ? AND whole = 1',
                             (account, segment_uid)).fetchone() is not None
        return {'segment_uid': segment_uid, 'present': False, 'tombstoned': whole, 'forgotten': forgotten,
                'jobs': jobs}
    return {'segment_uid': segment_uid, 'present': True, 'generation': seg['generation'], 'sha256': seg['sha256'],
            'phone_sha256': seg['phone_sha256'], 'bytes': seg['bytes'], 'tier': seg['tier'],
            'start_ms': seg['start_ms'], 'end_ms': seg['end_ms'], 'forgotten': forgotten, 'jobs': jobs}


def _held_inputs(ctx, conn, account, segment_uid, view):
    """What `_audio_where` needs, read under the request's connection: None when there is nothing to check, the string
    `forget-pending` while any Forget of the segment is unfinished, else (key, SegmentInput)."""
    if not view.get('present'):
        return None
    if any(f['state'] != 'done' for f in view.get('forgotten') or []):
        return 'forget-pending'
    try:
        key = stores.account_key(conn, ctx.config, account)
        return key, stores.job_segment(conn, key, account, segment_uid, view['generation'])
    except Exception:  # noqa: BLE001  no key, a generation rewritten since, an unreadable manifest: nothing to hold
        return 'missing'


def _audio_where(ctx, account, inputs):
    """AUDKEEP2: where the segment's capture file is right now. `bucket` only after the whole file was read back from
    the bucket and checked (server_audio.read_segment); a file on this host is only looked for (present at its size)."""
    if inputs is None:
        return 'missing'
    if isinstance(inputs, str):
        return inputs
    key, segment = inputs
    if not segment.chunks:
        return 'missing'
    if all(c.location == 'remote' for c in segment.chunks):
        try:
            remote = server_audio.bucket_for([segment])
        except server_audio.Unavailable:  # an unreadable bucket setting: nothing held, not a 500
            return 'missing'
        if remote is None:
            return 'missing'
        try:
            server_audio.read_segment(ctx.config, key, account, segment, remote)
            return 'bucket'
        except server_audio.Unavailable:
            return 'missing'
        finally:
            server_audio.close_bucket(remote)
    store = stores.Store(ctx.config)
    for chunk in segment.chunks:
        if chunk.location != 'local':
            continue
        try:
            if store.path(account, chunk.file).stat().st_size != chunk.cipher_bytes:
                return 'missing'
        except OSError:
            return 'missing'
    return 'host'


def abandon(conn, account, upload_id, now_ms):
    """An upload that will never complete: `abandoned`, and its incoming chunk files queued for purge."""
    upload = _upload(conn, account, upload_id)
    if upload is None or upload['state'] != 'receiving':
        return False
    conn.execute("UPDATE processing_upload SET state = 'abandoned' WHERE account_id = ? AND upload_id = ? "
                 "AND state = 'receiving'", (account, upload_id))
    for index in range(upload['next_index']):
        stores.queue_purge(conn, account, 'local', stores.incoming_path(upload_id, index), now_ms)
    return True


def abandon_stale_uploads(conn, now_ms, *, account=None):
    """Uploads left `receiving` for 7 days are abandoned and their files purged (1.6). Begin runs it for its own
    account; 1.4's daily task may run it for every account (ids only, then per account)."""
    if account is None:
        rows = conn.execute("/* all accounts: ids only */ SELECT account_id, upload_id FROM processing_upload "
                            "WHERE state = 'receiving' AND created_at <= ?", (now_ms - STALE_UPLOAD_MS,)).fetchall()
    else:
        rows = conn.execute("SELECT account_id, upload_id FROM processing_upload WHERE account_id = ? "
                            "AND state = 'receiving' AND created_at <= ?",
                            (account, now_ms - STALE_UPLOAD_MS)).fetchall()
    return sum(abandon(conn, a, u, now_ms) for a, u in rows)


def _cipher_bytes(nbytes):
    """What one Fernet `.rcp` file of `nbytes` takes on disk, at most (base64 of the token plus the RCPF header)."""
    return (nbytes + 1024) * 4 // 3 + 4096


def _stored(cipher, upload):
    """The upload's manifest as begin normalised it, and the generation it was planned for."""
    value = _unpack(cipher, upload['manifest'])
    return {k: v for k, v in value.items() if k != 'generation'}, value['generation']


def _open_chunk(ctx, cipher, account, segment_uid, generation, index, relative):
    """(plaintext, token) of a stored chunk; None when it does not open as that chunk."""
    try:
        token = stores.Store(ctx.config).read_token(account, relative)
        return stores.open_sealed(cipher, stores.audio_ident(account, segment_uid, generation, index), token), token
    except (FileNotFoundError, stores.Unreadable):
        return None


def _wants_process_job(conn, account, segment_uid):
    """A keep-only copy can be promoted (1.4 rule 2) when the segment has no open `process` job and no result the
    phone did not reject."""
    if any(j['kind'] == 'process' for j in queue.open_jobs(conn, account, segment_uid)):
        return False
    return conn.execute("SELECT 1 FROM processing_result r JOIN processing_job j "
                        "ON j.account_id = r.account_id AND j.job_id = r.job_id "
                        "WHERE r.account_id = ? AND r.segment_uid = ? AND j.kind = 'process' "
                        "AND (r.ack IS NULL OR r.ack != 'rejected') LIMIT 1",
                        (account, segment_uid)).fetchone() is None


def _complete_view(conn, account, segment_uid, *, hosted=False):
    seg = _segment(conn, account, segment_uid)
    jobs = [j for j in queue.segment_jobs(conn, account, segment_uid) if j['kind'] == 'process']
    open_ = [j for j in jobs if j['state'] in queue.OPEN]
    job = (open_ or jobs or [None])[-1] if seg is not None and seg['process'] else None
    if job is None:
        view = None
    else:
        view = {'job_id': job['job_id'], 'state': job['state'], 'lease_expires_at': job['lease_expires_at']}
        if hosted:
            view['error'] = job['error']
            if job['hosted_pause_error'] is not None:
                view['hosted_pause'] = {'error': job['hosted_pause_error'],
                                        'reset_at_ms': job['hosted_pause_reset_at']}
    return {'segment': None if seg is None else {'segment_uid': segment_uid, 'generation': seg['generation'],
                                                 'sha256': seg['sha256'], 'tier': seg['tier']}, 'job': view}


def _read_header(data, meta):
    if len(data) < HEADER.size:
        raise invalid('body')
    magic, version, codec, start = HEADER.unpack_from(data)
    if magic != MAGIC or version != 1:
        raise invalid('body')
    if codec != meta['codec']:
        raise invalid('codec')
    if start != meta['start_ms']:
        raise invalid('start_ms')


def _purge_now(ctx, account):
    """This account's purges, run right after its forgets are stored (the runner also runs hourly for everyone from
    `deletion.cleanup`). A failure leaves every purge queued for the next pass; the forget then answers `pending`."""
    try:
        stores.run_purges(ctx.config, now_ms=ctx.now(), busy_timeout_ms=ctx.config.busy_timeout_ms, account_id=account)
    except Exception as error:  # noqa: BLE001 - the answer is still right; the forget stays pending
        LOG.warning('processing purge after forget: %s', type(error).__name__)


def _forget_states(conn, account, answered):
    """The forgets' states after the purge runner, read again (pending on either stored account wins)."""
    accounts = (account,) if isinstance(account, str) else tuple(account)
    out = {}
    for forget_id, state in answered.items():
        states = []
        for target in accounts:
            row = conn.execute('SELECT state FROM processing_forget WHERE account_id = ? AND forget_id = ?',
                               (target, forget_id)).fetchone()
            if row is not None:
                states.append(row[0])
        out[forget_id] = next((value for value in states if value != 'done'), 'done' if states else state)
    return out


def send_wakes(ctx):
    """The API's half of processing-done wakes: send, through `ctx.push_notify` (APNs), the wakes the networkless
    worker recorded (processing/wake.py). The app runs this every `Config.wake_seconds`."""
    config = ctx.config
    from .. import db, hosted_invites

    def notify(account):
        conn = db.connect(config.database_path, busy_timeout_ms=config.busy_timeout_ms)
        try:
            owner = hosted_invites.owner_for_storage(conn, account)
        finally:
            conn.close()
        return ctx.push_notify(owner or account)

    return wake.drain(config.database_path, notify, ctx.clock, busy_timeout_ms=config.busy_timeout_ms)


def _job_page(request):
    values = []
    for name, default, minimum, maximum in (('after', 0, 0, 2 ** 62), ('limit', MAX_JOBS_PAGE, 1, MAX_JOBS_PAGE)):
        given = request.query_params.getlist(name)
        if len(given) > 1 or (given and not re.fullmatch(r'[0-9]{1,19}', given[0])):
            raise invalid(name)
        value = int(given[0]) if given else default
        if not minimum <= value <= maximum:
            raise invalid(name)
        values.append(value)
    return tuple(values)


def register(app, ctx):
    def run(work):
        return run_in_threadpool(ctx.run, work)

    @app.get(PREFIX + '/capabilities')
    async def capabilities(request: Request):
        """Section 9. Any session; no API header, so an app of any version can ask."""
        def work(conn):
            ctx.authenticate(conn, sessions_header(request))
            processing = keys.available(ctx.config)
            voices = processing and any(getattr(r, 'path', '').startswith(PREFIX + '/voices') for r in app.routes)
            return _answer(ctx, {'api': API, 'min_client_api': MIN_CLIENT_API, 'result_formats': RESULT_FORMATS,
                                 'naming_rules': NAMING_RULES, 'processing': processing, 'voices': voices,
                                 'hosted_audio_scope': True})
        return await run(work)

    # -- Upload (1.4 to 1.7). ------------------------------------------------------------------------------------

    @app.post(SEGMENT + '/uploads')
    async def begin(request: Request):
        raw = await request.body()

        def work(conn):
            account = _account(ctx, conn, request)
            _ready(ctx)
            segment_uid = _path_uid(request, 'segment_uid')
            meta = _manifest(raw)
            now = ctx.now()
            cipher = _cipher(ctx, conn, account, now)
            old = _upload(conn, account, meta['upload_id'])
            if old is not None:  # Rule 1: resume, or the same id for something else.
                if old['segment_uid'] != segment_uid or _stored(cipher, old)[0] != meta:
                    raise conflict()
                return _answer(ctx, {'upload': _upload_view(meta['upload_id'], old['state'], old['next_index'], meta),
                                     'segment': segment_view(conn, account, segment_uid, hosted=_hosted(request))})
            if _tombstoned(conn, account, segment_uid, meta['start_ms'], meta['end_ms']):  # Rule 4.
                raise Failure(409, 'segment-deleted')
            found_owner = found_seg = None
            for target in _targets(conn, account, hosted=_hosted(request)):
                candidate = _segment(conn, target, segment_uid)
                if candidate is not None and meta['sha256'] in (candidate['sha256'], candidate['phone_sha256']):
                    found_owner, found_seg = target, candidate
                    break
            if found_owner is not None:  # Rule 2, across the logical account's scopes.
                # The bytes are the same, but the phone recomputes its No cloud AI ranges (and its forgets) on every
                # prepare: keep them before any job runs, so no job reads an older, smaller private set.
                # A job already running read the smaller set: it is cancelled (the worker stops it at its next
                # heartbeat) and remade, so the new one runs with every range. Nothing grew: no job is touched.
                owner_cipher = cipher if found_owner == account else _cipher(ctx, conn, found_owner, now)
                if (_merge_private(conn, owner_cipher, found_owner, segment_uid,
                                   meta['private'] + meta['forgotten'], now)
                        and any(j['state'] == 'running'
                                for j in queue.open_jobs(conn, found_owner, segment_uid))):
                    queue.replace_open(conn, found_owner, segment_uid, found_seg['upload_id'],
                                       found_seg['generation'], now)
                if meta['process'] and _wants_process_job(conn, found_owner, segment_uid):
                    conn.execute('UPDATE processing_segment SET process = 1, updated_at = ? '
                                 'WHERE account_id = ? AND segment_uid = ?', (now, found_owner, segment_uid))
                    queue.create(conn, found_owner, segment_uid, found_seg['upload_id'], found_seg['generation'],
                                 'process', lease_expires_at=now + queue.LEASE_AT_UPLOAD_MS, now_ms=now)
                return _answer(ctx, {'upload': _upload_view(meta['upload_id'], 'duplicate', meta['chunk_count'], meta),
                                     'segment': segment_view(conn, found_owner, segment_uid, hosted=_hosted(request))})
            seg = _segment(conn, account, segment_uid)
            # Rule 3 (or a first upload): a new version, whose generation is fixed now (it is part of every chunk's
            # logical id). Older open uploads of the segment will never complete.
            ctx.capacity.check()  # Below the disk floor every upload step answers 507 disk-low; polls still answer.
            for (other,) in conn.execute("SELECT upload_id FROM processing_upload WHERE account_id = ? "
                                         "AND segment_uid = ? AND state = 'receiving'",
                                         (account, segment_uid)).fetchall():
                abandon(conn, account, other, now)
            abandon_stale_uploads(conn, now, account=account)
            generation = 0 if seg is None else seg['generation'] + 1
            # Flat, so `store.job_segment` finds `forgotten` and `forget_revision`; `generation` is the planned one.
            encrypted = _pack(cipher, {**meta, 'generation': generation})
            conn.execute('INSERT INTO processing_upload(account_id, upload_id, segment_uid, manifest, state, '
                         "next_index, created_at) VALUES (?, ?, ?, ?, 'receiving', 0, ?)",
                         (account, meta['upload_id'], segment_uid, encrypted, now))
            return _answer(ctx, {'upload': _upload_view(meta['upload_id'], 'receiving', 0, meta),
                                 'segment': segment_view(conn, account, segment_uid, hosted=_hosted(request))})
        return await run(work)

    @app.get(SEGMENT + '/uploads')
    async def upload_status(request: Request):
        def work(conn):
            account = _account(ctx, conn, request)
            _ready(ctx)
            segment_uid = _path_uid(request, 'segment_uid')
            given = request.query_params.getlist('upload_id')
            if len(given) != 1 or not UID.match(given[0]):
                raise invalid('upload_id')
            upload = _upload(conn, account, given[0])
            if upload is None or upload['segment_uid'] != segment_uid:
                raise not_found()
            meta, _generation = _stored(_cipher(ctx, conn, account, ctx.now()), upload)
            return _answer(ctx, {'upload': _upload_view(given[0], upload['state'], upload['next_index'], meta),
                                 'segment': segment_view(conn, account, segment_uid, hosted=_hosted(request))})
        return await run(work)

    @app.put(UPLOAD + '/chunks/{index}')
    async def put_chunk(request: Request):
        raw = await request.body()  # BodyLimit gives this route at most CHUNK_BODY.

        def work(conn):
            account = _account(ctx, conn, request)
            _ready(ctx)
            segment_uid, upload_id = _path_uid(request, 'segment_uid'), _path_uid(request, 'upload_id')
            index = request.path_params['index']
            if not re.fullmatch(r'[0-9]{1,5}', index):
                raise invalid('index')
            index = int(index)
            upload = _upload(conn, account, upload_id)
            if upload is None or upload['segment_uid'] != segment_uid:
                raise _missing(conn, account, segment_uid, upload)
            now = ctx.now()
            cipher = _cipher(ctx, conn, account, now)
            meta, generation = _stored(cipher, upload)
            if index >= meta['chunk_count']:
                raise conflict()
            expected = min(CHUNK_BYTES, meta['bytes'] - index * CHUNK_BYTES)
            digest = request.headers.get('x-chunk-sha256', '')
            if not SHA.match(digest):
                raise invalid('x-chunk-sha256')
            if len(raw) != expected:
                raise invalid('body')
            if hashlib.sha256(raw).hexdigest() != digest:
                raise invalid('x-chunk-sha256')

            def status():
                current = _upload(conn, account, upload_id)
                return _answer(ctx, {'upload': _upload_view(upload_id, current['state'], current['next_index'], meta),
                                     'segment': None})
            if upload['state'] == 'complete':  # A replay after complete: compare with the stored chunk.
                row = conn.execute("SELECT file, generation FROM processing_chunk WHERE account_id = ? "
                                   "AND segment_uid = ? AND upload_id = ? AND idx = ? AND location = 'local'",
                                   (account, segment_uid, upload_id, index)).fetchone()
                if row is not None:
                    opened = _open_chunk(ctx, cipher, account, segment_uid, row[1], index, row[0])
                    if opened is None or opened[0] != raw:
                        raise conflict()
                return status()
            if upload['state'] != 'receiving':
                raise conflict()
            relative = stores.incoming_path(upload_id, index)
            if index < upload['next_index']:  # The mirror's replay rule (mirror_audio.py:173-179).
                opened = _open_chunk(ctx, cipher, account, segment_uid, generation, index, relative)
                if opened is None or opened[0] != raw:
                    raise conflict()
                return status()
            if index != upload['next_index']:
                raise conflict()
            # No quota here: kept processing audio is not charged to the mirror quota; the disk floor is the guard.
            reservation = ctx.capacity.reserve(_cipher_bytes(len(raw)), 2)
            try:
                stores.Store(ctx.config).write(cipher, stores.audio_ident(account, segment_uid, generation, index),
                                               relative, raw)
                conn.execute('UPDATE processing_upload SET next_index = ? WHERE account_id = ? AND upload_id = ? '
                             "AND state = 'receiving' AND next_index = ?", (index + 1, account, upload_id, index))
            finally:
                reservation.release()
            return status()
        return await run(work)

    @app.post(UPLOAD + '/complete')
    async def complete(request: Request):
        raw = await request.body()

        def work(conn):
            account = _account(ctx, conn, request)
            _ready(ctx)
            store = stores.Store(ctx.config)
            segment_uid, upload_id = _path_uid(request, 'segment_uid'), _path_uid(request, 'upload_id')
            _object(raw)
            upload = _upload(conn, account, upload_id)
            if upload is None or upload['segment_uid'] != segment_uid:
                raise _missing(conn, account, segment_uid, upload)
            now = ctx.now()
            cipher = _cipher(ctx, conn, account, now)
            meta, generation = _stored(cipher, upload)
            if upload['state'] == 'complete':
                return _answer(ctx, _complete_view(conn, account, segment_uid, hosted=_hosted(request)))
            if upload['state'] != 'receiving' or upload['next_index'] != meta['chunk_count']:
                raise conflict()
            ctx.capacity.check()
            if _tombstoned(conn, account, segment_uid, meta['start_ms'], meta['end_ms']):
                abandon(conn, account, upload_id, now)
                raise Failure(409, 'segment-deleted')
            seg = _segment(conn, account, segment_uid)
            if seg is not None and seg['generation'] >= generation:
                # A server-side forget rewrote the segment while this upload was open: the phone's file is stale,
                # and this upload's generation is taken. The phone starts a new upload of its rewritten file.
                abandon(conn, account, upload_id, now)
                raise conflict()
            # Check the whole file one chunk at a time, in memory; nothing moves until it is right.
            whole, total, tokens = hashlib.sha256(), 0, []
            try:
                for index in range(meta['chunk_count']):
                    opened = _open_chunk(ctx, cipher, account, segment_uid, generation, index,
                                         stores.incoming_path(upload_id, index))
                    if opened is None:
                        raise invalid('sha256')
                    data, token = opened
                    if index == 0:
                        _read_header(data, meta)
                    whole.update(data)
                    total += len(data)
                    tokens.append((len(token), hashlib.sha256(token).hexdigest()))
                    del data, token, opened
                if total != meta['bytes'] or whole.hexdigest() != meta['sha256']:
                    raise invalid('sha256')
            except Failure:
                abandon(conn, account, upload_id, now)  # The refusal commits; the phone starts a new id.
                raise
            moved = []
            conn.execute('SAVEPOINT complete_upload')
            try:
                if seg is not None:  # Rule 3: the old generation goes, and its upload is superseded.
                    for file, location in conn.execute(
                            'SELECT file, location FROM processing_chunk WHERE account_id = ? AND segment_uid = ?',
                            (account, segment_uid)).fetchall():
                        stores.queue_chunk(conn, account, file, location,
                                           stores.object_tier(seg['tier'], seg['remote_at']), now)
                    conn.execute('DELETE FROM processing_chunk WHERE account_id = ? AND segment_uid = ?',
                                 (account, segment_uid))
                    conn.execute("UPDATE processing_upload SET state = 'superseded' WHERE account_id = ? "
                                 "AND segment_uid = ? AND state = 'complete'", (account, segment_uid))
                for index, (cipher_bytes, cipher_sha) in enumerate(tokens):
                    source = stores.incoming_path(upload_id, index)
                    path = stores.audio_path(segment_uid, generation, index)
                    if store.size(account, path) is not None:
                        store.unlink(account, path)  # Left by a crash between a rename and its commit: no row names it.
                    store.move(account, source, path)
                    moved.append((source, path))
                    conn.execute('INSERT INTO processing_chunk(account_id, segment_uid, generation, idx, upload_id, '
                                 "file, cipher_bytes, cipher_sha256, location) VALUES (?, ?, ?, ?, ?, ?, ?, ?, 'local')",
                                 (account, segment_uid, generation, index, upload_id, path, cipher_bytes, cipher_sha))
                private = _pack(cipher, meta['private'])
                values = (meta['start_ms'], meta['end_ms'], meta['codec'], generation, meta['bytes'], meta['sha256'],
                          meta['sha256'], upload_id, meta['chunk_count'], private, int(meta['process']), now)
                if seg is None:
                    conn.execute('INSERT INTO processing_segment(start_ms, end_ms, codec, generation, bytes, sha256, '
                                 'phone_sha256, upload_id, chunk_count, private, process, updated_at, created_at, '
                                 'account_id, segment_uid) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
                                 (*values, now, account, segment_uid))
                else:
                    conn.execute("UPDATE processing_segment SET start_ms = ?, end_ms = ?, codec = ?, generation = ?, "
                                 "bytes = ?, sha256 = ?, phone_sha256 = ?, upload_id = ?, chunk_count = ?, "
                                 "private = ?, process = ?, updated_at = ?, tier = 'hot', remote_at = NULL "
                                 'WHERE account_id = ? AND segment_uid = ?', (*values, account, segment_uid))
                conn.execute("UPDATE processing_upload SET state = 'complete', completed_at = ? WHERE account_id = ? "
                             'AND upload_id = ?', (now, account, upload_id))
                # Jobs on the old version are cancelled; an `improve` is remade on the new one (2.2: leases from K).
                lease = now + queue.LEASE_AT_UPLOAD_MS
                improve = [j for j in queue.cancel_open(conn, account, segment_uid, now) if j['kind'] == 'improve']
                # Tombstones recorded before or during the upload mask it now (6.1 step 1): a whole range deletes it,
                # a partial one rewrites it to a new generation.
                forget.enforce_segment(conn, ctx.config, account, segment_uid, now_ms=now)
            except BaseException:
                # Any failure (a refusal too, which ctx.run would commit) undoes the rows to here; the files go back
                # to where the still-receiving upload names them.
                conn.execute('ROLLBACK TO complete_upload')
                conn.execute('RELEASE complete_upload')
                for source, path in reversed(moved):
                    try:
                        store.move(account, path, source)
                    except OSError:
                        LOG.error('processing complete: a chunk could not be moved back')
                raise
            conn.execute('RELEASE complete_upload')
            seg = _segment(conn, account, segment_uid)
            if seg is None:
                raise Failure(409, 'segment-deleted')  # Commits: the deletion stands, its purges are queued.
            for _job in improve:
                queue.create(conn, account, segment_uid, upload_id, seg['generation'], 'improve',
                             lease_expires_at=lease, now_ms=now)
            if meta['process']:
                queue.create(conn, account, segment_uid, upload_id, seg['generation'], 'process',
                             lease_expires_at=lease, now_ms=now)
            LOG.info('processing upload complete: %d chunks, %d bytes', meta['chunk_count'], meta['bytes'])
            return _answer(ctx, _complete_view(conn, account, segment_uid, hosted=_hosted(request)))
        return await run(work)

    @app.get(SEGMENT)
    async def segment(request: Request):
        """1.7, with AUDKEEP2's `audio` and `audio_held` (issue #800). `audio_held` is true, and `sha256` given, only
        when the segment's whole capture file was just read back from the bucket and matched its sha256: the iPhone
        frees its own copy on that answer alone. `audio` says where the file is now: `bucket`, `host` (this host only,
        which the nightly backup does not carry, so not a held copy), `missing` (the rows outlived the files, as after
        a restore onto a fresh volume), or `forget-pending`. Nothing here is saved: every answer is a fresh check."""
        def work(conn):
            account = _account(ctx, conn, request)
            _ready(ctx)
            segment_uid = _path_uid(request, 'segment_uid')
            for target in _targets(conn, account, hosted=_hosted(request)):
                view = segment_view(conn, target, segment_uid)
                if view is not None:
                    return target, view, _held_inputs(ctx, conn, target, segment_uid, view)
            raise not_found()
        account, view, inputs = await run(work)
        if view.get('present'):
            where = await run_in_threadpool(_audio_where, ctx, account, inputs)
            view = {**view, 'audio': where, 'audio_held': where == 'bucket'}
            if where != 'bucket':
                view['sha256'] = None
        return _answer(ctx, {'segment': view})

    @app.get(SEGMENT + '/audio')
    async def segment_audio(request: Request):
        """AUDKEEP1: the segment's capture file, for an iPhone that freed its own copy (it keeps 30 days and bookmarked
        conversations) and needs it again to play. The current generation, read into memory from this host or the
        bucket and checked; nothing is written here. 409 `forget-pending` while any Forget of the segment is not done,
        so audio a Forget is removing is never handed back; 404 when the server has none."""
        def work(conn):
            account = _account(ctx, conn, request, writer=False)
            _ready(ctx)
            segment_uid = _path_uid(request, 'segment_uid')
            for target in _targets(conn, account, hosted=_hosted(request)):
                seg = _segment(conn, target, segment_uid)
                if seg is None or seg['upload_id'] is None:
                    continue
                if conn.execute("SELECT 1 FROM processing_forget WHERE account_id = ? AND segment_uid = ? "
                                "AND state != 'done' LIMIT 1", (target, segment_uid)).fetchone() is not None:
                    raise Failure(409, 'forget-pending')
                key = stores.account_key(conn, ctx.config, target)
                try:
                    return target, seg, key, stores.job_segment(conn, key, target, segment_uid, seg['generation'])
                except stores.StaleGeneration:
                    raise not_found() from None
            raise not_found()
        account, seg, key, segment = await run(work)

        def read():
            remote = server_audio.bucket_for([segment])
            try:
                return server_audio.read_segment(ctx.config, key, account, segment, remote)
            finally:
                server_audio.close_bucket(remote)
        try:
            data = await run_in_threadpool(read)
        except server_audio.Unavailable:
            raise not_found() from None
        return Response(data, media_type='application/octet-stream', headers={
            'Cache-Control': 'no-store', 'X-Content-Type-Options': 'nosniff', 'X-Recap-Sha256': seg['sha256'],
            'X-Recap-Generation': str(seg['generation'])})

    @app.post(SEGMENT + '/jobs')
    async def improve(request: Request):
        """2.7: `{"kind": "improve"}` for a stored segment. An open improve job is answered again, not doubled."""
        raw = await request.body()

        def work(conn):
            account = _account(ctx, conn, request)
            _ready(ctx)
            segment_uid = _path_uid(request, 'segment_uid')
            if _object(raw).get('kind') != 'improve':
                raise invalid('kind')
            for account in _targets(conn, account, hosted=_hosted(request)):
                seg = _segment(conn, account, segment_uid)
                if seg is not None:
                    break
            if seg is None:
                raise not_found()
            now = ctx.now()
            job = next((j for j in queue.open_jobs(conn, account, segment_uid) if j['kind'] == 'improve'), None)
            if job is None:
                job = queue.create(conn, account, segment_uid, seg['upload_id'], seg['generation'], 'improve',
                                   lease_expires_at=now + queue.LEASE_AT_UPLOAD_MS, now_ms=now)
            return _answer(ctx, {'job': queue.view(job)})
        return await run(work)

    # -- Jobs (2.5 to 3.1). ---------------------------------------------------------------------------------------

    @app.get(PREFIX + '/jobs')
    async def jobs(request: Request):
        def work(conn):
            account = _account(ctx, conn, request)
            _ready(ctx)
            after, limit = _job_page(request)
            targets = _targets(conn, account, hosted=_hosted(request))
            found, cursor, more = queue.events(conn, account, after, limit,
                                               fallback_account=targets[1] if len(targets) > 1 else None)
            return _answer(ctx, {'jobs': found, 'cursor': cursor, 'more': more})
        return await run(work)

    @app.post(JOB + '/release')
    async def release(request: Request):
        raw = await request.body()

        def work(conn):
            account = _account(ctx, conn, request)
            _ready(ctx)
            job_id = _path_uid(request, 'job_id')
            reason = _object(raw).get('reason')
            if reason not in queue.RELEASE_REASONS:
                raise invalid('reason')
            hosted = _hosted(request)
            for account in _targets(conn, account, hosted=hosted):
                outcome, job = queue.release(conn, account, job_id, reason, ctx.now(), hosted=hosted)
                if outcome != 'not-found':
                    return outcome, _answer(ctx, {'job': queue.view(job)})
            raise not_found()
        outcome, body = await run(work)
        if outcome == 'released':
            return body
        extra = {'lease_expires_at': body['job']['lease_expires_at']} if outcome == 'leased' else {}
        return JSONResponse({'error': outcome, **extra, **body}, status_code=409)

    @app.post(JOB + '/requeue')
    async def requeue(request: Request):
        """Server only: try a waiting job now. 200 with the job when it is queued
        now (or already running); 409 `done` (apply the result) or 409 `conflict` when it has ended."""
        raw = await request.body()

        def work(conn):
            account = _account(ctx, conn, request)
            _ready(ctx)
            job_id = _path_uid(request, 'job_id')
            _object(raw)
            for account in _targets(conn, account, hosted=_hosted(request)):
                outcome, job = queue.requeue(conn, account, job_id, ctx.now())
                if outcome != 'not-found':
                    return outcome, _answer(ctx, {'job': queue.view(job)})
            raise not_found()
        outcome, body = await run(work)
        if outcome in ('requeued', 'running'):
            return body
        return JSONResponse({'error': 'done' if outcome == 'done' else 'conflict', **body}, status_code=409)

    @app.get(JOB + '/result')
    async def result(request: Request):
        def work(conn):
            account = _account(ctx, conn, request)
            _ready(ctx)
            job_id = _path_uid(request, 'job_id')
            for account in _targets(conn, account, hosted=_hosted(request)):
                job = queue.get(conn, account, job_id)
                row = conn.execute('SELECT body FROM processing_result WHERE account_id = ? AND job_id = ?',
                                   (account, job_id)).fetchone()
                if job is not None and job['state'] == 'done' and row is not None:
                    body = _unpack(_cipher(ctx, conn, account, ctx.now()), row[0])
                    if not isinstance(body, dict):
                        raise Failure(500, 'server')
                    body['server_time_ms'] = ctx.now()
                    return body
            raise not_found()
        return JSONResponse(await run(work))

    @app.post(JOB + '/ack')
    async def ack(request: Request):
        raw = await request.body()

        def work(conn):
            account = _account(ctx, conn, request)
            _ready(ctx)
            job_id = _path_uid(request, 'job_id')
            value = _object(raw)
            outcome, code, naming = value.get('outcome'), value.get('code'), value.get('naming')
            if outcome not in ACK_OUTCOMES:
                raise invalid('outcome')
            if (outcome == 'rejected') != (code is not None) or (code is not None and code not in ACK_REASONS):
                raise invalid('code')
            turns = agreed = 0
            if naming is not None:
                if not isinstance(naming, dict):
                    raise invalid('naming')
                turns, agreed = _int(naming.get('turns'), 'naming', maximum=10 ** 9), _int(naming.get('agreed'), 'naming',
                                                                                          maximum=10 ** 9)
                if agreed > turns:
                    raise invalid('naming')
            changed = 0
            for account in _targets(conn, account, hosted=_hosted(request)):
                changed = conn.execute('UPDATE processing_result SET ack = ?, ack_code = ?, acked_at = ? '
                                       'WHERE account_id = ? AND job_id = ?',
                                       (outcome, code, ctx.now(), account, job_id)).rowcount
                if changed == 1:
                    break
            if changed != 1:
                raise not_found()
            LOG.info('processing ack: %s %s, naming %d of %d agreed', outcome, code or '-', agreed, turns)
            return _answer(ctx, {'ack': outcome})
        return await run(work)

    @app.get(PREFIX + '/status')
    async def status(request: Request):
        def work(conn):
            account = _account(ctx, conn, request)
            _ready(ctx)
            return _answer(ctx, queue.status(conn, account, ctx.now()))
        return await run(work)

    # -- Settings (7.1), forgets (6.1), usage (7.5). -----------------------------------------------------------

    def settings_view(conn, account):
        row = conn.execute('SELECT mode, library_id FROM processing_settings WHERE account_id = ?',
                           (account,)).fetchone()
        return {'mode': row[0] if row else 'iphone', 'library_id': row[1] if row else None}

    @app.get(PREFIX + '/settings')
    async def get_settings(request: Request):
        def work(conn):
            account = _account(ctx, conn, request)
            _ready(ctx)
            return _answer(ctx, settings_view(conn, account))
        return await run(work)

    @app.put(PREFIX + '/settings')
    async def put_settings(request: Request):
        """The phone mirrors its mode. On `iphone` every open job of the account is released. The server keeps one
        `library_id`: set once here; a different one is 409 `library-changed` (replacing a library is 1.5's
        voiceprint PUT with `X-Recap-Library-Replace`)."""
        raw = await request.body()

        def work(conn):
            account = _account(ctx, conn, request)
            _ready(ctx)
            value = _object(raw)
            mode = value.get('mode')
            if mode not in MODES:
                raise invalid('mode')
            library = value.get('library_id')
            if library is not None:
                _uid(library, 'library_id')
            current = settings_view(conn, account)
            if library is not None and current['library_id'] is not None and library != current['library_id']:
                raise Failure(409, 'library-changed')
            library = library or current['library_id']
            now = ctx.now()
            conn.execute('INSERT INTO processing_settings(account_id, mode, library_id, updated_at) VALUES (?, ?, ?, ?) '
                         'ON CONFLICT(account_id) DO UPDATE SET mode = excluded.mode, library_id = excluded.library_id, '
                         'updated_at = excluded.updated_at', (account, mode, library, now))
            if mode == 'iphone':
                queue.release_all(conn, account, now)
            return _answer(ctx, settings_view(conn, account))
        return await run(work)

    @app.post(PREFIX + '/forgets')
    async def forgets(request: Request):
        """6.1: idempotent by `forget_id`; at most 500 per call. 1.2's `forget.apply` does every step for one forget,
        jobs included (a deleted segment's open jobs `cancelled`, a rewritten one's remade on its new generation), and
        answers its state; a repeat of a recorded forget only finishes what is left. Once the forgets are stored the
        purge runner removes the files and objects they queued, so a forget can already answer `done`."""
        raw = await request.body()

        def work(conn):
            account = _account(ctx, conn, request)
            _ready(ctx)
            items = _object(raw).get('forgets')
            if not isinstance(items, list) or len(items) > MAX_FORGETS:
                raise invalid('forgets')
            parsed = []
            for item in items:
                if not isinstance(item, dict):
                    raise invalid('forgets')
                forget_id, segment_uid = item.get('forget_id'), item.get('segment_uid')
                if not isinstance(forget_id, str) or not FORGET_ID.match(forget_id):
                    raise invalid('forget_id')
                if not isinstance(segment_uid, str) or not (UID.match(segment_uid) or ENROLLMENT.match(segment_uid)):
                    raise invalid('segment_uid')
                start, end = _int(item.get('start_ms'), 'start_ms'), _int(item.get('end_ms'), 'end_ms')
                if end <= start:
                    raise invalid('end_ms')
                parsed.append({'forget_id': forget_id, 'segment_uid': segment_uid, 'start_ms': start, 'end_ms': end})
            now = ctx.now()
            accounts = _targets(conn, account, hosted=_hosted(request))
            for target in accounts:  # each key exists before any forget seals or reopens its data
                _cipher(ctx, conn, target, now)
            answered = {}
            for item in parsed:
                if item['forget_id'] not in answered:
                    states = [forget.apply(conn, ctx.config, target, item, now_ms=now) for target in accounts]
                    answered[item['forget_id']] = next((value for value in states if value != 'done'), 'done')
            LOG.info('processing forgets: %d received', len(parsed))
            return accounts, answered
        accounts, answered = await run(work)
        if any(state != 'done' for state in answered.values()):
            for target in accounts:
                await run_in_threadpool(_purge_now, ctx, target)
            answered = await run(lambda conn: _forget_states(conn, accounts, answered))
        return _answer(ctx, {'forgets': [{'forget_id': f, 'state': s} for f, s in answered.items()]})

    @app.get(PREFIX + '/usage')
    async def usage(request: Request):
        """7.5. Any session of the account; this account's numbers only. `audio.bytes` is the stored (encrypted) size
        of every current generation, wherever it sits; old generations waiting for purge are counted only in
        `pending_purges`."""
        def work(conn):
            account = _account(ctx, conn, request, writer=False)
            _ready(ctx)
            store = stores.Store(ctx.config)
            where = dict(conn.execute(
                'SELECT c.location, coalesce(sum(c.cipher_bytes), 0) FROM processing_chunk c JOIN processing_segment s '
                'ON s.account_id = c.account_id AND s.segment_uid = c.segment_uid AND s.generation = c.generation '
                "WHERE c.account_id = ? AND c.location IN ('local', 'remote') GROUP BY c.location", (account,)))
            count, seconds_ms, oldest, newest = conn.execute(
                'SELECT count(*), coalesce(sum(end_ms - start_ms), 0), min(start_ms), max(end_ms) '
                'FROM processing_segment WHERE account_id = ?', (account,)).fetchone()
            enrollment = 0
            for (file,) in conn.execute("SELECT file FROM processing_enrollment WHERE account_id = ?", (account,)):
                enrollment += store.size(account, file) or 0
            profiles = conn.execute('SELECT count(*) FROM processing_voice_profile WHERE account_id = ?',
                                    (account,)).fetchone()[0]
            purges = conn.execute('SELECT count(*) FROM processing_purge WHERE account_id = ?',
                                  (account,)).fetchone()[0]
            local, remote = where.get('local', 0), where.get('remote', 0)
            return _answer(ctx, {'audio': {'bytes': local + remote, 'segments': count, 'seconds': seconds_ms // 1000,
                                           'on_server_bytes': local, 'in_object_storage_bytes': remote,
                                           'oldest_ms': oldest, 'newest_ms': newest},
                                 'voices': {'enrollment_bytes': enrollment, 'profiles': profiles},
                                 'pending_purges': purges})
        return await run(work)
