"""Opt-in: the bake-off with the real candidate models. Runs only when both model folders are given.

    RECAP_WORKER_MODELS=/srv/recap/models RECAP_BAKEOFF_MODELS=/srv/recap/bakeoff-models \\
        python -m pytest worker/tests/test_bakeoff_real_models.py

Every candidate whose files (and Python package) are present runs through `bakeoff_mirror.run`, in its own child
process, on one mirrored conversation built from the app's synthetic known-script fixture (macOS text-to-speech
with known text, no one's recording), with the defaults: the phone's clean-up and FluidAudio's overlapping windows,
stitched (and the worker's VAD pass for the reference row). The others are left out by name.
"""
import argparse
import os
from pathlib import Path

import pytest

import bakeoff_mirror as bm
import test_bakeoff_mirror as tb
import test_diagnose_mirror as td

MODELS = os.environ.get('RECAP_WORKER_MODELS', '')
BAKEOFF = os.environ.get('RECAP_BAKEOFF_MODELS', '')
pytestmark = pytest.mark.skipif(not (MODELS and BAKEOFF and (Path(MODELS) / 'manifest.json').is_file()
                                     and (Path(BAKEOFF) / 'manifest.json').is_file()),
                                reason='set RECAP_WORKER_MODELS and RECAP_BAKEOFF_MODELS to fetched model folders')


def available() -> list[str]:
    roots = {'models': Path(MODELS), 'bakeoff': Path(BAKEOFF)}
    out = []
    for name, spec in bm.CANDIDATES.items():
        if bm.missing_modules(spec['kind']):
            continue
        try:
            bm.verify_files(name, spec, roots, verify=False)
        except SystemExit:
            continue
        out.append(name)
    return out


def test_every_available_candidate_transcribes_the_known_script(tmp_path):
    names = available()
    assert bm.BASELINE in names
    db, key, _ = tb.clip_database(tmp_path / 'db')
    out = tmp_path / 'out'
    out.mkdir()
    args = argparse.Namespace(db=db, key=key, account=td.ACCOUNT, models=Path(MODELS), bakeoff_models=Path(BAKEOFF),
                              out=out, candidates=','.join(names), count=1, min_minutes=0.1, max_minutes=90.0,
                              match_summary=None, started_before=None, piece_seconds=0.0, feed='windows',
                              variant='phone', native_windows=False, second_pass='', subset=3, language='en', whisper_beam=5, stop_rtf=0.0,
                              threads=2, nice=0, no_verify=False)
    summary = bm.run(args)
    for name in names:
        c = summary['candidates'][name]
        t = c['totals']
        assert c['status'] == 'ok', name
        assert t['conversations'] == 1 and t['empty_pieces'] == 0, name
        # Measured 1.4 to 5.9 % on this clip; a broken runner or stitch gives far more, in
        # every window. A model may still lose one window on its own (Qwen3-ASR answered one 15 s window of this
        # clip with a single word); the tool must then say so in `lost_pieces`, and the rest must be close.
        assert t['lost_pieces'] <= 1, (name, t['lost_pieces'])
        bound = 0.10 + t['lost_pieces'] * 14.96 / 88     # a lost window takes at most its share of the words
        assert t['word_difference_rate'] < bound, (name, t['word_difference_rate'], t['lost_pieces'])
        assert c['peak_rss_mb'] < 3 * 1024 and c['load_seconds'] < 120, name
