"""Exercise SIGTERM through the real API entry point and Uvicorn HTTP server."""
from contextlib import contextmanager
import http.client
import os
import signal
import socket
import subprocess
import sys
import time

from conftest import free_port, journal_key, put_headers


# Use a short equivalent wait in the test without making the production timeout
# configurable. Leaving the setting out must leave this subprocess unbounded.
SERVER = """
import asyncio
import os
import uvicorn
from fastapi.responses import StreamingResponse
from recap_server import app
from recap_server.__main__ import main

create_app, run = app.create_app, uvicorn.run

def session(config):
    class Clock:
        def now_ms(self):
            return int(os.environ['RECAP_TEST_NOW'])
    api = create_app(config, clock=Clock(), free_bytes=lambda: 1 << 50, free_inodes=lambda: 1 << 30)
    @api.get('/test-events')
    async def events():
        async def stream():
            yield b'data: ready\\n\\n'
            await asyncio.Event().wait()
        return StreamingResponse(stream(), media_type='text/event-stream')
    return api

def short_wait(*args, **kwargs):
    if kwargs.get('timeout_graceful_shutdown') is not None:
        kwargs['timeout_graceful_shutdown'] = 2
    return run(*args, **kwargs)

app.create_app = session
uvicorn.run = short_wait
main()
"""


@contextmanager
def api(harness, tmp_path):
    port = free_port()
    log_path = tmp_path / 'uvicorn.log'
    env = {**os.environ, 'RECAP_DATA_DIR': str(harness.config.data_dir),
           'RECAP_TEST_NOW': str(harness.clock.now_ms())}
    with log_path.open('wb') as log:
        process = subprocess.Popen([sys.executable, '-c', SERVER, 'serve', '--port', str(port)],
                                   stdout=log, stderr=log, env=env)
        try:
            wait_for_log(process, log_path, 'Application startup complete', timeout=20)
            yield process, port, log_path
        finally:
            if process.poll() is None:
                process.kill()
            process.wait(timeout=5)


def wait_for_log(process, path, phrase, *, timeout=5):
    deadline = time.monotonic() + timeout
    while phrase not in path.read_text(errors='replace'):
        assert process.poll() is None, path.read_text(errors='replace')
        assert time.monotonic() < deadline, phrase
        time.sleep(0.02)


def test_sigterm_finishes_application_shutdown_with_an_open_event_stream(harness, tmp_path):
    with api(harness, tmp_path) as (process, port, log):
        connection = http.client.HTTPConnection('127.0.0.1', port, timeout=5)
        try:
            connection.request('GET', '/test-events')
            response = connection.getresponse()
            assert response.status == 200
            assert response.getheader('Content-Type').startswith('text/event-stream')
            assert response.readline() == b'data: ready\n'
            process.terminate()
            assert process.wait(timeout=7) in (0, -signal.SIGTERM)
            assert 'Application shutdown complete' in log.read_text()
        finally:
            connection.close()


def test_sigterm_lets_an_in_flight_upload_finish_and_commit(harness, tmp_path):
    person = harness.account()
    key = journal_key()
    data = b'a' * 8192
    with api(harness, tmp_path) as (process, port, log):
        with socket.create_connection(('127.0.0.1', port), timeout=5) as connection:
            headers = put_headers(person, data, length=len(data), extra={'Expect': '100-continue'})
            request = f'PUT /v1/objects/{key} HTTP/1.1\r\nHost: localhost\r\n' + ''.join(
                f'{name}: {value}\r\n' for name, value in headers.items())
            connection.sendall(request.encode() + b'\r\n')
            with connection.makefile('rb') as incoming:
                assert incoming.readline().split()[1] == b'100'
                assert incoming.readline() == b'\r\n'
                connection.sendall(data[:100])
                process.terminate()
                wait_for_log(process, log, 'Waiting for connections to close')
                connection.sendall(data[100:])
                assert incoming.readline().split()[1] == b'201'
        assert process.wait(timeout=7) in (0, -signal.SIGTERM)
        assert 'Application shutdown complete' in log.read_text()
    assert harness.path_of(person, key).read_bytes() == data
