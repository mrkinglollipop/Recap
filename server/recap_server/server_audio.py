"""SRVAUD1: a mirrored conversation's audio, played from the server's own processing segments.

The phone's conversation document names the segments already stored for transcription. The server uses them to answer
`get_audio` without a second encode and upload from the phone, saving battery and reducing heat:

- Descriptor: `{start_ms, end_ms, segments, forgotten}` in wall ms. `segments` are the phone's segment uids (the
  processing segments' `segment_uid`); `forgotten` are the phone's own forgotten ranges, applied on top of the server's
  (`store.job_segment`: the upload manifest's plus Forget tombstones), so a Forget the server has not received yet is
  still silent here.
- Nothing is stored twice and nothing is transcoded to disk: a download decodes the segments in memory (`opuslog`)
  and returns WAV (16 kHz mono, 16-bit) for one window of at most `WINDOW_MS`.
- Audio that tiering moved to the bucket (`processing/tiering.py`, 7 days after recording) is read back from it on
  demand, into memory only: no copy is written to this host, so a later Forget or deletion has nothing extra to find.
  Each object is checked against its chunk row (size and sha256) before it is opened. With no bucket configured, a
  moved segment reads as unavailable and a phone-made copy still in `mirror_audio` is served instead, if any and
  only while `phone_copy_playable` allows it (Hunt 3 SYNC-2).
- The ticket carries the descriptor's digest: a changed conversation (Forget, new bounds, removal) voids old URLs.
"""
from __future__ import annotations

import hashlib
import json
import re
import struct
import asyncio
from array import array
from dataclasses import dataclass

from .errors import invalid
from .processing import opuslog
from .processing import store as stores
from .processing import tiering

WINDOW_MS = 120_000
MAX_SPAN_MS = 31 * 24 * 3600 * 1000
MAX_SEGMENTS = 5000
MAX_FORGOTTEN = 10_000
SAMPLES_PER_MS = opuslog.SAMPLE_RATE // 1000
CONTENT_TYPE = 'audio/wav'
RENDERS = 2  # concurrent window decodes per process; more wait on the event loop, holding no threadpool worker
_renders: dict = {}


def renders() -> asyncio.Semaphore:
    """The running loop's render cap (one per loop, so a test's fresh loop never meets another's semaphore)."""
    loop = asyncio.get_running_loop()
    if loop not in _renders:
        _renders.clear()
        _renders[loop] = asyncio.Semaphore(RENDERS)
    return _renders[loop]
_UID = re.compile(r'[A-Za-z0-9-]{1,64}')


class Unavailable(Exception):
    """Some of the audio cannot be read now (replaced, purged, never uploaded, or in the bucket with no bucket set)."""


def _int(value, name, *, minimum=0):
    if type(value) is not int or value < minimum:
        raise invalid(name)
    return value


def validate(value):
    """The descriptor from a conversation document, normalized; None when absent."""
    if value is None:
        return None
    if not isinstance(value, dict) or set(value) - {'start_ms', 'end_ms', 'segments', 'forgotten'} \
            or not {'start_ms', 'end_ms', 'segments'} <= set(value):
        raise invalid('server_audio')
    start, end = _int(value['start_ms'], 'server_audio'), _int(value['end_ms'], 'server_audio')
    if not start < end or end - start > MAX_SPAN_MS:
        raise invalid('server_audio')
    segments = value['segments']
    if (not isinstance(segments, list) or not 0 < len(segments) <= MAX_SEGMENTS
            or any(not isinstance(s, str) or not _UID.fullmatch(s) for s in segments) or len(set(segments)) != len(segments)):
        raise invalid('server_audio')
    forgotten = value.get('forgotten', [])
    if not isinstance(forgotten, list) or len(forgotten) > MAX_FORGOTTEN:
        raise invalid('server_audio')
    ranges = []
    for item in forgotten:
        if not isinstance(item, list) or len(item) != 2:
            raise invalid('server_audio')
        a, b = _int(item[0], 'server_audio'), _int(item[1], 'server_audio')
        if not a < b:
            raise invalid('server_audio')
        ranges.append([a, b])
    return {'start_ms': start, 'end_ms': end, 'segments': list(segments), 'forgotten': sorted(ranges)}


