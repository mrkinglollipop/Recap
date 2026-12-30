#!/usr/bin/env python3
"""The server's speech and voice models against what the phone produced, on one account's mirrored recordings.

Runs on your Recap host inside the worker image. The phone already mirrors,
for each conversation, its transcript lines (text, speaker label, offsets from the conversation start) and the
audio as independent M4A chunks (`Core/Mirror/MirrorDocument.swift`, `MirrorAudio.swift`;
`server/recap_server/mirror.py`, `mirror_audio.py`). Every value is Fernet-sealed JSON under `mirror.key`; an audio
chunk's bytes are sealed raw.

Output is numbers only: `summary.json` and `summary.txt`, one row per conversation under an opaque index, plus
totals. No conversation id, title, date, name or transcript word is written there (`check_numbers_only`).
`--private-detail DIR` writes per-conversation word and speaker diffs to a separate mode-0700 folder that stays on
the server.

The database: COMPARE.md runs this on a copy made with SQLite's backup API, mounted read-only, so the live file is
never even open in this process. Whatever `--db` is, it is opened read-only (`open_readonly`), only this
account's rows are read, in one short read transaction for the listing and one per selected conversation. Those
rows (still sealed) go into `OUT/.work/extract.sqlite`; everything slow runs on that, and it is deleted at the
end. Nothing is written outside OUT (and the private-detail folder when asked for).

Neither side is ground truth: words report agreement between the phone and the server, not accuracy.

    python -m compare_mirror accounts --db /data/recap.sqlite
    python -m compare_mirror run --db /data/recap.sqlite --key /run/compare/mirror.key \\
        --account ACCOUNT_ID --models /models --out /out
"""
from __future__ import annotations

import argparse
import contextlib
import difflib
import importlib.util
import io
import json
import math
import os
import re
import shutil
import sqlite3
import sys
import time
import unicodedata
from dataclasses import asdict, dataclass, field
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Iterator
from urllib.parse import quote

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parent))

from recap_worker import pipeline, speakers as voice  # noqa: E402
from recap_worker.__main__ import lower_priority  # noqa: E402
from recap_worker.audio import _Blocker  # noqa: E402
from recap_worker.result import AudioInfo  # noqa: E402

SCHEMA = 'recap.compare.mirror/1'
SAMPLE_RATE = 16_000
SAMPLES_PER_MS = SAMPLE_RATE // 1000
FRAME_SECONDS = 0.1          # resolution of the coverage and speaker comparison
DEFAULT_COUNT = 20
BUCKETS = ('one', 'two', 'three_plus')   # by the phone's distinct speaker labels
SPLIT_SHARE = 0.2            # a speaker is split across (or merges) others holding at least this share of its time...
SPLIT_MIN_SECONDS = 3.0      # ...and at least this many seconds
MIN_SPEAKER_SECONDS = 3.0    # "speakers with real speech": at least this much labelled time
AAC_DELAYS = (2112, 1024)    # AAC encoder delays (Apple's AudioToolbox, FFmpeg's encoder), largest first
ACCOUNT_ID = re.compile(r'[0-9a-f-]{36}\Z')
PLACEHOLDER = re.compile(r'(speaker|voice) \d+\Z', re.IGNORECASE)
OWNER_LABEL = 'Me'           # SpeakerStore.displayLabel for the owner
NAMES_SKIPPED = ('the mirror carries no voice vectors: mirror_profiles.py holds names, aliases and details only, '
                 'and voiceprints never reach the server (sharing.py)')
# The only places a string may appear in summary.json (check_numbers_only).
STRING_KEYS = {'schema', 'created', 'bucket', 'status', 'reason', 'error', 'models', 'versions', 'format', 'kind'}


# --------------------------------------------------------------------------------------------- reading


def open_readonly(path: Path | str) -> sqlite3.Connection:
    """The server database, read-only: `mode=ro`, `readonly_shm=1` and `query_only`.

    `mode=ro` never creates or writes the database or its WAL. `readonly_shm=1` opens the WAL index (`-shm`)
    read-only as well, so this reader does not even record its read mark there (measured: a plain `mode=ro` reader
    changes the -shm; this one does not, and still sees each commit the server makes). That is how SQLite reads a
    WAL database from a read-only mount anyway; it needs the server to hold the database open, which keeps the
    -wal and -shm present and current. Not `immutable`: that would ignore the WAL and the server's locks.
    With `isolation_level=None` each statement is its own read; `read_transaction` groups a few.
    """
    resolved = Path(path).resolve(strict=True)
    with open(resolved, 'rb') as f:
        header = f.read(100)
    wal_mode = header[:16] == b'SQLite format 3\x00' and header[18] == 2
    missing = [s for s in ('-wal', '-shm') if not Path(str(resolved) + s).exists()]
    if wal_mode and missing:
        # SQLite would create an empty -wal even under mode=ro (measured); refuse before it can.
        raise SystemExit(f'{resolved.name} is in WAL mode but {" and ".join(missing)} is missing: the server is not '
                         'holding it open. Run on a backup copy.')
    uri = 'file:' + quote(str(resolved), safe='/') + '?mode=ro&readonly_shm=1'
    conn = sqlite3.connect(uri, uri=True, isolation_level=None, timeout=5.0)
    try:
        conn.execute('PRAGMA query_only = ON')
        conn.execute('SELECT count(*) FROM sqlite_schema').fetchone()
    except sqlite3.Error as error:
        conn.close()
        raise SystemExit(f'cannot read the database read-only ({type(error).__name__}: {error}). If the server is '
                         'stopped, its -wal/-shm are absent: run on a backup copy.')
    return conn


@contextlib.contextmanager
def read_transaction(conn: sqlite3.Connection) -> Iterator[sqlite3.Connection]:
    """One short, consistent read (a deferred BEGIN takes no write lock and never blocks the server's writers)."""
    conn.execute('BEGIN')
    try:
        yield conn
    finally:
        if conn.in_transaction:
            conn.execute('COMMIT')


def load_key(path: Path | str):
    from cryptography.fernet import Fernet
    return Fernet(Path(path).read_bytes())  # as mirror.ensure_key reads it


def unseal(cipher, blob: bytes | None, default: Any = None) -> Any:
    return default if blob is None else json.loads(cipher.decrypt(blob))


