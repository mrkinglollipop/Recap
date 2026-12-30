#!/usr/bin/env python3
"""Downloads the bake-off's candidate speech models into a folder (default /srv/recap/bakeoff-models).

Only for `bakeoff_mirror.py`. It is a separate script, with its own folder and manifest, so
the worker's production models (`fetch_models.py`, /srv/recap/models) and their manifest are not touched. The
baseline, Parakeet TDT 0.6B v3 int8, is not fetched here: the bake-off reads it from the production folder, so it
is exactly what the worker runs.

Run on the host, not in a container (the bake-off has no network). Standard library only, no login and no token:
sherpa-onnx release assets on GitHub (one archive each, its SHA-256 pinned) and Hugging Face files at a pinned
commit (every file's SHA-256 pinned). Each download is checked before anything is unpacked or kept; a mismatch
stops with nothing installed for that model. Re-running replaces a model's folder.

    python3 worker/fetch_bakeoff_models.py [/srv/recap/bakeoff-models] [--only NAME,NAME]

About 6.5 GB of downloads for all seven; allow room to unpack the archives.
"""
from __future__ import annotations

import argparse
import json
import os
import shutil
import sys
import tempfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import fetch_models as fm  # noqa: E402  (download, unpack and sha256: the same checks as production)

SHERPA = f'{fm.BASE}/asr-models'
HF = 'https://huggingface.co'
TRANSDUCER = {'encoder': 'encoder.int8.onnx', 'decoder': 'decoder.int8.onnx', 'joiner': 'joiner.int8.onnx',
              'tokens': 'tokens.txt'}
PARAKEET_ULTRA_VOCAB_SHA256 = 'd58544679ea4bc6ac563d1f545eb7d474bd6cfa467f0a6e2c1dc1c7d37e3c35d'

