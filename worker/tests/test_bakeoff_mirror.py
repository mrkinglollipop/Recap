"""worker/bakeoff_mirror.py and fetch_bakeoff_models.py, with stand-in models (no downloads).

The database is test_diagnose_mirror's synthetic mirror (built with the server's own migrations and sealing: tones
per speaker, loud, 40 dB quieter and as digital silence under the phone's lines, plus another account's
conversation). Each stand-in runs in the bake-off's own child process, as a real model does: one hears every tone,
one is deaf to quiet audio even after the phone's gain, one adds a word to every window, one fails to load, one is
killed by its own SIGKILL (as the OOM killer would), and the VAD reference row has a level-sensitive VAD in front.
A real speech clip, the app's synthetic known-script fixture (Kokoro text-to-speech, no one's recording), checks
FluidAudio's windows and the phone's clean-up, and the phone's spans fed whole in pieces cut at quiet points.
"""
import argparse
import json
import math
import os
import signal
import sqlite3
import sys
import tarfile
import time
import wave
from pathlib import Path

import numpy as np
import pytest

sys.path.insert(0, str(Path(__file__).resolve().parent))
sys.path.insert(0, str(Path(__file__).resolve().parents[2] / 'server'))

import bakeoff_mirror as bm  # noqa: E402
import fetch_bakeoff_models as fb  # noqa: E402
import test_diagnose_mirror as td  # noqa: E402
from recap_worker import frontend  # noqa: E402
from test_diagnose_mirror import database  # noqa: E402,F401  (the fixture)
from recap_server import migrate, mirror, mirror_audio  # noqa: E402
from recap_server.config import Config  # noqa: E402

SR = 16_000
FIXTURE = Path(__file__).resolve().parents[2] / 'Tests' / 'Fixtures' / 'asr3-known-script'


