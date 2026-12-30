"""worker/compare_mirror.py against a synthetic mirror database built with the server's own migrations and sealing.

The database is made by `recap_server.migrate`, conversations go in through `mirror.payload` + `mirror.upsert`, and
audio rows are sealed with `mirror_audio._pack` / `Fernet.encrypt` exactly as the routes store them. The audio is
tones (one pitch per speaker) in AAC M4A chunks; stand-in models hear the tones, so the whole run is exercised
without the real models. Every transcript word, name and title below is a made-up word, so a leak is findable.
"""
import argparse
import hashlib
import io
import itertools
import json
import os
import re
import sqlite3
import stat
import subprocess
import sys
from pathlib import Path

import numpy as np
import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / 'server'))

import compare_mirror as cm  # noqa: E402
from recap_server import migrate, mirror, mirror_audio  # noqa: E402
from recap_server.config import Config  # noqa: E402
from recap_worker import pipeline  # noqa: E402
from recap_worker.models import Token  # noqa: E402
from recap_worker.result import FINGERPRINT_SIZE, ModelStamp  # noqa: E402

av = pytest.importorskip('av')

SR = 16_000
ACCOUNT = '0b6c2f1e-1111-4a2b-9c3d-aaaaaaaaaaaa'
OTHER = '0b6c2f1e-2222-4a2b-9c3d-bbbbbbbbbbbb'
FREQS = {'A': 300.0, 'B': 1200.0, 'C': 2600.0}
WORDS = {'A': 'zephyrquill', 'B': 'marblefinch', 'C': 'corvantile'}
PHONE_ONLY = 'obsidianlark'           # said only in the phone's transcript
LABELS = {'A': 'Me', 'B': 'Quintessaro', 'C': 'Speaker 3'}
TITLE = 'Velvetmorrow gathering'
CHUNK_S = 10
# (conversation id, account, start ms, script [(speaker, start s, end s)], audio: 'full' | 'none' | 'incomplete')
CONVERSATIONS = [
    ('conv-solo-yarrowmint', ACCOUNT, 1_700_000_000_000, [('A', 1, 12), ('A', 14, 28)], 'full'),
    ('conv-pair-thistlebrook', ACCOUNT, 1_700_000_100_000, [('A', 1, 9), ('B', 10, 19), ('A', 20, 28)], 'full'),
    ('conv-trio-quillhaven', ACCOUNT, 1_700_000_200_000,
     [('A', 1, 8), ('B', 9, 16), ('C', 17, 24), ('B', 25, 29)], 'full'),
    ('conv-noaudio-ferncliff', ACCOUNT, 1_700_000_300_000, [('A', 1, 9), ('B', 10, 19)], 'none'),
    ('conv-partial-moorgate', ACCOUNT, 1_700_000_400_000, [('A', 1, 9), ('B', 10, 19)], 'incomplete'),
    ('conv-other-lanternhill', OTHER, 1_700_000_500_000, [('A', 1, 9), ('B', 10, 19)], 'full'),
]
DURATION_S = 30
# Everything that must never reach the summary ('Me', the owner's generic label, is not a name).
SECRETS = [*WORDS.values(), PHONE_ONLY, LABELS['B'], LABELS['C'], *TITLE.split(), *(c[0] for c in CONVERSATIONS),
           ACCOUNT, OTHER]


def leaked(text):
    return [s for s in SECRETS if re.search(r'(?<![a-z0-9])' + re.escape(s.lower()) + r'(?![a-z0-9])', text.lower())]


def tone(script, seconds):
    x = np.zeros(seconds * SR, dtype=np.float32)
    for spk, s, e in script:
        t = np.arange((e - s) * SR) / SR
        x[s * SR:e * SR] = 0.3 * np.sin(2 * np.pi * FREQS[spk] * t)
    return x