def list_accounts(conn: sqlite3.Connection) -> list[dict]:
    """Account ids with counts only, oldest first: enough to recognise an account, nothing it holds."""
    with read_transaction(conn):
        rows = conn.execute(
            'SELECT a.id, a.created_at, '
            '(SELECT count(*) FROM mirror_conversations c WHERE c.account_id = a.id), '
            '(SELECT count(*) FROM mirror_audio m WHERE m.account_id = a.id), '
            '(SELECT count(*) FROM session s WHERE s.account_id = a.id AND s.ended_at IS NULL) '
            'FROM account a ORDER BY a.created_at, a.id').fetchall()
    return [{'account_id': r[0], 'created': datetime.fromtimestamp(r[1] / 1000, timezone.utc).strftime('%Y-%m-%d'),
             'mirrored_conversations': r[2], 'with_audio': r[3], 'live_sessions': r[4]} for r in rows]


@dataclass
class Candidate:
    conversation_id: str
    started_at: int
    duration_ms: int = 0
    phone_speakers: int = 0
    bucket: str | None = None
    reason: str | None = None     # why it is not eligible; None when it is


def bucket_for(speakers: int) -> str | None:
    if speakers <= 0:
        return None
    return BUCKETS[min(speakers, 3) - 1]


def candidates(conn: sqlite3.Connection, cipher, account: str, min_ms: int, max_ms: int) -> list[Candidate]:
    """Every mirrored conversation of the account, with whether it can be compared and why not."""
    columns = {r[1] for r in conn.execute('PRAGMA table_info(mirror_conversations)')}
    timing_column = 'transcript_timing' if 'transcript_timing' in columns else 'NULL'   # migration 012
    with read_transaction(conn):
        convs = conn.execute(f'SELECT id, started_at, {timing_column} FROM mirror_conversations WHERE account_id = ?',
                             (account,)).fetchall()
        audio = {cid: meta for cid, meta in conn.execute(
            'SELECT conversation_id, metadata FROM mirror_audio WHERE account_id = ?', (account,))}
        chunks = dict(conn.execute('SELECT conversation_id, count(*) FROM mirror_audio_chunks WHERE account_id = ? '
                                   'GROUP BY conversation_id', (account,)).fetchall())
    out = []
    for cid, started, timing in convs:
        c = Candidate(cid, int(unseal(cipher, started)))
        out.append(c)
        if cid not in audio:
            c.reason = 'no_audio'
            continue
        meta = unseal(cipher, audio[cid])
        c.duration_ms = int(meta['duration_ms'])
        if chunks.get(cid, 0) != meta['chunk_count']:
            c.reason = 'audio_incomplete'
        elif unseal(cipher, timing, 'offset') == 'none':
            c.reason = 'timing_estimated'      # an import whose line times were estimated
        elif c.duration_ms < min_ms:
            c.reason = 'too_short'
        elif c.duration_ms > max_ms:
            c.reason = 'too_long'
    for c in out:
        if c.reason is not None:
            continue
        with read_transaction(conn):   # one short read per conversation; only the speaker column is opened
            labels = conn.execute('SELECT speaker FROM mirror_transcript_lines WHERE account_id = ? '
                                  'AND conversation_id = ?', (account, c.conversation_id)).fetchall()
        if not labels:
            c.reason = 'no_transcript'
            continue
        c.phone_speakers = len({s for (blob,) in labels if (s := unseal(cipher, blob)) is not None})
        c.bucket = bucket_for(c.phone_speakers)
        if c.bucket is None:
            c.reason = 'no_speaker_labels'
    return out


def quotas(count: int) -> dict[str, int]:
    """Even across the buckets; the remainder goes to the many-speaker buckets first."""
    base, extra = divmod(count, len(BUCKETS))
    return {b: base + (1 if i >= len(BUCKETS) - extra else 0) for i, b in enumerate(BUCKETS)}


def select(cands: list[Candidate], count: int) -> tuple[list[Candidate], dict]:
    """The most recent eligible conversations, spread across the buckets; a short bucket is filled by recency."""
    eligible = sorted((c for c in cands if c.reason is None), key=lambda c: (-c.started_at, c.conversation_id))
    want = quotas(count)
    by = {b: [c for c in eligible if c.bucket == b] for b in BUCKETS}
    chosen = [c for b in BUCKETS for c in by[b][:want[b]]]
    taken = {id(c) for c in chosen}
    chosen += [c for c in eligible if id(c) not in taken][:max(0, count - len(chosen))]
    chosen.sort(key=lambda c: (-c.started_at, c.conversation_id))
    reasons: dict[str, int] = {}
    for c in cands:
        if c.reason is not None:
            reasons[c.reason] = reasons.get(c.reason, 0) + 1
    selected = {b: sum(1 for c in chosen if c.bucket == b) for b in BUCKETS}
    report = {'requested': count, 'mirrored_conversations': len(cands), 'eligible': len(eligible),
              'not_eligible': dict(sorted(reasons.items())),
              'eligible_by_bucket': {b: len(by[b]) for b in BUCKETS}, 'quota': want, 'selected': selected,
              'short_buckets': {b: want[b] - selected[b] for b in BUCKETS if selected[b] < want[b]},
              'selected_total': len(chosen)}
    return chosen, report


# --------------------------------------------------------------------------------------------- the copy

WORK_SCHEMA = (
    'CREATE TABLE conversation (n INTEGER PRIMARY KEY, id TEXT NOT NULL, duration_ms INTEGER NOT NULL, bucket TEXT)',
    'CREATE TABLE line (n INTEGER NOT NULL, idx INTEGER NOT NULL, start_ms BLOB, end_ms BLOB, speaker BLOB, text BLOB)',
    'CREATE TABLE chunk (n INTEGER NOT NULL, idx INTEGER NOT NULL, bounds BLOB NOT NULL, data BLOB NOT NULL)',
)


def private_dir(path: Path) -> Path:
    """A folder only this user can open (0700), created if missing; refuses a symlink or someone else's folder."""
    path = Path(path)
    if path.is_symlink():
        raise SystemExit(f'{path} is a symlink; refusing')
    path.mkdir(mode=0o700, parents=False, exist_ok=True)
    info = path.lstat()
    if info.st_uid != os.getuid():
        raise SystemExit(f'{path} belongs to another user; refusing')
    os.chmod(path, 0o700)
    return path


