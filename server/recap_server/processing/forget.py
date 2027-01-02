"""The server's half of Forget, conversation delete and enrollment removal (contract 6.1, 6.4).

1.3's `POST /v1/processing/forgets` calls `apply` once per forget inside its transaction, then `store.run_purges` after
commit for the files; 1.3's upload complete calls `enforce_segment` so a tombstone recorded before (or during) an upload
masks it. Each step is idempotent and re-checks what the server holds, so a repeat of the same forget, or `settle`
after the purge runner, only finishes what is left.

For one forget on one segment, in the caller's transaction:

1. The tombstone (`processing_forget`): uid and times only, kept until the account is deleted.
2. A range covering the segment's whole `[start_ms, end_ms]`: the segment row, its chunks, uploads and results go,
   ordinary open jobs are `cancelled` (receipts are kept, 6.4), hosted jobs are removed, and every file and
   remote object of every generation is queued for purge.
3. Otherwise the audio is rewritten in memory: each record whose frame the range selects keeps its header and clocks
   and gets the canonical silence packet `f8 ff fe` (the phone's R63 rule, `CaptureFileRewriter.removeFrames`, ported
   line for line). It is stored as `generation + 1`, the old generation is queued for purge, and an open job is
   cancelled and recreated on the new generation. Every stored result of the segment loses each piece, word and turn
   the range overlaps (the phone's strict overlap, `Forget.overlaps`).
4. Voiceprints lose each sample whose turn the range overlaps and each rejected turn it overlaps; an `enrollment:<id>`
   anchor removes that enrollment's audio and its samples.
5. `state = 'done'` only once nothing the server holds has sound or derived data in the range and every purge the
   forget queued is confirmed gone (local unlink and remote delete).
"""
import hashlib
import importlib
import json
import logging
import re
import struct

from .. import hosted_invites
from ..errors import conflict, invalid
from . import keys, queue, relay
from . import store as stores

LOG = logging.getLogger(__name__)
CHUNK_BYTES = 1024 * 1024
ENROLLMENT = 'enrollment:'

# The capture file (CaptureStore.swift): header magic, version u16LE, codec u8, start u64LE; each record arrival u64LE,
# first and last notification id u16LE, stream u64LE, source u8 (0 live, 1 ring), length u32LE, Opus bytes.
MAGIC = b'RCAPOPUS'
HEADER_BYTES = 19
RECORD_BYTES = 25
MAX_OPUS = 1275
LIVE, RING = 0, 1
SILENCE = bytes([0xf8, 0xff, 0xfe])


class AudioUnreadable(Exception):
    """Stored audio that cannot be parsed or does not match its digest. The forget stays pending."""


# -- R63, ported from CaptureFileRewriter.removeFrames and Forget.holdsForgottenSound. -----------------------------------

def _selects(range_, arrival, wall):
    """ForgottenRange.selectsFrame with the forget's bounds as the chosen bounds."""
    start, end = range_
    return (start <= arrival < end) or (start < wall + 20 and end > wall)


def _records(data):
    """Each complete, valid record as (offset, end, arrival, source, opus). An invalid record or a truncated tail
    ends the file, as `CaptureFileReader(tolerateTruncatedFinalRecord: true)` and the rewriter's `invalidRecord` break."""
    if len(data) < HEADER_BYTES or data[:8] != MAGIC or struct.unpack_from('<H', data, 8)[0] != 1:
        raise AudioUnreadable('not a capture file')
    offset = HEADER_BYTES
    while offset + RECORD_BYTES <= len(data):
        arrival = struct.unpack_from('<Q', data, offset)[0]
        source = data[offset + 20]
        size = struct.unpack_from('<I', data, offset + 21)[0]
        if not 0 < size <= MAX_OPUS or source not in (LIVE, RING):
            return
        end = offset + RECORD_BYTES + size
        if end > len(data):
            return
        yield offset, end, arrival, source, data[offset + RECORD_BYTES:end]
        offset = end


def _walls(data):
    """(offset, end, arrival, wall, opus) per record, the wall from CaptureWallClock.map."""
    previous = None
    for offset, end, arrival, source, opus in _records(data):
        wall = arrival
        if previous is not None and source == LIVE and previous[0] == LIVE and arrival >= previous[1]:
            wall = max(wall, previous[2] + 20)
        previous = (source, arrival, wall)
        yield offset, end, arrival, wall, opus


