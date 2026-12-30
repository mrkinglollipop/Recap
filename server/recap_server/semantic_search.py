"""Account-scoped, in-memory semantic retrieval over the opt-in transcript mirror."""

import hashlib
import heapq
import json
import logging
import os
import shutil
import threading
import time
from bisect import bisect_left
from collections import OrderedDict
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass
from typing import Any

from cryptography.fernet import InvalidToken

from . import db, mirror

LOG = logging.getLogger(__name__)
MAX_QUERY_CHARS = 512
MAX_LINE_CHARS = 4096
MAX_RESULTS = 20
# Cosine scores on Granite sit in a narrow band: nonsense queries top out near 0.77 on real
# data, real topical matches start near 0.82. Below this a line is noise, not evidence.
MIN_SCORE = 0.80
MAX_CONTEXT = 5
CONTEXT_CHARS = 300
MAX_LINES = 30_000
MAX_PERSISTED_LINES = 100_000
MAX_TEXT_BYTES = 16 * 1024 * 1024
MAX_VECTOR_BYTES = 96 * 1024 * 1024
MAX_CACHED_SCOPES = 4
BATCH_SIZE = 8
CACHE_SECONDS = 15 * 60
COHERENCE_SECONDS = 15
RETRY_SECONDS = 15
TIMEOUT_RETRY_SECONDS = 1
# Idle backfill: small paced slices so a query never waits long for the single CPU slot.
BACKFILL_SECONDS = 30
BACKFILL_PACE_SECONDS = 1.0
BACKFILL_MAX_LOAD = 2.5
BACKFILL_MIN_AVAILABLE_BYTES = 768 * 1024 * 1024
QUERY_WAIT_SECONDS = 3
PROGRESS_SECONDS = 5
BUILD_SECONDS = 30
INDEX_FORMAT = b'recap-transcript-lines-v1'
ENROLLMENT = 'enrollment:'
PRIVATE_LEVELS = ('noCloudAI', 'noCloudAIOrClaude')
NO_END = 2**63 - 1
UNFILTERED = (('from_', None), ('to', None), ('person', None), ('topic', None), ('conversation_id', None))


class _Unavailable(RuntimeError):
    pass


@dataclass(frozen=True)
class _Windows:
    starts: tuple[int, ...]
    ends: tuple[int, ...]

    def overlaps(self, start, end):
        # Forget.overlaps uses strict bounds and treats a zero-length line as 1 ms.
        candidate = bisect_left(self.starts, max(end, start + 1)) - 1
        return candidate >= 0 and self.ends[candidate] > start


@dataclass(frozen=True)
class _Policy:
    forgotten: _Windows
    rule_intervals: tuple[tuple[int, bytes, bytes], ...]

    def private_windows(self, cipher):
        def windows():
            for start, sealed_end, sealed_level in self.rule_intervals:
                if _open(cipher, sealed_level) in PRIVATE_LEVELS:
                    end = _open(cipher, sealed_end)
                    yield start, max(start + 1, end) if end is not None else NO_END
        return _merge_windows(windows())


@dataclass(frozen=True)
class _Manifest:
    version: bytes
    has_conversations: bool
    policy: _Policy


@dataclass(frozen=True)
class _Clip:
    conversation_id: str
    line_idx: int
    digest: bytes


@dataclass(frozen=True)
class _Index:
    version: bytes
    clips: tuple[_Clip, ...]
    vectors: Any
    expires_at: float
    complete: bool
    pending: bool

    @property
    def vector_bytes(self):
        return 0 if self.vectors is None else self.vectors.nbytes


def _seal_part(digest, value):
    digest.update(len(value).to_bytes(4, 'big'))
    digest.update(value)


def _merge_windows(windows):
    starts, ends = [], []
    for start, end in windows:
        if ends and start <= ends[-1]:
            ends[-1] = max(ends[-1], end)
        else:
            starts.append(start)
            ends.append(end)
            if len(starts) > MAX_LINES:
                raise _Unavailable('Too many protected time ranges')
    return _Windows(tuple(starts), tuple(ends))


