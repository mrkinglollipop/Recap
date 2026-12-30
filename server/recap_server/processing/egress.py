"""The worker's only way out when cloud transcripts are on: `python -m recap_server.processing.egress`.

A CONNECT proxy that opens a TCP tunnel to the exact `host:port` pairs in `RECAP_EGRESS_ALLOW` (compose sets
`openrouter.ai:443`) and refuses everything else. It runs in its own container (`stt-egress`, deploy/
compose.cloud-asr.yaml) on two networks: the internal `recap-stt`, shared only with the worker, and an ordinary
bridge for the way out. The worker's TLS runs end to end inside the tunnel, so this process sees only ciphertext: no
key, audio or text ever passes through it in the clear. It needs no key, data or secrets mount.

Logs carry the requested host (only an allowed host can be reached), byte counts and durations; nothing else.
Off by default: nothing starts it unless RECAP_WORKER_CLOUD_ASR=openrouter is set in recap.env.
"""
from __future__ import annotations

import asyncio
import logging
import os
import sys
import time

LOG = logging.getLogger(__name__)

ALLOW_ENV = 'RECAP_EGRESS_ALLOW'
LISTEN_ENV = 'RECAP_EGRESS_LISTEN'
DEFAULT_LISTEN = '0.0.0.0:3128'
MAX_HEAD_BYTES = 4096
HEAD_TIMEOUT_S = 10.0
CONNECT_TIMEOUT_S = 15.0
IDLE_TIMEOUT_S = 300.0  # one transcription reply can take a while; a silent tunnel past this is closed
MAX_TUNNELS = 12  # the worker runs one job at a time, with up to cloud_asr.PARALLEL (8) requests side by side
CHUNK = 64 * 1024


def parse_allow(text: str) -> frozenset[tuple[str, int]]:
    """`host:port[,host:port...]`, exact names only (no wildcards), lower-cased."""
    allowed = set()
    for item in (text or '').split(','):
        item = item.strip().lower()
        if not item:
            continue
        host, sep, port = item.rpartition(':')
        if not sep or not host or not port.isdigit() or '*' in host or '/' in host:
            raise ValueError('%s entries must be host:port, got %r' % (ALLOW_ENV, item))
        allowed.add((host, int(port)))
    if not allowed:
        raise ValueError(ALLOW_ENV + ' is empty')
    return frozenset(allowed)


def parse_connect(head: bytes):
    """`(host, port)` of a `CONNECT host:port HTTP/1.x` request head, else None."""
    try:
        line = head.split(b'\r\n', 1)[0].decode('ascii')
    except UnicodeDecodeError:
        return None
    parts = line.split(' ')
    if len(parts) != 3 or parts[0] != 'CONNECT' or not parts[2].startswith('HTTP/1.'):
        return None
    host, sep, port = parts[1].rpartition(':')
    if not sep or not host or not port.isdigit():
        return None
    return host.lower(), int(port)


class Egress:
    def __init__(self, allowed, *, open_connection=asyncio.open_connection, idle_timeout_s=IDLE_TIMEOUT_S):
        self.allowed = frozenset(allowed)
        self.open_connection = open_connection
        self.idle_timeout_s = idle_timeout_s
        self.slots = asyncio.Semaphore(MAX_TUNNELS)
        self.counts = {'tunnels': 0, 'refused': 0}

    async def _head(self, reader):
        head = b''
        while b'\r\n\r\n' not in head:
            chunk = await reader.read(MAX_HEAD_BYTES + 1 - len(head))
            if not chunk:
                return None
            head += chunk
            if len(head) > MAX_HEAD_BYTES:
                return None
        return head

    async def handle(self, reader, writer):
        try:
            try:
                head = await asyncio.wait_for(self._head(reader), HEAD_TIMEOUT_S)
            except asyncio.TimeoutError:
                head = None
            target = parse_connect(head) if head else None
            if target is None:
                self.counts['refused'] += 1
                LOG.warning('egress refused: not a CONNECT request')
                await self._reply(writer, b'405 Method Not Allowed')
                return
            if target not in self.allowed:
                self.counts['refused'] += 1
                LOG.warning('egress refused: %s:%d is not allowed', target[0][:253], target[1])
                await self._reply(writer, b'403 Forbidden')
                return
            if self.slots.locked():
                LOG.warning('egress refused: %d tunnels already open', MAX_TUNNELS)
                await self._reply(writer, b'503 Service Unavailable')
                return
            async with self.slots:
                await self._tunnel(target, reader, writer, head.split(b'\r\n\r\n', 1)[1])
        finally:
            writer.close()

    @staticmethod
    async def _reply(writer, status: bytes):
        writer.write(b'HTTP/1.1 ' + status + b'\r\nContent-Length: 0\r\nConnection: close\r\n\r\n')
        try:
            await writer.drain()
        except ConnectionError:
            pass

    async def _tunnel(self, target, reader, writer, early: bytes = b''):
        host, port = target
        try:
            up_reader, up_writer = await asyncio.wait_for(self.open_connection(host, port), CONNECT_TIMEOUT_S)
        except (OSError, asyncio.TimeoutError) as error:
            LOG.warning('egress: %s:%d unreachable (%s)', host, port, type(error).__name__)
            await self._reply(writer, b'502 Bad Gateway')
            return
        self.counts['tunnels'] += 1
        started = time.monotonic()
        writer.write(b'HTTP/1.1 200 Connection Established\r\n\r\n')
        sent, received = [len(early)], [0]
        if early:  # bytes the client sent right behind its request head belong to the tunnel
            up_writer.write(early)

        async def pipe(src, dst, total):
            try:
                while True:
                    data = await asyncio.wait_for(src.read(CHUNK), self.idle_timeout_s)
                    if not data:
                        break
                    total[0] += len(data)
                    dst.write(data)
                    await dst.drain()
            except (ConnectionError, asyncio.TimeoutError):
                pass
            finally:
                try:
                    if dst.can_write_eof():
                        dst.write_eof()
                except (OSError, RuntimeError):
                    pass

        try:
            await asyncio.gather(pipe(reader, up_writer, sent), pipe(up_reader, writer, received))
        finally:
            up_writer.close()
        LOG.info('egress tunnel %s:%d closed: sent %d bytes, received %d bytes, %.1f s',
                 host, port, sent[0], received[0], time.monotonic() - started)


async def serve(listen: str, allowed):
    host, _, port = listen.rpartition(':')
    egress = Egress(allowed)
    server = await asyncio.start_server(egress.handle, host or '0.0.0.0', int(port))
    LOG.info('egress listening on port %s for %d allowed host(s): %s', port, len(allowed),
             ', '.join('%s:%d' % a for a in sorted(allowed)))
    async with server:
        await server.serve_forever()


def main(env=None):
    env = os.environ if env is None else env
    logging.basicConfig(level=logging.INFO, format='%(levelname)s %(name)s %(message)s')
    try:
        allowed = parse_allow(env.get(ALLOW_ENV, ''))
    except ValueError as error:
        raise SystemExit('Bad settings: %s' % error) from None
    asyncio.run(serve(env.get(LISTEN_ENV) or DEFAULT_LISTEN, allowed))
    return 0


if __name__ == '__main__':
    sys.exit(main())