def holds_sound(data, ranges):
    """Whether any record a range selects still carries sound (Forget.holdsForgottenSound)."""
    return any(opus != SILENCE and any(_selects(r, arrival, wall) for r in ranges)
               for _o, _e, arrival, wall, opus in _walls(data))


def silence(data, ranges):
    """The file with every selected record's payload replaced by the silence packet, its header and clocks unchanged.
    Only complete valid records are kept, as on the phone."""
    out = bytearray(data[:HEADER_BYTES])
    for offset, end, arrival, wall, _opus in _walls(data):
        if any(_selects(r, arrival, wall) for r in ranges):
            out += data[offset:offset + 21] + struct.pack('<I', len(SILENCE)) + SILENCE
        else:
            out += data[offset:end]
    return bytes(out)


# -- Overlap and derived data. ----------------------------------------------------------------------------------------

def overlaps(start, end, range_):
    """Forget.overlaps: strict, and a zero-length span counts as one millisecond."""
    return start < range_[1] and range_[0] < max(end, start + 1)


def _hit(start, end, ranges):
    return isinstance(start, int) and isinstance(end, int) and any(overlaps(start, end, r) for r in ranges)


def filter_result(body, ranges):
    """Format 1 (contract 3.1) without any piece, word or turn the ranges overlap. Returns (body, changed)."""
    changed = False
    pieces = []
    for piece in body.get('pieces') or []:
        if _hit(piece.get('start_ms'), piece.get('end_ms'), ranges):
            changed = True
            continue
        if isinstance(piece.get('words'), list):
            words = [w for w in piece['words'] if not (isinstance(w, list) and len(w) >= 2 and _hit(w[0], w[1], ranges))]
            if len(words) != len(piece['words']):
                piece, changed = {**piece, 'words': words}, True
        pieces.append(piece)
    if 'pieces' in body:
        body = {**body, 'pieces': pieces}
    batches, removed = [], set()
    for batch in body.get('batches') or []:
        turns = []
        for turn in batch.get('turns') or []:
            if _hit(turn.get('start_ms'), turn.get('end_ms'), ranges):
                removed.add((batch.get('batch_start_ms'), turn.get('start_ms')))
            else:
                turns.append(turn)
        if len(turns) != len(batch.get('turns') or []):
            batch, changed = {**batch, 'turns': turns}, True
        batches.append(batch)
    if 'batches' in body:
        body = {**body, 'batches': batches}
    naming = body.get('naming')
    if isinstance(naming, dict) and isinstance(naming.get('turns'), list):
        # A named turn carries its batch and start only: it goes with its diarized turn, or when its start is inside.
        turns = [t for t in naming['turns'] if isinstance(t, dict)
                 and (t.get('batch_start_ms'), t.get('start_ms')) not in removed
                 and not _hit(t.get('start_ms'), t.get('start_ms'), ranges)]
        if len(turns) != len(naming['turns']):
            body, changed = {**body, 'naming': {**naming, 'turns': turns}}, True
    return body, changed


def filter_profile(body, segment_uid, ranges, enrollment_id=None):
    """A voiceprint document (contract 4.1) without samples or rejected turns in the ranges, or of the enrollment."""
    changed = False

    def doomed(item):
        turn = item.get('turn') if 'turn' in item else item
        if enrollment_id is not None:
            enrollment = item.get('enrollment')
            return isinstance(enrollment, dict) and enrollment.get('enrollment_id') == enrollment_id
        return (isinstance(turn, dict) and turn.get('segment_uid') == segment_uid
                and _hit(turn.get('start_ms'), turn.get('end_ms'), ranges))

    for field in ('samples', 'rejected_turns'):
        items = body.get(field)
        if isinstance(items, list):
            kept = [item for item in items if not (isinstance(item, dict) and doomed(item))]
            if len(kept) != len(items):
                body, changed = {**body, field: kept}, True
    return body, changed


# -- Jobs: the state changes a forget makes, through 1.3's queue (one place for job states and their events). ------

def _cancel_open(conn, account_id, segment_uid, now_ms):
    """Cancels the segment's open jobs (`queued`, `running` and `retry_wait`). Returns [(kind, lease_expires_at)]."""
    return [(job['kind'], job['lease_expires_at']) for job in queue.cancel_open(conn, account_id, segment_uid, now_ms)]


# -- Applying. --------------------------------------------------------------------------------------------------------

