"""Result format 1 (contract 3.1): the builder, its own validation, and a port of the checks the phone makes before it
applies a result (contract 3.4), so a server test can show which results the phone would refuse.

All times are absolute wall ms (integers). Nothing here logs content.
"""
from __future__ import annotations

import base64
import json
import math
import struct
from dataclasses import dataclass

FORMAT = 1
KNOWN_FORMATS = frozenset({FORMAT})
EMBEDDING_DIMENSIONS = 256
RANK = 20  # decision 10: the same weights as on-phone Parakeet

# Rejection codes, exactly the phone's (contract 2.6).
FORMAT_UNKNOWN = 'format-unknown'
SHA_MISMATCH = 'sha-mismatch'
FORGET_CHANGED = 'forget-changed'
CLOCK_MISMATCH = 'clock-mismatch'
OUT_OF_SPAN = 'out-of-span'


class ClockMismatch(Exception):
    """The server's reader disagrees with the phone's numbers for this file; the phone would refuse the result."""

    code = CLOCK_MISMATCH


@dataclass(frozen=True)
class SttStamp:
    engine: str
    model: str
    quantization: str
    version: str
    rank: int = RANK

    def as_json(self):
        return {'engine': self.engine, 'model': self.model, 'quantization': self.quantization,
                'version': self.version, 'rank': self.rank}


@dataclass(frozen=True)
class DiarizationStamp:
    pipeline: str
    segmentation: str
    embedding_model: str
    version: str

    def as_json(self):
        return {'pipeline': self.pipeline, 'segmentation': self.segmentation,
                'embedding_model': self.embedding_model, 'version': self.version}


@dataclass
class Piece:
    start_ms: int
    end_ms: int
    text: str
    words: list | None = None  # [[start_ms, end_ms, text], ...]


@dataclass
class Turn:
    start_ms: int
    end_ms: int
    label: str
    embedding: list | None  # 256 floats, any norm; normalised on encode
    loudness_db: float
    mixed: bool = False


@dataclass
class Batch:
    batch_start_ms: int
    through_ms: int
    turns: list


def normalized(vector):
    """`VoiceMath.normalized`: nil (None) for a zero or non-finite vector."""
    norm = math.sqrt(sum(float(v) * float(v) for v in vector))
    if not math.isfinite(norm) or norm <= 1e-6:
        return None
    return [float(v) / norm for v in vector]


def encode_embedding(vector) -> str | None:
    """`VoiceMath.encode` of the normalised vector: little-endian IEEE half precision, base64. None when the vector
    cannot be normalised (the phone stores no embedding then)."""
    unit = normalized(vector)
    if unit is None:
        return None
    return base64.b64encode(struct.pack('<%de' % len(unit), *unit)).decode('ascii')


