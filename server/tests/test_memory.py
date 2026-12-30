"""A 1 GiB streamed PUT and GET keep memory flat (row SV1's last "Done when" item). Real uvicorn on 127.0.0.1 in a
thread, a generator body of 64 KiB pieces, and tracemalloc around each transfer: it traces every Python allocation in
the process, the server's thread included."""
import hashlib
import tracemalloc

import httpx

from conftest import put_headers

PIECE = 64 * 1024
MIB = 1024 * 1024


def _body(size, block):
    def pieces():
        for _ in range(size // PIECE):
            yield block
    return pieces()


def _digest(size, block):
    h = hashlib.sha256()
    for _ in range(size // PIECE):
        h.update(block)
    return h.hexdigest()


def _put(http, person, key, size, block):
    digest = _digest(size, block)
    tracemalloc.reset_peak()
    response = http.put('/v1/objects/' + key, content=_body(size, block),
                        headers=put_headers(person, digest=digest, length=size), timeout=600)
    peak = tracemalloc.get_traced_memory()[1]
    assert response.status_code == 201, response.text
    assert response.json() == {'size': size, 'sha256': digest}
    return peak


def test_a_1_gib_put_and_get_keep_memory_flat(harness, live):
    a = harness.account()
    block = bytes(range(256)) * (PIECE // 256)
    small, large = 64 * MIB, 1024 * MIB
    with httpx.Client(base_url=live.url) as http:
        tracemalloc.start()
        try:
            small_peak = _put(http, a, 'db/2026/01/20260110T010000Z-small.rcdb', small, block)
            large_peak = _put(http, a, 'db/2026/01/20260110T020000Z-large.rcdb', large, block)
            tracemalloc.reset_peak()
            h, received = hashlib.sha256(), 0
            with http.stream('GET', '/v1/objects/db/2026/01/20260110T020000Z-large.rcdb', headers=a.headers,
                             timeout=600) as response:
                assert response.status_code == 200
                assert response.headers['content-length'] == str(large)
                for piece in response.iter_raw():
                    h.update(piece)
                    received += len(piece)
            get_peak = tracemalloc.get_traced_memory()[1]
        finally:
            tracemalloc.stop()
            for path in harness.object_files():  # 1.1 GiB that pytest would otherwise keep in its temp folders
                path.unlink()
    assert received == large and h.hexdigest() == _digest(large, block)
    assert response.headers['x-recap-sha256'] == h.hexdigest()
    print(f'peaks: 64 MiB PUT {small_peak / MIB:.1f} MiB, 1 GiB PUT {large_peak / MIB:.1f} MiB, '
          f'1 GiB GET {get_peak / MIB:.1f} MiB')
    assert small_peak < 32 * MIB and large_peak < 32 * MIB and get_peak < 32 * MIB
    assert abs(large_peak - small_peak) < 8 * MIB
    assert abs(get_peak - small_peak) < 8 * MIB