def _checked(forget):
    if not isinstance(forget, dict):
        raise invalid('forgets')
    forget_id, segment_uid = forget.get('forget_id'), forget.get('segment_uid')
    start, end = forget.get('start_ms'), forget.get('end_ms')
    if not isinstance(forget_id, str) or not 0 < len(forget_id) <= 200:
        raise invalid('forget_id')
    if not isinstance(segment_uid, str) or not 0 < len(segment_uid) <= 200:
        raise invalid('segment_uid')
    if type(start) is not int or type(end) is not int or not 0 <= start < end:
        raise invalid('start_ms', 'end_ms')
    return forget_id, segment_uid, start, end


def apply(conn, config, account_id, forget, *, now_ms, remote=None):
    """Record one forget and apply it to everything the server holds for its segment. Returns its state."""
    forget_id, segment_uid, start, end = _checked(forget)
    row = conn.execute('SELECT segment_uid, start_ms, end_ms FROM processing_forget WHERE account_id = ? AND forget_id = ?',
                       (account_id, forget_id)).fetchone()
    if row is None:
        conn.execute("INSERT INTO processing_forget(account_id, forget_id, segment_uid, start_ms, end_ms, whole, state, "
                     "received_at) VALUES (?, ?, ?, ?, ?, 0, 'pending', ?)",
                     (account_id, forget_id, segment_uid, start, end, now_ms))
        # Fence queued and claimed relay work in the tombstone transaction, even if rewriting must wait.
        if hosted_invites.owner_for_storage(conn, account_id) is not None:
            relay.purge_tasks(conn, account_id, segment_uid=segment_uid)
    elif tuple(row) != (segment_uid, start, end):
        raise conflict()
    # The tombstone is kept whatever happens below: one segment's cleanup failure never rolls back the request's other
    # forgets (the phone would resend the same batch forever). It stays pending and `settle` retries it.
    conn.execute('SAVEPOINT processing_forget_apply')
    try:
        enforce_segment(conn, config, account_id, segment_uid, now_ms=now_ms, remote=remote)
    except Exception as error:  # noqa: BLE001 - left pending, never assumed done
        if not conn.in_transaction:
            raise  # SQLite already ended the whole transaction (disk full, I/O error): the request fails as before
        LOG.error('forget: applying failed (%s); left pending', type(error).__name__)
        conn.execute('ROLLBACK TO processing_forget_apply')
        _drop_unrecorded_rewrite(conn, config, account_id, segment_uid)
    conn.execute('RELEASE processing_forget_apply')
    return conn.execute('SELECT state FROM processing_forget WHERE account_id = ? AND forget_id = ?',
                        (account_id, forget_id)).fetchone()[0]


def _drop_unrecorded_rewrite(conn, config, account_id, segment_uid):
    """After a rolled-back enforce: a rewrite may have written the next generation's files before the failure. No row
    names them any more, so nothing would ever purge them (and an upload's complete could not move a file onto them).
    Only files of generation + 1 that no `processing_chunk` row names are removed."""
    row = conn.execute('SELECT generation FROM processing_segment WHERE account_id = ? AND segment_uid = ?',
                       (account_id, segment_uid)).fetchone()
    if row is None:
        return
    store = stores.Store(config)
    try:
        directory = store.path(account_id, stores.audio_path(segment_uid, row[0] + 1, 0)).parent
        if not directory.is_dir():
            return
        names = [path.stem for path in directory.glob('*.rcp')]
    except OSError as error:
        LOG.error('forget: rewrite cleanup could not list files (%s)', type(error).__name__)
        return
    for name in names:
        if not name.isdigit():
            continue
        index = int(name)
        if conn.execute('SELECT 1 FROM processing_chunk WHERE account_id = ? AND segment_uid = ? AND generation = ? '
                        'AND idx = ?', (account_id, segment_uid, row[0] + 1, index)).fetchone() is None:
            try:
                store.unlink(account_id, stores.audio_path(segment_uid, row[0] + 1, index))
            except OSError as error:  # best effort: the forget itself is still pending and retried
                LOG.error('forget: rewrite cleanup could not remove a file (%s)', type(error).__name__)


def _tombstones(conn, account_id, segment_uid):
    return conn.execute('SELECT forget_id, start_ms, end_ms FROM processing_forget WHERE account_id = ? '
                        'AND segment_uid = ? ORDER BY received_at, forget_id', (account_id, segment_uid)).fetchall()