def first_tone(samples, frame=SR // 50):
    """Where the first tone starts. A real model hears no word in the padding before speech, so `Hears` counts
    its one word per second from here, not from wherever the worker's padded span or window began."""
    for i in range(0, len(samples) - frame + 1, frame):
        if td.which(samples[i:i + frame]):
            return i
    return len(samples)


class Hears:
    """Words for the tones it hears (one per second, as test_diagnose_mirror's stand-in); deaf below `floor`."""

    def __init__(self, floor_rms: float = 0.0, extra: str = '') -> None:
        self.floor, self.extra = floor_rms, extra

    def transcribe(self, samples):
        if np.sqrt(np.mean(np.square(samples, dtype=np.float64))) < self.floor:
            return ''
        words = []
        for i in range(first_tone(samples), len(samples) - SR // 2 + 1, SR):
            label = td.which(samples[i:i + SR // 2])
            if label:
                words.append(td.WORDS[label])
        return ' '.join(words + ([self.extra] if self.extra else []))

    def close(self):
        pass


class VadHears(Hears):
    """The worker today: test_diagnose_mirror's level-sensitive VAD (needs about -40 dBFS at 0.5) in front."""

    def __init__(self):
        super().__init__()
        self._vad = td.FakeSpeech()

    def speech_regions(self, samples):
        return self._vad.speech_regions(samples)


class KilledOnFourth(Hears):
    """SIGKILLs its own process on the fourth window: the first conversation (two windows) is done by then."""

    def __init__(self):
        super().__init__()
        self.calls = 0

    def transcribe(self, samples):
        self.calls += 1
        if self.calls == 4:
            os.kill(os.getpid(), signal.SIGKILL)
        return super().transcribe(samples)


def fake_loader(name, spec, folder, settings):
    """Module level, so the child process can unpickle it by name."""
    if name == 'parakeet-v3-vad':
        return VadHears()
    if name == 'parakeet-v2':
        # Even with the 30 dB gain cap the quiet tones stay below about 0.07 RMS;
        # the normalized loud tones are near 0.1 RMS. The stand-in hears only the latter.
        return Hears(floor_rms=0.08)
    if name == 'canary-1b-v2':
        return Hears(extra='pellucid')            # one extra word per window
    if name == 'moonshine-base':
        raise RuntimeError('cannot load')
    if name == 'qwen3-asr-0.6b':
        return KilledOnFourth()
    return Hears()


def args_for(db, key, out, **changes):
    values = dict(db=db, key=key, account=td.ACCOUNT, models=Path('/nonexistent'), bakeoff_models=Path('/nonexistent'),
                  out=out, candidates='parakeet-v3,parakeet-v3-vad,parakeet-v2,canary-1b-v2,moonshine-base,whisper-turbo',
                  count=4, min_minutes=0.1, max_minutes=90.0, match_summary=None, started_before=None, piece_seconds=0.0,
                  feed='windows', variant='phone', native_windows=False, second_pass='whisper-turbo,canary-1b-v2,qwen3-asr-0.6b', subset=3,
                  language='en', whisper_beam=5, stop_rtf=1.0, threads=2, nice=0, no_verify=True)
    values.update(changes)
    return argparse.Namespace(**values)


@pytest.fixture(scope='module')
def run_result(database, tmp_path_factory):  # noqa: F811
    db, key = database
    out = tmp_path_factory.mktemp('out')
    before = td.digest(db)
    summary = bm.run(args_for(db, key, out), loader=fake_loader)
    return summary, out, before, td.digest(db)


def rows(summary):
    return {r['index']: r for r in summary['conversations']}


# ---------------------------------------------------------------- the default run, stand-ins in child processes


def test_every_model_gets_the_same_windows_of_the_same_conversations(run_result):
    summary, *_ = run_result
    by = rows(summary)
    assert sorted(by) == [1, 2, 3, 4] and summary['selection']['selected_total'] == 4   # the other account left out
    for r in by.values():
        fed = {n: c['fed_seconds'] for n, c in r['candidates'].items() if 'error' not in c and n != 'parakeet-v3-vad'}
        assert len(set(fed.values())) == 1                     # the same audio for every model, VAD or not
        if r['index'] == 4:
            assert fed['parakeet-v3'] == 0                     # digital silence: the phone has no batch there
        else:
            assert fed['parakeet-v3'] >= r['audio_seconds']    # all of it, overlaps counted twice
    one = by[1]['candidates']['parakeet-v3']                   # 20 s: two windows, the second end-aligned
    assert one['pieces'] == 2 and one['seams'] == 1 and one['longest_piece_seconds'] == 14.96
    assert one['fed_seconds'] == round(2 * 239_360 / SR, 1)
    assert one['word_difference_rate'] <= 0.15                 # stitched: about the phone's words


def test_the_vad_reference_loses_the_quiet_conversation_and_the_phones_front_end_does_not(run_result):
    summary, *_ = run_result
    quiet = rows(summary)[3]['candidates']
    assert quiet['parakeet-v3']['words'] > 0.8 * rows(summary)[3]['phone']['words']
    assert quiet['parakeet-v3-vad']['words'] == 0 and quiet['parakeet-v3-vad']['pieces'] == 0
    loud = rows(summary)[1]['candidates']['parakeet-v3-vad']
    assert loud['word_difference_rate'] == 0.0 and loud['vad_seconds'] >= 0     # heard word for word
    assert summary['candidates']['parakeet-v3-vad']['feed'] == 'vad'
    assert summary['candidates']['parakeet-v3-vad']['variant'] == 'raw'


def test_word_difference_empty_windows_and_the_baseline_on_the_same_set(run_result):
    summary, *_ = run_result
    by = rows(summary)
    quiet = by[3]['candidates']
    assert quiet['parakeet-v3']['empty_pieces'] == 0
    assert quiet['parakeet-v2']['empty_pieces'] == quiet['parakeet-v2']['pieces'] > 0
    assert quiet['parakeet-v2']['words'] == 0
    assert by[1]['candidates']['parakeet-v2']['empty_pieces'] == 0
    silent = by[4]['candidates']['parakeet-v3']                 # digital silence where the phone heard speech
    assert silent['words'] == 0 and silent['empty_pieces'] == silent['pieces']
    assert silent['pieces'] == 0                                # no batch (frontend.batches): nothing is sent, as on the phone
    assert silent['lost_pieces'] == 0
    assert quiet['parakeet-v2']['lost_pieces'] > 0 and quiet['parakeet-v3']['lost_pieces'] == 0
    assert by[1]['candidates']['parakeet-v3']['lost_pieces'] == 0
    t = {n: c['totals'] for n, c in summary['candidates'].items()}
    assert t['parakeet-v2']['empty_piece_share'] > t['parakeet-v3']['empty_piece_share']
    canary = t['canary-1b-v2']                                  # its extra word fills even the silent one, so per row
    assert by[1]['candidates']['canary-1b-v2']['word_difference_rate'] > by[1]['candidates']['parakeet-v3']['word_difference_rate']
    same = [by[i]['candidates']['parakeet-v3'] for i in summary['settings']['second_pass_conversations']]
    assert canary['reference_word_difference_rate_same_conversations'] == bm.pooled(same)
    assert canary['words'] > sum(r['words'] for r in same)
    assert 'reference_word_difference_rate_same_conversations' not in t['parakeet-v3']
    assert t['parakeet-v3']['too_slow_for_daily_use'] is False and t['parakeet-v3']['rtf'] < bm.DAILY_RTF


def test_second_pass_models_run_on_three_conversations(run_result):
    summary, *_ = run_result
    s = summary['settings']
    assert s['second_pass'] == ['canary-1b-v2', 'whisper-turbo']   # qwen3 was not asked for
    picked = s['second_pass_conversations']
    assert len(picked) == 3 and 4 in picked                     # each speaker bucket, then by index
    for name in s['second_pass']:
        c = summary['candidates'][name]
        assert c['conversations_run'] == picked and c['totals']['conversations'] == 3
    assert summary['candidates']['parakeet-v3']['conversations_run'] == [1, 2, 3, 4]


def test_windows_follow_each_models_limit(run_result):
    summary, *_ = run_result
    for name, c in summary['candidates'].items():
        assert c['piece_seconds'] == bm.CANDIDATES[name]['piece_seconds']
        if c['totals']['conversations']:
            assert c['totals']['longest_piece_seconds'] <= min(c['piece_seconds'], 14.96) + 1e-6
    t = summary['candidates']
    assert t['whisper-turbo']['totals']['longest_piece_seconds'] == 14.96   # the phone's window, not Whisper's 30 s


def test_a_model_that_fails_to_load_is_reported_and_the_others_still_run(run_result):
    summary, *_ = run_result
    c = summary['candidates']['moonshine-base']
    assert c['status'] == 'failed' and c['error'] == 'RuntimeError' and c['totals']['conversations'] == 0
    assert summary['candidates']['whisper-turbo']['status'] == 'ok'
    assert all('moonshine-base' not in r['candidates'] for r in summary['conversations'])


def test_a_killed_model_keeps_the_conversations_it_finished(database, tmp_path):  # noqa: F811
    db, key = database
    summary = bm.run(args_for(db, key, tmp_path, candidates='qwen3-asr-0.6b,parakeet-v3'), loader=fake_loader)
    c = summary['candidates']['qwen3-asr-0.6b']
    assert c['status'] == 'killed' and c['exit_signal'] == signal.SIGKILL
    assert 1 <= c['totals']['conversations'] < 3
    assert summary['candidates']['parakeet-v3']['status'] == 'ok'               # the next model still ran
    assert summary['candidates']['parakeet-v3']['totals']['conversations'] == 4


def test_table(run_result):
    summary, out, *_ = run_result
    text = (out / 'bakeoff.txt').read_text()
    for name in summary['settings']['order']:
        assert name in text
    assert 'failed' in text and 'RuntimeError' in text and 'selection: 4 of 4 eligible' in text
    assert ' ok' in text and 'second-pass candidate (3 conversations)' in text and 'FluidAudio windows' in text


def test_output_holds_no_transcript_text_names_titles_or_ids(run_result):
    summary, out, *_ = run_result
    for name in ('bakeoff.json', 'bakeoff.txt'):
        assert td.leaked((out / name).read_text()) == [] and 'pellucid' not in (out / name).read_text().lower()
    assert sorted(p.name for p in out.iterdir()) == ['bakeoff.json', 'bakeoff.txt']   # .work is gone
    bm.check_numbers_only(json.loads((out / 'bakeoff.json').read_text()))


def test_database_is_unchanged(run_result):
    *_, before, after = run_result
    assert before == after


def test_spans_feed_gives_every_model_the_phones_spans(database, tmp_path):  # noqa: F811
    db, key = database
    summary = bm.run(args_for(db, key, tmp_path, candidates='parakeet-v3,parakeet-v2', feed='spans', variant='raw'),
                     loader=fake_loader)
    by = rows(summary)
    for r in by.values():
        fed = {n: c['fed_seconds'] for n, c in r['candidates'].items()}
        assert len(set(fed.values())) == 1 and fed['parakeet-v3'] >= r['phone']['speech_seconds']
    assert by[1]['candidates']['parakeet-v3']['word_difference_rate'] == 0.0          # loud: heard word for word
    assert by[1]['candidates']['parakeet-v3']['words'] == by[1]['phone']['words']
    assert by[3]['candidates']['parakeet-v2']['words'] == 0                          # raw: quiet stays quiet


def test_check_numbers_only_refuses_strays():
    bm.check_numbers_only({'schema': 'x', 'candidates': {'parakeet-v3': {'status': 'ok', 'feed': 'windows'}}})
    with pytest.raises(ValueError):
        bm.check_numbers_only({'conversations': [{'phone': {'words': 'Ostrovanne said hello'}}]})
    with pytest.raises(ValueError):
        bm.check_numbers_only({'conversations': [{'candidates': {'Pellucid harborview': {}}}]})


def test_arguments_are_checked(database, tmp_path):  # noqa: F811
    db, key = database
    for bad in (dict(account='all'), dict(candidates='parakeet-v3,gpt-voice'), dict(candidates='parakeet-v3,parakeet-v3'),
                dict(variant='loud'), dict(feed='vad'), dict(second_pass='gpt-voice')):
        with pytest.raises(SystemExit):
            bm.run(args_for(db, key, tmp_path, **bad), loader=fake_loader)


def test_match_summary_selects_the_earlier_conversations(database, tmp_path):  # noqa: F811
    db, key = database
    earlier = {'conversations': [
        {'index': 7, 'bucket': 'two', 'audio_seconds': 40.0, 'words': {'phone_words': td.phone_words(td.CONVERSATIONS[2][3])}},
        {'index': 11, 'bucket': 'one', 'audio_seconds': 50.0, 'words': {'phone_words': td.phone_words(td.CONVERSATIONS[3][3])}}]}
    prev = tmp_path / 'summary.json'
    prev.write_text(json.dumps(earlier))
    out = tmp_path / 'out'
    out.mkdir()
    summary = bm.run(args_for(db, key, out, match_summary=prev, candidates='parakeet-v3'), loader=fake_loader)
    assert [r['index'] for r in summary['conversations']] == [7, 11]
    assert summary['selection']['mode'] == 'matched' and summary['selection']['phone_words_verified'] == 2


# ---------------------------------------------------------------- real speech: windows, clean-up, pieces


def known_script():
    with wave.open(str(FIXTURE.with_suffix('.wav'))) as w:
        assert w.getframerate() == SR and w.getnchannels() == 1
        return np.frombuffer(w.readframes(w.getnframes()), np.int16).astype(np.float32) / 32768


CLIP_SECONDS = 90         # the 87.9 s clip from 1 s on, silence around it


def clip_database(folder: Path) -> tuple[Path, Path, float]:
    """The known-script clip as one mirrored conversation whose one phone line holds its text, over the clip."""
    clip = known_script()
    x = np.zeros(CLIP_SECONDS * SR, np.float32)
    x[SR:SR + len(clip)] = clip
    folder.mkdir(parents=True, exist_ok=True)
    config = Config(data_dir=folder)
    migrate.migrate(config.database_path)
    cipher = mirror.ensure_key(config)
    conn = sqlite3.connect(config.database_path, isolation_level=None)
    conn.execute('INSERT INTO account(id, created_at) VALUES (?, 0)', (td.ACCOUNT,))
    ms = CLIP_SECONDS * 1000
    body = {'started_at': 1_700_000_000_000, 'ended_at': 1_700_000_000_000 + ms, 'title': 'x',
            'transcript_timing': 'clock',
            'lines': [{'idx': 0, 'start_ms': 1000, 'end_ms': 1000 + round(len(clip) / SR * 1000), 'speaker': 'Me',
                       'text': FIXTURE.with_suffix('.txt').read_text()}]}
    conn.execute('BEGIN IMMEDIATE')
    mirror.upsert(conn, config, td.ACCOUNT, mirror.payload(json.dumps(body).encode(), 'conv-clip'))
    meta = {'upload_id': '7a2e3d4c-5b6a-4f7e-9a8b-0c1d2e3f4a5b', 'content_type': 'audio/mp4', 'duration_ms': ms,
            'chunk_count': 1}
    conn.execute('INSERT INTO mirror_audio(account_id, conversation_id, upload_id, metadata) '
                 'VALUES (?, ?, ?, ?)',
                 (td.ACCOUNT, 'conv-clip', meta['upload_id'], mirror_audio._pack(cipher, meta)))
    conn.execute('INSERT INTO mirror_audio_chunks(account_id, conversation_id, idx, bounds, data) '
                 'VALUES (?, ?, ?, ?, ?)',
                 (td.ACCOUNT, 'conv-clip', 0, mirror_audio._pack(cipher, {'start_ms': 0, 'end_ms': ms}),
                  cipher.encrypt(td.m4a(x))))
    conn.execute('COMMIT')
    conn.execute('PRAGMA journal_mode = DELETE')
    conn.close()
    return config.database_path, config.mirror_key_path, len(clip) / SR


@pytest.fixture(scope='module')
def clip(tmp_path_factory):
    return clip_database(tmp_path_factory.mktemp('clip'))


class Recorder:
    def __init__(self):
        self.pieces = []

    def transcribe(self, samples):
        self.pieces.append(np.array(samples))
        return 'word'


def clip_run(clip, tmp_path, spec, settings):
    db, key, seconds = clip
    out = tmp_path / 'o'
    out.mkdir()
    bm.cm.private_dir(out / '.work')
    conn = bm.cm.open_readonly(db)
    cipher = bm.cm.load_key(key)
    chosen, _ = bm.cm.select(bm.cm.candidates(conn, cipher, td.ACCOUNT, 0, 10 ** 9), 1)
    work = bm.cm.extract(conn, cipher, td.ACCOUNT, chosen, out / '.work' / 'x.sqlite')
    conn.close()
    rec = Recorder()
    row = bm.transcribe_conversation(work, cipher, 1, CLIP_SECONDS * 1000, rec, spec,
                                     {'overlap_seconds': 2.0} | settings)
    decoded = np.concatenate(list(bm.cm.MirrorAudioSource(work, cipher, 1, CLIP_SECONDS * 1000).blocks()))
    work.close()
    return rec, row, seconds, decoded


def test_the_default_sends_fluidaudios_windows_of_the_phones_clean_audio(clip, tmp_path):
    rec, row, _, decoded = clip_run(clip, tmp_path, {'piece_seconds': 15.0}, {'variant': 'phone', 'feed': 'windows'})
    # The phone's batches (frontend.batches): 30 s at most, no 2 s gap in this clip, so three of 30 s. Windows and
    # seams stay inside a batch: three windows per batch, two seams each, never a window across a batch boundary.
    prepared = frontend.prepare_speech(decoded)
    batches = [(k * 30 * SR, (k + 1) * 30 * SR) for k in range(3)]
    assert frontend.batches(decoded) == batches and CLIP_SECONDS == 90
    plan = [(start + a, start + b) for start, end in batches
            for a, b in frontend.windows(end - start, SR, prepared[start:end])]
    assert [len(p) for p in rec.pieces] == [b - a for a, b in plan]
    assert all(a // (30 * SR) == (b - 1) // (30 * SR) for a, b in plan)
    assert row['pieces'] == 9 and row['seams'] == 6 and row['words'] == 9     # no VAD: every window sent
    x = np.zeros(CLIP_SECONDS * SR, np.float32)
    for (a, b), piece in zip(plan, rec.pieces, strict=True):
        # Check the actual model input after quiet-boundary alignment and per-span gain.
        np.testing.assert_array_equal(piece, prepared[a:b])
        x[a:b] = piece
    assert np.max(np.abs(x)) <= 10 ** (-1 / 20) + 1e-6                     # the phone's -1 dBFS ceiling
    assert np.allclose(x * 32768, np.round(x * 32768), atol=1e-3)           # 16-bit samples, as the phone's
    assert abs(np.mean(x)) < 1e-3                                           # the 80 Hz high-pass leaves no offset


@pytest.mark.parametrize('limit', [9.0, 15.0, 30.0])
def test_the_phones_span_is_fed_whole_in_pieces_cut_at_quiet_points(clip, tmp_path, limit):
    rec, row, seconds, _ = clip_run(clip, tmp_path, {'piece_seconds': limit}, {'variant': 'raw', 'feed': 'spans'})
    lengths = [len(p) / SR for p in rec.pieces]
    span = round(seconds, 3) + 2 * bm.pipeline.Config().speech_pad_seconds   # the line, padded as the worker pads
    assert math.isclose(sum(lengths), span, abs_tol=1e-3) and row['fed_seconds'] == round(span, 1)
    assert max(lengths) <= limit and row['longest_piece_seconds'] <= limit
    assert row['pieces'] == len(lengths) >= math.ceil(span / limit)
    level = [np.sqrt(np.mean(np.square(p, dtype=np.float64))) for p in rec.pieces]
    edges = [np.sqrt(np.mean(np.square(p[-SR // 20:], dtype=np.float64))) for p in rec.pieces[:-1]]
    assert all(e < 0.5 * np.median(level) for e in edges)       # every cut lands where it is quiet
    assert row['empty_pieces'] == 0 and row['words'] == len(lengths)


def test_chunk_plan_is_fluidaudios():
    n = 60 * SR
    plan = bm.chunk_plan(n, 15.0)
    assert plan[0] == (0, 239_360) and plan[1] == (207_360, 446_720)     # 14.96 s windows, 12.96 s stride
    assert plan[-1] == (n - 239_360, n) and all(b - a == 239_360 for a, b in plan)   # the last one end-aligned
    assert all(plan[i][1] - plan[i + 1][0] >= 32_000 for i in range(len(plan) - 1))  # at least 2 s overlap
    assert bm.chunk_plan(240_000, 15.0) == [(0, 240_000)] and bm.chunk_plan(10 * SR, 15.0) == [(0, 10 * SR)]
    assert bm.chunk_plan(4_799, 15.0) == []                               # under FluidAudio's 0.3 s
    moon = bm.chunk_plan(n, 9.0)
    assert moon[0] == (0, 143_360) and moon[1][0] == 143_360 - 32_000     # a shorter model: its own window
    assert bm.chunk_plan(n, 30.0) == plan                                 # a longer one gets the phone's
    native = bm.chunk_plan(n, 30.0, native=True)                          # unless asked: its own 29.92 s
    assert native[0] == (0, 478_720) and native[1][0] == 478_720 - 32_000 and native[-1][1] == n


def test_stitch_keeps_the_overlap_once():
    w = [f'w{i}' for i in range(40)]
    joined, matched = bm.stitch(w[:20], (20, 14.96), w[17:37], 14.96, 2.0)
    assert joined == w[:37] and matched
    noisy = w[16:18] + ['xx'] + w[19:37]                    # a word misheard in the overlap
    joined, matched = bm.stitch(w[:20], (20, 14.96), noisy, 14.96, 2.0)
    assert matched and joined[:17] == w[:17] and joined[-18:] == w[19:37] and len(joined) in (37, 38)
    a, b = [f'a{i}' for i in range(10)], [f'b{i}' for i in range(10)]
    assert bm.stitch(a, (10, 10.0), b, 10.0, 2.0) == (a[:9] + b[1:], False)     # no shared run: halves
    assert bm.stitch(a, (10, 10.0), [], 10.0, 2.0) == (a, False)
    assert bm.stitch([], (0, 10.0), b, 10.0, 2.0) == (b, False)
    joined, matched = bm.stitch(w[:20] + w[:3], (3, 14.96), w[1:10], 14.96, 2.0)   # only the last window's tail
    assert joined == w[:20] + w[:10] and matched


def test_cgroup_peak_is_sampled_while_a_model_runs(tmp_path, monkeypatch):
    current = tmp_path / 'memory.current'
    current.write_text(str(100 * bm.memory.MB))
    monkeypatch.setattr(bm.CgroupPeak, 'PATHS', (str(current),))
    monkeypatch.setenv('RECAP_WORKER_IN_CONTAINER', '1')
    with bm.CgroupPeak() as cg:
        current.write_text(str(300 * bm.memory.MB))
        time.sleep(0.2)
        current.write_text(str(200 * bm.memory.MB))
        time.sleep(0.1)
    assert cg.report() == {'cgroup_before_mb': 100, 'cgroup_peak_mb': 300}
    monkeypatch.delenv('RECAP_WORKER_IN_CONTAINER')
    with bm.CgroupPeak() as cg:
        pass
    assert cg.report() == {'cgroup_before_mb': None, 'cgroup_peak_mb': None}


# ---------------------------------------------------------------- small parts


def test_speed_rules():
    assert not bm.should_stop(500, 400, 1.0)                     # under 10 min fed: never judged
    assert bm.should_stop(700, 600, 1.0) and not bm.should_stop(590, 600, 1.0)
    assert not bm.should_stop(10_000, 600, 0)
    result = {'rows': {1: {'audio_seconds': 100.0, 'fed_seconds': 60.0, 'infer_seconds': 36.0, 'pieces': 4,
                           'empty_pieces': 1, 'empty_piece_seconds': 15.0, 'phone_words': 100, 'words': 90,
                           'edits': 19, 'word_difference_rate': 0.2, 'longest_piece_seconds': 15.0,
                           'other_seconds': 1.0}}}
    t = bm.candidate_totals('x', result, None)
    assert t['rtf'] == 0.6 and t['too_slow_for_daily_use'] is True and t['rtf_of_recording'] == 0.36
    assert t['empty_piece_share'] == 0.25 and t['empty_seconds_share'] == 0.25 and t['word_difference_rate'] == 0.2


def test_every_candidate_has_a_runtime_and_a_fetch_pin():
    assert list(bm.CANDIDATES)[0] == bm.BASELINE and bm.CANDIDATES[bm.BASELINE]['root'] == 'models'
    for name, spec in bm.CANDIDATES.items():
        assert spec['kind'] in bm.MODULES and spec['piece_seconds'] > 0
        if spec['root'] == 'models':
            assert name.startswith(bm.BASELINE) and spec['folder'] == bm.models.LAYOUT['asr'][0]
        else:
            pin = fb.MODELS[name]
            assert set(spec['files'].values()) <= fb.members(pin)
            assert ('sha256' in pin and 'url' in pin) or (set(pin['hashes']) >= set(spec['files'].values())
                                                          and len(pin['revision']) == 40)


def manifest(root, entries):
    root.mkdir(parents=True, exist_ok=True)
    (root / 'manifest.json').write_text(json.dumps({'models': entries}))


def test_verify_files(tmp_path):
    spec = dict(bm.CANDIDATES['parakeet-v2'])
    folder = tmp_path / 'b' / spec['folder']
    folder.mkdir(parents=True)
    hashes = {}
    for f in spec['files'].values():
        (folder / f).write_bytes(f.encode())
        hashes[f] = bm.models.sha256(folder / f)
    roots = {'models': tmp_path / 'm', 'bakeoff': tmp_path / 'b'}
    with pytest.raises(SystemExit, match='manifest.json missing'):
        bm.verify_files('parakeet-v2', spec, roots)
    manifest(tmp_path / 'b', {'parakeet-v2': {'files': hashes}})
    stamp = bm.verify_files('parakeet-v2', spec, roots)
    assert stamp['sha256'] == hashes['encoder.int8.onnx'] and stamp['file'].endswith('encoder.int8.onnx')
    (folder / 'tokens.txt').write_bytes(b'changed')
    with pytest.raises(SystemExit, match='does not match'):
        bm.verify_files('parakeet-v2', spec, roots)
    bm.verify_files('parakeet-v2', spec, roots, verify=False)
    (folder / 'tokens.txt').unlink()
    with pytest.raises(SystemExit, match='missing'):
        bm.verify_files('parakeet-v2', spec, roots, verify=False)


# ---------------------------------------------------------------- fetch_bakeoff_models, against local files


def sha(path):
    return bm.models.sha256(path)


def test_fetch_checks_every_hash_and_installs_flat(tmp_path, monkeypatch):
    src = tmp_path / 'src'
    (src / 'pkg' / 'tokenizer').mkdir(parents=True)
    for name in ('encoder.int8.onnx', 'README.md'):
        (src / 'pkg' / name).write_bytes(name.encode() * 10)
    (src / 'pkg' / 'tokenizer' / 'vocab.json').write_bytes(b'{}')
    archive = src / 'pkg.tar.bz2'
    with tarfile.open(archive, 'w:bz2') as tar:
        tar.add(src / 'pkg', arcname='pkg')
    (src / 'hf').mkdir()
    (src / 'hf' / 'model.bin').write_bytes(b'weights')
    test_models = {
        'archive-model': {'name': 'a', 'license': 'MIT', 'kind': 'sherpa_transducer', 'folder': 'a',
                          'url': f'{fb.SHERPA}/pkg.tar.bz2', 'sha256': sha(archive),
                          'members': {'encoder.int8.onnx', 'vocab.json'},
                          'files': {'encoder': 'encoder.int8.onnx', 'vocab': 'vocab.json'}},
        'hf-model': {'name': 'h', 'license': 'MIT', 'kind': 'faster_whisper', 'folder': 'h', 'repo': 'o/r',
                     'revision': '0' * 40, 'hashes': {'model.bin': sha(src / 'hf' / 'model.bin')},
                     'files': {'model': 'model.bin'}}}
    monkeypatch.setattr(fb, 'MODELS', test_models)
    seen = []

    def local(url, dest, expected):
        seen.append(url)
        path = src / 'pkg.tar.bz2' if url.startswith(fb.SHERPA) else src / 'hf' / url.rsplit('/', 1)[1]
        fb.fm.download('file://' + str(path), dest, expected)       # the production download and its hash check

    root = tmp_path / 'models'
    assert fb.main([str(root)], download=local) == 0
    assert seen[1] == f'{fb.HF}/o/r/resolve/{"0" * 40}/model.bin'
    assert sorted(p.name for p in (root / 'a').iterdir()) == ['encoder.int8.onnx', 'vocab.json']   # flat, README left
    entries = json.loads((root / 'manifest.json').read_text())['models']
    assert entries['archive-model']['files']['vocab.json'] == sha(src / 'pkg' / 'tokenizer' / 'vocab.json')
    assert entries['hf-model']['revision'] == '0' * 40 and entries['hf-model']['kind'] == 'faster_whisper'
    test_models['hf-model']['hashes']['model.bin'] = '1' * 64
    (root / 'h' / 'model.bin').write_bytes(b'kept')
    with pytest.raises(SystemExit, match='does not match'):
        fb.main([str(root), '--only', 'hf-model'], download=local)
    assert (root / 'h' / 'model.bin').read_bytes() == b'kept'           # nothing replaced on a mismatch
    with pytest.raises(SystemExit, match='unknown model'):
        fb.main([str(root), '--only', 'nope'], download=local)
    assert not list(root.glob('.fetch-*'))


def test_fetch_pins_are_complete():
    for spec in fb.MODELS.values():
        assert spec['license'] and spec['kind'] in bm.MODULES and spec['download_bytes'] > 0
        if 'url' in spec:
            assert spec['url'].startswith(fb.SHERPA + '/') and len(spec['sha256']) == 64
        else:
            assert all(len(h) == 64 for h in spec['hashes'].values()) and len(spec['revision']) == 40


def test_parakeet_v2_download_uses_the_production_file_pins(tmp_path):
    def pinned_source(url, dest, expected):
        name = url.rsplit('/', 1)[1]
        assert url == ('https://huggingface.co/csukuangfj/sherpa-onnx-nemo-parakeet-tdt-0.6b-v2-int8'
                       f'/resolve/84b478d541cdbf0c296a7ab5f1e20a6f8f998114/{name}')
        assert expected == bm.models.PINNED_FILES['asr-v2'][name]
        dest.write_bytes(name.encode())

    root = tmp_path / 'bakeoff'
    assert fb.main([str(root), '--only', 'parakeet-v2'], download=pinned_source) == 0
    folder = root / 'parakeet-tdt-0.6b-v2-int8'
    assert {file.name for file in folder.iterdir()} == set(bm.models.PINNED_FILES['asr-v2'])


@pytest.mark.parametrize(('model', 'revision'), [
    ('parakeet-ultra', '402e1190ce85b9793118ee223db21fb0d12f52db'),
    ('canary-1b-v2', '7a5091cce4a32c051058999c6316c2376f81bd08'),
])
def test_bakeoff_installs_each_pinned_model_file_from_the_recovered_revision(tmp_path, model, revision):
    root = tmp_path / 'bakeoff'

    def pinned_source(url, dest, expected):
        assert url.startswith('https://huggingface.co/') and f'/resolve/{revision}/' in url
        assert len(expected) == 64
        dest.write_bytes(url.rsplit('/', 1)[1].encode())

    assert fb.main([str(root), '--only', model], download=pinned_source) == 0
    stamp = json.loads((root / 'manifest.json').read_text())['models'][model]
    assert stamp['revision'] == revision
    for name in bm.CANDIDATES[model]['files'].values():
        assert (root / stamp['folder'] / name).read_bytes() == name.encode()


def test_the_worker_front_end_is_used_when_it_is_there(monkeypatch):
    assert bm.front_end_source() == ('recap_worker.frontend' if bm._frontend else 'bakeoff_mirror (local fallback)')
    calls = []
    seen = []

    class Frontend:
        @staticmethod
        def prepare_speech(x):
            calls.append(len(x))
            return x * 0.5

        @staticmethod
        def windows(n, sr, samples=None):
            seen.append(samples)
            return [(0.0, 14.96), (12.96, n / sr)]             # in seconds: converted to samples

    monkeypatch.setattr(bm, '_frontend', Frontend)
    x = np.full(20 * SR, 0.2, np.float32)
    assert np.allclose(bm.front_end(x, 'phone'), 0.1) and calls == [20 * SR]
    assert np.allclose(bm.front_end(x, 'raw'), x)                       # only the phone variant is its
    assert bm.feed_windows(20 * SR, 15.0) == [(0, 239_360), (207_360, 20 * SR)]
    assert seen == [None]
    assert bm.feed_windows(20 * SR, 15.0, samples=x) == [(0, 239_360), (207_360, 20 * SR)]
    assert seen[-1] is x                                                # the prepared batch reaches the planner
    assert bm.feed_windows(20 * SR, 9.0) == bm.chunk_plan(20 * SR, 9.0)            # shorter models: local plan
    assert bm.feed_windows(60 * SR, 30.0, native=True) == bm.chunk_plan(60 * SR, 30.0, native=True)
    assert bm.front_end_source() == 'recap_worker.frontend'


def test_the_mirror_source_refuses_to_start_without_pyav(monkeypatch):
    real = bm.cm.importlib.util.find_spec
    monkeypatch.setattr(bm.cm.importlib.util, 'find_spec', lambda name, *a: None if name == 'av' else real(name, *a))
    with pytest.raises(RuntimeError, match='PyAV'):
        bm.cm.MirrorAudioSource(None, None, 1, 1000)