def decode_embedding(text: str) -> list:
    raw = base64.b64decode(text)
    return list(struct.unpack('<%de' % (len(raw) // 2), raw))


def loudness(samples) -> float:
    """`VoiceMath.loudness` of Int16 samples taken as `Float(s) / 32768`: mean RMS level in dBFS, -100 for silence."""
    n = len(samples)
    if n == 0:
        return -100.0
    power = sum(map(int.__mul__, samples, samples)) / (32768.0 * 32768.0) / n
    return max(-100.0, 10 * math.log10(power)) if power > 1e-10 else -100.0


SPEECH_RMS = 200  # `ConversationBoundarySignals.Tuning.speechRMS`, signed 16-bit PCM
FRAME_SAMPLES = 320
FRAME_MS = 20


def speech_activity(decoded) -> list:
    """The phone's boundary marks (`ConversationAudioSignals.decode`), so it need not decode the audio itself: each
    group's last frame is speech when its RMS is at least 200, and equal neighbours that touch merge. Returned as
    blocks of touching runs, `{'start_ms', 'speech' (of the first run), 'frames': [run lengths]}`; the runs in a block
    alternate. Blocks may overlap or run backwards where wall times do (a ring record after a live burst), as the
    phone's own runs do; the phone sorts them. Empty when a packet was undecodable or a record invalid, as the phone
    gives no evidence then. Phone-identical by integer
    arithmetic: sqrt(sum/320) >= 200 exactly when sum >= 40000 * 320, and the phone's Double sum of 320 Int16 squares
    is exact."""
    if decoded.undecodable_packets or decoded.invalid_tail:
        return []  # the phone's reader reports or throws on these, and its boundary read then keeps nothing
    import numpy as np  # the worker's environment has it (pyproject)
    count = len(decoded.walls)
    if not count:
        return []
    pcm = np.frombuffer(decoded.pcm, dtype=np.int16, count=count * FRAME_SAMPLES).astype(np.int64)
    energy = (pcm * pcm).reshape(count, FRAME_SAMPLES).sum(axis=1)
    speech = energy >= SPEECH_RMS * SPEECH_RMS * FRAME_SAMPLES
    last = decoded.group_last
    runs = []  # [start, end, speech], merged exactly as the phone merges
    for i in range(count):
        if last and not last[i]:
            continue
        start, voiced = int(decoded.walls[i]), bool(speech[i])
        if runs and runs[-1][1] == start and runs[-1][2] == voiced:
            runs[-1][1] = start + FRAME_MS
        else:
            runs.append([start, start + FRAME_MS, voiced])
    blocks = []
    for start, end, voiced in runs:
        frames = (end - start) // FRAME_MS
        if blocks and blocks[-1]['end'] == start:
            blocks[-1]['frames'].append(frames)
        else:
            blocks.append({'start_ms': start, 'speech': voiced, 'frames': [frames], 'end': start})
        blocks[-1]['end'] = end
    for block in blocks:
        del block['end']
    return blocks


def mark_mixed(turns):
    """Gate 1 of contract 4.4 (`SpeakerStore.commit`'s update): a turn is mixed when turns with other labels in the
    same batch overlap at least a quarter of its length, summed."""
    for turn in turns:
        overlap = sum(min(turn.end_ms, o.end_ms) - max(turn.start_ms, o.start_ms) for o in turns
                      if o.label != turn.label and o.start_ms < turn.end_ms and o.end_ms > turn.start_ms)
        turn.mixed = 4 * overlap >= turn.end_ms - turn.start_ms


def check_clock(decoded, *, start_ms: int, end_ms: int):
    """Before any model runs: the header's start and the phone's own end (`end_ms` = its last frame's wall ms + 20,
    contract 1.4) must equal what this reader produced, else the phone's check 3.4 step 4 refuses the result."""
    if decoded.start_ms != start_ms or decoded.consumed_through_ms != end_ms:
        raise ClockMismatch()


def build(*, job, segment, decoded, stt: SttStamp, pieces, diarization: DiarizationStamp | None, batches,
          naming=None, compute_seconds: float, server_time_ms: int) -> dict:
    """The format 1 body. `job` has `job_id`, `kind`, `segment_uid`, `generation`; `segment` has `sha256` and
    `forget_revision`; `decoded` is `opuslog.DecodedSegment`. Times outside `[start_ms, consumed_through_ms]` are
    clamped into it (a ring record after a live burst can leave an earlier frame's wall past the last one's)."""
    lo, hi = decoded.start_ms, decoded.consumed_through_ms

    def clamp(a, b):
        return max(lo, min(hi, int(a))), max(lo, min(hi, int(b)))

    out_pieces = []
    for piece in sorted(pieces, key=lambda p: (p.start_ms, p.end_ms)):
        text = piece.text.strip()
        start, end = clamp(piece.start_ms, piece.end_ms)
        if out_pieces and start < out_pieces[-1]['end_ms']:
            start = out_pieces[-1]['end_ms']
        if not text:
            continue
        if end <= start:
            if out_pieces:  # nothing of its own span left: its words join the piece before
                prev = out_pieces[-1]
                prev['text'] = prev['text'] + ' ' + text
                if piece.words and 'words' in prev:
                    prev['words'] += [[prev['end_ms'], prev['end_ms'], w[2]] for w in piece.words]
            continue
        entry = {'start_ms': start, 'end_ms': end, 'text': text}
        if piece.words is not None:
            words = []
            for ws, we, wt in piece.words:
                a, b = max(start, min(end, int(ws))), max(start, min(end, int(we)))
                if wt.strip():
                    words.append([a, max(a, b), wt.strip()])
            entry['words'] = words
        out_pieces.append(entry)

    out_batches = []
    for batch in batches:
        turns = []
        for turn in batch.turns:
            start, end = clamp(turn.start_ms, turn.end_ms)
            if end <= start:
                continue
            entry = {'start_ms': start, 'end_ms': end, 'label': turn.label,
                     'loudness_db': round(float(turn.loudness_db), 3), 'mixed': bool(turn.mixed)}
            encoded = encode_embedding(turn.embedding) if turn.embedding is not None else None
            if encoded is not None:
                entry['embedding'] = encoded
            turns.append(entry)
        b_start, through = clamp(batch.batch_start_ms, batch.through_ms)
        out_batches.append({'batch_start_ms': b_start, 'through_ms': through, 'turns': turns})

    body = {
        'server_time_ms': int(server_time_ms),
        'format': FORMAT,
        'job_id': job.job_id, 'kind': job.kind,
        'segment_uid': job.segment_uid, 'generation': int(job.generation),
        'audio_sha256': segment.sha256, 'forget_revision': int(segment.forget_revision),
        'start_ms': lo,
        'consumed_through_ms': hi,
        'frames': decoded.frames,
        'stt': stt.as_json(),
        'pieces': out_pieces,
        'diarization': diarization.as_json() if diarization is not None else None,
        'batches': out_batches,
        'naming': naming,
        'activity': speech_activity(decoded),
        'timing': {'audio_seconds': round(decoded.frames * 0.02, 3), 'compute_seconds': round(compute_seconds, 3)},
    }
    validate(body)
    return body


def validate(body: dict):
    """The shape contract 3.1 promises. Raises ValueError (a builder bug, never the audio's fault)."""
    if body.get('format') != FORMAT:
        raise ValueError('format')
    lo, hi = body['start_ms'], body['consumed_through_ms']
    if not (isinstance(lo, int) and isinstance(hi, int) and lo <= hi):
        raise ValueError('span')
    previous_end = None
    for piece in body['pieces']:
        if not (lo <= piece['start_ms'] < piece['end_ms'] <= hi) or not piece['text'] or piece['text'] != piece['text'].strip():
            raise ValueError('piece')
        if previous_end is not None and piece['start_ms'] < previous_end:
            raise ValueError('piece order')
        previous_end = piece['end_ms']
        for ws, we, wt in piece.get('words', ()):
            if not (piece['start_ms'] <= ws <= we <= piece['end_ms']) or not wt:
                raise ValueError('word')
    for batch in body['batches']:
        if not (lo <= batch['batch_start_ms'] <= batch['through_ms'] <= hi):
            raise ValueError('batch')
        for turn in batch['turns']:
            if not (lo <= turn['start_ms'] < turn['end_ms'] <= hi):
                raise ValueError('turn')
            if 'embedding' in turn and len(base64.b64decode(turn['embedding'])) != 2 * EMBEDDING_DIMENSIONS:
                raise ValueError('embedding')
    for block in body.get('activity') or ():
        frames, start = block['frames'], block['start_ms']
        if not (isinstance(start, int) and isinstance(block['speech'], bool) and frames
                and all(isinstance(n, int) and n > 0 for n in frames)):
            raise ValueError('activity')


def phone_check(body: dict, *, upload_sha256: str, forget_revision: int, local=None) -> str | None:
    """Contract 3.4 in order, as the phone runs it. `local` is `(consumed_through_ms, frames)` from the phone's own
    reader when its file still exists. Returns the rejection code, or None when the phone would apply the result."""
    if body.get('format') not in KNOWN_FORMATS:
        return FORMAT_UNKNOWN
    if body.get('audio_sha256') != upload_sha256:
        return SHA_MISMATCH
    if body.get('forget_revision') != forget_revision:
        return FORGET_CHANGED
    if local is not None and (body.get('consumed_through_ms'), body.get('frames')) != tuple(local):
        return CLOCK_MISMATCH
    lo, hi = body['start_ms'], body['consumed_through_ms']

    def inside(a, b):
        return lo <= a <= b <= hi
    for piece in body['pieces']:
        if not inside(piece['start_ms'], piece['end_ms']):
            return OUT_OF_SPAN
        if any(not inside(w[0], w[1]) for w in piece.get('words', ())):
            return OUT_OF_SPAN
    for batch in body['batches']:
        if any(not inside(t['start_ms'], t['end_ms']) for t in batch['turns']):
            return OUT_OF_SPAN
    return None


def encode(body: dict) -> bytes:
    return json.dumps(body, separators=(',', ':'), ensure_ascii=False).encode('utf-8')
