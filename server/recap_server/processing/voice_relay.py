"""Optional voice relay: a relay Mac can compute speaker turns and fingerprints (`diarize.diarize`). The server
runs the voice stage itself whenever it has no usable relay answer.

It uses the STT relay (`relay.py`): the same tables, routes, sealing, timeouts and pauses. A voice agent in the relay
file has `"kinds": ["voices"]` and its own name, token and key. Speech and voice agents claim only their own work.

1. The worker decodes the segment as usual. If a voice agent has polled within `relay.SEEN_FRESH_MS`, is ready and is not
   paused, the worker seals a request to its key: the uploaded Opus log, forgotten ranges and segment start and end.
2. The agent (a separate program, not included in this repository) claims and decodes it with `opuslog`, checks
   the clock, runs `diarize.diarize` with the pinned `PackageVoices` models, and seals the resulting batches.
3. The worker checks the pipeline, segmentation and fingerprint model (including the pinned file's hash), batch
   boundaries, turn bounds and that each fingerprint has 256 finite numbers. It applies its own stamp and recomputes
   mixed turns so the result does not depend on which machine ran the model.

The server runs the stage locally if the relay is absent, unavailable, declines, times out, fails, returns an
invalid reply or cannot accept the segment size. An agent that has not polled or answered in `relay.DOWN_S` is down;
an unclaimed request moves on after `relay.VOICE_CLAIM_WAIT_S`. Voice naming always runs on the server.

The database and API see only sealed bytes. Logs carry counts, durations and failure kinds, never audio, text,
fingerprints or tokens.
"""
from __future__ import annotations

import base64
import bisect
import json
import logging
import math
import re
import struct

from . import diarize, opuslog, relay
from .result import Batch, DiarizationStamp, Turn, check_clock, mark_mixed

LOG = logging.getLogger(__name__)

MAX_AUDIO = 16 * 1024 * 1024    # maximum Opus bytes sent; the server handles larger segments
DIMENSIONS = 256
MAX_TURNS = 20_000
_LABEL = re.compile(r'[A-Za-z0-9_-]{1,16}')  # fullmatch: no trailing newline gets through
_TEXT = re.compile(r'[\x20-\x7e]{1,200}')


# --- the request (worker -> Mac) ------------------------------------------------------------------------------------


def encode_request(audio: bytes, *, forgotten, start_ms: int, end_ms: int) -> bytes:
    """A JSON header line, then the segment's Opus log bytes as they are."""
    head = {'v': 1, 'start_ms': int(start_ms), 'end_ms': int(end_ms),
            'forgotten': [[int(r.start_ms), int(r.end_ms)] if isinstance(r, opuslog.Range) else [int(r[0]), int(r[1])]
                          for r in forgotten]}
    return json.dumps(head, separators=(',', ':')).encode() + b'\n' + bytes(audio)


def decode_request(data: bytes):
    """`(audio, forgotten ranges, start_ms, end_ms)`; ValueError for anything else."""
    line, sep, audio = data.partition(b'\n')
    if not sep or len(line) > 1 << 20:
        raise ValueError('header')
    head = json.loads(line)
    if not isinstance(head, dict) or head.get('v') != 1:
        raise ValueError('version')
    start_ms, end_ms, rows = head.get('start_ms'), head.get('end_ms'), head.get('forgotten')
    if type(start_ms) is not int or type(end_ms) is not int or not isinstance(rows, list):
        raise ValueError('fields')
    forgotten = []
    for row in rows:
        if not (isinstance(row, list) and len(row) == 2 and all(type(v) is int for v in row)):
            raise ValueError('forgotten')
        forgotten.append(opuslog.Range(row[0], row[1]))
    return audio, forgotten, start_ms, end_ms


def answer(model, data: bytes) -> bytes:
    """The relay agent processes one request with the same voice code as the worker, before sealing the reply."""
    audio, forgotten, start_ms, end_ms = decode_request(data)
    decoded = opuslog.decode(audio, forgotten=forgotten, start_ms=start_ms, end_ms=end_ms)
    del audio
    check_clock(decoded, start_ms=start_ms, end_ms=end_ms)
    return encode_reply(model.stamp, diarize.diarize(model, decoded, forgotten))


# --- the reply (Mac -> worker) --------------------------------------------------------------------------------------


def _vector(values) -> str:
    return base64.b64encode(struct.pack('<%df' % len(values), *values)).decode('ascii')


def encode_reply(stamp: DiarizationStamp, batches) -> bytes:
    """Fingerprints as base64 little-endian float32 (what the models make): about 1.4 KB a turn."""
    return json.dumps({'stamp': stamp.as_json(), 'batches': [
        {'batch_start_ms': b.batch_start_ms, 'through_ms': b.through_ms,
         'turns': [[t.start_ms, t.end_ms, t.label, _vector(t.embedding) if t.embedding is not None else None,
                    t.loudness_db] for t in b.turns]} for b in batches]}, separators=(',', ':')).encode()


def expected_batches(decoded):
    """`(batch_start_ms, through_ms)` of every batch the worker would cut itself."""
    walls = decoded.walls
    return [(walls[a], walls[b - 1] + opuslog.FRAME_MS) for a, b in diarize.batches(walls)]


