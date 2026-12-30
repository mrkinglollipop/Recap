"""worker/bakeoff_configs.py on a synthetic mirror built with the server's own migrations and sealing.

As test_diagnose_mirror.py (PR 440): conversations go in through `mirror.payload` + `mirror.upsert`, audio rows are
sealed as the routes seal them, the audio is tones (one pitch per speaker) in AAC M4A chunks, every transcript word,
name and title is made up so a leak is findable. The stand-in model hears a tone at any level; its VAD needs level
after the phone's front end. One conversation has a tone where the phone has no line (a "hallucination"), one is
quiet, one is digital silence under the phone's lines.
"""
import argparse
import hashlib
import io
import json
import math
import re
import sqlite3
import sys
from pathlib import Path
from types import SimpleNamespace

import numpy as np
import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / 'server'))

import bakeoff_configs as bc  # noqa: E402
from recap_server import migrate, mirror, mirror_audio  # noqa: E402
from recap_server.config import Config  # noqa: E402
from recap_worker import pipeline  # noqa: E402
from recap_worker.models import Token  # noqa: E402
from recap_worker.result import ModelStamp  # noqa: E402

av = pytest.importorskip('av')

SR = 16_000
ACCOUNT = '3c1d2e4f-1111-4a2b-9c3d-aaaaaaaaaaaa'
OTHER = '3c1d2e4f-2222-4a2b-9c3d-bbbbbbbbbbbb'
FREQS = {'A': 300.0, 'B': 1200.0}
WORDS = {'A': 'gloamweaver', 'B': 'tidequarrel'}
LABELS = {'A': 'Me', 'B': 'Ostrovanne'}
TITLE = 'Pellucid harborview'
CHUNK_S = 10
LOUD, QUIET = 0.3, 0.003
# (id, account, start ms, phone script, audio script (None: the phone's), seconds, amplitude: 0 = digital silence)
CONVERSATIONS = [
    ('conv-newest-brindlemoss', ACCOUNT, 1_700_000_400_000, [('A', 1, 9), ('B', 10, 19)], None, 20, LOUD),
    ('conv-extra-cobblewick', ACCOUNT, 1_700_000_300_000, [('A', 1, 12)], [('A', 1, 12), ('B', 20, 28)], 30, LOUD),
    ('conv-quiet-fennelgate', ACCOUNT, 1_700_000_200_000, [('A', 2, 14), ('B', 16, 29)], None, 40, QUIET),
    ('conv-silent-marrowdene', ACCOUNT, 1_700_000_100_000, [('A', 2, 20), ('B', 22, 40)], None, 50, 0.0),
    ('conv-other-saltmarsh', OTHER, 1_700_000_500_000, [('A', 1, 9), ('B', 10, 19)], None, 20, LOUD),
]
SECRETS = [*WORDS.values(), LABELS['B'], *TITLE.split(), *(c[0] for c in CONVERSATIONS), ACCOUNT, OTHER]


def leaked(text):
    return [s for s in SECRETS if re.search(r'(?<![a-z0-9])' + re.escape(s.lower()) + r'(?![a-z0-9])', text.lower())]


def tone(script, seconds, amplitude):
    x = np.zeros(seconds * SR, dtype=np.float32)
    for spk, s, e in script:
        t = np.arange((e - s) * SR) / SR
        x[s * SR:e * SR] = amplitude * np.sin(2 * np.pi * FREQS[spk] * t)
    return x


def m4a(samples):
    buf = io.BytesIO()
    with av.open(buf, 'w', format='mp4') as c:
        s = c.add_stream('aac', rate=SR, layout='mono')
        s.bit_rate = 48_000
        frame = av.AudioFrame.from_ndarray(samples.reshape(1, -1).astype(np.float32), format='fltp', layout='mono')
        frame.sample_rate = SR
        for p in s.encode(frame):
            c.mux(p)
        for p in s.encode(None):
            c.mux(p)
    return buf.getvalue()


def document(script, started, seconds):
    lines = [{'idx': i, 'start_ms': s * 1000, 'end_ms': e * 1000, 'speaker': LABELS[spk],
              'text': ', '.join([WORDS[spk].capitalize()] + [WORDS[spk]] * (e - s - 1)) + '.'}
             for i, (spk, s, e) in enumerate(script)]
    return {'started_at': started, 'ended_at': started + seconds * 1000, 'title': TITLE, 'gist': TITLE,
            'transcript_timing': 'clock', 'lines': lines}