def _policy(source, account_id):
    # A processing Forget can arrive before the updated mirror.
    forgotten = _merge_windows(source.execute(
        'SELECT start_ms, end_ms FROM processing_forget '
        'WHERE account_id = ? AND substr(segment_uid, 1, ?) != ? ORDER BY start_ms, end_ms',
        (account_id, len(ENROLLMENT), ENROLLMENT),
    ))
    rules = []
    for row in source.execute(
        'SELECT start_time, end_time, private_level FROM mirror_rule_intervals '
        'WHERE account_id = ? ORDER BY start_time, rule_id', (account_id,),
    ):
        rules.append(row)
        if len(rules) > MAX_LINES:
            raise _Unavailable('Too many mirrored processing rule intervals')
    return _Policy(forgotten, tuple(rules))


def _manifest(source, account_id):
    """Version one SQLite snapshot of the account's mirror and privacy data.

    An accepted mirror replacement reseals updated_at even at an equal phone
    timestamp. A rollback keeps its old seal and a delete removes it.
    """
    digest = hashlib.sha256(INDEX_FORMAT)
    has_conversations = False
    for cid, seal, allowed in source.execute(
        'SELECT id, updated_at, semantic_search_allowed FROM mirror_conversations '
        'WHERE account_id = ? ORDER BY id', (account_id,),
    ):
        has_conversations = True
        _seal_part(digest, cid.encode())
        _seal_part(digest, seal)
        _seal_part(digest, allowed or b'')
    policy = _policy(source, account_id) if has_conversations else _Policy(_Windows((), ()), ())
    _seal_part(digest, b'processing forgets')
    for start, end in zip(policy.forgotten.starts, policy.forgotten.ends):
        _seal_part(digest, str(start).encode())
        _seal_part(digest, str(end).encode())
    _seal_part(digest, b'mirror processing rules')
    for start, end, level in policy.rule_intervals:
        for value in (str(start).encode(), end, level):
            _seal_part(digest, value)
    return _Manifest(digest.digest(), has_conversations, policy)


def _open(cipher, value):
    return json.loads(cipher.decrypt(value))


def _timing(cipher, value):
    return _open(cipher, value) if value is not None else 'offset'


def _private(windows, cipher, started_at, sealed_end):
    if not windows.starts:
        return False
    ended_at = _open(cipher, sealed_end)
    # Conversation ends are inclusive in RuleProcessingIntervals.policy.
    return windows.overlaps(started_at, ended_at + 1 if ended_at is not None else NO_END)


def _eligible(source, account_id, cipher, *, from_, to, person, topic, conversation_id):
    """Mirror search's conversation filters, over this account's current rows."""
    eligible = {conversation_id} if conversation_id is not None else None
    if from_ is not None or to is not None:
        dated = set()
        for cid, sealed in source.execute(
            'SELECT id, started_at FROM mirror_conversations WHERE account_id = ?', (account_id,),
        ):
            if eligible is not None and cid not in eligible:
                continue
            stamp = _open(cipher, sealed)
            if (from_ is None or stamp >= from_) and (to is None or stamp < to):
                dated.add(cid)
        eligible = dated

    for value, entity, field, link in (
        (person, 'people', 'person_id', 'conversation_people'),
        (topic, 'topics', 'topic_id', 'conversation_topics'),
    ):
        if value is None:
            continue
        matched_ids = set()
        alias_sql = ', aliases' if entity == 'people' else ''
        for key, sealed_name, *sealed_aliases in source.execute(
            f'SELECT id, name{alias_sql} FROM mirror_{entity} WHERE account_id = ?', (account_id,),
        ):
            if key == value or _open(cipher, sealed_name).casefold() == value.casefold():
                matched_ids.add(key)
            elif sealed_aliases and any(alias.casefold() == value.casefold()
                                        for alias in _open(cipher, sealed_aliases[0])):
                matched_ids.add(key)
        linked = {
            cid for cid, key in source.execute(
                f'SELECT conversation_id, {field} FROM mirror_{link} WHERE account_id = ?', (account_id,),
            ) if key in matched_ids
        }
        eligible = linked if eligible is None else eligible & linked
    return eligible