def enforce_segment(conn, config, account_id, segment_uid, *, now_ms, remote=None):
    """Make what the server holds for `segment_uid` agree with every tombstone on it. Returns True when it does (then
    each of its tombstones whose purges are all confirmed is marked done), False when something is left: unreadable
    audio, audio in object storage with no client to read it back, an open upload not yet complete, or a voice
    document whose rebuild (1.5's `voices.rebuild_after_forget`) has not returned."""
    tombs = _tombstones(conn, account_id, segment_uid)
    if not tombs:
        return True
    tag = tombs[-1][0]
    ranges = [(s, e) for _f, s, e in tombs]
    cipher = keys.account_key(conn, config, account_id, now_ms=now_ms)
    if segment_uid.startswith(ENROLLMENT):
        enrollment = segment_uid[len(ENROLLMENT):]
        _drop_enrollment(conn, account_id, enrollment, tag, now_ms)
        complete = _voices(conn, config, cipher, account_id, None, [], enrollment, now_ms)
    else:
        complete = _enforce_audio(conn, config, cipher, account_id, segment_uid, ranges, tag, now_ms, remote)
        _filter_results(conn, cipher, account_id, segment_uid, ranges)
        complete = _voices(conn, config, cipher, account_id, segment_uid, ranges, None, now_ms) and complete
    if complete:
        _mark_done(conn, account_id, segment_uid, now_ms)
    return complete


def _queue_chunk(conn, account_id, file, location, tier, tag, now_ms, queued):
    queued.extend(stores.queue_chunk(conn, account_id, file, location, tier, now_ms, tag=tag))


CHUNK_FILE = re.compile(r'[0-9]{1,6}\.rcp\Z')
TEMP_FILE = re.compile(r'\.tmp-[0-9a-f]{32}\Z')


def _segment_uploads(conn, cipher, account_id, segment_uid):
    """List the segment's uploads. Read manifests only for unfinished uploads that may have moved orphan chunks;
    completed generations are owned by processing_chunk rows, even if an old manifest no longer opens."""
    out = []
    for upload_id, state, next_index, manifest in conn.execute(
            "SELECT upload_id, state, next_index, manifest FROM processing_upload WHERE account_id = ? "
            "AND segment_uid = ? ORDER BY upload_id", (account_id, segment_uid)).fetchall():
        meta = json.loads(cipher.decrypt(manifest)) if state in ('receiving', 'abandoned') else {}
        generation = meta.get('generation')
        out.append({'upload_id': upload_id, 'state': state, 'next_index': next_index,
                    'generation': None if generation is None else int(generation),
                    'start_ms': None if meta.get('start_ms') is None else int(meta['start_ms']),
                    'end_ms': None if meta.get('end_ms') is None else int(meta['end_ms'])})
    return out


def _upload_directory_paths(conn, config, account_id, directory_relative, chunk_path, *, skip_named=False):
    """Real chunk files in one directory of the segment's uploads. A killed write's temp file is removed here; a
    `skip_named` chunk is one a live `processing_chunk` row still names, so never part of an upload's leftover."""
    directory = stores.Store(config).path(account_id, directory_relative).parent
    try:
        entries = sorted(directory.iterdir(), key=lambda entry: entry.name)
    except FileNotFoundError:
        return []
    paths, removed = [], False
    for entry in entries:
        name = entry.name
        if TEMP_FILE.fullmatch(name):
            entry.unlink(missing_ok=True)
            removed = True
        elif CHUNK_FILE.fullmatch(name):
            relative = chunk_path(name)
            if skip_named and conn.execute('SELECT 1 FROM processing_chunk WHERE account_id = ? AND file = ? LIMIT 1',
                                           (account_id, relative)).fetchone() is not None:
                continue
            paths.append(relative)
    if removed:
        stores._fsync_dir(directory)
    return paths


def _upload_paths_on_disk(conn, config, account_id, segment_uid, upload, *, staged, moved):
    """What an upload really left on disk: its staged incoming chunks (including ones whose `next_index` update did
    not commit) and chunks it moved into its planned final generation before `complete` committed."""
    upload_id, generation = upload['upload_id'], upload['generation']
    paths = []
    if staged:
        paths += _upload_directory_paths(conn, config, account_id, stores.incoming_path(upload_id, 0),
                                         lambda name: f'incoming/{upload_id}/{name}')
    if moved and generation is not None:
        paths += _upload_directory_paths(conn, config, account_id, stores.audio_path(segment_uid, generation, 0),
                                         lambda name: f'audio/{segment_uid}/{generation}/{name}', skip_named=True)
    return paths