def m4a(samples):
    """AAC-LC 16 kHz mono in MP4, as MirrorAudio.swift writes (here through FFmpeg's encoder)."""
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


def phone_document(script, started):
    lines = []
    for i, (spk, s, e) in enumerate(script):
        words = [WORDS[spk].capitalize()] + [WORDS[spk]] * (e - s - 1)
        if i == 1:
            words.append(PHONE_ONLY)
        lines.append({'idx': i, 'start_ms': s * 1000, 'end_ms': e * 1000, 'speaker': LABELS[spk],
                      'text': ', '.join(words) + '.'})
    return {'started_at': started, 'ended_at': started + DURATION_S * 1000, 'title': TITLE, 'gist': TITLE,
            'transcript_timing': 'clock', 'lines': lines,
            'people': [{'id': 'p1', 'name': LABELS['B']}]}


def build_db(folder: Path) -> tuple[Path, Path]:
    config = Config(data_dir=folder)
    migrate.migrate(config.database_path)
    cipher = mirror.ensure_key(config)
    conn = sqlite3.connect(config.database_path, isolation_level=None)
    conn.execute('PRAGMA journal_mode = WAL')
    for account in (ACCOUNT, OTHER):
        conn.execute('INSERT INTO account(id, created_at) VALUES (?, 0)', (account,))
    for cid, account, started, script, audio in CONVERSATIONS:
        conn.execute('BEGIN IMMEDIATE')
        mirror.upsert(conn, config, account, mirror.payload(json.dumps(phone_document(script, started)).encode(), cid))
        if audio != 'none':
            x = tone(script, DURATION_S)
            count = DURATION_S // CHUNK_S
            meta = {'upload_id': '6f1d2c3b-4a59-4e6f-8a7b-9c0d1e2f3a4b', 'content_type': 'audio/mp4',
                    'duration_ms': DURATION_S * 1000, 'chunk_count': count}
            conn.execute('INSERT INTO mirror_audio(account_id, conversation_id, upload_id, metadata) '
                         'VALUES (?, ?, ?, ?)',
                         (account, cid, meta['upload_id'], mirror_audio._pack(cipher, meta)))
            for i in range(count - (1 if audio == 'incomplete' else 0)):
                bounds = {'start_ms': i * CHUNK_S * 1000, 'end_ms': (i + 1) * CHUNK_S * 1000}
                data = m4a(x[i * CHUNK_S * SR:(i + 1) * CHUNK_S * SR])
                conn.execute('INSERT INTO mirror_audio_chunks(account_id, conversation_id, idx, bounds, data) '
                             'VALUES (?, ?, ?, ?, ?)',
                             (account, cid, i, mirror_audio._pack(cipher, bounds), cipher.encrypt(data)))
        conn.execute('COMMIT')
    conn.close()
    return config.database_path, config.mirror_key_path


def which(x):
    if len(x) == 0 or np.sqrt(np.mean(x ** 2)) < 0.05:
        return None
    f = np.fft.rfftfreq(len(x), 1 / SR)[int(np.argmax(np.abs(np.fft.rfft(x))))]
    return min(FREQS, key=lambda k: abs(FREQS[k] - f))


