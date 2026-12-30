"""A faithful port of the phone's voice arithmetic (`VoiceMath.swift`) and its media test (`VoiceQuality`,
`VoiceClusters.swift:8-98`), for the server's naming (contract 4.4).

The phone computes in 32-bit floats, one operation at a time, in index order. A cosine at exactly the 0.6 bar has to
come out the same on both sides, so every operation here is rounded to a 32-bit float the way Swift's `Float` is:
each product and each running sum, then the square roots, their product and the division. A product or quotient of
two floats computed in double precision and rounded once is the correctly rounded float result, so those match bit
for bit; a sum can differ only when its operands are more than 29 binary orders of magnitude apart, which embeddings
of unit length do not reach in practice.

Embeddings travel as little-endian IEEE half precision (`VoiceMath.encode`), rounded to nearest even, which is what
Python's `struct` `e` format does too.
"""
import base64
import math
import struct
from array import array
from operator import add, mul

_F32 = struct.Struct('<f')
_pack, _unpack = _F32.pack, _F32.unpack


def f32(value):
    """`Float(value)`: the nearest 32-bit float."""
    return _unpack(_pack(value))[0]


def f32s(values):
    """Every value rounded to a 32-bit float at once."""
    return array('f', values).tolist()


# Swift literals typed as Float.
MATCH_THRESHOLD = f32(0.6)
MATCH_MARGIN = f32(0.05)
UNSTABLE_BELOW = f32(0.65)
NORM_FLOOR = f32(1e-6)


def decode(data):
    """`VoiceMath.decode`: pairs of bytes as half floats (an odd trailing byte is ignored)."""
    count = len(data) // 2
    return list(struct.unpack('<%de' % count, bytes(data[:count * 2])))


def encode(vector):
    """`VoiceMath.encode`."""
    return struct.pack('<%de' % len(vector), *vector)


def decode_b64(text):
    return decode(base64.b64decode(text, validate=True))


def encode_b64(vector):
    return base64.b64encode(encode(vector)).decode('ascii')


def encode_f32_b64(vector):
    """256 little-endian 32-bit floats: the phone's exact centroid (`centroid_f32` in the voice document)."""
    return base64.b64encode(struct.pack('<%df' % len(vector), *vector)).decode('ascii')