def digest(descriptor) -> str:
    return hashlib.sha256(json.dumps(descriptor, sort_keys=True, separators=(',', ':')).encode()).hexdigest()


def _processing_accounts(conn, account_id):
    from . import hosted_delete
    scope = hosted_delete.processing_scope(conn, account_id)
    return (scope,) if scope == account_id else (scope, account_id)


def load(conn, cipher, account_id, conversation_id):
    row = conn.execute('SELECT descriptor FROM mirror_server_audio WHERE account_id = ? AND conversation_id = ?',
                       (account_id, conversation_id)).fetchone()
    return json.loads(cipher.decrypt(row[0])) if row is not None else None


def save(conn, cipher, account_id, conversation_id, descriptor):
    """Inside the conversation's upsert: replace the descriptor, or drop it when the document has none."""
    if descriptor is None:
        conn.execute('DELETE FROM mirror_server_audio WHERE account_id = ? AND conversation_id = ?',
                     (account_id, conversation_id))
        return
    sealed = cipher.encrypt(json.dumps(descriptor, sort_keys=True).encode())
    conn.execute('INSERT INTO mirror_server_audio VALUES (?, ?, ?) ON CONFLICT(account_id, conversation_id) '
                 'DO UPDATE SET descriptor = excluded.descriptor', (account_id, conversation_id, sealed))
    # Hunt 3 SYNC-2: from here on the phone no longer tracks any copy it made earlier; remember that, durably, so the
    # copy is never Claude's fallback once the document stops carrying this descriptor (`phone_copy_playable`).
    conn.execute('UPDATE mirror_audio SET handed_off = 1 WHERE account_id = ? AND conversation_id = ?',
                 (account_id, conversation_id))
    # Release review #735 H1: once the server plays a conversation, the phone stops tracking the copy it made earlier
    # and never replaces it, so a Forget it applies afterwards cannot reach that copy, which `get_audio` still serves
    # when the server's own audio is not on this host (moved to the bucket after 7 days, or removed). When the
    # conversation has any forgotten range, that older copy may predate it: drop it, and the chunks with it.
    low, high = descriptor['start_ms'], descriptor['end_ms']
    if any(a < high and b > low for a, b in descriptor['forgotten']):
        conn.execute('DELETE FROM mirror_audio WHERE account_id = ? AND conversation_id = ?', (account_id, conversation_id))


def phone_copy_playable(conn, account_id, conversation_id, descriptor) -> bool:
    """Whether Claude may play the conversation's phone-made copy (`mirror_audio`) in place of the server's audio.

    Hunt 3 SYNC-2: a copy made before handoff is no longer tracked by the phone, so a Forget or Include Audio off
    after it cannot reach it. Such a copy plays only while the document still carries a descriptor (none: Include
    Audio is off or nothing is kept) and no Forget the server holds for the descriptor's segments overlaps the
    conversation (the descriptor may not have caught up with it yet, and a whole-segment Forget is exactly what makes
    the server's own audio unavailable). A copy the phone still owns (never handed off) plays as before."""
    row = conn.execute('SELECT handed_off FROM mirror_audio WHERE account_id = ? AND conversation_id = ?',
                       (account_id, conversation_id)).fetchone()
    if row is None:
        return False
    if not row[0]:
        return True
    if descriptor is None:
        return False
    low, high = descriptor['start_ms'], descriptor['end_ms']
    if any(a < high and b > low for a, b in descriptor['forgotten']):
        return False
    accounts = _processing_accounts(conn, account_id)
    return not any(conn.execute('SELECT 1 FROM processing_forget WHERE account_id = ? AND segment_uid = ? '
                                'AND start_ms < ? AND end_ms > ? LIMIT 1', (target, uid, high, low)).fetchone()
                   for uid in descriptor['segments'] for target in accounts)


