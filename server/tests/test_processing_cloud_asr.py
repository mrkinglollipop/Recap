"""Cloud transcripts from OpenRouter (`processing/cloud_asr.py`, `processing/egress.py`, deploy/compose.cloud-asr.yaml).

Off by default, and then nothing changes; on, the cloud's text with trustworthy word times, and Parakeet whenever the
cloud fails or its words cannot be timed. Every HTTP call here is faked; nothing leaves the machine.
"""
import asyncio
import base64
import io
import json
import logging
import re
import threading
import wave
from pathlib import Path

import pytest

from recap_server.processing import asr, cloud_asr, egress, result, worker
from test_processing_worker import T0, Clock, FakeBackend, Models, opuslog_bytes
from test_processing_worker import db_path  # noqa: F401  (the fixture)

KEY = 'sk-or-v1-' + 'f' * 64
CLOUD_TEXT = 'We should go, Mark.'
DEPLOY = Path(__file__).resolve().parents[2] / 'deploy'


@pytest.fixture(autouse=True)
def fresh_process():
    cloud_asr.reset()
    yield
    cloud_asr.reset()


class Ticker:
    """A monotonic clock the test moves by hand."""

    def __init__(self):
        self.now = 1000.0

    def __call__(self):
        return self.now


class Post:
    """OpenRouter as the worker sees it: answers in order (status, JSON or bytes), the last one repeated."""

    def __init__(self, *answers):
        self.answers = list(answers)
        self.requests = []
        self.lock = threading.Lock()  # a job's requests run side by side (`CloudSpeech.transcribe_spans`)

    def __call__(self, body, headers, timeout):
        with self.lock:
            self.requests.append((json.loads(body), dict(headers), timeout))
            status, reply = self.answers.pop(0) if len(self.answers) > 1 else self.answers[0]
        if isinstance(reply, Exception):
            raise reply
        return status, reply if isinstance(reply, bytes) else json.dumps(reply).encode()


def verbose(text=CLOUD_TEXT, words=None, cost=0.0001):
    body = {'text': text, 'usage': {'cost': cost}}
    if words is not None:
        body['words'] = [{'word': w, 'start': s, 'end': e} for w, s, e in words]
    return 200, body


def wrapped(models, post, ticker=None, settings=None):
    """The worker's speech loader with the cloud on, over the fake Parakeet in `Models`."""
    load_local = models.speech()
    settings = settings or cloud_asr.Settings()

    def load():
        client = cloud_asr.OpenRouter(KEY, settings.model, post=post)
        return cloud_asr.CloudSpeech(load_local(), settings, client=client, prepare=lambda s: cloud_asr.wav(s.tobytes()),
                                     clock=ticker or Ticker())
    return load


def run(db_path, speech_loader, models=None, backend=None, data=None):
    backend = backend or FakeBackend(db_path)
    models = models or Models(db_path)
    job = backend.add_job(data=data)
    r = worker.JobRunner(db_path, backend, Clock(), speech_loader=speech_loader, voice_loader=models.voices(),
                         namer=lambda *a, **k: None)
    assert r.run_one() == 'done'
    return json.loads(backend.sealed[job.job_id][len(b'sealed:'):])


def parakeet_body(db_path):
    return run(db_path, Models(db_path).speech())


def same_but_timing(a, b):
    strip = lambda body: {k: v for k, v in body.items() if k not in ('timing', 'job_id', 'segment_uid', 'audio_sha256')}
    return strip(a) == strip(b)


# --- off ------------------------------------------------------------------------------------------------------------


def test_off_is_the_default_and_leaves_the_speech_loader_untouched(monkeypatch, tmp_path):
    base = {'RECAP_DATA_DIR': str(tmp_path), 'RECAP_WORKER_MODELS': '/models'}
    for env in ({}, {'RECAP_WORKER_CLOUD_ASR': ''}, {'RECAP_WORKER_CLOUD_ASR': 'off'},
                {'RECAP_WORKER_CLOUD_ASR': 'OFF', 'RECAP_OPENROUTER_STT_MODEL': 'x-ai/grok-stt-2.0'}):
        settings = worker.Settings.from_env({**base, **env})
        assert settings.cloud is None
    sentinel = object()
    monkeypatch.setattr(asr, 'load', lambda models_dir, choice: sentinel)
    assert settings.speech_loader()() is sentinel, 'off: exactly the local model, no wrapper'
    with pytest.raises(SystemExit, match='RECAP_WORKER_CLOUD_ASR'):
        worker.Settings.from_env({**base, 'RECAP_WORKER_CLOUD_ASR': 'yes'})
    with pytest.raises(SystemExit, match='RECAP_OPENROUTER_STT_MODEL'):
        worker.Settings.from_env({**base, 'RECAP_WORKER_CLOUD_ASR': 'openrouter', 'RECAP_OPENROUTER_STT_MODEL': 'x y'})