def extract(conn: sqlite3.Connection, cipher, account: str, chosen: list[Candidate], dest: Path) -> sqlite3.Connection:
    """Copies the chosen conversations' sealed lines and audio into `dest`, one short read per conversation.

    Audio and lines are read in the same transaction, so a replacement upload in between cannot mix two versions.
    A conversation whose audio changed since the listing (now incomplete or gone) is dropped (`duration_ms` 0).
    """
    fd = os.open(dest, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    os.close(fd)
    work = sqlite3.connect(dest, isolation_level=None)
    work.execute('PRAGMA journal_mode = OFF')
    work.execute('PRAGMA synchronous = OFF')
    for statement in WORK_SCHEMA:
        work.execute(statement)
    for n, c in enumerate(chosen, 1):
        work.execute('BEGIN')
        with read_transaction(conn):
            row = conn.execute('SELECT metadata FROM mirror_audio WHERE account_id = ? AND conversation_id = ?',
                               (account, c.conversation_id)).fetchone()
            meta = unseal(cipher, row[0]) if row else None
            have = conn.execute('SELECT count(*) FROM mirror_audio_chunks WHERE account_id = ? AND conversation_id = ?',
                                (account, c.conversation_id)).fetchone()[0]
            ok = meta is not None and have == meta['chunk_count']
            if ok:
                for r in conn.execute('SELECT idx, start_ms, end_ms, speaker, text FROM mirror_transcript_lines '
                                      'WHERE account_id = ? AND conversation_id = ? ORDER BY idx',
                                      (account, c.conversation_id)):
                    work.execute('INSERT INTO line VALUES (?, ?, ?, ?, ?, ?)', (n, *r))
                for r in conn.execute('SELECT idx, bounds, data FROM mirror_audio_chunks '
                                      'WHERE account_id = ? AND conversation_id = ? ORDER BY idx',
                                      (account, c.conversation_id)):
                    work.execute('INSERT INTO chunk VALUES (?, ?, ?, ?)', (n, *r))
        work.execute('INSERT INTO conversation VALUES (?, ?, ?, ?)',
                     (n, c.conversation_id, int(meta['duration_ms']) if ok else 0, c.bucket))
        work.execute('COMMIT')
    return work


# --------------------------------------------------------------------------------------------- audio


def decode_chunk(data: bytes) -> tuple[np.ndarray, str]:
    """One mirror chunk (an independent M4A: AAC-LC 16 kHz mono, `MirrorAudio.swift`) to 16 kHz mono float32."""
    import av
    parts = []
    with av.open(io.BytesIO(data), mode='r') as container:
        stream = container.streams.audio[0]
        codec = stream.codec_context.name
        resampler = av.AudioResampler(format='flt', layout='mono', rate=SAMPLE_RATE)
        for frame in container.decode(stream):
            parts += [f.to_ndarray().reshape(-1) for f in resampler.resample(frame)]
        parts += [f.to_ndarray().reshape(-1) for f in resampler.resample(None)]
    pcm = np.concatenate(parts).astype(np.float32, copy=False) if parts else np.zeros(0, np.float32)
    return pcm, codec


def fit(pcm: np.ndarray, expected: int, codec: str) -> tuple[np.ndarray, int, bool]:
    """Exactly `expected` samples: the phone wrote (end - start) ms of PCM into each chunk.

    An AAC decoder returns the encoder's delay (priming) first unless the container's edit list trims it, and up
    to one frame (1,024 samples) of padding last. So a surplus is split as: the largest known delay that fits
    comes off the front (taking it off the end would shift every later word), the rest off the end.
    Returns (samples, samples padded, priming trimmed).
    """
    trimmed = False
    surplus = len(pcm) - expected
    if codec == 'aac':
        delay = next((d for d in AAC_DELAYS if surplus >= d), 0)
        if delay:
            pcm, trimmed = pcm[delay:], True
    if len(pcm) >= expected:
        return pcm[:expected], 0, trimmed
    return np.concatenate([pcm, np.zeros(expected - len(pcm), np.float32)]), expected - len(pcm), trimmed


@dataclass
class AudioStats:
    chunks: int = 0
    undecodable_chunks: int = 0
    gap_seconds: float = 0.0        # time between chunks no chunk covers, written as silence
    padded_seconds: float = 0.0     # chunks that decoded shorter than their bounds
    overlap_seconds: float = 0.0    # chunk time already covered by the one before (dropped)
    priming_trimmed: int = 0


class MirrorAudioSource:
    """A conversation's mirror audio as the worker's 16 kHz timeline (the `AudioSource` interface).

    Each chunk lands at its own `start_ms`, so time stays on the conversation clock that the phone's line offsets
    use; a gap becomes silence, a short chunk is padded, an undecodable one is silence and counted. Chunks are
    decrypted one at a time; nothing plaintext is written to disk.
    """

    def __init__(self, work: sqlite3.Connection, cipher, n: int, duration_ms: int) -> None:
        if importlib.util.find_spec('av') is None:      # else every chunk would count as undecodable silence
            raise RuntimeError('PyAV (`av`) is not installed: build the image with '
                               '--build-arg WORKER_EXTRAS="--extra worker --extra benchmark"')
        self.work, self.cipher, self.n, self.duration_ms = work, cipher, n, duration_ms
        self.info: AudioInfo | None = None
        self.stats = AudioStats()

    def blocks(self) -> Iterator[np.ndarray]:
        info = AudioInfo(format='mirror', duration_seconds=0.0)
        self.info, self.stats = info, AudioStats()
        out, written = _Blocker(), 0
        total = self.duration_ms * SAMPLES_PER_MS
        order = [i for (i,) in self.work.execute('SELECT idx FROM chunk WHERE n = ? ORDER BY idx', (self.n,))]
        for idx in order:                  # one sealed chunk in memory at a time
            bounds_blob, data_blob = self.work.execute('SELECT bounds, data FROM chunk WHERE n = ? AND idx = ?',
                                                       (self.n, idx)).fetchone()
            bounds = unseal(self.cipher, bounds_blob)
            start = min(total, int(bounds['start_ms']) * SAMPLES_PER_MS)
            end = min(total, int(bounds['end_ms']) * SAMPLES_PER_MS)
            if end <= start:
                continue
            self.stats.chunks += 1
            if start > written:
                self.stats.gap_seconds += (start - written) / SAMPLE_RATE
                info.silence_filled_seconds += (start - written) / SAMPLE_RATE
                yield from out.add_silence(start - written)
                written = start
            try:
                pcm, codec = decode_chunk(self.cipher.decrypt(data_blob))
                info.format = f'mirror:{codec}'
            except Exception:  # noqa: BLE001 - a damaged chunk is silence, counted; never its contents in a log
                pcm, codec = np.zeros(0, np.float32), 'none'
                self.stats.undecodable_chunks += 1
            pcm, padded, trimmed = fit(pcm, end - start, codec)
            self.stats.padded_seconds += padded / SAMPLE_RATE
            self.stats.priming_trimmed += int(trimmed)
            skip = written - start
            if skip > 0:
                self.stats.overlap_seconds += skip / SAMPLE_RATE
            yield from out.add(pcm[max(0, skip):])
            written = max(written, end)
            del pcm
        if written < total:
            self.stats.gap_seconds += (total - written) / SAMPLE_RATE
            info.silence_filled_seconds += (total - written) / SAMPLE_RATE
            yield from out.add_silence(total - written)
            written = total
        yield from out.flush()
        info.duration_seconds = written / SAMPLE_RATE


@dataclass
class PhoneLine:
    start: float
    end: float
    speaker: str | None
    text: str


def phone_lines(work: sqlite3.Connection, cipher, n: int, duration: float) -> list[PhoneLine]:
    out = []
    for s, e, spk, text in work.execute('SELECT start_ms, end_ms, speaker, text FROM line WHERE n = ? ORDER BY idx', (n,)):
        start = min(duration, max(0.0, unseal(cipher, s) / 1000))
        end = min(duration, max(start, unseal(cipher, e) / 1000))
        out.append(PhoneLine(start, end, unseal(cipher, spk), unseal(cipher, text) or ''))
    return out


# --------------------------------------------------------------------------------------------- words

_ONES = ('zero one two three four five six seven eight nine ten eleven twelve thirteen fourteen fifteen sixteen '
         'seventeen eighteen nineteen').split()
_TENS = ('', '', 'twenty', 'thirty', 'forty', 'fifty', 'sixty', 'seventy', 'eighty', 'ninety')
_SCALES = ((10 ** 12, 'trillion'), (10 ** 9, 'billion'), (10 ** 6, 'million'), (1000, 'thousand'))
_ORDINAL = {'one': 'first', 'two': 'second', 'three': 'third', 'five': 'fifth', 'eight': 'eighth', 'nine': 'ninth',
            'twelve': 'twelfth'}
_TOKEN = re.compile(r"\d+(?:\.\d+)?(?:st|nd|rd|th)?|[^\W\d_]+(?:'[^\W\d_]+)*")


def number_words(n: int) -> list[str]:
    if n < 20:
        return [_ONES[n]]
    if n < 100:
        return [_TENS[n // 10]] + ([_ONES[n % 10]] if n % 10 else [])
    if n < 1000:
        return [_ONES[n // 100], 'hundred'] + (number_words(n % 100) if n % 100 else [])
    for value, name in _SCALES:
        if n >= value:
            return number_words(n // value) + [name] + (number_words(n % value) if n % value else [])
    raise AssertionError('unreachable')


def _ordinal(words: list[str]) -> list[str]:
    last = words[-1]
    last = _ORDINAL.get(last) or (last[:-1] + 'ieth' if last.endswith('y') else last + 'th')
    return words[:-1] + [last]


def normalize_words(text: str) -> list[str]:
    """Words for comparison: case and punctuation dropped, numbers spelled out ('25' and 'twenty five' agree)."""
    text = unicodedata.normalize('NFKC', text).lower().replace('’', "'").replace('‘', "'")
    text = re.sub(r'(?<=\d),(?=\d{3}(?!\d))', '', text)          # 1,000 -> 1000
    text = text.replace('%', ' percent ').replace('&', ' and ')
    words: list[str] = []
    for tok in _TOKEN.findall(text):
        if tok[0].isdigit():
            m = re.fullmatch(r'(\d+)(?:\.(\d+))?(st|nd|rd|th)?', tok)
            whole = number_words(int(m[1]))
            if m[3] and not m[2]:
                whole = _ordinal(whole)
            words += whole
            if m[2]:
                words += ['point'] + [_ONES[int(d)] for d in m[2]]
        else:
            words.append(tok.replace("'", ''))
    return words


def edit_distance(a: list[str], b: list[str]) -> int:
    """Word-level Levenshtein distance; one numpy row per word of the shorter side (an hour is ~10k words)."""
    if len(a) > len(b):
        a, b = b, a
    if not a:
        return len(b)
    vocab: dict[str, int] = {}
    ai = [vocab.setdefault(w, len(vocab)) for w in a]
    bi = np.array([vocab.setdefault(w, len(vocab)) for w in b], dtype=np.int64)
    cols = np.arange(len(b) + 1, dtype=np.int64)
    prev = cols.copy()
    for i, x in enumerate(ai, 1):
        cur = np.empty_like(prev)
        cur[0] = i
        cur[1:] = np.minimum(prev[1:] + 1, prev[:-1] + (bi != x))   # deletion, substitution or match
        prev = np.minimum.accumulate(cur - cols) + cols               # insertions, left to right
    return int(prev[-1])


def word_metrics(phone_text: str, server_text: str, duration: float) -> dict:
    p, s = normalize_words(phone_text), normalize_words(server_text)
    edits = edit_distance(p, s)
    mean = (len(p) + len(s)) / 2
    minutes = duration / 60 if duration > 0 else float('nan')
    return {'phone_words': len(p), 'server_words': len(s), 'edits': edits,
            'word_difference_rate': round(edits / mean, 4) if mean else 0.0,
            'edits_per_phone_word': round(edits / len(p), 4) if p else None,
            'phone_wpm': _r(len(p) / minutes, 1), 'server_wpm': _r(len(s) / minutes, 1)}


# --------------------------------------------------------------------------------------------- time and speakers


def frame_count(duration: float) -> int:
    return max(0, int(math.ceil(duration / FRAME_SECONDS - 1e-9)))


def mask(intervals: list[tuple[float, float]], frames: int) -> np.ndarray:
    m = np.zeros(frames, dtype=bool)
    for s, e in intervals:
        lo, hi = max(0, int(math.floor(s / FRAME_SECONDS + 1e-9))), min(frames, int(math.ceil(e / FRAME_SECONDS - 1e-9)))
        if hi > lo:
            m[lo:hi] = True
    return m


def coverage(phone: list[tuple[float, float]], server: list[tuple[float, float]], duration: float,
             server_vad_seconds: float | None = None) -> dict:
    """How much of the audio each side put words on, and where only one side did (who missed speech)."""
    n = frame_count(duration)
    p, s = mask(phone, n), mask(server, n)
    out = {'phone_covered_share': _share(p.sum(), n), 'server_covered_share': _share(s.sum(), n),
           'both_seconds': round(float((p & s).sum()) * FRAME_SECONDS, 1),
           'phone_only_seconds': round(float((p & ~s).sum()) * FRAME_SECONDS, 1),
           'server_only_seconds': round(float((s & ~p).sum()) * FRAME_SECONDS, 1)}
    if server_vad_seconds is not None:
        out['server_vad_share'] = _share(server_vad_seconds / FRAME_SECONDS, n)
    return out


def label_matrix(intervals: list[tuple[float, float, Any]], frames: int) -> tuple[list[Any], np.ndarray]:
    """(labels in first-seen order, bool [label, frame]); None labels are left out."""
    labels: list[Any] = []
    rows: dict[Any, np.ndarray] = {}
    for s, e, lab in intervals:
        if lab is None:
            continue
        if lab not in rows:
            labels.append(lab)
            rows[lab] = np.zeros(frames, dtype=bool)
        rows[lab] |= mask([(s, e)], frames)
    return labels, (np.stack([rows[lab] for lab in labels]) if labels else np.zeros((0, frames), dtype=bool))


def assignment(score: np.ndarray) -> list[tuple[int, int]]:
    """Rows to columns, one-to-one, maximising the total score (Hungarian method; no SciPy in the image)."""
    rows, cols = score.shape
    if rows == 0 or cols == 0:
        return []
    size = max(rows, cols)
    cost = np.zeros((size, size))
    cost[:rows, :cols] = score.max() - score      # padding costs the same as a zero score
    INF = float('inf')
    u, v = [0.0] * (size + 1), [0.0] * (size + 1)
    p, way = [0] * (size + 1), [0] * (size + 1)
    for i in range(1, size + 1):
        p[0], j0 = i, 0
        minv, used = [INF] * (size + 1), [False] * (size + 1)
        while True:
            used[j0] = True
            i0, delta, j1 = p[j0], INF, 0
            for j in range(1, size + 1):
                if not used[j]:
                    cur = cost[i0 - 1][j - 1] - u[i0] - v[j]
                    if cur < minv[j]:
                        minv[j], way[j] = cur, j0
                    if minv[j] < delta:
                        delta, j1 = minv[j], j
            for j in range(size + 1):
                if used[j]:
                    u[p[j]] += delta
                    v[j] -= delta
                else:
                    minv[j] -= delta
            j0 = j1
            if p[j0] == 0:
                break
        while j0:
            j1 = way[j0]
            p[j0] = p[j1]
            j0 = j1
    pairs = [(p[j] - 1, j - 1) for j in range(1, size + 1) if p[j] and p[j] - 1 < rows and j - 1 < cols]
    return sorted(pairs)


def speaker_metrics(phone: list[tuple[float, float, Any]], server: list[tuple[float, float, Any]],
                    duration: float) -> tuple[dict, dict[Any, Any]]:
    """Maps server speakers to phone speakers by time overlap and scores the agreement.

    Only time both sides label counts. `agreement` maps one to one (a split voice counts against the server);
    `agreement_splits_forgiven` maps each server speaker to the phone speaker it overlaps most. Returns
    (numbers, {server label: phone label}) for the one-to-one map.
    """
    n = frame_count(duration)
    plabels, P = label_matrix(phone, n)
    slabels, S = label_matrix(server, n)
    both = P.any(axis=0) & S.any(axis=0)
    pw = P / np.maximum(1, P.sum(axis=0))         # a frame two labels share counts half to each
    sw = S / np.maximum(1, S.sum(axis=0))
    overlap = np.zeros((len(plabels), len(slabels)))       # seconds, phone speaker x server speaker
    if len(plabels) and len(slabels):
        overlap = (pw[:, both] @ sw[:, both].T) * FRAME_SECONDS
    pairs = [(i, j) for i, j in assignment(overlap) if overlap[i, j] > 0]
    mapping = {slabels[j]: plabels[i] for i, j in pairs}

    def agree(of_server: dict[int, int]) -> float | None:
        if not both.any():
            return None
        hit = np.zeros(n, dtype=bool)
        for j, i in of_server.items():
            hit |= S[j] & P[i]
        return _share((hit & both).sum(), both.sum())

    many = {j: int(np.argmax(overlap[:, j])) for j in range(len(slabels)) if len(plabels) and overlap[:, j].max() > 0}
    phone_seconds, server_seconds = P.sum(axis=1) * FRAME_SECONDS, S.sum(axis=1) * FRAME_SECONDS
    p_tot, s_tot = overlap.sum(axis=1), overlap.sum(axis=0)
    splits = sum(1 for i in range(len(plabels))
                 if sum(overlap[i, j] >= max(SPLIT_SHARE * p_tot[i], SPLIT_MIN_SECONDS) for j in range(len(slabels))) >= 2)
    merges = sum(1 for j in range(len(slabels))
                 if sum(overlap[i, j] >= max(SPLIT_SHARE * s_tot[j], SPLIT_MIN_SECONDS) for i in range(len(plabels))) >= 2)
    return {'phone_speakers': len(plabels), 'server_speakers': len(slabels),
            'phone_speakers_3s': int((phone_seconds >= MIN_SPEAKER_SECONDS).sum()),
            'server_speakers_3s': int((server_seconds >= MIN_SPEAKER_SECONDS).sum()),
            'compared_seconds': round(float(both.sum()) * FRAME_SECONDS, 1),
            'agreement': agree({j: i for i, j in pairs}),
            'agreement_splits_forgiven': agree(many),
            'splits': splits, 'merges': merges,
            'unmapped_server_speakers': len(slabels) - len(pairs)}, mapping


def label_kind(label: str | None) -> str:
    if label is None:
        return 'none'
    if label == OWNER_LABEL:
        return 'owner'
    return 'placeholder' if PLACEHOLDER.fullmatch(label.strip()) else 'named'


def phone_naming(lines: list[PhoneLine]) -> dict:
    """How the phone labelled its speech: owner, a person's name, or a placeholder ("Speaker 2"). Counts only."""
    seconds = {'owner': 0.0, 'named': 0.0, 'placeholder': 0.0, 'none': 0.0}
    distinct: dict[str, set] = {k: set() for k in seconds}
    for line in lines:
        kind = label_kind(line.speaker)
        seconds[kind] += line.end - line.start
        distinct[kind].add(line.speaker)
    total = sum(seconds.values())
    return {'share_' + k: _share(v, total) for k, v in seconds.items()} | {
        'named_speakers': len(distinct['named']), 'placeholder_speakers': len(distinct['placeholder'])}


def suggest_names(fingerprints: dict[Any, np.ndarray], profiles: dict[str, np.ndarray]) -> dict[Any, str | None]:
    """The phone's naming rule (>= 0.6 and 0.05 ahead, `speakers.best_match`) on each server speaker."""
    return {sid: voice.best_match(fp, profiles)[0] for sid, fp in fingerprints.items()}


def naming_agreement(mapping: dict[Any, Any], suggestions: dict[Any, str | None]) -> dict:
    """Per mapped server speaker: does the server's suggested name equal the phone's name for that speaker?

    A phone placeholder or owner label counts as the phone naming nobody / the owner, as `label_kind` says.
    """
    out = {'compared': 0, 'same_name': 0, 'both_unnamed': 0, 'server_none_phone_named': 0,
           'server_named_phone_unnamed': 0, 'different_name': 0}
    for sid, phone_label in mapping.items():
        kind = label_kind(phone_label)
        phone_name = phone_label if kind in ('named', 'owner') else None
        suggested = suggestions.get(sid)
        out['compared'] += 1
        if suggested is None:
            out['both_unnamed' if phone_name is None else 'server_none_phone_named'] += 1
        elif phone_name is None:
            out['server_named_phone_unnamed'] += 1
        else:
            out['same_name' if suggested == phone_name else 'different_name'] += 1
    return out


def phone_voice_profiles(work: sqlite3.Connection) -> dict[str, np.ndarray] | None:
    """The phone's voice profiles with vectors, if the mirror carried them. It does not (`NAMES_SKIPPED`)."""
    return None


# --------------------------------------------------------------------------------------------- one conversation

STAGES = ('load_speech', 'decode', 'vad', 'transcribe', 'release', 'load_voice', 'diarize', 'fingerprint', 'link', 'total')


def compare_one(work: sqlite3.Connection, cipher, n: int, duration_ms: int, loaders: pipeline.Loaders,
                cfg: pipeline.Config, detail_dir: Path | None = None) -> tuple[dict, Any]:
    """Runs the worker's pipeline on one conversation and compares; returns (numbers, the worker's Result)."""
    duration = duration_ms / 1000
    source = MirrorAudioSource(work, cipher, n, duration_ms)
    result = pipeline.process(source, loaders, cfg)
    lines = phone_lines(work, cipher, n, duration)
    server_text = ' '.join(s.text for s in result.segments)
    phone_text = ' '.join(line.text for line in lines)
    speakers, mapping = speaker_metrics([(x.start, x.end, x.speaker) for x in lines],
                                        [(t.start, t.end, t.speaker) for t in result.turns], duration)
    profiles = phone_voice_profiles(work)
    if profiles:
        fps = {s.id: np.asarray(s.fingerprint) for s in result.speakers}
        names = {'status': 'compared'} | naming_agreement(mapping, suggest_names(fps, profiles))
    else:
        names = {'status': 'skipped', 'reason': 'no_phone_voice_vectors'}
    audio_seconds = result.audio.duration_seconds or duration
    timing = {stage: {'seconds': result.timing.get(stage, 0.0), 'rtf': _r(result.timing.get(stage, 0.0) / audio_seconds, 4)}
              for stage in STAGES}
    stats = {k: v if isinstance(v, int) else _r(v, 1) for k, v in asdict(source.stats).items()}
    row = {'audio_seconds': round(audio_seconds, 1), 'audio': stats,
           'words': word_metrics(phone_text, server_text, audio_seconds),
           'coverage': coverage([(x.start, x.end) for x in lines if x.text.strip()],
                                [(s.start, s.end) for s in result.segments], audio_seconds,
                                result.config.get('vad_speech_seconds')),
           'speakers': speakers, 'phone_naming': phone_naming(lines), 'names': names, 'time': timing,
           'memory_mb': {'peak_rss_stage_max': max((v for k, v in result.memory.items() if k.startswith('peak_rss.')),
                                                   default=None),
                         'peak_rss_process': result.memory.get('peak_rss'),
                         'cgroup_peak': result.memory.get('cgroup_peak')}}
    if detail_dir is not None:
        write_detail(detail_dir, n, work, lines, result, mapping, phone_text, server_text)
    return row, result


def write_detail(folder: Path, n: int, work: sqlite3.Connection, lines: list[PhoneLine], result, mapping,
                 phone_text: str, server_text: str) -> None:
    """PRIVATE: transcript words and the conversation id. Only under --private-detail, mode 0600, on the server."""
    cid = work.execute('SELECT id FROM conversation WHERE n = ?', (n,)).fetchone()[0]
    p, s = normalize_words(phone_text), normalize_words(server_text)
    out = [f'# conversation {n}: id {cid}', '', '## speaker map (server -> phone)']
    out += [f'{sid} -> {label}' for sid, label in sorted(mapping.items())]
    out += ['', '## word diff (normalised; "-" phone only, "+" server only)']
    for op, a0, a1, b0, b1 in difflib.SequenceMatcher(a=p, b=s, autojunk=False).get_opcodes():
        if op == 'equal':
            out.append('  ' + ' '.join(p[a0:a1]))
        else:
            if a1 > a0:
                out.append('- ' + ' '.join(p[a0:a1]))
            if b1 > b0:
                out.append('+ ' + ' '.join(s[b0:b1]))
    out += ['', '## phone lines']
    out += [f'{x.start:8.1f} {x.end:8.1f} {x.speaker}: {x.text}' for x in lines]
    out += ['', '## server segments']
    out += [f'{x.start:8.1f} {x.end:8.1f} {x.speaker}: {x.text}' for x in result.segments]
    fd = os.open(folder / f'{n:03d}.txt', os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, 'w', encoding='utf-8') as f:
        f.write('\n'.join(out) + '\n')


# --------------------------------------------------------------------------------------------- output


def _r(value: float | None, digits: int) -> float | None:
    if value is None or not math.isfinite(value):
        return None
    return round(float(value), digits)


def _share(part: float, whole: float) -> float | None:
    return round(float(part) / float(whole), 4) if whole else None


def check_numbers_only(value: Any, path: tuple[str, ...] = ()) -> None:
    """Refuses any string outside the few fixed fields (`STRING_KEYS`) before summary.json is written."""
    if isinstance(value, dict):
        for k, v in value.items():
            check_numbers_only(v, path + (str(k),))
    elif isinstance(value, (list, tuple)):
        for v in value:
            check_numbers_only(v, path)
    elif isinstance(value, str) and not STRING_KEYS & set(path):
        raise ValueError('a string outside the fixed fields: ' + '.'.join(path))


def totals(rows: list[dict]) -> dict:
    ok = [r for r in rows if 'error' not in r]
    audio = sum(r['audio_seconds'] for r in ok)
    phone_words = sum(r['words']['phone_words'] for r in ok)
    server_words = sum(r['words']['server_words'] for r in ok)
    edits = sum(r['words']['edits'] for r in ok)
    compared = sum(r['speakers']['compared_seconds'] for r in ok)

    def weighted(key: str) -> float | None:
        vals = [(r['speakers'][key], r['speakers']['compared_seconds']) for r in ok if r['speakers'][key] is not None]
        w = sum(s for _, s in vals)
        return round(sum(a * s for a, s in vals) / w, 4) if w else None

    stage = {s: round(sum(r['time'][s]['seconds'] for r in ok), 1) for s in STAGES}
    named = [r['names'] for r in ok if r['names']['status'] == 'compared']
    mem = [r['memory_mb'][k] for r in ok for k in ('peak_rss_process', 'peak_rss_stage_max') if r['memory_mb'][k]]
    cg = [r['memory_mb']['cgroup_peak'] for r in ok if r['memory_mb']['cgroup_peak']]
    counts = [(r['speakers']['phone_speakers_3s'], r['speakers']['server_speakers_3s']) for r in ok]
    mean_words = (phone_words + server_words) / 2
    if named:
        names = {'status': 'compared'} | {k: sum(x[k] for x in named) for k in named[0] if k != 'status'}
    else:
        names = {'status': 'skipped', 'reason': 'no_phone_voice_vectors'}
    return {'conversations': len(rows), 'failed': len(rows) - len(ok), 'audio_minutes': round(audio / 60, 1),
            'words': {'phone_words': phone_words, 'server_words': server_words, 'edits': edits,
                      'word_difference_rate': round(edits / mean_words, 4) if mean_words else None,
                      'phone_wpm': _r(phone_words / (audio / 60), 1) if audio else None,
                      'server_wpm': _r(server_words / (audio / 60), 1) if audio else None},
            'coverage': {k: (round(sum(r['coverage'][k] * r['audio_seconds'] for r in ok) / audio, 4) if audio else None)
                         for k in ('phone_covered_share', 'server_covered_share')}
                        | {k: round(sum(r['coverage'][k] for r in ok), 1)
                           for k in ('both_seconds', 'phone_only_seconds', 'server_only_seconds')},
            'speakers': {'compared_seconds': round(compared, 1), 'agreement': weighted('agreement'),
                         'agreement_splits_forgiven': weighted('agreement_splits_forgiven'),
                         'splits': sum(r['speakers']['splits'] for r in ok),
                         'merges': sum(r['speakers']['merges'] for r in ok),
                         'same_count_3s': sum(p == s for p, s in counts),
                         'server_more_3s': sum(s > p for p, s in counts),
                         'server_fewer_3s': sum(s < p for p, s in counts)},
            'names': names,
            'time': {s: {'seconds': stage[s], 'rtf': round(stage[s] / audio, 4) if audio else None} for s in STAGES},
            'memory_mb': {'peak_rss_max': max(mem, default=None), 'cgroup_peak_max': max(cg, default=None)}}


def table(summary: dict) -> str:
    def pct(v):
        return '   -' if v is None else f'{100 * v:4.0f}'

    head = (' idx bucket      min  wdiff%  wpm ph/sv   cov% ph/sv  spk ph/sv  agree%  forgv%  split merge   rtf  peakMB')
    out = [head]
    for r in summary['conversations']:
        if 'error' in r:
            out.append(f"{r['index']:4d} {r['bucket']:<10} failed: {r['error']}")
            continue
        w, c, s = r['words'], r['coverage'], r['speakers']
        rtf, peak = r['time']['total']['rtf'] or 0, r['memory_mb']['peak_rss_stage_max'] or 0
        out.append(f"{r['index']:4d} {r['bucket']:<10} {r['audio_seconds'] / 60:5.1f}  {pct(w['word_difference_rate'])}  "
                   f"{w['phone_wpm'] or 0:4.0f}/{w['server_wpm'] or 0:<4.0f} "
                   f"{pct(c['phone_covered_share'])}/{pct(c['server_covered_share'])}  "
                   f"{s['phone_speakers_3s']:4d}/{s['server_speakers_3s']:<4d} {pct(s['agreement'])}    "
                   f"{pct(s['agreement_splits_forgiven'])}   {s['splits']:4d} {s['merges']:5d}  {rtf:5.2f}  {peak:6.0f}")
    t = summary['totals']
    w, c, s = t['words'], t['coverage'], t['speakers']
    out += ['', f"total: {t['conversations']} conversations ({t['failed']} failed), {t['audio_minutes']} min of audio",
            f"words: difference {pct(w['word_difference_rate'])} %, phone {w['phone_words']} / server {w['server_words']} words, "
            f"{w['phone_wpm']} / {w['server_wpm']} per minute",
            f"coverage: phone {pct(c['phone_covered_share'])} % / server {pct(c['server_covered_share'])} % of the audio; "
            f"phone only {c['phone_only_seconds']} s, server only {c['server_only_seconds']} s",
            f"speakers: agreement {pct(s['agreement'])} % ({pct(s['agreement_splits_forgiven'])} % with splits forgiven) "
            f"over {s['compared_seconds']} s; splits {s['splits']}, merges {s['merges']}; "
            f"counts (>= 3 s) equal {s['same_count_3s']}, server more {s['server_more_3s']}, fewer {s['server_fewer_3s']}",
            'names: ' + (t['names']['status'] if t['names']['status'] == 'compared' else
                         'skipped (' + NAMES_SKIPPED + ')'),
            f"time: real-time factor {t['time']['total']['rtf']} (transcribe {t['time']['transcribe']['rtf']}, "
            f"diarize {t['time']['diarize']['rtf']}); peak RSS {t['memory_mb']['peak_rss_max']} MB, "
            f"cgroup peak {t['memory_mb']['cgroup_peak_max']} MB"]
    sel = summary['selection']
    out.append(f"selection: {sel['selected_total']} of {sel['eligible']} eligible ({sel['mirrored_conversations']} mirrored); "
               f"by bucket {sel['selected']}" + (f"; SHORT {sel['short_buckets']}" if sel['short_buckets'] else ''))
    return '\n'.join(out) + '\n'


def write_atomic(path: Path, text: str) -> None:
    tmp = path.with_name(path.name + '.partial')
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, 'w', encoding='utf-8') as f:
        f.write(text)
    os.replace(tmp, path)


# --------------------------------------------------------------------------------------------- CLI


def run(args: argparse.Namespace, loaders_for=None) -> dict:
    """`loaders_for(first: bool)` gives the model loaders; tests pass stand-ins."""
    if not ACCOUNT_ID.fullmatch(args.account):
        raise SystemExit('--account must be an account id (36 characters, hex and dashes)')
    out = Path(args.out)
    if not out.is_dir():
        raise SystemExit(f'{out} is not a folder')
    detail = None
    if args.private_detail:
        detail = Path(args.private_detail)
        if detail.resolve() == out.resolve():
            raise SystemExit('--private-detail must be its own folder, not the summary folder')
        detail = private_dir(detail)
    work_dir = out / '.work'
    if work_dir.exists() and not work_dir.is_symlink():
        shutil.rmtree(work_dir)            # a copy left by an earlier run that was killed
    lower_priority(args.nice)
    cipher = load_key(args.key)
    conn = open_readonly(args.db)
    try:
        exists = conn.execute('SELECT 1 FROM account WHERE id = ?', (args.account,)).fetchone()
        if exists is None:
            raise SystemExit('no such account')
        cands = candidates(conn, cipher, args.account, int(args.min_minutes * 60_000), int(args.max_minutes * 60_000))
        chosen, report = select(cands, args.count)
        minutes = sum(c.duration_ms for c in chosen) / 60_000
        print(f'selected {len(chosen)} conversations, {minutes:.0f} min of audio; expect about '
              f'{minutes * 0.45 + len(chosen) * 0.1:.0f} min on 2 cores', file=sys.stderr)
        private_dir(work_dir)
        t0 = time.perf_counter()
        work = extract(conn, cipher, args.account, chosen, work_dir / 'extract.sqlite')
        report['extract_seconds'] = round(time.perf_counter() - t0, 1)
    finally:
        conn.close()                       # --db is not read again
    print(f'extract done in {report["extract_seconds"]:.0f} s; the database given as --db is no longer read',
          file=sys.stderr)
    if loaders_for is None:
        def loaders_for(first: bool) -> pipeline.Loaders:
            return pipeline.model_loaders(args.models, threads=args.threads, verify=first and not args.no_verify)
    rows, stamps = [], {}
    try:
        convs = work.execute('SELECT n, duration_ms, bucket FROM conversation ORDER BY n').fetchall()
        for n, duration_ms, bucket in convs:
            row: dict[str, Any] = {'index': n, 'bucket': bucket}
            if duration_ms <= 0:
                row['error'] = 'audio_changed_during_run'
                rows.append(row)
                continue
            t1 = time.perf_counter()
            try:
                metrics, result = compare_one(work, cipher, n, duration_ms, loaders_for(not stamps), pipeline.Config(), detail)
                row |= metrics
                stamps = stamps or {k: asdict(v) for k, v in result.models.items()}
            except Exception as error:  # noqa: BLE001 - one bad conversation must not stop the run; its text never logged
                row['error'] = type(error).__name__
            rows.append(row)
            print(f'conversation {n}/{len(convs)}: {duration_ms / 60_000:.1f} min audio, '
                  f'{time.perf_counter() - t1:.0f} s{" (failed)" if "error" in row else ""}', file=sys.stderr)
    finally:
        work.close()
        shutil.rmtree(work_dir, ignore_errors=True)
    summary = {'schema': SCHEMA, 'created': datetime.now(timezone.utc).strftime('%Y-%m-%dT%H:%MZ'),
               'selection': report, 'models': stamps, 'versions': pipeline.versions(),
               'settings': {'threads': args.threads, 'frame_seconds': FRAME_SECONDS, 'split_share': SPLIT_SHARE,
                            'split_min_seconds': SPLIT_MIN_SECONDS, 'min_speaker_seconds': MIN_SPEAKER_SECONDS,
                            'min_minutes': args.min_minutes, 'max_minutes': args.max_minutes},
               'conversations': rows, 'totals': totals(rows)}
    check_numbers_only(summary)
    write_atomic(out / 'summary.json', json.dumps(summary, indent=1, allow_nan=False) + '\n')
    text = table(summary)
    write_atomic(out / 'summary.txt', text)
    sys.stdout.write(text)
    return summary


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(prog='compare_mirror', description=__doc__.split('\n\n')[0])
    sub = parser.add_subparsers(dest='command', required=True)
    a = sub.add_parser('accounts', help='account ids with counts only (read-only)')
    a.add_argument('--db', required=True, type=Path)
    r = sub.add_parser('run', help='compare one account (read-only on the database; writes only OUT)')
    r.add_argument('--db', required=True, type=Path)
    r.add_argument('--key', required=True, type=Path, help='mirror.key')
    r.add_argument('--account', required=True, help='the account to compare; there is no default')
    r.add_argument('--models', type=Path, default=Path(os.environ.get('RECAP_WORKER_MODELS', '/models')))
    r.add_argument('--out', required=True, type=Path)
    r.add_argument('--count', type=int, default=DEFAULT_COUNT)
    r.add_argument('--min-minutes', type=float, default=1.0)
    r.add_argument('--max-minutes', type=float, default=90.0)
    r.add_argument('--threads', type=int, default=int(os.environ.get('RECAP_WORKER_THREADS', '2')))
    r.add_argument('--nice', type=int, default=19)
    r.add_argument('--no-verify', action='store_true', help='skip re-hashing the model files on the first load')
    r.add_argument('--private-detail', type=Path, default=None,
                   help='PRIVATE: also write per-conversation diffs (transcript text, ids) to this 0700 folder')
    args = parser.parse_args(argv)
    if args.command == 'accounts':
        conn = open_readonly(args.db)
        try:
            for row in list_accounts(conn):
                print(f"{row['account_id']}  created {row['created']}  mirrored {row['mirrored_conversations']}  "
                      f"with audio {row['with_audio']}  live sessions {row['live_sessions']}")
        finally:
            conn.close()
        return 0
    if args.count < 1:
        raise SystemExit('--count must be at least 1')
    run(args)
    return 0


if __name__ == '__main__':
    sys.exit(main())