def _overlapping(conn, account_id, descriptor, low, high, *, remote_ok):
    """The descriptor's segment rows overlapping wall `[low, high)`, each found in its owning processing scope and
    checked to be readable: every chunk of its current generation on this host, or (with `remote_ok`) in the bucket."""
    readable = ('local', 'remote') if remote_ok else ('local',)
    accounts = _processing_accounts(conn, account_id)
    rows = []
    for uid in descriptor['segments']:
        seen, chosen = False, None
        for target in accounts:
            row = conn.execute('SELECT start_ms, end_ms, generation, tier FROM processing_segment '
                               'WHERE account_id = ? AND segment_uid = ?', (target, uid)).fetchone()
            if row is None:
                continue
            seen = True
            start, end, generation, tier = row
            if end <= low or start >= high:
                continue
            chosen = (target, generation, tier)
            break
        if not seen:
            raise Unavailable()
        if chosen is None:
            continue
        target, generation, tier = chosen
        if tier not in (('hot', 'moving', 'remote') if remote_ok else ('hot',)):
            raise Unavailable()
        chunks = conn.execute('SELECT location FROM processing_chunk WHERE account_id = ? AND segment_uid = ? '
                              'AND generation = ?', (target, uid, generation)).fetchall()
        if not chunks or any(location not in readable for (location,) in chunks):
            raise Unavailable()
        rows.append((target, uid, generation))
    return rows


def remote_ok() -> bool:
    """Whether a bucket is configured, so moved audio can be read back (the client is made per render)."""
    return stores.remote_configured()


def available(conn, account_id, descriptor) -> bool:
    """Every segment the descriptor names is readable now, here or in the bucket (checked again at download)."""
    try:
        _overlapping(conn, account_id, descriptor, descriptor['start_ms'], descriptor['end_ms'], remote_ok=remote_ok())
        return True
    except Unavailable:
        return False