# `files` maps the role a runner in bakeoff_mirror.py needs to the file name in the model's folder.
MODELS = {
    'parakeet-v2': {
        'name': 'nemo-parakeet-tdt-0.6b-v2-int8 (sherpa-onnx export)',
        'license': 'CC-BY-4.0 (NVIDIA)',
        'kind': 'sherpa_transducer',
        'folder': 'parakeet-tdt-0.6b-v2-int8',
        'repo': fm.PARAKEET_V2_REPO,
        'revision': fm.PARAKEET_V2_REVISION,
        'hashes': fm.PINNED_FILES['asr-v2'],
        'download_bytes': 661_288_526,
        'files': TRANSDUCER,
    },
    'parakeet-ultra': {
        'name': 'Moondream parakeet-ultra, a post-training of parakeet-tdt-0.6b-v3, int8 (sherpa-onnx export)',
        'license': 'CC-BY-4.0 (Moondream, NVIDIA)',
        'kind': 'sherpa_transducer',
        'folder': 'parakeet-tdt-0.6b-ultra-int8',
        # The upstream release job copied the same staging directory to HF and to
        # the original archive. Pin its four runtime files rather than the replaced tarball.
        'repo': 'csukuangfj/sherpa-onnx-nemo-parakeet-tdt-0.6b-ultra-int8',
        'revision': '402e1190ce85b9793118ee223db21fb0d12f52db',
        'hashes': {
            'encoder.int8.onnx': 'b43072e1b721f18a3df03fcfeb763ff7c4debdf29843598a3aba2f703e2780a3',
            'decoder.int8.onnx': '1fab98fe6c12aded87d2da66272cc9e148d0a0044ce3850a12fe56302ec4a922',
            'joiner.int8.onnx': '8a71aaccfdba3d451775507a889afd2257d2e754463fd81095a8c8f290f924c2',
            'tokens.txt': PARAKEET_ULTRA_VOCAB_SHA256,
        },
        'download_bytes': 670_576_835,
        'files': TRANSDUCER,
    },
    'canary-1b-v2': {
        'name': 'nvidia canary-1b-v2, int8 (onnx-asr export, istupakov/canary-1b-v2-onnx)',
        'license': 'CC-BY-4.0 (NVIDIA)',
        'kind': 'onnx_asr_canary',
        'folder': 'canary-1b-v2-int8',
        'repo': 'istupakov/canary-1b-v2-onnx',
        'revision': '7a5091cce4a32c051058999c6316c2376f81bd08',
        'download_bytes': 1_029_326_602,
        'hashes': {
            'config.json': 'f90ace8e35326dcd47c7330b230644fa0835083ed1e89e2f59aa08ba10d74f54',
            'vocab.txt': '2c9efe6104fd29522ea27ce0e3aef5d37c690af4e5a4232e643e23ca403ffea3',
            'decoder-model.int8.onnx': '52d83aa7aad41fbbe4f9dfcd341d784735a6eb4c6eb0d3290fc27a0d8ac39abf',
            'encoder-model.int8.onnx': '6d96e9945898e5ace48f4efecd459ca1df81859730be27b8af6b197639403ee1',
        },
        'files': {'encoder': 'encoder-model.int8.onnx', 'decoder': 'decoder-model.int8.onnx', 'vocab': 'vocab.txt',
                  'config': 'config.json'},
    },
    'whisper-turbo': {
        'name': 'openai whisper-large-v3-turbo, CTranslate2 (mobiuslabsgmbh/faster-whisper-large-v3-turbo), run int8',
        'license': 'MIT (OpenAI; conversion MIT)',
        'kind': 'faster_whisper',
        'folder': 'faster-whisper-large-v3-turbo',
        'repo': 'mobiuslabsgmbh/faster-whisper-large-v3-turbo',
        'revision': '0a363e9161cbc7ed1431c9597a8ceaf0c4f78fcf',
        'download_bytes': 1_621_665_983,
        'hashes': {
            'config.json': 'b0253ea6c0d3bea6b1e19e91a02acfd3b53f4467362efcb5a3e6b16c9b3a9b7e',
            'preprocessor_config.json': '7ccc62c6f2765af1f3b46c00c9b5894426835a05021c8b9c01eecb6dfb542711',
            'tokenizer.json': '297b13372ac43916285644fb9687add3cc62ee2a1adb60da3dc25cc94c1871fd',
            'vocabulary.json': 'c69260f2ab26d659b7c398f9a2b2b48ed0df16c3b47d7326782fd9cba71690c1',
            'model.bin': 'e76620f83d5f5b69efd3d87e3dc180c1bd21df9fbebacfd4335e5e1efcc018da',
        },
        'files': {'model': 'model.bin', 'tokenizer': 'tokenizer.json'},
    },
    'distil-large-v3.5': {
        'name': 'distil-whisper distil-large-v3.5, CTranslate2 (distil-whisper/distil-large-v3.5-ct2), run int8',
        'license': 'MIT (Hugging Face distil-whisper)',
        'kind': 'faster_whisper',
        'folder': 'faster-distil-large-v3.5',
        'repo': 'distil-whisper/distil-large-v3.5-ct2',
        'revision': '9793ccc07920e0f830e1dba0343efcdf0ef8c903',
        'download_bytes': 1_516_479_656,
        'hashes': {
            'config.json': '90c55f775cc4e0bb17293d0bf12f96557a486f20dea886fabd8e6075a3588b21',
            'preprocessor_config.json': '7ccc62c6f2765af1f3b46c00c9b5894426835a05021c8b9c01eecb6dfb542711',
            'tokenizer.json': 'b3c8202bbf06d8ee4232c5984baa563784ac4737e2e7fdc42fa180200d3cfcdb',
            'vocabulary.json': 'c69260f2ab26d659b7c398f9a2b2b48ed0df16c3b47d7326782fd9cba71690c1',
            'model.bin': 'c58b88b8585ffcd2135fddaaf421ce72cb223b32edea70d156aed1dea319a119',
        },
        'files': {'model': 'model.bin', 'tokenizer': 'tokenizer.json'},
    },
    'moonshine-base': {
        'name': 'moonshine-base English, quantized 2026-02-27 (sherpa-onnx export)',
        'license': 'MIT (Moonshine AI; English models)',
        'kind': 'sherpa_moonshine_v2',
        'folder': 'moonshine-base-en-2026-02-27',
        'url': f'{SHERPA}/sherpa-onnx-moonshine-base-en-quantized-2026-02-27.tar.bz2',
        'sha256': '43232c1d13013d37317163baec3135bd771a186a4356f28c889bab453bb0e891',
        'download_bytes': 111_266_225,
        'members': {'encoder_model.ort', 'decoder_model_merged.ort', 'tokens.txt', 'LICENSE'},
        'files': {'encoder': 'encoder_model.ort', 'decoder': 'decoder_model_merged.ort', 'tokens': 'tokens.txt'},
    },
    'qwen3-asr-0.6b': {
        'name': 'Qwen3-ASR-0.6B, int8 (sherpa-onnx export 2026-03-25)',
        'license': 'Apache-2.0 (Qwen)',
        'kind': 'sherpa_qwen3',
        'folder': 'qwen3-asr-0.6b-int8',
        'url': f'{SHERPA}/sherpa-onnx-qwen3-asr-0.6B-int8-2026-03-25.tar.bz2',
        'sha256': '393f8a14e2f5fb96746aaab342997a40641001fbd5bf9592a080a8329178ee96',
        'download_bytes': 878_702_423,
        # The tokenizer's three files sit in a sub-folder in the archive; unpacked flat, the model folder is it.
        'members': {'conv_frontend.onnx', 'encoder.int8.onnx', 'decoder.int8.onnx', 'merges.txt', 'vocab.json',
                    'tokenizer_config.json'},
        'files': {'conv_frontend': 'conv_frontend.onnx', 'encoder': 'encoder.int8.onnx', 'decoder': 'decoder.int8.onnx',
                  'vocab': 'vocab.json', 'merges': 'merges.txt', 'tokenizer_config': 'tokenizer_config.json'},
    },
}