def test_on_reads_the_switch_model_key_file_and_egress_from_the_environment(monkeypatch, tmp_path):
    settings = worker.Settings.from_env({'RECAP_DATA_DIR': str(tmp_path), 'RECAP_WORKER_MODELS': '/models',
                                         'RECAP_WORKER_CLOUD_ASR': 'openrouter',
                                         'RECAP_OPENROUTER_STT_MODEL': 'microsoft/mai-transcribe-2',
                                         'RECAP_STT_EGRESS': 'stt-egress:3128'})
    assert settings.cloud == cloud_asr.Settings('microsoft/mai-transcribe-2', '/run/recap-secrets/openrouter.key',
                                                'stt-egress:3128')
    assert cloud_asr.Settings.from_env({'RECAP_WORKER_CLOUD_ASR': 'openrouter'}).model == 'x-ai/grok-stt-2.0'
    local = Models(tmp_path / 'unused.sqlite').speech()
    monkeypatch.setattr(asr, 'load', lambda models_dir, choice: local())
    speech = settings.speech_loader()()
    assert isinstance(speech, cloud_asr.CloudSpeech)
    speech.release()


# --- on: the request ------------------------------------------------------------------------------------------------


def test_each_span_is_sent_as_the_phone_sends_it(db_path):
    post = Post(verbose(words=[('We', 0.2, 0.4), ('should', 0.4, 0.8), ('go,', 0.8, 1.0), ('Mark.', 1.0, 1.2)]))
    run(db_path, wrapped(Models(db_path), post))
    [(body, headers, timeout)] = post.requests
    assert body['model'] == 'x-ai/grok-stt-2.0'
    assert body['response_format'] == 'verbose_json' and body['timestamp_granularities'] == ['word']
    assert body['input_audio']['format'] == 'wav'
    with wave.open(io.BytesIO(base64.b64decode(body['input_audio']['data']))) as w:
        assert (w.getnchannels(), w.getsampwidth(), w.getframerate(), w.getnframes()) == (1, 2, 16_000, 150 * 320)
    assert headers == {'Authorization': 'Bearer ' + KEY, 'Content-Type': 'application/json'}
    assert timeout == 60.0


def test_the_timeout_grows_with_the_audio_as_on_the_phone():
    assert cloud_asr.request_timeout(960_044, 30.0) == 60.0
    assert cloud_asr.request_timeout(4_000_000, 30.0) == pytest.approx(5_333_336 / 32_768)


# --- on: text and times ---------------------------------------------------------------------------------------------


def test_provider_word_times_give_the_cloud_text_its_times(db_path):
    words = [('we', 0.25, 0.45), ('should', 0.45, 0.75), ('go', 0.8, 0.95), ('mark', 1.0, 1.3)]
    body = run(db_path, wrapped(Models(db_path), Post(verbose(words=words))))
    assert body['pieces'] == [{'start_ms': T0 + 250, 'end_ms': T0 + 1300, 'text': 'We should go, Mark.',
                               'words': [[T0 + 250, T0 + 450, 'We'], [T0 + 450, T0 + 750, 'should'],
                                         [T0 + 800, T0 + 950, 'go,'], [T0 + 1000, T0 + 1300, 'Mark.']]}]
    assert body['stt']['model'] == 'x-ai/grok-stt-2.0' and body['stt']['quantization'] == 'provider'
    assert body['stt']['rank'] == result.RANK == 20, 'server text never outranks the phone cloud pass (30)'
    assert 'parakeet-tdt-0.6b-v2' in body['stt']['version']
    assert result.phone_check(body, upload_sha256=body['audio_sha256'], forget_revision=3) is None