def _queue_local_paths(conn, account_id, paths, tag, now_ms, queued):
    for relative in sorted(set(paths)):
        queued.append(stores.queue_purge(conn, account_id, 'local', relative, now_ms, tag=tag))


def _end_upload(conn, config, account_id, segment_uid, upload, tag, now_ms, queued):
    """An open upload of a segment deleted whole: every chunk file it really left on disk is queued for purge and its
    row goes, so a later chunk or complete answers `segment-deleted`."""
    _queue_local_paths(conn, account_id, _upload_paths_on_disk(conn, config, account_id, segment_uid, upload,
                                                               staged=True, moved=True), tag, now_ms, queued)
    conn.execute('DELETE FROM processing_upload WHERE account_id = ? AND upload_id = ?',
                 (account_id, upload['upload_id']))


def _enforce_audio(conn, config, cipher, account_id, segment_uid, ranges, tag, now_ms, remote):
    segment = conn.execute('SELECT start_ms, end_ms, generation, sha256, upload_id, tier, remote_at FROM processing_segment '
                           'WHERE account_id = ? AND segment_uid = ?', (account_id, segment_uid)).fetchone()
    queued = []
    # Incoming chunks have no `processing_chunk` rows (1.3 keeps an open upload's planned generation in its encrypted
    # manifest). A crash can leave a staged file before `next_index` commits, or a chunk moved into the planned final
    # generation before `complete` commits, with no row naming it. Dead uploads never write again, so purge what they
    # really left on disk; a killed write's temp file in any upload's incoming directory is removed too.
    all_uploads = _segment_uploads(conn, cipher, account_id, segment_uid)
    leftover, staged_on_disk = [], {}
    for upload in all_uploads:
        if upload['state'] == 'receiving':
            staged_on_disk[upload['upload_id']] = bool(_upload_directory_paths(
                conn, config, account_id, stores.incoming_path(upload['upload_id'], 0),
                lambda name: f'incoming/{upload["upload_id"]}/{name}'))
        elif upload['state'] in ('complete', 'superseded'):
            leftover += _upload_paths_on_disk(conn, config, account_id, segment_uid, upload, staged=True, moved=False)
        else:
            leftover += _upload_paths_on_disk(conn, config, account_id, segment_uid, upload, staged=True, moved=True)
    _queue_local_paths(conn, account_id, leftover, tag, now_ms, queued)
    uploads = [upload for upload in all_uploads if upload['state'] == 'receiving']
    owner = hosted_invites.owner_for_storage(conn, account_id)
    if owner is not None and owner != account_id:
        # The hosted phone stops the upload as soon as a Forget is recorded. It will not
        # complete an upload to trigger rewriting, so purge overlapping staged chunks now.
        retained = []
        for upload in uploads:
            up_start, up_end = upload['start_ms'], upload['end_ms']
            if not any(start < up_end and end > up_start for start, end in ranges):
                retained.append(upload)
            elif not any(start <= up_start and end >= up_end for start, end in ranges):
                _end_upload(conn, config, account_id, segment_uid, upload, tag, now_ms, queued)
            else:
                retained.append(upload)  # whole deletion records its stronger tombstone below
        uploads = retained
    if segment is None:
        # Nothing complete is stored. An open upload a range covers whole ends here; any other open upload's chunks
        # may hold audio from before the forget, including chunks not sent yet: its complete calls enforce_segment,
        # which applies this tombstone then, so until it completes (or is abandoned and purged) the forget is not done.
        left = False
        for upload in uploads:
            up_start, up_end = upload['start_ms'], upload['end_ms']
            if any(s <= up_start and e >= up_end for s, e in ranges):
                _end_upload(conn, config, account_id, segment_uid, upload, tag, now_ms, queued)
                conn.execute('UPDATE processing_forget SET whole = 1 WHERE account_id = ? AND segment_uid = ? '
                             'AND start_ms <= ? AND end_ms >= ?', (account_id, segment_uid, up_start, up_end))
            else:
                left = True
        return not left
    seg_start, seg_end, generation, sha256, upload_id, tier, remote_at = segment
    purge_tier = stores.object_tier(tier, remote_at)
    if any(s <= seg_start and e >= seg_end for s, e in ranges):
        for upload in uploads:
            _end_upload(conn, config, account_id, segment_uid, upload, tag, now_ms, queued)
        _delete_whole(conn, account_id, segment_uid, purge_tier, tag, now_ms, queued)
        conn.execute('UPDATE processing_forget SET whole = 1 WHERE account_id = ? AND segment_uid = ? '
                     'AND start_ms <= ? AND end_ms >= ?', (account_id, segment_uid, seg_start, seg_end))
        return True
    # Object-store I/O never belongs in the caller's write transaction. Maintenance hydrates remote (and
    # interrupted `moving`) generations first, then calls settle again once every chunk is local.
    if tier != 'hot':
        return False
    # A partial range with a newer version still uploading: the stored version is rewritten below, and the open
    # upload is masked at its complete; until then its chunks may hold the range's sound.
    # A known next_index counts even if its files are missing; a staged file on disk counts even before next_index
    # commits, so a partial Forget cannot report done over a replacement upload's real bytes.
    pending_upload = any(upload['next_index'] > 0 or staged_on_disk.get(upload['upload_id']) for upload in uploads)
    chunks = conn.execute('SELECT idx, file, location FROM processing_chunk WHERE account_id = ? AND segment_uid = ? '
                          'AND generation = ? ORDER BY idx', (account_id, segment_uid, generation)).fetchall()
    pieces = []
    for idx, file, location in chunks:
        if location == 'remote':
            LOG.warning('forget: segment audio has not been hydrated; left pending')
            return False
        try:
            token = stores.Store(config).read_token(account_id, file)
        except OSError as error:
            # A restore onto a fresh volume can leave the row without its file. Results are still filtered below.
            LOG.error('forget: a stored chunk cannot be read (%s); left pending', type(error).__name__)
            return False
        try:
            pieces.append(stores.open_sealed(cipher, stores.audio_ident(account_id, segment_uid, generation, idx), token))
        except stores.Unreadable:
            LOG.error('forget: a stored chunk does not open; left pending')
            return False
    data = b''.join(pieces)
    if hashlib.sha256(data).hexdigest() != sha256:
        LOG.error('forget: stored audio does not match its digest; left pending')
        return False
    try:
        if not holds_sound(data, ranges):
            return not pending_upload
        rewritten = silence(data, ranges)
    except AudioUnreadable:
        LOG.error('forget: stored audio is not a capture file; left pending')
        return False
    _store_generation(conn, config, cipher, account_id, segment_uid, generation, upload_id, rewritten, chunks, purge_tier,
                      tag, now_ms, queued)
    return not pending_upload