def decode_f32_b64(text):
    data = base64.b64decode(text, validate=True)
    return list(struct.unpack('<%df' % (len(data) // 4), data))


def _sequential_sum(products):
    total = 0.0
    for value in products:
        total = _unpack(_pack(total + value))[0]
    return total


def norm_squared(vector):
    """`vector.reduce(0) { $0 + $1 * $1 }` in Float."""
    return _sequential_sum(array('f', map(mul, vector, vector)))


class Vector:
    """A float vector with its squared norm computed once (the phone recomputes it in every cosine; the value is
    the same, since each of `cosine`'s three sums runs on its own)."""
    __slots__ = ('values', 'norm2')

    def __init__(self, values):
        self.values = f32s(values)
        self.norm2 = norm_squared(self.values)

    def __len__(self):
        return len(self.values)


def _vector(value):
    return value if isinstance(value, Vector) else Vector(value)


def cosine(a, b):
    """`VoiceMath.cosine`: -1 for different lengths, an empty vector or a zero vector."""
    a, b = _vector(a), _vector(b)
    if len(a) != len(b) or not len(a):
        return -1.0
    dot = _sequential_sum(array('f', map(mul, a.values, b.values)))
    if not (a.norm2 > 0 and b.norm2 > 0):
        return -1.0
    denominator = f32(f32(math.sqrt(a.norm2)) * f32(math.sqrt(b.norm2)))
    return f32(dot / denominator)


def normalized(vector):
    """`VoiceMath.normalized`, or None for a zero, tiny or non-finite vector."""
    values = vector.values if isinstance(vector, Vector) else f32s(vector)
    total = norm_squared(values)
    norm = f32(math.sqrt(total)) if total >= 0 and math.isfinite(total) else math.nan
    if not math.isfinite(norm) or not norm > NORM_FLOOR:
        return None
    return f32s(value / norm for value in values)


def centroid(weighted):
    """`VoiceMath.centroid`: the weighted mean of `(vector, weight)` pairs, renormalised; None when there is nothing.
    The first vector fixes the length; a vector of another length or a weight not above zero is left out."""
    if not weighted:
        return None
    first = weighted[0][0]
    first = first.values if isinstance(first, Vector) else first
    total = [0.0] * len(first)
    for vector, weight in weighted:
        values = vector.values if isinstance(vector, Vector) else vector
        weight = f32(weight)
        if len(values) != len(total) or not weight > 0:
            continue
        total = f32s(map(add, total, f32s(value * weight for value in values)))
    return normalized(total)


def seconds_weight(milliseconds):
    """`Float(min(Double(ms) / 1000, 10))`: a turn's weight in a group centroid."""
    return f32(min(milliseconds / 1000, 10))


def stored_embedding(values):
    """What the phone keeps for a turn it commits: `normalized(embedding)` encoded as half floats, read back.
    None when the embedding is absent or cannot be normalised (`SpeakerStore.commit`)."""
    if values is None:
        return None
    unit = normalized(values)
    return None if unit is None else decode(encode(unit))


# -- VoiceQuality ------------------------------------------------------------------------------------------------------

class Sample:
    """`VoiceQuality.Sample`."""
    __slots__ = ('milliseconds', 'label', 'embedding', 'overlapped')

    def __init__(self, milliseconds, label, embedding, overlapped=False):
        self.milliseconds = milliseconds
        self.label = label
        self.embedding = embedding
        self.overlapped = overlapped


class KnownVoices:
    """`VoiceQuality.KnownVoices`: every profile with a centroid, and whether it is a person."""

    def __init__(self, voices=(), threshold=1.0, margin=1.0):
        self.voices = [(_vector(c), is_person) for c, is_person in voices]
        self.threshold = f32(threshold)
        self.margin = f32(margin)

    def recognizes(self, samples):
        clean = [(s.embedding, seconds_weight(s.milliseconds)) for s in samples
                 if not s.overlapped and s.embedding is not None]
        center = centroid(clean)
        if not self.voices or center is None:
            return False
        center = Vector(center)
        scores = sorted(((cosine(center, c), is_person) for c, is_person in self.voices), key=lambda s: -s[0])
        best = scores[0]
        if not best[1] or not best[0] >= self.threshold:
            return False
        second = scores[1][0] if len(scores) > 1 else -1.0
        return f32(best[0] - second) >= self.margin


NO_KNOWN_VOICES = KnownVoices()


def is_overlapped(index, spans):
    """`VoiceQuality.isOverlapped`: other labels cover a quarter or more of the turn. `spans` are
    `(label, start, end)`."""
    label, start, end = spans[index]
    covered = 0
    for other_label, other_start, other_end in spans:
        if other_label != label and other_start < end and other_end > start:
            covered += min(end, other_end) - max(start, other_start)
    return 4 * covered >= end - start


def is_unstable(vectors):
    """`VoiceQuality.isUnstable`: at least three, and half or more under 0.65 from their own center."""
    if len(vectors) < 3:
        return False
    center = centroid([(v, 1.0) for v in vectors])
    if center is None:
        return False
    center = Vector(center)
    return sum(1 for v in vectors if cosine(v, center) < UNSTABLE_BELOW) * 2 >= len(vectors)


def non_person_labels(samples, people=NO_KNOWN_VOICES):
    """`VoiceQuality.nonPersonLabels(_ samples:people:)`. Samples are in the diarizer's order (the flip count
    reads neighbours)."""
    if len(samples) < 4:
        return set()
    by_label = {}
    for sample in samples:
        by_label.setdefault(sample.label, []).append(sample)
    short = sum(1 for s in samples if s.milliseconds <= 2500)
    flips = sum(1 for a, b in zip(samples, samples[1:]) if a.label != b.label)
    if len(samples) >= 8 and len(by_label) >= 4 and short * 4 >= len(samples) * 3 and flips * 4 >= (len(samples) - 1) * 3:
        return set(by_label)
    return {label for label, group in by_label.items()
            if is_unstable([s.embedding for s in group if not s.overlapped and s.embedding is not None])
            and not people.recognizes(group)}


def non_person_turn_labels(turns, people=NO_KNOWN_VOICES):
    """`VoiceQuality.nonPersonLabels(_ turns: [NewTurn], people:)`. `turns` are dicts with `start_ms`, `end_ms`,
    `label` and `vector` (the decoded embedding or None), in the diarizer's order."""
    spans = [(t['label'], t['start_ms'], t['end_ms']) for t in turns]
    return non_person_labels([Sample(t['end_ms'] - t['start_ms'], t['label'], t['vector'], is_overlapped(i, spans))
                              for i, t in enumerate(turns)], people)