def test_a_jobs_requests_run_side_by_side_and_parakeet_waits_unless_needed(db_path):
    """A job's spans go to the cloud at once, in order, and Parakeet runs only for a span
    whose reply has no word times of its own (or is far shorter than the sound it was given: these words fill the span).
    Both requests must be in flight together to pass the barrier."""
    words = [('w%d' % i, i * 0.8 + 0.25, i * 0.8 + 0.45) for i in range(37)]
    text = ' '.join(w for w, _, _ in words)
    barrier = threading.Barrier(2, timeout=10)

    class Together(Post):
        def __call__(self, *args):
            barrier.wait()
            return super().__call__(*args)
    models = Models(db_path)
    data = opuslog_bytes(frames=3_000)  # 60 s: two phone spans
    body = run(db_path, wrapped(models, Together(verbose(text=text, words=words))), data=data)
    assert ' '.join(p['text'] for p in body['pieces']) == ' '.join([text] * 2)
    assert models.windows == [], 'provider times on every span: Parakeet never ran'
    # Without provider times Parakeet runs, for each span, to time the cloud's words.
    models = Models(db_path)
    body = run(db_path, wrapped(models, Post(verbose())), data=data)
    assert len(models.windows) == 2 and [p['text'] for p in body['pieces']] == ['We should go, Mark.'] * 2


def test_without_provider_times_the_cloud_words_take_parakeets_times(db_path):
    body = run(db_path, wrapped(Models(db_path), Post(verbose())))
    # Parakeet times the first three words; the cloud adds a fourth at the end.
    assert body['pieces'] == [{'start_ms': T0 + 200, 'end_ms': T0 + 1100, 'text': 'We should go, Mark.',
                               'words': [[T0 + 200, T0 + 400, 'We'], [T0 + 400, T0 + 800, 'should'],
                                         [T0 + 800, T0 + 1100, 'go,'], [T0 + 1100, T0 + 1100, 'Mark.']]}]
    assert body['stt']['model'] == 'x-ai/grok-stt-2.0'


def test_cloud_text_that_does_not_line_up_keeps_parakeet_byte_for_byte(db_path):
    expected = parakeet_body(db_path)
    body = run(db_path, wrapped(Models(db_path), Post(verbose(text='Completely different words here entirely'))))
    assert same_but_timing(body, expected)
    assert body['stt'] == expected['stt'] and body['stt']['model'] == 'parakeet-tdt-0.6b-v2'


def test_the_alignment_shares_the_time_of_replaced_words_and_ignores_case_and_punctuation():
    timed = [(0.0, 0.5, 'hello'), (0.5, 1.0, 'wurld'), (1.0, 1.5, 'its'), (1.5, 2.0, 'me')]
    assert cloud_asr.align(['Hello,', 'big', 'world!', "It's", 'me.'], timed) == [
        (0.0, 0.5, 'Hello,'), (0.5, 0.75, 'big'), (0.75, 1.0, 'world!'), (1.0, 1.5, "It's"), (1.5, 2.0, 'me.')]
    assert cloud_asr.align(['one', 'two', 'three'], timed) is None, 'under half lined up: no invented times'
    assert cloud_asr.align([], timed) is None and cloud_asr.align(['a'], []) is None


# --- on: fallbacks --------------------------------------------------------------------------------------------------


def test_no_key_file_means_parakeet_byte_for_byte(db_path, tmp_path, caplog):
    expected = parakeet_body(db_path)
    settings = cloud_asr.Settings(key_file=str(tmp_path / 'missing.key'))
    load_local = Models(db_path).speech()
    caplog.set_level(logging.INFO)
    body = run(db_path, lambda: cloud_asr.CloudSpeech(load_local(), settings, prepare=lambda s: 1 / 0))
    assert same_but_timing(body, expected)
    assert 'openrouter stt off for this job: the key file is missing' in caplog.text


