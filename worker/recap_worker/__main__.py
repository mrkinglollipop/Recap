"""CLI: `python -m recap_worker transcribe AUDIO [-o result.json]`.

The result goes to stdout (or `-o`); stderr carries only sizes and timings, never transcript text.
"""
from __future__ import annotations

import argparse
import os
import sys
import tempfile
from pathlib import Path

DEFAULT_MODELS = os.environ.get('RECAP_WORKER_MODELS', '/models')


def lower_priority(niceness: int) -> None:
    """Before any model thread exists, so ONNX Runtime's threads inherit it."""
    if niceness > 0:
        try:
            os.nice(niceness)
        except OSError:
            pass


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(prog='recap_worker')
    sub = parser.add_subparsers(dest='command', required=True)
    t = sub.add_parser('transcribe', help='audio file in, result JSON out')
    t.add_argument('audio', type=Path)
    t.add_argument('-o', '--out', default='-', help="result file, or '-' for stdout")
    t.add_argument('--models', type=Path, default=Path(DEFAULT_MODELS))
    t.add_argument('--threads', type=int, default=int(os.environ.get('RECAP_WORKER_THREADS', '2')))
    t.add_argument('--nice', type=int, default=int(os.environ.get('RECAP_WORKER_NICE', '19')))
    t.add_argument('--no-verify', action='store_true', help='skip re-hashing the model files')
    t.add_argument('--grouping', choices=('sherpa', 'phone', 'pyannote'),
                   default=os.environ.get('RECAP_WORKER_GROUPING', 'phone'),
                   help="speaker turns: the phone's community-1 pipeline (default), or sherpa-onnx's diarizer")
    t.add_argument('--speech-gate', choices=('none', 'silero'), default=os.environ.get('RECAP_WORKER_SPEECH_GATE'),
                   help="none (default): every sample, FluidAudio's windows, as the phone; silero: VAD on the prepared audio")
    t.add_argument('--vad-threshold', type=float, help='Silero threshold, with --speech-gate silero (default 0.35)')
    t.add_argument('--vad-min-silence', type=float,
                   help='Silero minimum silence in seconds, with --speech-gate silero (default 0.5)')
    t.add_argument('--asr-model', choices=('parakeet-v2', 'parakeet-v3'), default=os.environ.get('RECAP_WORKER_ASR_MODEL'),
                   help="parakeet-v2 (default, English only) or parakeet-v3 (the phone's model, multilingual; "
                        "give it --speech-gate silero: without a gate it drops about one window in three)")
    t.add_argument('--indent', type=int, default=None)
    sub.add_parser('version')
    args = parser.parse_args(argv)

    if args.command == 'version':
        from .pipeline import versions
        print(versions())
        return 0

    lower_priority(args.nice)
    from . import pipeline

    cfg = pipeline.speech_config(args.speech_gate, args.vad_threshold, args.vad_min_silence, args.asr_model)
    loaders = pipeline.model_loaders(args.models, threads=args.threads, verify=not args.no_verify,
                                     grouping=args.grouping, cfg=cfg)
    result = pipeline.process(args.audio, loaders, cfg)
    text = result.to_json(indent=args.indent)
    if args.out == '-':
        sys.stdout.write(text + '\n')
    else:
        out = Path(args.out)
        with tempfile.NamedTemporaryFile('w', dir=out.parent, delete=False, suffix='.partial') as f:
            f.write(text + '\n')
        os.replace(f.name, out)
    print(f'audio {result.audio.duration_seconds:.1f}s speakers {len(result.speakers)} segments {len(result.segments)} '
          f'total {result.timing["total"]:.1f}s peak_rss {result.memory["peak_rss"]:.0f}MB', file=sys.stderr)
    return 0


if __name__ == '__main__':
    sys.exit(main())
