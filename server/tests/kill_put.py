"""Runs one request against the real app, in its own process, with a storage that ends the process at one named
point with os._exit(137), as a kill would: no cleanup of any kind runs. The parent test then starts a new app on the
same data directory. Nothing in production code knows about this; the storage is injected.

Usage: python kill_put.py <data dir> <point> <method> <key> <token file> <key id> <body file> <now ms>
`point` is a checkpoint name (storage.py), or `mid-stream` to die after the second body write."""
import asyncio
import hashlib
import os
import sys
from pathlib import Path

import httpx

from recap_server.app import create_app
from recap_server.config import Config
from recap_server.storage import Storage


class KillAt(Storage):
    def __init__(self, root, point):
        super().__init__(root)
        self.point = point
        self.writes = 0

    def checkpoint(self, name):
        if name == self.point:
            os._exit(137)

    def write(self, file, data):
        super().write(file, data)
        self.writes += 1
        if self.point == 'mid-stream' and self.writes == 2:
            os._exit(137)


class Clock:
    def __init__(self, now):
        self.now = now

    def now_ms(self):
        return self.now


async def main(data_dir, point, method, key, token_file, key_id, body_file, now):
    config = Config(data_dir=Path(data_dir))
    app = create_app(config, clock=Clock(int(now)), free_bytes=lambda: 1 << 50,
                     storage=KillAt(config.objects_dir, point))
    token = Path(token_file).read_text().strip()
    body = Path(body_file).read_bytes()
    headers = {'Authorization': f'Bearer {token}'}
    content = None
    if method == 'PUT':
        headers.update({'If-None-Match': '*', 'X-Recap-SHA256': hashlib.sha256(body).hexdigest(),
                        'X-Recap-Key-Id': key_id, 'Content-Length': str(len(body))})
        third = len(body) // 3 or 1

        async def pieces():
            for start in range(0, len(body), third):
                yield body[start:start + third]
        content = pieces()
    async with httpx.AsyncClient(transport=httpx.ASGITransport(app=app), base_url='http://127.0.0.1') as http:
        response = await http.request(method, '/v1/objects/' + key, content=content, headers=headers)
    print(response.status_code)
    sys.exit(0)  # The point was never reached: the parent sees 0, not 137.


if __name__ == '__main__':
    asyncio.run(main(*sys.argv[1:]))