@pytest.mark.parametrize('answer, kind, minutes', [
    ((402, {'error': {'message': 'Insufficient credits', 'code': 402}}), 'out_of_credit', 60),
    ((401, {'error': {'message': 'No auth credentials found'}}), 'key_rejected', 60),
    ((404, {'error': {'message': 'model not found'}}), 'model_missing', 60),
    ((429, {'error': {'message': 'Rate limit exceeded'}}), 'rate_limited', 5),
    ((503, b'<html>bad gateway</html>'), 'provider_down', 5),
    ((200, b'not json'), 'malformed', 5),
    ((200, {'no': 'text'}), 'malformed', 5),
    ((0, TimeoutError('timed out')), 'no_connection', 5),
    ((0, ConnectionRefusedError()), 'no_connection', 5),
])
def test_any_cloud_failure_falls_back_to_parakeet_and_pauses_the_cloud(db_path, caplog, monkeypatch, answer, kind, minutes):
    monkeypatch.setattr(cloud_asr, 'PARALLEL', 1)  # one at a time: a request not yet started stays home after a failure
    expected = parakeet_body(db_path)
    post, ticker = Post(answer), Ticker()
    caplog.set_level(logging.INFO)
    data = opuslog_bytes(frames=3_000)  # 60 s: two phone spans
    body = run(db_path, wrapped(Models(db_path), post, ticker), data=data)
    assert len(post.requests) == 1, 'one request; the rest of the job goes on without the cloud'
    assert body['stt']['model'] == 'parakeet-tdt-0.6b-v2' and len(body['pieces']) == 2
    assert [p['text'] for p in body['pieces']] == ['We should go.'] * 2
    assert 'openrouter stt failed: %s' % kind in caplog.text and 'paused %d min' % minutes in caplog.text
    assert caplog.text.count('openrouter stt failed') == 1, 'one pause and one line per job'
    # The next job inside the pause does not call at all; after it, the cloud is tried again.
    run(db_path, wrapped(Models(db_path), post, ticker))
    assert len(post.requests) == 1
    ticker.now += minutes * 60
    run(db_path, wrapped(Models(db_path), post, ticker))
    assert len(post.requests) == 2
    assert same_but_timing(parakeet_body(db_path), expected)


def test_a_model_that_refuses_verbose_json_gets_one_plain_request_and_then_plain_ones(db_path):
    post = Post((400, {'error': {'message': 'response_format verbose_json is not supported'}}),
                (200, {'text': CLOUD_TEXT}))
    body = run(db_path, wrapped(Models(db_path), post))
    first, second = (r[0] for r in post.requests)
    assert first['response_format'] == 'verbose_json' and 'response_format' not in second
    assert 'timestamp_granularities' not in second and second['input_audio'] == first['input_audio']
    assert body['pieces'][0]['text'] == CLOUD_TEXT, 'plain text, timed by Parakeet'
    run(db_path, wrapped(Models(db_path), post))
    assert 'response_format' not in post.requests[2][0], 'remembered for this model in this process'


def test_cloud_time_per_job_is_capped(db_path, monkeypatch):
    monkeypatch.setattr(cloud_asr, 'PARALLEL', 1)  # one at a time, so the second request starts after the budget
    ticker = Ticker()
    post = Post(verbose())

    class Slow(Post):
        def __call__(self, *args):
            ticker.now += cloud_asr.JOB_BUDGET_S
            return post(*args)
    data = opuslog_bytes(frames=3_000)
    body = run(db_path, wrapped(Models(db_path), Slow(), ticker), data=data)
    assert len(post.requests) == 1 and [p['text'] for p in body['pieces']] == [CLOUD_TEXT, 'We should go.']
    assert body['stt']['model'] == 'x-ai/grok-stt-2.0', 'one span used the cloud: the stamp says so'


def test_logs_carry_numbers_never_the_key_audio_or_text(db_path, caplog):
    caplog.set_level(logging.DEBUG)
    run(db_path, wrapped(Models(db_path), Post(verbose(text='Secret plans for Tuesday.'))))
    run(db_path, wrapped(Models(db_path), Post((402, {'error': {'message': 'key ' + KEY + ' is out of credit'}}))))
    text = caplog.text
    assert 'openrouter stt: model x-ai/grok-stt-2.0, spans sent 1 (3.0 s)' in text and 'cost $0.0001' in text
    for secret in (KEY, KEY[-20:], 'Secret', 'Tuesday', 'should', 'out of credit'):
        assert secret not in text


def test_the_key_file_is_read_with_the_master_keys_care(tmp_path):
    good = tmp_path / 'openrouter.key'
    good.write_text(KEY + '\n')
    assert cloud_asr.read_key(good) == KEY
    data = tmp_path / 'data'
    data.mkdir()
    (data / 'openrouter.key').write_text(KEY)
    for path, reason in ((data / 'openrouter.key', 'inside RECAP_DATA_DIR'), (tmp_path / 'none', 'missing')):
        with pytest.raises(cloud_asr.KeyUnavailable, match=reason):
            cloud_asr.read_key(path, data)
    (tmp_path / 'two').write_text('a b\n')
    with pytest.raises(cloud_asr.KeyUnavailable, match='one line') as caught:
        cloud_asr.read_key(tmp_path / 'two')
    assert 'a b' not in str(caught.value)