@pytest.fixture(scope='module')
def database(tmp_path_factory):
    folder = tmp_path_factory.mktemp('data')
    config = Config(data_dir=folder)
    migrate.migrate(config.database_path)
    cipher = mirror.ensure_key(config)
    conn = sqlite3.connect(config.database_path, isolation_level=None)
    for account in (ACCOUNT, OTHER):
        conn.execute('INSERT INTO account(id, created_at) VALUES (?, 0)', (account,))
    for cid, account, started, script, audio, seconds, amplitude in CONVERSATIONS:
        conn.execute('BEGIN IMMEDIATE')
        mirror.upsert(conn, config, account, mirror.payload(json.dumps(document(script, started, seconds)).encode(), cid))
        x = tone(audio or script, seconds, amplitude)
        count = math.ceil(seconds / CHUNK_S)
        meta = {'upload_id': '7a2e3d4c-5b6a-4f7e-9a8b-0c1d2e3f4a5b', 'content_type': 'audio/mp4',
                'duration_ms': seconds * 1000, 'chunk_count': count}
        conn.execute('INSERT INTO mirror_audio(account_id, conversation_id, upload_id, metadata) '
                     'VALUES (?, ?, ?, ?)',
                     (account, cid, meta['upload_id'], mirror_audio._pack(cipher, meta)))
        for i in range(count):
            s, e = i * CHUNK_S, min(seconds, (i + 1) * CHUNK_S)
            conn.execute('INSERT INTO mirror_audio_chunks(account_id, conversation_id, idx, bounds, data) '
                         'VALUES (?, ?, ?, ?, ?)',
                         (account, cid, i, mirror_audio._pack(cipher, {'start_ms': s * 1000, 'end_ms': e * 1000}),
                          cipher.encrypt(m4a(x[s * SR:e * SR]))))
        conn.execute('COMMIT')
    conn.execute('PRAGMA journal_mode = DELETE')
    conn.close()
    return config.database_path, config.mirror_key_path


def which(x):
    if len(x) == 0 or np.sqrt(np.mean(np.square(x, dtype=np.float64))) < 1e-5:
        return None
    f = np.fft.rfftfreq(len(x), 1 / SR)[int(np.argmax(np.abs(np.fft.rfft(x))))]
    return min(FREQS, key=lambda k: abs(FREQS[k] - f))


