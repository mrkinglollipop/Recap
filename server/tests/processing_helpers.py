"""Shared helpers for the cloud processing API tests (1.3's routes against 1.2's real store, keys and forget).

`harness(tmp_path)` is a server with a processing master key outside its data directory, as on the host (contract
5.2); everything else is the real code: migration 024, `processing/keys.py`, `processing/store.py`,
`processing/forget.py`. The request helpers build begin manifests and upload files the way the phone does.
"""
import hashlib
import random
import struct
import uuid

from conftest import Harness
from recap_server.processing import keys
from recap_server.processing import store as stores
from recap_server.processing.routes import CHUNK_BYTES

API = {'X-Recap-Processing-Api': '1'}
T_START = 1768006800000 - 20 * 60 * 1000  # Twenty minutes before the harness clock's T0.
RECORD = struct.Struct('<QHHQBI')  # arrival, first and last notification id, stream, source, length (25 bytes)
HEADER = struct.Struct('<8sHBQ')


def harness(tmp_path, **overrides):
    """A Harness whose config names a processing master key in a secrets directory beside (not inside) the data."""
    secrets = tmp_path / 'secrets'
    secrets.mkdir(exist_ok=True)
    path = secrets / 'processing_master.key'
    if not path.exists():
        keys.generate(path)
    return Harness(tmp_path, processing_master_key_file=path, **overrides)


def remove_master_key(h):
    """The master key goes missing: processing becomes unavailable (it is read from the file on every use)."""
    h.config.processing_master_key_file.chmod(0o600)
    h.config.processing_master_key_file.unlink()


def cipher(h, conn, account_id):
    """The account's data key, as the routes get it."""
    return keys.account_key(conn, h.config, account_id, now_ms=h.clock.now_ms())


def account_dir(h, account_id):
    return stores.Store(h.config).account_dir(account_id)


def files(h):
    """Every file under the processing directory, all accounts."""
    root = h.config.processing_dir
    return sorted(p for p in root.rglob('*') if p.is_file()) if root.is_dir() else []


def run_purges(h, remote=None):
    return stores.run_purges(h.config, remote=remote, now_ms=h.clock.now_ms())


def headers(person, **extra):
    return {**person.headers, **API, **extra}


def uid():
    return str(uuid.uuid4())


def sha(data):
    return hashlib.sha256(data).hexdigest()


def opuslog(size, *, start_ms=T_START, seed=0, codec=21):
    """A capture file (`CaptureStore.swift`) of exactly `size` bytes: the real 19-byte header, then valid live records
    20 ms apart whose payloads are random bytes (sound, as far as Forget's rewrite is concerned; the API never decodes
    them). The worker's tests use real Opus packets instead."""
    rng = random.Random(seed)
    out = bytearray(HEADER.pack(b'RCAPOPUS', 1, codec, start_ms))
    i = 0
    while len(out) < size:
        left = size - len(out)
        if left <= RECORD.size + 1275:
            payload = left - RECORD.size
            if payload < 1:  # Too little left for a record: give the room to a shorter previous one.
                raise ValueError('size leaves a partial record')
        elif left < 2 * (RECORD.size + 1):
            raise ValueError('size leaves a partial record')
        else:
            payload = min(80, left - RECORD.size - (RECORD.size + 1))  # About a pendant frame's Opus size.
        out += RECORD.pack(start_ms + 20 * i, i % 65536, i % 65536, 7, 0, payload) + rng.randbytes(payload)
        i += 1
    return bytes(out)


def manifest(data, *, upload_id=None, start_ms=T_START, end_ms=None, process=True, **over):
    value = {'upload_id': upload_id or uid(), 'library_id': None, 'process': process, 'codec': 21,
             'start_ms': start_ms, 'end_ms': end_ms or start_ms + 600_000, 'bytes': len(data), 'sha256': sha(data),
             'chunk_bytes': CHUNK_BYTES, 'chunk_count': -(-len(data) // CHUNK_BYTES), 'forget_revision': 0,
             'forgotten': [], 'private': [], 'recorded_by': 'pendant'}
    value.update(over)
    return value


def base(segment_uid):
    return '/v1/processing/segments/' + segment_uid


def begin(client, person, segment_uid, meta):
    return client.post(base(segment_uid) + '/uploads', json=meta, headers=headers(person))


def put_chunk(client, person, segment_uid, upload_id, index, data):
    return client.put(f'{base(segment_uid)}/uploads/{upload_id}/chunks/{index}', content=data,
                      headers=headers(person, **{'X-Chunk-Sha256': sha(data)}))


def chunks(data):
    return [data[i:i + CHUNK_BYTES] for i in range(0, len(data), CHUNK_BYTES)]


def complete(client, person, segment_uid, upload_id):
    return client.post(f'{base(segment_uid)}/uploads/{upload_id}/complete', json={}, headers=headers(person))


def upload(client, person, segment_uid, data, **meta_over):
    """Begin, every chunk, complete: the complete answer's JSON. The manifest's start is the file header's."""
    meta_over.setdefault('start_ms', struct.unpack_from('<Q', data, 11)[0])
    meta = manifest(data, **meta_over)
    answer = begin(client, person, segment_uid, meta)
    assert answer.status_code == 200, answer.text
    for index, piece in enumerate(chunks(data)):
        answer = put_chunk(client, person, segment_uid, meta['upload_id'], index, piece)
        assert answer.status_code == 200, answer.text
    answer = complete(client, person, segment_uid, meta['upload_id'])
    assert answer.status_code == 200, answer.text
    return answer.json()


def result_body(job_id, segment_uid, pieces=()):
    return {'format': 1, 'job_id': job_id, 'kind': 'process', 'segment_uid': segment_uid, 'generation': 0,
            'audio_sha256': '0' * 64, 'forget_revision': 0, 'start_ms': T_START, 'consumed_through_ms': T_START + 600_000,
            'frames': 30000, 'pieces': list(pieces), 'batches': [], 'naming': None}