def _stored_vector(cipher, sealed, expected):
    if sealed is None:
        return None
    import numpy as np

    try:
        value = cipher.decrypt(sealed)
    except InvalidToken:
        return None
    size = len(value) - len(expected)
    if not 4 <= size <= 768 * 4 or size % 4 or not value.startswith(expected):
        return None
    vector = np.frombuffer(value, dtype='<f4', offset=len(expected))
    if not np.isfinite(vector).all() or not np.isclose(np.linalg.norm(vector), 1.0, atol=1e-3):
        return None
    return vector


def _snapshot(store, model, scope):
    """Select a bounded corpus from the requested range, newest first."""
    account_id = store.account_id
    with store._source() as source:
        manifest = _manifest(source, account_id)
        if not manifest.has_conversations:
            return manifest.version, [], True
        cipher = mirror.account_cipher(source, store.config, account_id)
        rules = manifest.policy.private_windows(cipher)
        eligible = _eligible(source, account_id, cipher, **dict(scope))
        conversations = []
        for cid, started, ended, mode, allowed in source.execute(
            'SELECT c.id, c.started_at, c.ended_at, c.transcript_timing, c.semantic_search_allowed '
            'FROM mirror_conversations c WHERE c.account_id = ? AND c.semantic_search_allowed IS NOT NULL '
            'AND EXISTS (SELECT 1 FROM mirror_transcript_lines l WHERE l.account_id = c.account_id '
            'AND l.conversation_id = c.id)', (account_id,),
        ):
            if eligible is not None and cid not in eligible:
                continue
            if _open(cipher, allowed) is True and _timing(cipher, mode) in ('clock', 'offset'):
                started_at = _open(cipher, started)
                if not _private(rules, cipher, started_at, ended):
                    conversations.append((started_at, cid))

        inputs = []
        text_bytes = 0
        fits = True
        for started_at, cid in sorted(conversations, reverse=True):
            for idx, start, end, text, body in source.execute(
                'SELECT l.idx, l.start_ms, l.end_ms, l.text, v.body FROM mirror_transcript_lines l '
                'LEFT JOIN mirror_semantic_vectors v ON v.account_id = l.account_id '
                'AND v.conversation_id = l.conversation_id AND v.line_idx = l.idx AND v.model = ? '
                'WHERE l.account_id = ? AND l.conversation_id = ? ORDER BY l.idx',
                (model, account_id, cid),
            ):
                if manifest.policy.forgotten.starts and manifest.policy.forgotten.overlaps(
                    started_at + _open(cipher, start), started_at + _open(cipher, end),
                ):
                    continue
                line = _open(cipher, text)
                if len(line) > MAX_LINE_CHARS:
                    fits = False
                    continue
                if not line.strip():
                    continue
                raw = line.encode()
                text_bytes += len(raw)
                if len(inputs) >= MAX_LINES or text_bytes > MAX_TEXT_BYTES:
                    return manifest.version, inputs, False
                clip = _Clip(cid, idx, hashlib.sha256(raw).digest())
                vector = _stored_vector(cipher, body, clip.digest)
                inputs.append((clip, line if vector is None else None, vector))
    return manifest.version, inputs, fits


def _context(source, account_id, cipher, forgotten, started_at, clip, count):
    """Up to count lines either side of a verified hit, skipping forgotten or blank lines."""
    lines = {'before': [], 'after': []}
    for side, query in (
        ('before', 'l.idx < ? ORDER BY l.idx DESC'),
        ('after', 'l.idx > ? ORDER BY l.idx'),
    ):
        # Over-fetch a little: forgotten and blank lines are skipped, not counted.
        for idx, start, end, text, speaker in source.execute(
            'SELECT l.idx, l.start_ms, l.end_ms, l.text, l.speaker FROM mirror_transcript_lines l '
            f'WHERE l.account_id = ? AND l.conversation_id = ? AND {query} LIMIT ?',
            (account_id, clip.conversation_id, clip.line_idx, count * 3),
        ):
            if forgotten.starts and forgotten.overlaps(
                started_at + _open(cipher, start), started_at + _open(cipher, end),
            ):
                continue
            line = _open(cipher, text)
            if not line.strip():
                continue
            lines[side].append({'idx': idx, 'speaker': _open(cipher, speaker),
                                'text': line[:CONTEXT_CHARS]})
            if len(lines[side]) == count:
                break
    return lines['before'][::-1], lines['after']