def test_provider_words_are_checked_as_the_phone_checks_them():
    root = {'words': [{'word': 'a', 'start': 0.1, 'end': 0.2}, {'word': 'b', 'start': 0.3, 'end': 0.3},
                      {'word': 'c', 'start': -1, 'end': 0.2}, {'text': 'd', 'start': 0.4, 'end': 9.0},
                      {'word': ' ', 'start': 0.5, 'end': 0.6}, {'word': 'e', 'start': True, 'end': 0.6},
                      {'word': 'f', 'start': 3.0, 'end': 3.5}, 'junk']}
    assert cloud_asr.provider_words(root, 3.0) == [(0.1, 0.2, 'a'), (0.4, 3.0, 'd')]
    assert cloud_asr.provider_words({'text': 'x'}, 3.0) is None


# --- the egress proxy -----------------------------------------------------------------------------------------------


def _exchange(allowed, request, upstream_reply=b''):
    """One client connection through `Egress` to a local upstream; returns (proxy reply, bytes the upstream got)."""
    async def main():
        got = []

        async def upstream(reader, writer):
            got.append(await reader.read(100))
            writer.write(upstream_reply)
            await writer.drain()
            writer.close()
        up = await asyncio.start_server(upstream, '127.0.0.1', 0)
        up_port = up.sockets[0].getsockname()[1]
        proxy = egress.Egress({(h, up_port if p is None else p) for h, p in allowed})
        server = await asyncio.start_server(proxy.handle, '127.0.0.1', 0)
        reader, writer = await asyncio.open_connection('127.0.0.1', server.sockets[0].getsockname()[1])
        writer.write(request.replace(b'PORT', str(up_port).encode()))
        await writer.drain()
        reply = await asyncio.wait_for(reader.read(-1), 5)
        writer.close()
        server.close()
        up.close()
        return reply, b''.join(got), proxy.counts
    return asyncio.run(main())


def test_the_egress_tunnels_only_to_the_allowed_host_and_port():
    reply, got, counts = _exchange({('127.0.0.1', None)}, b'CONNECT 127.0.0.1:PORT HTTP/1.1\r\n\r\nhello',
                                   upstream_reply=b'world')
    assert reply == b'HTTP/1.1 200 Connection Established\r\n\r\nworld' and got == b'hello'
    assert counts == {'tunnels': 1, 'refused': 0}
    reply, got, counts = _exchange({('127.0.0.1', 1)}, b'CONNECT 127.0.0.1:PORT HTTP/1.1\r\n\r\n')
    assert reply.startswith(b'HTTP/1.1 403') and got == b'' and counts['refused'] == 1
    reply, got, _ = _exchange({('openrouter.ai', 443)}, b'CONNECT localhost:PORT HTTP/1.1\r\n\r\n')
    assert reply.startswith(b'HTTP/1.1 403') and got == b''
    reply, got, _ = _exchange({('127.0.0.1', None)}, b'GET http://127.0.0.1:PORT/ HTTP/1.1\r\n\r\n')
    assert reply.startswith(b'HTTP/1.1 405') and got == b''


def test_the_egress_allow_list_is_exact_host_port_pairs():
    assert egress.parse_allow('openrouter.ai:443') == {('openrouter.ai', 443)}
    for bad in ('', 'openrouter.ai', '*.openrouter.ai:443', 'https://openrouter.ai:443/x'):
        with pytest.raises(ValueError):
            egress.parse_allow(bad)
    assert egress.parse_connect(b'CONNECT OpenRouter.ai:443 HTTP/1.1\r\nHost: x\r\n\r\n') == ('openrouter.ai', 443)
    assert egress.parse_connect(b'CONNECT openrouter.ai HTTP/1.1\r\n\r\n') is None


# --- deploy ---------------------------------------------------------------------------------------------------------


def test_the_base_compose_keeps_the_worker_networkless_and_only_the_switch_adds_the_cloud_file():
    base = (DEPLOY / 'compose.yaml').read_text()
    worker_block = base[base.index('\n  worker:'):base.index('\nnetworks:')]
    assert re.search(r'^    network_mode: none$', worker_block, re.M)
    assert 'openrouter' not in base.lower() and 'RECAP_WORKER_CLOUD_ASR' not in base
    script = (DEPLOY / 'start-worker.sh').read_text()
    assert re.search(r'RECAP_WORKER_CLOUD_ASR', script)
    assert script.count('compose.cloud-asr.yaml') == 1, 'added in one place, behind the switch'
    overlay = (DEPLOY / 'compose.cloud-asr.yaml').read_text()
    egress_block = overlay[overlay.index('\n  stt-egress:'):overlay.index('\n  worker:')]
    assert 'volumes' not in egress_block and 'secrets' not in egress_block, 'the proxy holds no key and no data'
    assert 'RECAP_EGRESS_ALLOW: openrouter.ai:443\n' in egress_block
    assert re.search(r'^    internal: true$', overlay, re.M) and 'network_mode: recap-stt' in overlay