def parse_reply(data: bytes, *, local: DiarizationStamp, decoded, forgotten=()):
    """The relay batches if compatible with the worker's local results; ValueError otherwise."""
    root = json.loads(data)
    if not isinstance(root, dict) or not isinstance(root.get('stamp'), dict) or not isinstance(root.get('batches'),
                                                                                                list):
        raise ValueError('shape')
    stamp = root['stamp']
    for field in ('pipeline', 'segmentation', 'embedding_model', 'version'):
        if not isinstance(stamp.get(field), str) or not _TEXT.fullmatch(stamp[field]):
            raise ValueError('stamp')
    if (stamp['pipeline'], stamp['segmentation'], stamp['embedding_model']) != \
            (local.pipeline, local.segmentation, local.embedding_model):
        raise ValueError('another model')
    if model_hash(stamp['version']) != model_hash(local.version):
        raise ValueError('another model file')
    want = expected_batches(decoded)
    walls = decoded.walls
    gone = sorted(walls[i] for i in range(len(walls))
                  if any(r.overlaps(walls[i], walls[i] + opuslog.FRAME_MS) for r in forgotten)) if forgotten else []
    rows = root['batches']
    if len(rows) != len(want):
        raise ValueError('batches')
    out, count = [], 0
    for row, (start, through) in zip(rows, want):
        if not isinstance(row, dict) or row.get('batch_start_ms') != start or row.get('through_ms') != through \
                or not isinstance(row.get('turns'), list):
            raise ValueError('batch walls')
        turns = []
        for item in row['turns']:
            count += 1
            if count > MAX_TURNS or not (isinstance(item, list) and len(item) == 5):
                raise ValueError('turn')
            a, b, label, vector, level = item
            if type(a) is not int or type(b) is not int or not start <= a < b <= through:
                raise ValueError('turn time')
            if gone and bisect.bisect_right(gone, a - opuslog.FRAME_MS) < bisect.bisect_left(gone, b):
                raise ValueError('turn over a forgotten frame')  # the worker's own never covers one
            if not isinstance(label, str) or not _LABEL.fullmatch(label):
                raise ValueError('label')
            if not isinstance(level, (int, float)) or isinstance(level, bool) or not math.isfinite(level) \
                    or not -100.0 <= level <= 1.0:
                raise ValueError('loudness')
            embedding = None
            if vector is not None:
                if not isinstance(vector, str):
                    raise ValueError('fingerprint')
                raw = base64.b64decode(vector, validate=True)
                if len(raw) != 4 * DIMENSIONS:
                    raise ValueError('fingerprint size')
                embedding = list(struct.unpack('<%df' % DIMENSIONS, raw))
                if not all(math.isfinite(v) for v in embedding):
                    raise ValueError('fingerprint values')
            turns.append(Turn(start_ms=a, end_ms=b, label=label, embedding=embedding, loudness_db=float(level)))
        mark_mixed(turns)  # worked out here, not taken from the Mac
        out.append(Batch(batch_start_ms=start, through_ms=through, turns=turns))
    return out


def model_hash(version: str) -> str:
    """The pinned fingerprint model's hash in a stamp's version (`diarize.model_version`); '' when it has none."""
    _, sep, digest = version.rpartition('model sha256:')
    return digest.strip() if sep else ''


# --- the worker's side ----------------------------------------------------------------------------------------------


class RemoteVoices:
    """The worker's voice stage on the Macs listed for voices, in order; None when none of them gave a usable answer
    (the worker then runs the stage itself). Relay failures do not raise."""

    def __init__(self, clients, local_stamp):
        self.clients = list(clients)
        self.local_stamp = local_stamp  # a zero-argument callable returning the server's DiarizationStamp

    def bind(self, binding):
        """Bind every voice relay client to one hosted processing job (None clears it)."""
        for client in self.clients:
            if hasattr(client, 'bind'):
                client.bind(binding)

    def __call__(self, audio: bytes, segment, decoded, forgotten):
        if not self.clients:
            return None
        if getattr(segment, 'private', None):
            return None  # "No cloud AI" segments stay on the server, as for speech
        if len(audio) > MAX_AUDIO:
            LOG.info('voices relay: segment too big to send (%d MB); done here', len(audio) >> 20)
            return None
        try:
            local = self.local_stamp()
        except Exception as error:  # noqa: BLE001 - no stamp to check against: done here, as before
            LOG.warning('voices relay: local stamp unreadable (%s); done here', type(error).__name__)
            return None
        if model_hash(local.version) == '':
            return None
        seconds = len(decoded.walls) * opuslog.FRAME_MS / 1000.0  # audio, not wall span (a gappy day is short)
        payload = None
        for client in self.clients:
            if not client.available():
                continue
            if payload is None:
                payload = encode_request(audio, forgotten=forgotten, start_ms=segment.start_ms,
                                         end_ms=segment.end_ms)
            try:
                batches = parse_reply(client.request(payload, seconds), local=local, decoded=decoded,
                                      forgotten=forgotten)
            except relay.RelayFailure as error:
                if error.kind == 'inactive':
                    LOG.info('voices relay: job no longer active; done here')
                    return None
                if error.kind == 'declined':
                    LOG.info('voices relay: %s declined; next in line', client.name)
                elif error.kind == 'down':
                    LOG.warning('voices relay: %s is not answering (down); next in line', client.name)
                elif error.kind != 'paused':
                    LOG.warning('voices relay: %s failed: %s; resting it %d s', client.name, error.kind,
                                relay.miss(client.clock, client.name))
                continue
            except MemoryError:
                raise
            except Exception as error:  # noqa: BLE001 - a reply that does not check out, a database error: next
                LOG.warning('voices relay: %s failed: %s; resting it %d s', client.name, type(error).__name__,
                            relay.miss(client.clock, client.name))
                continue
            relay.answered(client.name)
            LOG.info('voices relay: %s answered (%d batches, %d turns, %.0f s of audio)', client.name, len(batches),
                     sum(len(b.turns) for b in batches), seconds)
            return local, batches
        return None