def windows(descriptor, start_offset, end_offset):
    """`[a, b)` offsets of the WINDOW_MS grid overlapping `[start_offset, end_offset)`."""
    duration = descriptor['end_ms'] - descriptor['start_ms']
    out, a = [], (start_offset // WINDOW_MS) * WINDOW_MS
    while a < min(end_offset, duration):
        out.append((a, min(duration, a + WINDOW_MS)))
        a += WINDOW_MS
    return out


@dataclass
class Plan:
    """What one download reads, gathered inside the transaction; the decode runs after it, outside the write lock."""
    low: int
    high: int
    inputs: list  # (key, storage account, SegmentInput)
    forgotten: list


def plan(conn, config, account_id, descriptor, start_offset, end_offset) -> Plan:
    duration = descriptor['end_ms'] - descriptor['start_ms']
    if not 0 <= start_offset < end_offset <= duration or end_offset - start_offset > WINDOW_MS:
        raise Unavailable()
    low, high = descriptor['start_ms'] + start_offset, descriptor['start_ms'] + end_offset
    inputs = []
    for target, uid, generation in _overlapping(conn, account_id, descriptor, low, high, remote_ok=remote_ok()):
        key = stores.account_key(conn, config, target)
        inputs.append((key, target, stores.job_segment(conn, key, target, uid, generation)))
    return Plan(low, high, inputs, [tuple(r) for r in descriptor['forgotten']])


def read_segment(config, key, account_id, segment, remote) -> bytes:
    """One segment's whole capture file (its current generation), opened in memory from this host or the bucket and
    checked against the segment's size and sha256. Raises Unavailable when any of it cannot be read."""
    audio = bytearray()
    for chunk in sorted(segment.chunks, key=lambda c: c.index):
        try:
            if chunk.location == 'local':
                audio += stores.read_file(config, key, account_id, chunk.file)
            elif chunk.location == 'remote' and remote is not None:
                token = tiering.fetch(remote, account_id, chunk.file, expected_sha256=chunk.cipher_sha256,
                                      expected_bytes=chunk.cipher_bytes)
                audio += stores.open_token(key, account_id, chunk.file, token)
            else:
                raise Unavailable()
        except Unavailable:
            raise
        except Exception as error:  # noqa: BLE001  purged or rewritten since the plan (a Forget won), or unreadable
            raise Unavailable() from error
    if len(audio) != segment.bytes or hashlib.sha256(audio).hexdigest() != segment.sha256:
        raise Unavailable()
    return bytes(audio)


def bucket_for(segments):
    """The bucket client when any chunk is in the bucket (the caller closes it with `close_bucket`), else None."""
    if not any(c.location == 'remote' for segment in segments for c in segment.chunks):
        return None
    try:
        return stores.remote_client(config=None)
    except Exception as error:  # noqa: BLE001  an unreadable bucket setting: the audio is unavailable, not a 500
        raise Unavailable() from error


def close_bucket(remote):
    if remote is not None and hasattr(remote, 'close'):
        remote.close()


def render(config, plan_: Plan) -> bytes:
    """WAV for wall `[low, high)`: decoded frames at their wall times, silence where there is none or it is forgotten.

    Frames are streamed and only those overlapping the window are kept, so memory stays at one window (about 3.8 MB)
    however long the capture file is. File order is not wall order (offline ring audio arrives after live audio), so
    the whole segment is read rather than stopping at `high`. Callers hold `renders()` around it (`mirror_audio.download`)."""
    low, high = plan_.low, plan_.high
    total = (high - low) * SAMPLES_PER_MS
    pcm = array('h', bytes(2 * total))
    remote = bucket_for([segment for _, _, segment in plan_.inputs])
    try:
        for key, account_id, segment in plan_.inputs:
            _place_segment(config, plan_, key, account_id, segment, remote, pcm)
    finally:
        close_bucket(remote)
    for a, b in plan_.forgotten:  # the phone's ranges again, over any frame another segment placed there
        a, b = max(a, low), min(b, high)
        if a < b:
            pcm[(a - low) * SAMPLES_PER_MS:(b - low) * SAMPLES_PER_MS] = array('h', bytes(2 * (b - a) * SAMPLES_PER_MS))
    return wav(pcm)


def _place_segment(config, plan_, key, account_id, segment, remote, pcm):
    forgotten = [opuslog.Range(int(a), int(b)) for a, b in list(segment.forgotten) + plan_.forgotten]
    data = read_segment(config, key, account_id, segment, remote)
    try:
        _place(pcm, plan_.low, plan_.high, data, forgotten, segment.start_ms, segment.end_ms)
    except (opuslog.AudioError, opuslog.SpanExceeded, opuslog.OpusDecodeError) as error:
        raise Unavailable() from error


def _place(pcm, low, high, data, forgotten, start_ms, end_ms):
    """`opuslog.decode`'s rules (readable prefix kept, span and frame budget enforced, all-undecodable is no audio),
    writing each frame that overlaps `[low, high)` into `pcm` instead of keeping the whole segment."""
    reader = opuslog.SegmentAudioReader(data, masked_ranges=forgotten)
    budget = opuslog.frame_budget(start_ms, end_ms)
    total, size, frames = len(pcm), opuslog.FRAME_SAMPLES, 0
    while True:
        try:
            group = reader.next_group()
        except opuslog.InvalidRecord:
            if frames == 0:
                raise
            break
        if group is None:
            break
        for frame in group:
            if frame.wall_ms >= end_ms + opuslog.FRAME_MS or frames >= budget:
                raise opuslog.SpanExceeded()
            frames += 1
            wall = frame.wall_ms
            if wall + opuslog.FRAME_MS <= low or wall >= high:
                continue
            offset = (wall - low) * SAMPLES_PER_MS
            first, last = max(0, -offset), min(size, total - offset)
            if first < last:
                pcm[offset + first:offset + last] = frame.samples[first:last]
    if frames == 0 or (reader.decoded_packets == 0 and reader.undecodable_packets > 0):
        raise opuslog.NoAudio()


def wav(pcm: array) -> bytes:
    data = pcm.tobytes() if struct.pack('=h', 1) == struct.pack('<h', 1) else _little(pcm)
    rate = opuslog.SAMPLE_RATE
    return (b'RIFF' + struct.pack('<I', 36 + len(data)) + b'WAVE'
            + b'fmt ' + struct.pack('<IHHIIHH', 16, 1, 1, rate, rate * 2, 2, 16)
            + b'data' + struct.pack('<I', len(data)) + data)


def _little(pcm):
    swapped = array('h', pcm)
    swapped.byteswap()
    return swapped.tobytes()