def _live_clip(source, account_id, cipher, forgotten, private, clip):
    """Verify a reference and hydrate it only while the current revision is eligible."""
    row = source.execute(
        'SELECT c.started_at, c.ended_at, c.transcript_timing, c.semantic_search_allowed, '
        'l.start_ms, l.end_ms, l.text, l.speaker '
        'FROM mirror_transcript_lines l JOIN mirror_conversations c ON c.account_id = l.account_id '
        'AND c.id = l.conversation_id WHERE l.account_id = ? AND l.conversation_id = ? AND l.idx = ?',
        (account_id, clip.conversation_id, clip.line_idx),
    ).fetchone()
    if row is None or row[3] is None or _open(cipher, row[3]) is not True:
        return None
    started_at = _open(cipher, row[0])
    timing = _timing(cipher, row[2])
    start, end = (_open(cipher, value) for value in row[4:6])
    if (timing not in ('clock', 'offset') or _private(private, cipher, started_at, row[1])
            or forgotten.overlaps(started_at + start, started_at + end)):
        return None
    text = _open(cipher, row[6])
    if hashlib.sha256(text.encode()).digest() != clip.digest:
        return None
    return {
        'conversation_id': clip.conversation_id,
        'line_start_idx': clip.line_idx,
        'line_end_idx': clip.line_idx,
        'start_ms': start,
        'end_ms': end,
        'conversation_started_at': started_at,
        'transcript_timing': timing,
        'text': text,
        'speaker': _open(cipher, row[7]),
    }


def _current_batch(source, store, batch):
    account_id = store.account_id
    policy = _policy(source, account_id)
    cipher = mirror.account_cipher(source, store.config, account_id)
    private = policy.private_windows(cipher)
    return cipher, [
        (clip, value) for clip, value in batch
        if _live_clip(source, account_id, cipher, policy.forgotten, private, clip) is not None
    ]


def _save_batch(store, model, batch):
    config, account_id = store.config, store.account_id
    # Observe the server's existing free-disk floor before adding derived data.
    if shutil.disk_usage(config.data_dir).free - 128 * 1024 < config.disk_floor:
        raise _Unavailable('Semantic vector storage unavailable')
    with db.transaction(config.database_path, busy_timeout_ms=config.busy_timeout_ms) as conn:
        cipher, current = _current_batch(conn, store, batch)
        conn.executemany(
            'INSERT INTO mirror_semantic_vectors(account_id, conversation_id, line_idx, model, body, saved_at) '
            'VALUES (?, ?, ?, ?, ?, ?) ON CONFLICT(account_id, conversation_id, line_idx) '
            'DO UPDATE SET model = excluded.model, body = excluded.body, saved_at = excluded.saved_at',
            [(account_id, clip.conversation_id, clip.line_idx, model,
              cipher.encrypt(clip.digest + vector.astype('<f4', copy=False).tobytes()), time.time_ns())
             for clip, vector in current],
        )
        usage = conn.execute('SELECT count FROM semantic_vector_usage WHERE account_id = ?', (account_id,)).fetchone()
        count = usage[0] if usage is not None else 0
        if count > MAX_PERSISTED_LINES:
            conn.execute(
                'DELETE FROM mirror_semantic_vectors WHERE rowid IN ('
                'SELECT rowid FROM mirror_semantic_vectors WHERE account_id = ? ORDER BY saved_at LIMIT ?)',
                (account_id, count - MAX_PERSISTED_LINES),
            )
    return current