def _store_generation(conn, config, cipher, account_id, segment_uid, generation, upload_id, data, old_chunks, tier,
                      tag, now_ms, queued):
    store = stores.Store(config)
    new = generation + 1
    written = []
    conn.execute('SAVEPOINT processing_forget_rewrite')
    try:
        for (_idx, file, location) in old_chunks:
            _queue_chunk(conn, account_id, file, location, tier, tag, now_ms, queued)
        conn.execute('DELETE FROM processing_chunk WHERE account_id = ? AND segment_uid = ? AND generation = ?',
                     (account_id, segment_uid, generation))
        count = max(1, -(-len(data) // CHUNK_BYTES))
        for index in range(count):
            relative = stores.audio_path(segment_uid, new, index)
            written.append(relative)
            size, digest = store.write(cipher, stores.audio_ident(account_id, segment_uid, new, index), relative,
                                       data[index * CHUNK_BYTES:(index + 1) * CHUNK_BYTES])
            conn.execute('INSERT INTO processing_chunk(account_id, segment_uid, generation, idx, upload_id, file, '
                         "cipher_bytes, cipher_sha256, location) VALUES (?, ?, ?, ?, ?, ?, ?, ?, 'local')",
                         (account_id, segment_uid, new, index, upload_id, relative, size, digest))
        conn.execute("UPDATE processing_segment SET generation = ?, sha256 = ?, bytes = ?, chunk_count = ?, tier = 'hot', "
                     'remote_at = NULL, updated_at = ? WHERE account_id = ? AND segment_uid = ?',
                     (new, hashlib.sha256(data).hexdigest(), len(data), count, now_ms, account_id, segment_uid))
        # An open job is remade on the new generation with the old one's lease: a rewrite never extends the server's
        # claim on the segment.
        queue.replace_open(conn, account_id, segment_uid, upload_id, new, now_ms)
    except BaseException:
        conn.execute('ROLLBACK TO processing_forget_rewrite')
        conn.execute('RELEASE processing_forget_rewrite')
        for relative in written:
            store.unlink(account_id, relative)
        raise
    conn.execute('RELEASE processing_forget_rewrite')


def _delete_whole(conn, account_id, segment_uid, tier, tag, now_ms, queued):
    for file, location in conn.execute('SELECT file, location FROM processing_chunk WHERE account_id = ? '
                                       'AND segment_uid = ?', (account_id, segment_uid)).fetchall():
        _queue_chunk(conn, account_id, file, location, tier, tag, now_ms, queued)
    if hosted_invites.owner_for_storage(conn, account_id) is None:
        _cancel_open(conn, account_id, segment_uid, now_ms)
    else:
        # Keep the feed positions monotonic without retaining the deleted job IDs.
        conn.execute("UPDATE processing_job_event SET job_id = '' WHERE account_id = ? AND job_id IN "
                     '(SELECT job_id FROM processing_job WHERE account_id = ? AND segment_uid = ?)',
                     (account_id, account_id, segment_uid))
        conn.execute('DELETE FROM processing_job WHERE account_id = ? AND segment_uid = ?', (account_id, segment_uid))
    conn.execute('DELETE FROM processing_result WHERE account_id = ? AND segment_uid = ?', (account_id, segment_uid))
    conn.execute('DELETE FROM processing_speech WHERE account_id = ? AND segment_uid = ?', (account_id, segment_uid))
    conn.execute('DELETE FROM processing_chunk WHERE account_id = ? AND segment_uid = ?', (account_id, segment_uid))
    conn.execute('DELETE FROM processing_upload WHERE account_id = ? AND segment_uid = ?', (account_id, segment_uid))
    conn.execute('DELETE FROM processing_segment WHERE account_id = ? AND segment_uid = ?', (account_id, segment_uid))


def _filter_results(conn, cipher, account_id, segment_uid, ranges):
    # A saved speech stage (worker, migration 034) is reused only under the ranges it was heard with; drop it rather
    # than keep words a Forget just removed.
    conn.execute('DELETE FROM processing_speech WHERE account_id = ? AND segment_uid = ?', (account_id, segment_uid))
    for job_id, body in conn.execute('SELECT job_id, body FROM processing_result WHERE account_id = ? AND segment_uid = ?',
                                     (account_id, segment_uid)).fetchall():
        value, changed = filter_result(json.loads(cipher.decrypt(body)), ranges)
        if changed:
            conn.execute('UPDATE processing_result SET body = ? WHERE job_id = ? AND account_id = ?',
                         (cipher.encrypt(json.dumps(value, separators=(',', ':')).encode()), job_id, account_id))


def voices_module():
    """1.5's `processing/voices.py`, or None before it exists. Tests replace this."""
    try:
        voices = importlib.import_module(__package__ + '.voices')
    except ModuleNotFoundError as error:
        if error.name == __package__ + '.voices':
            return None
        raise
    return voices


def _voices(conn, config, cipher, account_id, segment_uid, ranges, enrollment, now_ms):
    """Step 4 (contract 6.1): drop the forgotten samples and rejected turns from every voice
    document, then have 1.5 rebuild each changed document's centroid and negatives from what is left (or mark it unfit
    for naming until rebuilt) through `voices.rebuild_after_forget(conn, config, account_id, profile_keys, now_ms=)`.
    Until that returns, the documents are left exactly as they were and the forget is not done, so a later pass (the
    phone resends until done, and the purge runner settles) tries again."""
    conn.execute('SAVEPOINT processing_forget_voices')
    try:
        changed = []
        for key, body in conn.execute('SELECT profile_key, body FROM processing_voice_profile WHERE account_id = ? '
                                      'ORDER BY profile_key', (account_id,)).fetchall():
            value, hit = filter_profile(json.loads(cipher.decrypt(body)), segment_uid, ranges, enrollment)
            if hit:
                conn.execute('UPDATE processing_voice_profile SET body = ?, updated_at = ? WHERE account_id = ? '
                             'AND profile_key = ?',
                             (cipher.encrypt(json.dumps(value, separators=(',', ':')).encode()), now_ms, account_id, key))
                changed.append(key)
        if changed:
            voices = voices_module()
            if voices is None:
                raise _RebuildUnavailable
            voices.rebuild_after_forget(conn, config, account_id, changed, now_ms=now_ms)
    except _RebuildUnavailable:
        LOG.warning('forget: voice documents changed but no rebuild is available; left pending')
        conn.execute('ROLLBACK TO processing_forget_voices')
        conn.execute('RELEASE processing_forget_voices')
        return False
    except Exception as error:  # noqa: BLE001 - the documents stay as they were; the forget stays pending
        LOG.error('forget: voice rebuild failed: %s', type(error).__name__)
        conn.execute('ROLLBACK TO processing_forget_voices')
        conn.execute('RELEASE processing_forget_voices')
        return False
    conn.execute('RELEASE processing_forget_voices')
    return True


class _RebuildUnavailable(Exception):
    pass


def _drop_enrollment(conn, account_id, enrollment, tag, now_ms):
    for file, location in conn.execute('SELECT file, location FROM processing_enrollment WHERE account_id = ? '
                                       'AND enrollment_id = ?', (account_id, enrollment)).fetchall():
        # Every copy: the local file (a move may have left it) and, once tiering has started (`moving`, `remote`),
        # the object, which may already be in the bucket.
        stores.queue_purge(conn, account_id, 'local', file, now_ms, tag=tag)
        if location in ('moving', 'remote'):
            stores.queue_purge(conn, account_id, 'remote', file, now_ms, tag=tag)
    conn.execute('DELETE FROM processing_enrollment WHERE account_id = ? AND enrollment_id = ?',
                 (account_id, enrollment))


def _purges_pending(conn, account_id, segment_uid, *, remote_copies=True):
    """Whether a deletion the segment's forgets wait on is still unconfirmed: one a forget queued (its tag), or any
    remote copy of the segment's audio, whoever queued it. Hydration for a pending forget, or a later forget of
    hydrated audio, queues the bucket's old objects untagged; the forgotten sound is still there until they go.
    `remote_copies=False` asks only about the forgets' own deletions (whether enforcing again would add anything)."""
    tags = [f for (f,) in conn.execute('SELECT forget_id FROM processing_forget WHERE account_id = ? AND segment_uid = ?',
                                       (account_id, segment_uid))]
    return (any(stores.pending_for(conn, account_id, tag) for tag in tags)
            or (remote_copies and stores.remote_pending_for_segment(conn, account_id, segment_uid) > 0))


def _mark_done(conn, account_id, segment_uid, now_ms):
    """Every pending tombstone of the segment becomes done once no purge any of them queued is left."""
    if _purges_pending(conn, account_id, segment_uid):
        return
    conn.execute("UPDATE processing_forget SET state = 'done', done_at = ? WHERE account_id = ? AND segment_uid = ? "
                 "AND state = 'pending'", (now_ms, account_id, segment_uid))


def settle(conn, config, *, now_ms, remote=None, account_id=None, segment_uid=None):
    """After the purge runner: each segment with a pending forget whose purges are all confirmed is enforced again
    (idempotent: it re-reads what is stored and finds nothing left to change) and, if that holds, marked done. So
    `done` always means checked, never assumed. With `account_id`, only that account's."""
    if segment_uid is not None:
        if account_id is None:
            raise ValueError('segment_uid requires account_id')
        segments = [(account_id, segment_uid)]
    elif account_id is None:
        segments = conn.execute("SELECT DISTINCT account_id, segment_uid FROM processing_forget WHERE state = 'pending' "
                                'ORDER BY account_id, segment_uid').fetchall()
    else:
        segments = conn.execute("SELECT DISTINCT account_id, segment_uid FROM processing_forget WHERE account_id = ? "
                                "AND state = 'pending' ORDER BY segment_uid", (account_id,)).fetchall()
    for account_id, segment_uid in segments:
        if _purges_pending(conn, account_id, segment_uid, remote_copies=False):
            continue  # enforcing again now would only queue the same deletions twice
        conn.execute('SAVEPOINT processing_settle')
        try:
            enforce_segment(conn, config, account_id, segment_uid, now_ms=now_ms, remote=remote)
        except Exception as error:  # noqa: BLE001 - one segment never blocks the others; it stays pending
            if not conn.in_transaction:
                raise
            LOG.warning('forget settle: %s', type(error).__name__)
            conn.execute('ROLLBACK TO processing_settle')
            _drop_unrecorded_rewrite(conn, config, account_id, segment_uid)
        conn.execute('RELEASE processing_settle')