class FakeSpeech:
    """VAD: half-second blocks with a tone above a level the threshold sets. ASR: one word per second of tone,
    except that 'v3' says nothing for a call that starts inside a tone (the int8 export's known habit)."""

    def __init__(self, threshold, model):
        self.threshold, self.model = threshold, model
        self.stamps = {'asr': ModelStamp(f'fake-{model}', 'asr.onnx', '0' * 64)}

    def speech_regions(self, samples):
        out, step = [], SR // 2
        floor = 10 ** ((-60 + 40 * self.threshold) / 20)
        for i in range(0, len(samples) - step + 1, step):
            block = samples[i:i + step]
            if which(block) and np.sqrt(np.mean(np.square(block, dtype=np.float64))) >= floor:
                s, e = i / SR, (i + step) / SR
                out[-1:] = [(out[-1][0], e)] if out and abs(out[-1][1] - s) < 1e-9 else out[-1:] + [(s, e)]
        return out

    def transcribe(self, samples):
        if self.model == 'parakeet-v3' and which(samples[:SR // 10]):
            return []
        out = []
        for i in range(0, len(samples) - SR // 2 + 1, SR):
            lab = which(samples[i:i + SR // 2])
            if lab:
                out.append(Token(' ' + WORDS[lab], i / SR, 0.5))
        return out

    def close(self):
        pass


class ListQueue(list):
    put = list.append


def in_process(job, monkeypatch):
    def loaders(root, threads=2, verify=True, grouping='phone', cfg=None):
        return SimpleNamespace(speech=lambda: FakeSpeech(cfg.vad_threshold, cfg.asr_model), voice=None)
    monkeypatch.setattr(pipeline, 'model_loaders', loaders)
    q = ListQueue()
    bc.config_job(job, q)
    return q[0] | {'seconds': 1.0, 'cgroup_peak_mb': None}


def args_for(db, key, out, **changes):
    values = dict(db=db, key=key, account=ACCOUNT, models=Path('/nonexistent'), out=out, count=4, min_minutes=0.1,
                  max_minutes=90.0, threads=2, nice=0, no_verify=True, match_summary=None,
                  configs=','.join(bc.CONFIGS), focus='4')
    values.update(changes)
    return argparse.Namespace(**values)


def digest(path):
    return {p.name: hashlib.sha256(p.read_bytes()).hexdigest() for p in sorted(path.parent.glob(path.name + '*'))}


@pytest.fixture(scope='module')
def run_result(database, tmp_path_factory):
    db, key = database
    out = tmp_path_factory.mktemp('out')
    before = digest(db)
    mp = pytest.MonkeyPatch()
    try:
        summary = bc.run(args_for(db, key, out), runner=lambda job: in_process(job, mp))
    finally:
        mp.undo()
    return summary, out, before, digest(db)


def by_index(summary):
    return {r['index']: r for r in summary['conversations']}


def test_every_config_runs_on_the_selection_and_nothing_else(run_result):
    summary, out, before, after = run_result
    assert summary['order'] == list(bc.CONFIGS)
    assert summary['selection']['mode'] == 'recency' and summary['selection']['selected_total'] == 4
    assert [r['bucket'] for r in summary['conversations']] == ['two', 'one', 'two', 'two']
    for name in bc.CONFIGS:
        assert summary['configs'][name]['status'] == 'ok'
        assert summary['configs'][name]['totals']['all']['conversations'] == 4
    assert before == after                          # the database file is untouched
    assert not (out / '.work').exists()             # the sealed copy is gone


def test_the_worker_path_finds_the_words_and_v3s_blind_calls_show(run_result):
    summary, *_ = run_result
    rows = by_index(summary)
    loud = rows[1]['configs']
    # 8 + 9 phone words; one word per second of tone
    assert rows[1]['phone_words'] == 17
    assert loud['v2-vad-0.35']['words'] == pytest.approx(17, abs=2)
    assert loud['v2-windows']['words'] == pytest.approx(17, abs=2)
    # v3's stand-in returns nothing for calls that start inside a tone: VAD pieces start just before one
    assert loud['v3-vad-0.35']['words'] >= loud['v2-windows']['words'] - 2
    windows = summary['configs']['v2-windows']['totals']['all']
    assert windows['calls'] >= 4 and windows['model_seconds'] >= windows['fed_seconds'] > 0


def test_words_outside_the_phones_lines_are_counted(run_result):
    summary, *_ = run_result
    extra = by_index(summary)[2]['configs']['v2-windows']
    assert extra['phone_words'] == 11
    assert extra['outside_phone_speech_words'] == pytest.approx(8, abs=1)
    assert extra['words'] == pytest.approx(19, abs=2)


def test_digital_silence_under_the_phone_is_lost_and_focus_pools_it(run_result):
    summary, *_ = run_result
    silent = by_index(summary)[4]['configs']
    for name in bc.CONFIGS:
        assert silent[name]['words'] == 0
    # the phone has no frames in a zero run of more than 2 s, so neither does the worker: no call at all
    assert silent['v2-windows']['calls'] == 0 and silent['v2-windows']['words_per_phone_word'] == 0
    focus = summary['configs']['v2-windows']['totals']['focus']
    assert focus['conversations'] == 1 and focus['words'] == 0 and focus['words_per_phone_word'] == 0
    assert summary['configs']['v2-windows']['totals']['rest']['conversations'] == 3


def test_no_text_name_title_or_id_reaches_the_output(run_result, capsys):
    summary, out, *_ = run_result
    text = (out / 'configs.txt').read_text() + (out / 'configs.json').read_text()
    assert leaked(text) == []
    bc.check_numbers_only(summary)
    with pytest.raises(ValueError):
        bc.check_numbers_only({'conversations': [{'note': 'gloamweaver'}]})


def test_selects_the_diagnosis_rows_again(database, run_result, tmp_path, monkeypatch):
    db, key = database
    summary, *_ = run_result
    prior = {'schema': 'recap.diagnose.mirror/1', 'conversations': [
        {'index': 18, 'bucket': 'two', 'audio': {'metadata_seconds': 40.0}, 'phone': {'words': 25}},
        {'index': 19, 'bucket': 'one', 'audio': {'metadata_seconds': 30.0}, 'phone': {'words': 11}}]}
    path = tmp_path / 'diagnosis.json'
    path.write_text(json.dumps(prior))
    out = tmp_path / 'out'
    out.mkdir()
    again = bc.run(args_for(db, key, out, match_summary=path, configs='v2-windows', focus='18,19'),
                   runner=lambda job: in_process(job, monkeypatch))
    sel = again['selection']
    assert sel['mode'] == 'matched' and sel['matched'] == 2 and sel['phone_words_verified'] == 2
    assert [r['index'] for r in again['conversations']] == [18, 19]
    assert again['configs']['v2-windows']['totals']['focus']['conversations'] == 2


def test_a_call_is_placed_by_its_slice_and_lost_where_the_phone_has_words():
    class Stub:
        stamps = {}

        def transcribe(self, samples):
            return [Token(' word', 0.0, 0.5)] if samples[0] > 0 else []

    prepared = np.zeros(10 * SR, dtype=np.float32)
    prepared[5 * SR:] = 1.0
    c = bc.Counted(Stub())
    c.window_start = 100.0
    batch = prepared[2 * SR:]                    # a view of a view, as transcribe_batch slices
    c.transcribe(batch[SR:3 * SR])
    c.transcribe(prepared[6 * SR:8 * SR])
    c.transcribe(np.zeros(SR, dtype=np.float32))  # not a slice: placed at the window start
    assert c.calls == [(103.0, 2.0, 0), (106.0, 2.0, 1), (100.0, 1.0, 0)]
    phone = bc.PhoneSide([SimpleNamespace(start=102.0, end=104.0, text='one two three four five six'),
                          SimpleNamespace(start=110.0, end=111.0, text='  ')])
    assert phone.words == 6 and phone.spans == [(102.0, 104.0)]
    assert phone.words_between(103.0, 105.0) == pytest.approx(3.0)
    assert not phone.outside(104.9) and phone.outside(105.1) and phone.outside(100.5)