def first_tone(samples, frame=SR // 50):
    """Where the first tone starts. A real model hears no word in the padding before speech, so the stand-ins
    count their one word per second from here, not from wherever the worker started the piece."""
    for i in range(0, len(samples) - frame + 1, frame):
        if which(samples[i:i + frame]):
            return i
    return len(samples)


class FakeSpeech:
    stamps = {'asr': ModelStamp('fake-asr', 'asr.onnx', '0' * 64)}

    def speech_regions(self, samples):
        out, step = [], SR // 2
        for i in range(0, len(samples) - step + 1, step):
            if which(samples[i:i + step]):
                s, e = i / SR, (i + step) / SR
                out[-1:] = [(out[-1][0], e)] if out and abs(out[-1][1] - s) < 1e-9 else out[-1:] + [(s, e)]
        return out

    def transcribe(self, samples):
        out = []
        for i in range(first_tone(samples), len(samples) - SR // 2 + 1, SR):
            lab = which(samples[i:i + SR // 2])
            if lab:
                out.append(Token(' ' + WORDS[lab], i / SR, 0.5))
        return out

    def close(self):
        pass


class FakeVoice:
    stamps = {'embedding': ModelStamp('fake-emb', 'emb.onnx', '1' * 64)}

    def __init__(self):
        rng = np.random.default_rng(7)
        self.base = {k: rng.normal(size=FINGERPRINT_SIZE) for k in FREQS}

    def turns(self, samples):
        step, local, out = SR // 2, {}, []
        for n, i in enumerate(range(0, len(samples) - step + 1, step)):
            lab = which(samples[i:i + step])
            if lab is None:
                continue
            spk = local.setdefault(lab, len(local))
            s, e = n * 0.5, (n + 1) * 0.5
            if out and out[-1][2] == spk and abs(out[-1][1] - s) < 1e-9:
                out[-1] = (out[-1][0], e, spk)
            else:
                out.append((s, e, spk))
        return out

    def embed(self, samples):
        return self.base[which(samples)].astype(np.float32)

    def close(self):
        pass


def fake_loaders(first):
    return pipeline.Loaders(speech=FakeSpeech, voice=FakeVoice)


def digest(path: Path) -> dict[str, str]:
    """The database file, its WAL and its WAL index (-shm), byte for byte."""
    return {p.name: hashlib.sha256(p.read_bytes()).hexdigest() for p in sorted(path.parent.glob(path.name + '*'))}


SERVER_STAND_IN = '''
import sqlite3, sys
conn = sqlite3.connect(sys.argv[1], isolation_level=None)
conn.execute('PRAGMA journal_mode = WAL')
conn.execute('SELECT count(*) FROM account').fetchone()
print('open', flush=True)
sys.stdin.read()
conn.close()
'''


@pytest.fixture(scope='module')
def database(tmp_path_factory):
    """The synthetic database, held open in WAL mode by another process, as the live server holds it."""
    folder = tmp_path_factory.mktemp('data')
    db, key = build_db(folder)
    server = subprocess.Popen([sys.executable, '-c', SERVER_STAND_IN, str(db)], stdin=subprocess.PIPE,
                              stdout=subprocess.PIPE, text=True)
    assert server.stdout.readline().strip() == 'open'
    assert sorted(p.name for p in folder.iterdir()) == ['mirror.key', db.name, db.name + '-shm', db.name + '-wal']
    yield db, key
    server.stdin.close()
    server.wait(timeout=10)


def args_for(db, key, out, **changes):
    values = dict(db=db, key=key, account=ACCOUNT, models=Path('/nonexistent'), out=out, count=6, min_minutes=0.1,
                  max_minutes=90.0, threads=2, nice=0, no_verify=True, private_detail=None)
    values.update(changes)
    return argparse.Namespace(**values)


@pytest.fixture(scope='module')
def run_result(database, tmp_path_factory):
    db, key = database
    out = tmp_path_factory.mktemp('out')
    before = digest(db)
    summary = cm.run(args_for(db, key, out), loaders_for=fake_loaders)
    return summary, out, before, digest(db)


# ---------------------------------------------------------------- the whole run


def test_selects_only_this_account_and_says_which_buckets_are_short(run_result):
    summary, *_ = run_result
    sel = summary['selection']
    assert sel['mirrored_conversations'] == 5              # the other account's conversation is never read
    assert sel['not_eligible'] == {'audio_incomplete': 1, 'no_audio': 1}
    assert sel['selected'] == {'one': 1, 'two': 1, 'three_plus': 1}
    assert sel['short_buckets'] == {'one': 1, 'two': 1, 'three_plus': 1}
    assert [r['bucket'] for r in summary['conversations']] == ['three_plus', 'two', 'one']   # newest first
    assert [r['index'] for r in summary['conversations']] == [1, 2, 3]


def test_compares_words_speakers_and_time(run_result):
    summary, *_ = run_result
    rows = {r['bucket']: r for r in summary['conversations']}
    assert all('error' not in r for r in rows.values())
    for r in rows.values():
        assert r['audio_seconds'] == DURATION_S
        assert r['audio']['chunks'] == 3 and r['audio']['undecodable_chunks'] == 0
        # the phone says one extra word in its second line; otherwise the same words
        assert r['words']['edits'] <= 3 + (1 if r['bucket'] != 'one' else 1)
        assert r['words']['word_difference_rate'] < 0.1
        assert r['coverage']['phone_covered_share'] > 0.7 and r['coverage']['server_covered_share'] > 0.6
        assert r['speakers']['agreement'] > 0.9
        assert r['names'] == {'status': 'skipped', 'reason': 'no_phone_voice_vectors'}
        assert r['time']['total']['seconds'] > 0
    assert rows['one']['speakers']['phone_speakers'] == 1 and rows['one']['speakers']['server_speakers'] == 1
    assert rows['two']['speakers']['server_speakers'] == 2
    assert rows['three_plus']['speakers']['phone_speakers'] == 3 and rows['three_plus']['speakers']['server_speakers'] == 3
    assert rows['three_plus']['phone_naming']['named_speakers'] == 1
    assert rows['three_plus']['phone_naming']['placeholder_speakers'] == 1
    assert summary['totals']['conversations'] == 3 and summary['totals']['failed'] == 0


def test_output_holds_no_transcript_text_names_titles_or_ids(run_result):
    _, out, *_ = run_result
    files = sorted(p.name for p in out.iterdir())
    assert files == ['summary.json', 'summary.txt']        # the database copy is gone
    for name in files:
        assert leaked((out / name).read_text()) == [], name


def test_live_database_is_unchanged_and_never_written(run_result, database):
    _, _, before, after = run_result
    assert before == after and len(after) == 3     # not even the -shm read marks changed
    conn = cm.open_readonly(database[0])
    try:
        with pytest.raises(sqlite3.OperationalError):
            conn.execute('CREATE TABLE intruder (x)')
        with pytest.raises(sqlite3.OperationalError):
            conn.execute("DELETE FROM account")
    finally:
        conn.close()


def test_readonly_open_never_creates_a_database_or_its_wal(tmp_path):
    with pytest.raises(FileNotFoundError):
        cm.open_readonly(tmp_path / 'missing.sqlite')
    assert not (tmp_path / 'missing.sqlite').exists()
    path = tmp_path / 'closed.sqlite'                     # a WAL database nobody holds open: no -wal, no -shm
    conn = sqlite3.connect(path)
    conn.execute('PRAGMA journal_mode = WAL')
    conn.execute('CREATE TABLE t (x)')
    conn.close()
    assert sorted(p.name for p in tmp_path.iterdir()) == ['closed.sqlite']
    with pytest.raises(SystemExit):
        cm.open_readonly(path)
    assert sorted(p.name for p in tmp_path.iterdir()) == ['closed.sqlite']


def test_account_is_required_and_checked(database, tmp_path):
    db, key = database
    with pytest.raises(SystemExit):
        cm.run(args_for(db, key, tmp_path, account='all'), loaders_for=fake_loaders)
    with pytest.raises(SystemExit):
        cm.run(args_for(db, key, tmp_path, account='0b6c2f1e-3333-4a2b-9c3d-cccccccccccc'), loaders_for=fake_loaders)
    with pytest.raises(SystemExit):
        cm.main(['run', '--db', str(db), '--key', str(key), '--out', str(tmp_path)])   # no --account
    assert list(tmp_path.iterdir()) == []


def test_private_detail_is_a_separate_0700_folder(database, tmp_path):
    db, key = database
    out, detail = tmp_path / 'out', tmp_path / 'private'
    out.mkdir()
    cm.run(args_for(db, key, out, count=1, private_detail=detail), loaders_for=fake_loaders)
    assert stat.S_IMODE(detail.stat().st_mode) == 0o700
    files = list(detail.iterdir())
    assert len(files) == 1 and stat.S_IMODE(files[0].stat().st_mode) == 0o600
    assert WORDS['A'] in files[0].read_text()                 # the diff is the point of that folder...
    assert leaked((out / 'summary.json').read_text()) == []  # ...and still nothing reaches the summary
    with pytest.raises(SystemExit):
        cm.run(args_for(db, key, out, private_detail=out), loaders_for=fake_loaders)


def test_accounts_lists_ids_and_counts_only(database, capsys):
    cm.main(['accounts', '--db', str(database[0])])
    text = capsys.readouterr().out
    assert ACCOUNT in text and OTHER in text
    assert 'mirrored 5' in text and 'with audio 4' in text
    assert set(leaked(text)) == {ACCOUNT, OTHER}


def test_check_numbers_only_refuses_a_stray_string():
    cm.check_numbers_only({'bucket': 'two', 'words': {'edits': 3}, 'error': 'ValueError'})
    with pytest.raises(ValueError):
        cm.check_numbers_only({'conversations': [{'words': {'sample': WORDS['A']}}]})


# ---------------------------------------------------------------- decoding the mirror's audio


def chunk_rows(x, bounds_ms, cipher, skip=(), corrupt=()):
    work = sqlite3.connect(':memory:')
    for statement in cm.WORK_SCHEMA:
        work.execute(statement)
    for i, (s, e) in enumerate(bounds_ms):
        if i in skip:
            continue
        data = b'not an m4a' if i in corrupt else m4a(x[s * SR // 1000:e * SR // 1000])
        work.execute('INSERT INTO chunk VALUES (1, ?, ?, ?)',
                     (i, mirror_audio._pack(cipher, {'start_ms': s, 'end_ms': e}), cipher.encrypt(data)))
    return work


def timeline(source):
    return np.concatenate(list(source.blocks()))


def test_chunks_land_on_the_conversation_clock(tmp_path):
    cipher = mirror.ensure_key(Config(data_dir=tmp_path))
    x = tone([('A', 2, 5), ('B', 12, 16), ('A', 23, 27)], 30)
    work = chunk_rows(x, [(0, 10_000), (10_000, 20_000), (20_000, 30_000)], cipher)
    source = cm.MirrorAudioSource(work, cipher, 1, 30_000)
    y = timeline(source)
    assert len(y) == 30 * SR and source.info.duration_seconds == 30
    assert source.info.format == 'mirror:aac'
    for spk, s, e in [('A', 2, 5), ('B', 12, 16), ('A', 23, 27)]:
        assert which(y[int((s + 0.2) * SR):int((e - 0.2) * SR)]) == spk
    onset = np.argmax(np.abs(y[int(1.5 * SR):]) > 0.1) / SR + 1.5
    assert abs(onset - 2.0) < 0.02           # FFmpeg's 1,024-sample priming came off the front, not the end
    assert source.stats.priming_trimmed == 3 and source.stats.gap_seconds == 0


def test_missing_and_damaged_chunks_become_silence_in_place(tmp_path):
    cipher = mirror.ensure_key(Config(data_dir=tmp_path))
    x = tone([('A', 1, 9), ('B', 11, 19), ('A', 21, 29), ('B', 31, 39)], 40)
    bounds = [(0, 10_000), (10_000, 20_000), (20_000, 30_000), (30_000, 40_000)]
    work = chunk_rows(x, bounds, cipher, skip={1}, corrupt={2})
    source = cm.MirrorAudioSource(work, cipher, 1, 45_000)    # metadata says 45 s: the tail is silence too
    y = timeline(source)
    assert len(y) == 45 * SR
    assert which(y[2 * SR:8 * SR]) == 'A'
    assert which(y[11 * SR:19 * SR]) is None and which(y[21 * SR:29 * SR]) is None
    assert which(y[32 * SR:38 * SR]) == 'B'                    # later audio did not shift earlier
    assert source.stats.gap_seconds == pytest.approx(15.0)
    assert source.stats.undecodable_chunks == 1 and source.stats.chunks == 3


def test_fit_splits_priming_from_padding():
    x = np.arange(10_000, dtype=np.float32)
    y, padded, trimmed = cm.fit(np.concatenate([np.zeros(2112, np.float32), x, np.zeros(500, np.float32)]), 10_000, 'aac')
    assert trimmed and not padded and np.array_equal(y, x)
    y, _, trimmed = cm.fit(np.concatenate([x, np.zeros(700, np.float32)]), 10_000, 'aac')
    assert not trimmed and np.array_equal(y, x)
    y, padded, _ = cm.fit(x[:9_000], 10_000, 'aac')
    assert padded == 1_000 and len(y) == 10_000


# ---------------------------------------------------------------- the comparison math


def test_normalize_words():
    assert cm.normalize_words("It's 25%, the 3rd one—OK?") == ['its', 'twenty', 'five', 'percent', 'the', 'third',
                                                               'one', 'ok']
    assert cm.normalize_words('1,000 and 3.5') == ['one', 'thousand', 'and', 'three', 'point', 'five']
    assert cm.normalize_words('twenty-five') == cm.normalize_words('25')
    assert cm.normalize_words('2,400,017') == ['two', 'million', 'four', 'hundred', 'thousand', 'seventeen']
    assert cm.normalize_words('the 21st, 12th') == ['the', 'twenty', 'first', 'twelfth']


def slow_distance(a, b):
    prev = list(range(len(b) + 1))
    for i, x in enumerate(a, 1):
        cur = [i] + [0] * len(b)
        for j, y in enumerate(b, 1):
            cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (x != y))
        prev = cur
    return prev[-1]


def test_edit_distance_matches_the_textbook_one():
    rng = np.random.default_rng(1)
    for _ in range(200):
        a = list(rng.choice(list('abcd'), size=rng.integers(0, 12)))
        b = list(rng.choice(list('abcd'), size=rng.integers(0, 12)))
        assert cm.edit_distance(a, b) == slow_distance(a, b) == cm.edit_distance(b, a)


def test_word_metrics_report_agreement_both_ways():
    m = cm.word_metrics('one two three four', 'one too three four five', 60.0)
    assert m['edits'] == 2 and m['phone_words'] == 4 and m['server_words'] == 5
    assert m['word_difference_rate'] == round(2 / 4.5, 4) and m['edits_per_phone_word'] == 0.5
    assert m['phone_wpm'] == 4.0 and m['server_wpm'] == 5.0


def test_assignment_is_optimal():
    rng = np.random.default_rng(2)
    for _ in range(100):
        rows, cols = int(rng.integers(1, 6)), int(rng.integers(1, 6))
        score = rng.integers(0, 20, size=(rows, cols)).astype(float)
        pairs = cm.assignment(score)
        assert len({i for i, _ in pairs}) == len(pairs) == len({j for _, j in pairs}) == min(rows, cols)
        if rows <= cols:
            best = max(sum(score[i, j] for i, j in zip(range(rows), perm)) for perm in itertools.permutations(range(cols), rows))
        else:
            best = max(sum(score[i, j] for i, j in zip(perm, range(cols))) for perm in itertools.permutations(range(rows), cols))
        assert sum(score[i, j] for i, j in pairs) == best


def test_speaker_split_and_merge():
    phone = [(0, 10, 'Me'), (10, 20, 'Ann')]
    split = [(0, 10, 'S1'), (10, 15, 'S2'), (15, 20, 'S3')]
    m, mapping = cm.speaker_metrics(phone, split, 20)
    assert m['agreement'] == 0.75 and m['agreement_splits_forgiven'] == 1.0
    assert m['splits'] == 1 and m['merges'] == 0 and m['unmapped_server_speakers'] == 1
    assert mapping['S1'] == 'Me' and mapping.get('S2', mapping.get('S3')) == 'Ann'
    merged = [(0, 20, 'S1')]
    m, mapping = cm.speaker_metrics(phone, merged, 20)
    assert m['agreement'] == 0.5 and m['merges'] == 1 and m['splits'] == 0
    assert m['phone_speakers'] == 2 and m['server_speakers'] == 1


def test_speaker_agreement_counts_only_time_both_sides_label():
    phone = [(0, 10, 'Me'), (10, 20, None)]
    server = [(5, 20, 'S1')]
    m, _ = cm.speaker_metrics(phone, server, 30)
    assert m['compared_seconds'] == 5.0 and m['agreement'] == 1.0


def test_coverage_shows_who_missed_speech():
    c = cm.coverage([(0, 10), (20, 30)], [(0, 10), (10, 15)], 40, server_vad_seconds=12)
    assert c['phone_covered_share'] == 0.5 and c['server_covered_share'] == 0.375
    assert (c['both_seconds'], c['phone_only_seconds'], c['server_only_seconds']) == (10.0, 10.0, 5.0)
    assert c['server_vad_share'] == 0.3


def test_naming_agreement():
    mapping = {'S1': 'Me', 'S2': 'Ann', 'S3': 'Speaker 3', 'S4': 'Bob', 'S5': 'Voice 2', 'S6': 'Cy'}
    suggestions = {'S1': 'Me', 'S2': None, 'S3': None, 'S4': 'Ann', 'S5': 'Ann', 'S6': 'Cy'}
    assert cm.naming_agreement(mapping, suggestions) == {
        'compared': 6, 'same_name': 2, 'both_unnamed': 1, 'server_none_phone_named': 1,
        'server_named_phone_unnamed': 1, 'different_name': 1}


def test_suggest_names_uses_the_phones_rule():
    rng = np.random.default_rng(5)
    ann, bob = rng.normal(size=256), rng.normal(size=256)
    near_ann = ann + 0.1 * rng.normal(size=256)
    between = ann + bob
    assert cm.suggest_names({'S1': near_ann, 'S2': between}, {'Ann': ann, 'Bob': bob}) == {'S1': 'Ann', 'S2': None}


def test_selection_spreads_across_buckets_by_recency():
    cands = [cm.Candidate(f'c{i}', started_at=i, phone_speakers=s, bucket=cm.bucket_for(s))
             for i, s in enumerate([1, 1, 1, 1, 2, 2, 3, 1, 1, 2])]
    cands.append(cm.Candidate('old-noaudio', started_at=99, reason='no_audio'))
    chosen, report = cm.select(cands, 6)
    assert report['quota'] == {'one': 2, 'two': 2, 'three_plus': 2}
    assert report['short_buckets'] == {'three_plus': 1}
    assert [c.conversation_id for c in chosen] == ['c9', 'c8', 'c7', 'c6', 'c5', 'c4']
    assert report['selected'] == {'one': 2, 'two': 3, 'three_plus': 1}   # the short bucket filled by recency
    assert report['not_eligible'] == {'no_audio': 1}
    assert cm.quotas(20) == {'one': 6, 'two': 7, 'three_plus': 7}


def test_private_dir_is_0700_even_with_a_loose_umask(tmp_path):
    old = os.umask(0)
    try:
        path = cm.private_dir(tmp_path / 'detail')
    finally:
        os.umask(old)
    assert stat.S_IMODE(path.stat().st_mode) == 0o700