def _result(status, passages=()):
    return {'status': status, 'passages': list(passages)}


class SemanticSearch:
    """Single CPU inference slot and bounded account generations for one API process."""

    def __init__(self, config, encoder=None):
        self.config = config
        self._encoder = encoder
        self._model = getattr(encoder, 'model_version', 'injected-test-encoder') if encoder is not None else None
        self._socket = getattr(config, 'granite_socket', None)
        self._state = threading.Lock()
        self._inference = threading.Lock()
        self._cache = OrderedDict()
        self._executor = ThreadPoolExecutor(max_workers=1, thread_name_prefix='recap-semantic')
        self._pending = None
        self._failure = None
        self._expiry_timer = None
        self._closed = False
        self._backfilled = {}

    def close(self):
        with self._state:
            self._closed = True
            self._cache.clear()
            if self._expiry_timer is not None:
                self._expiry_timer.cancel()
                self._expiry_timer = None
        self._executor.shutdown(wait=False, cancel_futures=True)

    def _encode(self, texts):
        import numpy as np

        if self._encoder is None:
            from .granite_runtime import GraniteEncoder
            self._encoder = GraniteEncoder(self._socket)
        vectors = np.asarray(self._encoder.encode(texts), dtype=np.float32)
        if (vectors.ndim != 2 or vectors.shape[0] != len(texts) or not 1 <= vectors.shape[1] <= 768
                or not np.isfinite(vectors).all()):
            raise _Unavailable('Unexpected embedding shape or value')
        lengths = np.linalg.norm(vectors, axis=1, keepdims=True)
        if not np.isfinite(lengths).all() or (lengths <= 0).any():
            raise _Unavailable('Invalid embedding norm')
        return vectors / lengths

    def _prune(self):
        now = time.monotonic()
        for key in [key for key, value in self._cache.items() if value.expires_at <= now]:
            self._cache.pop(key)

    def _wake_expiry(self):
        with self._state:
            self._expiry_timer = None
            self._prune()
            candidates = tuple(self._cache.items())
        for key, index in candidates:
            account_id, _ = key
            try:
                store = mirror.Mirror(self.config, account_id)
                with store._source() as source:
                    if _manifest(source, account_id).version == index.version:
                        continue
            except Exception:
                LOG.warning('Semantic transcript index could not be revalidated')
            with self._state:
                if self._cache.get(key) is index:
                    self._cache.pop(key)
        with self._state:
            self._schedule_expiry()

    def _schedule_expiry(self):
        if self._closed or self._expiry_timer is not None or not self._cache:
            return
        deadline = min(index.expires_at for index in self._cache.values())
        delay = min(COHERENCE_SECONDS, max(0, deadline - time.monotonic()))
        timer = threading.Timer(delay, self._wake_expiry)
        timer.daemon = True
        self._expiry_timer = timer
        timer.start()

    def _publish(self, key, version, inputs, available, fits):
        import numpy as np

        ordered = [clip for clip, _, _ in inputs if clip in available]
        vectors = np.stack([available[clip] for clip in ordered]) if ordered else None
        if vectors is not None:
            vectors.flags.writeable = False
        pending = len(ordered) != len(inputs)
        index = _Index(version, tuple(ordered), vectors, time.monotonic() + CACHE_SECONDS,
                       fits and not pending, pending)
        with self._state:
            if self._closed:
                return
            self._prune()
            self._cache[key] = index
            self._cache.move_to_end(key)
            while (len(self._cache) > MAX_CACHED_SCOPES
                   or sum(value.vector_bytes for value in self._cache.values()) > MAX_VECTOR_BYTES):
                self._cache.popitem(last=False)
            self._schedule_expiry()

    def _build(self, store, key, requested_version, pace=0.0):
        _, scope = key
        try:
            if self._model is None:
                from .granite_runtime import GRANITE_MODEL_VERSION
                self._model = GRANITE_MODEL_VERSION
            version, inputs, fits = _snapshot(store, self._model, scope)
            available = {clip: vector for clip, _, vector in inputs if vector is not None}
            missing = [(clip, line) for clip, line, vector in inputs if vector is None]
            self._publish(key, version, inputs, available, fits)
            deadline = time.monotonic() + BUILD_SECONDS
            next_progress = time.monotonic()
            for offset in range(0, len(missing), BATCH_SIZE):
                with self._state:
                    if self._closed:
                        return
                batch = missing[offset:offset + BATCH_SIZE]
                with self._inference:
                    # Fresh account checks on both sides of inference allow
                    # unrelated mirror activity without blocking Forget on CPU work.
                    with store._source() as source:
                        _, current = _current_batch(source, store, batch)
                    if not current:
                        continue
                    encoded = self._encode([line for _, line in current])
                vectors = [(clip, vector) for (clip, _), vector in zip(current, encoded)]
                stored = _save_batch(store, self._model, vectors)
                available.update(stored)
                now = time.monotonic()
                if now >= next_progress:
                    self._publish(key, version, inputs, available, fits)
                    next_progress = now + PROGRESS_SECONDS
                if now >= deadline:
                    break
                if pace:
                    time.sleep(pace)
            self._publish(key, version, inputs, available, fits)
        except Exception as error:
            timed_out = isinstance(error, TimeoutError)
            if not timed_out:
                LOG.warning('Semantic transcript index unavailable')
            retry = TIMEOUT_RETRY_SECONDS if timed_out else RETRY_SECONDS
            with self._state:
                self._failure = (key, requested_version, time.monotonic() + retry, timed_out)
        finally:
            with self._state:
                self._pending = None

    def _forget_cached_account(self, account_id):
        with self._state:
            for key in [key for key in self._cache if key[0] == account_id]:
                self._cache.pop(key)

    def _index_for(self, store, version, scope, pace=0.0):
        key = store.account_id, scope
        broad_key = store.account_id, UNFILTERED
        with self._state:
            self._prune()
            if self._closed:
                return None, 'unavailable'
            broad = self._cache.get(broad_key)
            if broad is not None and broad.version == version and broad.complete:
                self._cache.move_to_end(broad_key)
                return broad, 'ready'
            index = self._cache.get(key)
            if index is not None:
                self._cache.move_to_end(key)
                if index.version == version and not index.pending:
                    return index, 'ready' if index.complete else 'partial'
            failure = self._failure
            failed = (failure is not None and failure[:2] == (key, version)
                      and failure[2] > time.monotonic())
            if not failed and self._pending is None:
                self._pending = key
                self._executor.submit(self._build, store, key, version, pace)
            if index is not None and index.clips:
                return index, 'partial'
            if failed:
                if failure[3]:
                    raise TimeoutError('Granite indexing timed out')
                return None, 'unavailable'
            if broad is not None and broad.clips:
                return broad, 'partial'
            return None, 'indexing' if self._pending == key else 'busy'

    def _search(self, account_id, query, limit, filters, context=0):
        store = mirror.Mirror(self.config, account_id)
        scope = tuple(filters.items())
        with store._source() as source:
            manifest = _manifest(source, account_id)
        if not manifest.has_conversations:
            self._forget_cached_account(account_id)
            return _result('ready')
        index, status = self._index_for(store, manifest.version, scope)
        if index is None or not index.clips:
            return _result(status)
        if not self._inference.acquire(timeout=QUERY_WAIT_SECONDS):
            return _result('busy')
        try:
            vector = self._encode([query])[0]
        finally:
            self._inference.release()
        scores = index.vectors @ vector

        with store._source() as source:
            current = _manifest(source, account_id)
            if not current.has_conversations:
                self._forget_cached_account(account_id)
                return _result('ready')
            cipher = mirror.account_cipher(source, self.config, account_id)
            eligible = _eligible(source, account_id, cipher, **filters)
            rows = [row for row, clip in enumerate(index.clips)
                    if scores[row] >= MIN_SCORE and (eligible is None or clip.conversation_id in eligible)]
            stale = current.version != index.version
            # A stale generation can still answer with individually verified
            # clips. Backfill a bounded number of stale or withdrawn candidates.
            selected = heapq.nlargest(limit * 4 if stale else limit, rows, key=lambda row: (scores[row], -row))
            private = current.policy.private_windows(cipher)
            passages = []
            for row in selected:
                clip = _live_clip(source, account_id, cipher, current.policy.forgotten, private, index.clips[row])
                if clip is None:
                    stale = True
                    continue
                clip['score'] = max(-1.0, min(1.0, float(scores[row])))
                if context:
                    clip['before'], clip['after'] = _context(
                        source, account_id, cipher, current.policy.forgotten, clip['conversation_started_at'],
                        index.clips[row], context)
                passages.append(clip)
                if len(passages) == limit:
                    break
        if stale:
            self._index_for(store, current.version, scope)
        return _result('partial' if stale else status, passages)

    def _host_is_quiet(self):
        try:
            if os.getloadavg()[0] > BACKFILL_MAX_LOAD:
                return False
            with open('/proc/meminfo') as meminfo:
                for line in meminfo:
                    if line.startswith('MemAvailable:'):
                        return int(line.split()[1]) * 1024 >= BACKFILL_MIN_AVAILABLE_BYTES
        except (OSError, ValueError):
            pass
        return True

    def backfill_tick(self):
        """Embed one account's missing lines slowly. Does nothing while busy, loaded or low on memory.

        Searches only ever embed what they need, so without this the rest of an account stays
        unindexed. Each tick hands one account to the normal single-slot builder in paced
        slices, using the same eligibility, privacy and Forget checks as a search.
        """
        if self._encoder is None and self._socket is None:
            return
        with self._state:
            if self._closed or self._pending is not None:
                return
        if not self._host_is_quiet():
            return
        try:
            with mirror.Mirror(self.config, '')._source() as source:
                accounts = [row[0] for row in source.execute(
                    'SELECT DISTINCT account_id FROM mirror_conversations '
                    'WHERE semantic_search_allowed IS NOT NULL ORDER BY account_id')]
            for account_id in accounts:
                store = mirror.Mirror(self.config, account_id)
                with store._source() as source:
                    manifest = _manifest(source, account_id)
                if not manifest.has_conversations or self._backfilled.get(account_id) == manifest.version:
                    continue
                index, _ = self._index_for(store, manifest.version, UNFILTERED, BACKFILL_PACE_SECONDS)
                if index is not None and index.version == manifest.version and not index.pending:
                    self._backfilled[account_id] = manifest.version
                    continue
                return
        except Exception:
            LOG.warning('Semantic transcript backfill skipped')

    def search(self, account_id, query, *, from_=None, to=None, person=None, topic=None, conversation_id=None, limit=8, context=0):
        if not isinstance(query, str) or not query.strip() or len(query) > MAX_QUERY_CHARS:
            raise ValueError(f'Query must contain 1 to {MAX_QUERY_CHARS} characters')
        if type(limit) is not int or not 1 <= limit <= MAX_RESULTS:
            raise ValueError(f'Limit must be between 1 and {MAX_RESULTS}')
        if type(context) is not int or not 0 <= context <= MAX_CONTEXT:
            raise ValueError(f'Context must be between 0 and {MAX_CONTEXT}')
        from_ = mirror.timestamp(from_) if from_ is not None else None
        to = mirror.timestamp(to) if to is not None else None
        for name, value in (('person', person), ('topic', topic), ('conversation_id', conversation_id)):
            if value is not None and (not isinstance(value, str) or not 1 <= len(value) <= 200):
                raise ValueError(f'{name} must contain 1 to 200 characters')
        if self._encoder is None and self._socket is None:
            return _result('unavailable')
        with self._state:
            if self._closed:
                return _result('unavailable')
        try:
            return self._search(account_id, query, limit, {
                'from_': from_, 'to': to, 'person': person, 'topic': topic, 'conversation_id': conversation_id,
            }, context)
        except TimeoutError:
            raise
        except Exception:
            LOG.warning('Semantic transcript search unavailable')
            return _result('unavailable')