# --- replies far shorter than the sound they were given (`sparse`, `fuller`) ----------------------------------------


class _Local:
    """Parakeet: `per_second` words a second over the whole span, counted."""

    stamp = result.SttStamp('parakeet', 'parakeet-tdt-0.6b-v2', 'fp32', 'test')

    def __init__(self, per_second=2):
        self.calls = 0
        self.per_second = per_second

    def transcribe(self, samples):
        self.calls += 1
        n = len(samples) * self.per_second // 16_000
        step = 1.0 / max(self.per_second, 1)
        return [asr.Token(' p%d' % i, i * step, i * step + step / 2) for i in range(n)]

    def release(self):
        pass


class _Client:
    def __init__(self, reply):
        self.reply = reply

    def transcribe(self, audio, seconds):
        return self.reply


def _span(sound_until=30.0, seconds=30):
    """A span with steady sound (about -20 dBFS) until `sound_until` seconds and digital silence after it."""
    import array
    import random
    rng = random.Random(7)
    loud = int(sound_until * 16_000)
    return array.array('h', (int(rng.gauss(0, 3000)) if i < loud else 0 for i in range(seconds * 16_000)))


def _reply(n, seconds=30.0):
    """The cloud's `n` words with provider timestamps spread over the span."""
    step = seconds / max(n, 1)
    words = [('c%d' % i, i * step, i * step + step / 2) for i in range(n)]
    return cloud_asr.Reply(' '.join(w for w, _, _ in words), [(s, e, w) for w, s, e in words], None)


def _speech(reply, local):
    return cloud_asr.CloudSpeech(local, cloud_asr.Settings(), client=_Client(reply), prepare=lambda s: b'')


def test_a_reply_far_shorter_than_the_sound_gives_way_to_parakeet_when_it_heard_far_more():
    local = _Local()
    speech = _speech(_reply(10), local)
    tokens = speech.transcribe(_span())
    assert local.calls == 1
    assert [t.text.strip() for t in tokens] == ['p%d' % i for i in range(60)]
    assert speech.counts['checked'] == 1 and speech.counts['fuller'] == 1


def test_a_short_reply_stays_when_parakeet_heard_no_more():
    local = _Local(per_second=0)  # Parakeet hears nothing either (noise, not speech)
    speech = _speech(_reply(10), local)
    tokens = speech.transcribe(_span())
    assert local.calls == 1 and [t.text.strip() for t in tokens] == ['c%d' % i for i in range(10)]
    assert speech.counts['checked'] == 1 and speech.counts['fuller'] == 0


def test_a_few_words_in_a_mostly_silent_span_are_not_checked():
    local = _Local()
    reply = cloud_asr.Reply('c0 c1', [(0.2, 0.7, 'c0'), (1.0, 1.5, 'c1')], None)
    tokens = _speech(reply, local).transcribe(_span(sound_until=2.0))
    assert [t.text.strip() for t in tokens] == ['c0', 'c1']
    assert local.calls == 0


def test_a_full_reply_is_not_checked():
    local = _Local()
    tokens = _speech(_reply(45), local).transcribe(_span())
    assert local.calls == 0 and len(tokens) == 45


def test_the_thresholds():
    assert cloud_asr.fuller(45, 10) and cloud_asr.fuller(8, 0) and not cloud_asr.fuller(7, 0)
    assert not cloud_asr.fuller(30, 20) and not cloud_asr.fuller(19, 10)
    assert cloud_asr.sound_seconds(_span(sound_until=12.0)) == pytest.approx(12.0, abs=0.1)
    assert cloud_asr.sound_seconds(_span(sound_until=0.0)) == 0.0

def test_a_dispatched_cloud_failure_leaves_the_job_cost_unknown():
    class Failing:
        def transcribe(self, _audio, _seconds):
            raise TimeoutError('synthetic timeout after dispatch')

    local = _Local()
    speech = cloud_asr.CloudSpeech(local, cloud_asr.Settings(), client=Failing(), prepare=lambda _s: b'')
    tokens = speech.transcribe(_span(seconds=1))
    assert tokens and local.calls == 1
    assert speech.cost_known is False and speech.cost_usd == 0.0