def members(spec: dict) -> set[str]:
    return set(spec.get('members') or spec['files'].values())


def fetch_one(key: str, spec: dict, root: Path, tmpdir: Path, download=fm.download) -> dict:
    """Downloads, checks and installs one model; returns its manifest entry."""
    staging = tmpdir / spec['folder']
    staging.mkdir()
    if 'url' in spec:
        archive = tmpdir / os.path.basename(spec['url'])
        download(spec['url'], archive, spec['sha256'])
        fm.unpack(archive, members(spec), staging)
        archive.unlink()
        source = {'url': spec['url'], 'archive_sha256': spec['sha256']}
    else:
        for name, expected in spec['hashes'].items():
            download(f"{HF}/{spec['repo']}/resolve/{spec['revision']}/{name}", staging / name, expected)
        source = {'repo': spec['repo'], 'revision': spec['revision']}
    files = {p.name: fm.sha256(p) for p in sorted(staging.iterdir()) if p.name != 'LICENSE'}
    missing = set(spec['files'].values()) - set(files)
    if missing:
        raise SystemExit(f'{key}: missing {sorted(missing)}; nothing installed')
    folder = root / spec['folder']
    if folder.exists():
        shutil.rmtree(folder)
    staging.rename(folder)
    for p in [folder, *folder.iterdir()]:
        p.chmod(0o755 if p.is_dir() else 0o644)
    return {'name': spec['name'], 'license': spec['license'], 'kind': spec['kind'], 'folder': spec['folder'],
            'files': files} | source


def main(argv: list[str] | None = None, download=fm.download) -> int:
    parser = argparse.ArgumentParser(prog='fetch_bakeoff_models', description=__doc__.split('\n\n')[0])
    parser.add_argument('root', nargs='?', default='/srv/recap/bakeoff-models', type=Path)
    parser.add_argument('--only', default='', help=f'comma separated, of {", ".join(MODELS)} (default: all)')
    args = parser.parse_args(argv)
    keys = [k for k in args.only.split(',') if k] or list(MODELS)
    unknown = [k for k in keys if k not in MODELS]
    if unknown:
        raise SystemExit(f'unknown model {", ".join(unknown)}: one of {", ".join(MODELS)}')
    root = args.root
    root.mkdir(parents=True, exist_ok=True)
    manifest_path = root / 'manifest.json'
    manifest = json.loads(manifest_path.read_text()) if manifest_path.is_file() else {'models': {}}
    with tempfile.TemporaryDirectory(dir=root, prefix='.fetch-') as tmp:
        for key in keys:
            manifest['models'][key] = fetch_one(key, MODELS[key], root, Path(tmp), download)
            partial = root / 'manifest.json.partial'          # after each model, so a later failure keeps it
            partial.write_text(json.dumps(manifest, indent=2) + '\n')
            partial.chmod(0o644)
            partial.rename(manifest_path)
            print(f'{key} ready', file=sys.stderr)
    print(f'models ready in {root}', file=sys.stderr)
    return 0


if __name__ == '__main__':
    sys.exit(main())
