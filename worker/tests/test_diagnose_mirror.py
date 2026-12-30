"""worker/diagnose_mirror.py against a synthetic mirror database built with the server's own migrations and sealing.

As in test_compare_mirror.py: the database comes from `recap_server.migrate`, conversations go in through
`mirror.payload` + `mirror.upsert`, audio rows are sealed as the routes seal them, and the audio is tones (one pitch
per speaker) in AAC M4A chunks. Here the same conversation exists loud (-13 dBFS), quiet (-53 dBFS) and as digital
silence under the phone's lines. The stand-in VAD hears a tone only when it is loud enough for the threshold (as a
level-sensitive detector would); the stand-in recogniser hears it at any level. So the run must show the quiet
conversation lost at the VAD and found again by feeding the phone's spans, by gain, and by a lower threshold, and
the silent one lost in the audio itself. Every transcript word, name and title is made up, so a leak is findable.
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

import diagnose_mirror as dm  # noqa: E402
from recap_server import migrate, mirror, mirror_audio  # noqa: E402
from recap_server.config import Config  # noqa: E402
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
# (id, account, start ms, script, seconds, amplitude: 0 = digital silence, None = no audio)
CONVERSATIONS = [
    ('conv-newest-brindlemoss', ACCOUNT, 1_700_000_400_000, [('A', 1, 9), ('B', 10, 19)], 20, LOUD),
    ('conv-loud-cobblewick', ACCOUNT, 1_700_000_300_000, [('A', 1, 12), ('B', 14, 28)], 30, LOUD),
    ('conv-quiet-fennelgate', ACCOUNT, 1_700_000_200_000, [('A', 2, 14), ('B', 16, 29), ('A', 31, 38)], 40, QUIET),
    ('conv-silent-marrowdene', ACCOUNT, 1_700_000_100_000, [('A', 2, 20), ('A', 22, 40)], 50, 0.0),
    ('conv-noaudio-wrenhollow', ACCOUNT, 1_700_000_050_000, [('A', 1, 9)], 10, None),
    ('conv-other-saltmarsh', OTHER, 1_700_000_500_000, [('A', 1, 9), ('B', 10, 19)], 20, LOUD),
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


def phone_words(script):
    return sum(e - s for _, s, e in script)


@pytest.fixture(scope='module')
def database(tmp_path_factory):
    """Like the host's backup copy: a finished database file (rollback journal), no server holding it."""
    folder = tmp_path_factory.mktemp('data')
    config = Config(data_dir=folder)
    migrate.migrate(config.database_path)
    cipher = mirror.ensure_key(config)
    conn = sqlite3.connect(config.database_path, isolation_level=None)
    for account in (ACCOUNT, OTHER):
        conn.execute('INSERT INTO account(id, created_at) VALUES (?, 0)', (account,))
    for cid, account, started, script, seconds, amplitude in CONVERSATIONS:
        conn.execute('BEGIN IMMEDIATE')
        mirror.upsert(conn, config, account, mirror.payload(json.dumps(document(script, started, seconds)).encode(), cid))
        if amplitude is not None:
            x = tone(script, seconds, amplitude)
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
    """VAD that needs level (probability rises from 0 at -60 dBFS to 1 at -20 dBFS); ASR that does not."""
    stamps = {'asr': ModelStamp('fake-asr', 'asr.onnx', '0' * 64)}

    def __init__(self):
        self._vad_config = SimpleNamespace(silero_vad=SimpleNamespace(
            threshold=0.5, min_silence_duration=0.25, min_speech_duration=0.25, max_speech_duration=20))
        self.closed = False

    def speech_regions(self, samples):
        out, step = [], SR // 2
        for i in range(0, len(samples) - step + 1, step):
            block = samples[i:i + step]
            rms = np.sqrt(np.mean(np.square(block, dtype=np.float64)))
            prob = min(1.0, max(0.0, (20 * math.log10(max(rms, 1e-12)) + 60) / 40))
            if which(block) and prob >= self._vad_config.silero_vad.threshold:
                s, e = i / SR, (i + step) / SR
                out[-1:] = [(out[-1][0], e)] if out and abs(out[-1][1] - s) < 1e-9 else out[-1:] + [(s, e)]
        return out

    def transcribe(self, samples):
        out = []
        for i in range(0, len(samples) - SR // 2 + 1, SR):
            lab = which(samples[i:i + SR // 2])
            if lab:
                out.append(Token(' ' + WORDS[lab], i / SR, 0.5))
        return out

    def close(self):
        self.closed = True


def args_for(db, key, out, **changes):
    values = dict(db=db, key=key, account=ACCOUNT, models=Path('/nonexistent'), out=out, count=4, min_minutes=0.1,
                  max_minutes=90.0, threads=2, nice=0, no_verify=True, match_summary=None, started_before=None,
                  thresholds='0.5,0.35,0.2,0.1', vad_variants='raw,peak,phone', span_variants='raw,phone',
                  passes='raw@0.5,phone@0.2')
    values.update(changes)
    return argparse.Namespace(**values)


def digest(path):
    return {p.name: hashlib.sha256(p.read_bytes()).hexdigest() for p in sorted(path.parent.glob(path.name + '*'))}


@pytest.fixture(scope='module')
def run_result(database, tmp_path_factory):
    db, key = database
    out = tmp_path_factory.mktemp('out')
    before = digest(db)
    summary = dm.run(args_for(db, key, out), speech_loader=FakeSpeech)
    return summary, out, before, digest(db)


def rows(summary):
    return {r['index']: r for r in summary['conversations']}


# ---------------------------------------------------------------- the whole run


def test_selection_is_compare_mirrors_and_keeps_the_other_account_out(run_result):
    summary, *_ = run_result
    sel = summary['selection']
    assert sel['mode'] == 'recency' and sel['mirrored_conversations'] == 5 and sel['selected_total'] == 4
    assert sel['not_eligible'] == {'no_audio': 1}
    assert [r['bucket'] for r in summary['conversations']] == ['two', 'two', 'two', 'one']   # newest first
    assert all('error' not in r for r in summary['conversations'])


def test_reports_the_copy_against_the_conversation(run_result):
    summary, *_ = run_result
    for r, (_, _, _, _, seconds, _) in zip(summary['conversations'], CONVERSATIONS):
        a = r['audio']
        assert a['metadata_seconds'] == a['conversation_seconds'] == a['timeline_seconds'] == seconds
        assert a['chunks']['sample_rates'] == {'16000': math.ceil(seconds / CHUNK_S)}
        assert a['chunks']['channels'] == {'1': math.ceil(seconds / CHUNK_S)}
        assert a['chunks']['format'] == 'aac' and a['chunks']['undecodable'] == 0
        assert a['chunks']['bounds_seconds'] == seconds
        # FFmpeg's AAC adds 1,024 samples of priming and pads to a whole 1,024-sample frame
        assert 60 <= a['chunks']['decoded_minus_bounds_ms_per_chunk'] <= 200
        assert a['assembly']['gap_seconds'] == 0 and a['assembly']['padded_seconds'] == 0


def test_levels_inside_and_outside_the_phones_speech(run_result):
    summary, *_ = run_result
    loud, quiet, silent = rows(summary)[2], rows(summary)[3], rows(summary)[4]
    tone_db = 20 * math.log10(LOUD / math.sqrt(2))
    assert loud['level']['in_phone_speech']['rms_dbfs'] == pytest.approx(tone_db, abs=1.5)
    assert quiet['level']['in_phone_speech']['rms_dbfs'] == pytest.approx(tone_db - 40, abs=1.5)
    assert quiet['level']['speech_minus_rest_p50_db'] > 20
    for r in (loud, quiet):
        assert r['level']['in_phone_speech']['digital_silence_share'] < 0.05
        assert r['level']['outside_phone_speech']['digital_silence_share'] > 0.5
    assert silent['level']['in_phone_speech']['digital_silence_share'] > 0.95
    assert silent['level']['in_phone_speech']['rms_dbfs'] is None or silent['level']['in_phone_speech']['rms_dbfs'] < -90
    assert quiet['gain']['phone']['max_db'] == pytest.approx(dm.PHONE_MAX_GAIN_DB)
    assert quiet['gain']['phone']['at_cap_share'] == 1.0
    assert loud['gain']['phone']['max_db'] < 0          # the phone turns a loud batch down to -20 dBFS RMS
    assert silent['gain']['phone']['silent_windows'] == 1


def test_separates_a_vad_loss_from_missing_audio(run_result):
    summary, *_ = run_result
    loud, quiet, silent = rows(summary)[2], rows(summary)[3], rows(summary)[4]
    cover = lambda r, v, t: r['vad'][v][t]['phone_speech_covered_share']   # noqa: E731
    for t in ('0.5', '0.35', '0.2', '0.1'):
        assert cover(loud, 'raw', t) > 0.9
    # quiet: the VAD misses it at the worker's threshold, finds it lower down, after gain or after peak normalising
    assert cover(quiet, 'raw', '0.5') < 0.05 and cover(quiet, 'raw', '0.2') < 0.05
    assert cover(quiet, 'raw', '0.1') > 0.9
    assert cover(quiet, 'phone', '0.5') > 0.9 and cover(quiet, 'peak', '0.5') > 0.9
    want = phone_words(CONVERSATIONS[2][3])
    for v in ('raw', 'phone'):          # fed the phone's spans, the recogniser hears it at any level
        assert quiet['phone_spans_asr'][v]['words'] == pytest.approx(want, abs=3)
        assert quiet['phone_spans_asr'][v]['word_difference_rate'] < 0.15
    assert quiet['passes']['raw@0.5']['words'] == 0
    assert quiet['passes']['phone@0.2']['words'] == pytest.approx(want, abs=3)
    assert quiet['passes']['phone@0.2']['coverage']['server_covered_share'] > 0.5
    assert loud['passes']['raw@0.5']['words'] == pytest.approx(phone_words(CONVERSATIONS[1][3]), abs=3)
    # silent: nothing anywhere, whatever is done to it
    for v in ('raw', 'peak', 'phone'):
        assert cover(silent, v, '0.1') == 0
    assert silent['phone_spans_asr']['raw']['words'] == 0 and silent['phone']['words'] == phone_words(CONVERSATIONS[3][3])
    # every piece fed from the silent copy gave no word; the quiet one's worker pass was fed nothing at all
    spans = silent['phone_spans_asr']['raw']
    assert spans['pieces'] >= 3 and spans['empty_pieces'] == spans['pieces'] and spans['empty_piece_seconds'] > 30
    assert quiet['passes']['raw@0.5']['pieces'] == 0 and quiet['phone_spans_asr']['raw']['empty_pieces'] == 0


def test_totals_and_table(run_result):
    summary, out, *_ = run_result
    t = summary['totals']
    assert t['conversations'] == 4 and t['failed'] == 0
    assert t['phone']['words'] == sum(phone_words(c[3]) for c in CONVERSATIONS[:4])
    assert t['passes']['raw@0.5']['words'] < t['passes']['phone@0.2']['words']
    assert 0 < t['vad']['raw']['0.5']['phone_speech_covered_share'] < t['vad']['raw']['0.1']['phone_speech_covered_share']
    text = (out / 'diagnosis.txt').read_text()
    assert 'speech pass phone@0.2' in text and 'raw@0.35' in text and 'selection: 4 of 4 eligible' in text
    assert summary['settings']['vad_min_speech_seconds'] == 0.25 and summary['settings']['vad_max_speech_seconds'] == 20


def test_output_holds_no_transcript_text_names_titles_or_ids(run_result, capsys):
    summary, out, *_ = run_result
    for name in ('diagnosis.json', 'diagnosis.txt'):
        assert leaked((out / name).read_text()) == []
    assert sorted(p.name for p in out.iterdir()) == ['diagnosis.json', 'diagnosis.txt']   # .work is gone
    dm.check_numbers_only(json.loads((out / 'diagnosis.json').read_text()))


def test_database_is_unchanged(run_result):
    *_, before, after = run_result
    assert before == after


def test_check_numbers_only_refuses_a_stray_string():
    dm.check_numbers_only({'schema': 'x', 'conversations': [{'audio': {'chunks': {'format': 'aac'}}}]})
    with pytest.raises(ValueError):
        dm.check_numbers_only({'conversations': [{'phone': {'lines': 'Ostrovanne said hello'}}]})


def test_account_is_required_and_checked(database, tmp_path):
    db, key = database
    with pytest.raises(SystemExit):
        dm.run(args_for(db, key, tmp_path, account='all'), speech_loader=FakeSpeech)
    with pytest.raises(SystemExit):
        dm.run(args_for(db, key, tmp_path, account='3c1d2e4f-3333-4a2b-9c3d-cccccccccccc'), speech_loader=FakeSpeech)


# ---------------------------------------------------------------- picking the earlier run's conversations


def test_match_summary_json_selects_the_earlier_conversations_by_bucket_length_and_words(database, tmp_path):
    db, key = database
    earlier = {'conversations': [
        {'index': 5, 'bucket': 'two', 'audio_seconds': 30.0, 'words': {'phone_words': phone_words(CONVERSATIONS[1][3])}},
        {'index': 9, 'bucket': 'two', 'audio_seconds': 40.0, 'words': {'phone_words': phone_words(CONVERSATIONS[2][3])}},
        {'index': 12, 'bucket': 'one', 'audio_seconds': 50.0, 'words': {'phone_words': phone_words(CONVERSATIONS[3][3])}},
        {'index': 13, 'bucket': 'one', 'audio_seconds': 77.0, 'words': {'phone_words': 3}},      # gone since
        {'index': 14, 'bucket': 'two', 'error': 'RuntimeError'}]}
    prev = tmp_path / 'summary.json'
    prev.write_text(json.dumps(earlier))
    out = tmp_path / 'out'
    out.mkdir()
    summary = dm.run(args_for(db, key, out, match_summary=prev), speech_loader=FakeSpeech)
    sel = summary['selection']
    assert sel['mode'] == 'matched' and sel['rows'] == 4 and sel['matched'] == 3 and sel['unmatched'] == 1
    assert sel['phone_words_verified'] == 3
    assert [r['index'] for r in summary['conversations']] == [5, 9, 12]        # the newest one is left out
    assert [r['audio']['metadata_seconds'] for r in summary['conversations']] == [30, 40, 50]


def test_match_summary_txt(database, tmp_path):
    db, key = database
    lines = [' idx bucket      min  wdiff%  wpm ph/sv   cov% ph/sv  spk ph/sv  agree%  forgv%  split merge   rtf  peakMB']
    for idx, (_, _, _, script, seconds, _) in zip((3, 8), CONVERSATIONS[1:3]):
        wpm = phone_words(script) / (seconds / 60)
        lines.append(f"{idx:4d} {'two':<10} {seconds / 60:5.1f}    12  {wpm:4.0f}/{0:<4.0f}   50/  40     2/2     90      "
                     f"95      0     0   0.20     900")
    lines.append(f"{'7':>4} {'one':<10} failed: RuntimeError")
    prev = tmp_path / 'summary.txt'
    prev.write_text('\n'.join(lines) + '\n\ntotal: 3 conversations\n')
    assert [r['index'] for r in dm.prior_rows(prev)] == [3, 8]
    out = tmp_path / 'out'
    out.mkdir()
    summary = dm.run(args_for(db, key, out, match_summary=prev), speech_loader=FakeSpeech)
    assert [r['index'] for r in summary['conversations']] == [3, 8]
    assert [r['audio']['metadata_seconds'] for r in summary['conversations']] == [30, 40]


def test_started_before_leaves_later_conversations_out(database, tmp_path):
    db, key = database
    summary = dm.run(args_for(db, key, tmp_path, count=2, started_before='2023-11-14T22:18:00Z',
                              span_variants='', passes='', vad_variants='raw', thresholds='0.5'),
                     speech_loader=FakeSpeech)
    # 1_700_000_280_000 ms is 2023-11-14T22:18:00Z: the newest (…400_000) and the loud one (…300_000) are after it
    assert summary['selection']['not_eligible']['started_after_cutoff'] == 2
    assert [r['audio']['metadata_seconds'] for r in summary['conversations']] == [40, 50]


# ---------------------------------------------------------------- the phone's preprocessing


def phone_highpass_reference(x):
    """A line-by-line port of TranscriptionAudio.highPass."""
    out = [float(v) for v in x]
    omega = 2 * math.pi * 80 / 16_000
    cosine, sine = math.cos(omega), math.sin(omega)
    for q in (0.541196100146197, 1.306562964876377):
        alpha = sine / (2 * q)
        a0 = 1 + alpha
        b0, b1 = (1 + cosine) / (2 * a0), -(1 + cosine) / a0
        a1, a2 = -2 * cosine / a0, (1 - alpha) / a0
        z1 = z2 = 0.0
        for i, v in enumerate(out):
            y = b0 * v + z1
            z1 = b1 * v - a1 * y + z2
            z2 = b0 * v - a2 * y
            out[i] = y
    return np.array(out)


def test_highpass_is_the_phones_filter():
    rng = np.random.default_rng(3)
    x = (rng.normal(0, 0.1, 40_000) + 0.05).astype(np.float32)     # with a DC offset, across 1 s pushes
    assert np.max(np.abs(dm.highpass(x) - phone_highpass_reference(x))) < 1e-9
    t = np.arange(4 * SR) / SR
    low, high = np.sin(2 * np.pi * 20 * t), np.sin(2 * np.pi * 1000 * t)
    rms = lambda v: np.sqrt(np.mean(v[SR:] ** 2))   # noqa: E731 - past the start-up transient
    assert rms(dm.highpass(low)) < 0.01 * rms(low)
    assert rms(dm.highpass(high)) == pytest.approx(rms(high), rel=0.01)
    assert len(dm.highpass(np.zeros(0, np.float32))) == 0


def test_phone_process_gain_is_capped_targeted_and_limited():
    t = np.arange(10 * SR) / SR
    quiet = (0.001 * np.sin(2 * np.pi * 500 * t)).astype(np.float32)
    y, gain = dm.phone_process(quiet)
    assert gain == pytest.approx(24.0)
    assert 20 * math.log10(np.sqrt(np.mean(y.astype(np.float64) ** 2))) == pytest.approx(-63 + 24, abs=0.5)
    loud = (0.5 * np.sin(2 * np.pi * 500 * t)).astype(np.float32)
    y, gain = dm.phone_process(loud)
    assert 20 * math.log10(np.sqrt(np.mean(y[SR:].astype(np.float64) ** 2))) == pytest.approx(-20, abs=0.5)
    spiky = np.zeros(10 * SR, np.float32)
    spiky[SR * 5] = 0.9
    spiky += (1e-4 * np.sin(2 * np.pi * 500 * t)).astype(np.float32)
    y, gain = dm.phone_process(spiky)
    assert np.max(np.abs(y)) <= 10 ** (-1 / 20) + 1e-4      # the peak ceiling wins over the RMS target
    assert dm.phone_process(np.zeros(SR, np.float32)) == (pytest.approx(np.zeros(SR)), None)
    y, gain = dm.peak_normalize(quiet)
    assert np.max(np.abs(y)) == pytest.approx(10 ** (-1 / 20), rel=1e-4) and gain == pytest.approx(59, abs=0.1)


def test_vad_threshold_is_restored():
    speech = FakeSpeech()
    x = tone([('A', 0, 2)], 2, QUIET)
    assert dm.vad_regions(speech, x, 0.1) and not dm.vad_regions(speech, x, 0.5)
    assert speech._vad_config.silero_vad.threshold == 0.5


def test_parse_pass():
    assert dm.parse_pass('phone@0.2') == ('phone', 0.2)
    for bad in ('phone', 'loud@0.2', 'raw@1.5'):
        with pytest.raises(SystemExit):
            dm.parse_pass(bad)


def test_phone_variant_applies_the_phone_gain_per_batch_not_per_window():
    """A loud half and a quiet half 3 s apart (a zero gap over 2 s splits the phone's batches) each get their own gain."""
    t = np.arange(SR * 4) / SR
    loud = (0.5 * np.sin(2 * np.pi * 440 * t)).astype(np.float32)
    quiet = (0.005 * np.sin(2 * np.pi * 440 * t)).astype(np.float32)
    x = np.concatenate([loud, np.zeros(SR * 3, np.float32), quiet])
    out, gains = dm.phone_batches(x)
    assert len(out) == len(x) and len(gains) == 2
    assert gains[0] < gains[1] and gains[1] == pytest.approx(dm.PHONE_MAX_GAIN_DB, abs=1e-3)   # the quiet batch is boosted
    assert not out[SR * 4 + 100:SR * 7 - 100].any()                                           # the gap stays zero
    assert dm.phone_batches(np.zeros(SR, np.float32)) == (pytest.approx(np.zeros(SR)), [None])
    p = dm.Prepared(x)
    assert p.get('phone') is p.get('phone') and p.batch_gains_db['phone'] == gains


def test_the_default_load_path_asks_for_silero_and_the_phone_model(database, tmp_path, monkeypatch):
    """The worker's own defaults are v2 with no VAD; the diagnostic needs the VAD, so it names its config."""
    db, key = database
    seen = {}

    def loaders(root, threads=2, verify=True, grouping='phone', cfg=None):
        seen['cfg'] = cfg
        return dm.pipeline.Loaders(speech=FakeSpeech, voice=lambda: None)

    monkeypatch.setattr(dm.pipeline, 'model_loaders', loaders)
    dm.run(args_for(db, key, tmp_path))
    assert (seen['cfg'].speech_gate, seen['cfg'].asr_model) == ('silero', 'parakeet-v3')
