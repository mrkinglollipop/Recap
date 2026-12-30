#!/usr/bin/env python3
"""Downloads the worker's model files into a folder (default /srv/recap-models) and writes manifest.json.

Run on the host, not in the worker (the worker has no network). Standard library only. No login or
token: the models are public on GitHub and Hugging Face. Each download is checked against a pinned
SHA-256 before it is unpacked or installed. Re-running downloads again and replaces the folders.

    python3 worker/fetch_models.py [/srv/recap-models]
"""
from __future__ import annotations

import hashlib
import json
import os
import shutil
import sys
import tarfile
import tempfile
import urllib.request
from pathlib import Path

from recap_worker.models import PINNED_FILES

BASE = 'https://github.com/k2-fsa/sherpa-onnx/releases/download'
# These upstream revisions have the exact runtime files verified in recap_worker.models. The
# GitHub archives with the same names were replaced and no longer contain the pinned encoders.
PARAKEET_V3 = ('https://huggingface.co/csukuangfj/sherpa-onnx-nemo-parakeet-tdt-0.6b-v3-int8/resolve/'
               'ed5d745623472f97cfc2e6c2916ee248798fc5a8')
PARAKEET_V2_REPO = 'csukuangfj/sherpa-onnx-nemo-parakeet-tdt-0.6b-v2-int8'
PARAKEET_V2_REVISION = '84b478d541cdbf0c296a7ab5f1e20a6f8f998114'
PARAKEET_V2 = f'https://huggingface.co/{PARAKEET_V2_REPO}/resolve/{PARAKEET_V2_REVISION}'
# FluidInference/speaker-diarization-coreml at the revision FluidAudio 0.18.3 pins (ModelNames.swift, Repo.diarizer).
FLUID = ('https://huggingface.co/FluidInference/speaker-diarization-coreml/resolve/'
         'df2625ac79a7ac6b65ad868fee6d80f320da4232')
MODELS = {
    # `asr_model='parakeet-v3'`: the phone's model, multilingual.
    'asr': {
        'name': 'nemo-parakeet-tdt-0.6b-v3-int8 (sherpa-onnx export)',
        'url': PARAKEET_V3,
        'downloads': {name: f'{PARAKEET_V3}/{name}' for name in PINNED_FILES['asr']},
        'folder': 'parakeet-tdt-0.6b-v3-int8',
        'license': 'CC-BY-4.0 (NVIDIA)',
    },
    # The default (`asr_model='parakeet-v2'`) is English only. In the bake-off it had no blank windows (PR 440)
    # and recovered the most words from the phone's transcript on test audio (PR 450).
    'asr-v2': {
        'name': 'nemo-parakeet-tdt-0.6b-v2-int8 (sherpa-onnx export)',
        'url': PARAKEET_V2,
        'downloads': {name: f'{PARAKEET_V2}/{name}' for name in PINNED_FILES['asr-v2']},
        'folder': 'parakeet-tdt-0.6b-v2-int8',
        'license': 'CC-BY-4.0 (NVIDIA)',
    },
    # Only for `speech_gate='silero'` (not the default). Still fetched, so the option keeps working.
    'vad': {
        'name': 'silero-vad v5 (sherpa-onnx release asset)',
        'url': f'{BASE}/asr-models/silero_vad.onnx',
        'sha256': '9e2449e1087496d8d4caba907f23e0bd3f78d91fa552479bb9c23ac09cbb1fd6',
        'folder': 'silero-vad',
        'members': None,
        'license': 'MIT (Silero)',
    },
    'segmentation': {
        'name': 'pyannote-segmentation-3.0 (sherpa-onnx export)',
        'url': f'{BASE}/speaker-segmentation-models/sherpa-onnx-pyannote-segmentation-3-0.tar.bz2',
        'sha256': '24615ee884c897d9d2ba09bb4d30da6bb1b15e685065962db5b02e76e4996488',
        'folder': 'pyannote-segmentation-3-0',
        'members': {'model.onnx', 'LICENSE'},
        'license': 'MIT (pyannote)',
    },
    'embedding': {
        'name': 'wespeaker-voxceleb-resnet34-LM (sherpa-onnx export)',
        # Upstream replaced the named asset with our exact preprocessed bytes. Pin the asset
        # ID and check both that model's installed pin and its original pin before metadata.
        'url': 'https://api.github.com/repos/k2-fsa/sherpa-onnx/releases/assets/845903141',
        'asset_filename': 'wespeaker_en_voxceleb_resnet34_LM.onnx',
        'raw_sha256': 'e9848563da86f263117134dfd7ad63c92355b37de492b55e325400c9d9c39012',
        'folder': 'wespeaker-resnet34-lm',
        'members': None,  # a bare file
        # The original export left out WeSpeaker's per-utterance feature mean subtraction, so
        # sherpa-onnx skips it and fingerprints shift with loudness (measured: different-speaker
        # cosine 0.19 to 0.59 on average as the level rises). WeSpeaker and pyannote subtract the mean;
        # this metadata key makes sherpa-onnx do the same. The weights are not touched.
        'required_metadata': {'feature_normalize_type': 'global-mean'},
        'license': 'see WeSpeaker upstream (VoxCeleb-trained)',
    },
    # Only for the opt-in phone speaker grouping (recap_worker/grouping.py): community-1's x-vector
    # transform and PLDA (BUT Speech@FIT), as FluidAudio ships them to the phone.
    'plda': {
        'name': 'pyannote community-1 PLDA and x-vector transform (FluidInference JSON)',
        'url': f'{FLUID}/plda-parameters.json',
        'downloads': {
            'plda-parameters.json': f'{FLUID}/plda-parameters.json',
            'xvector-transform.json': f'{FLUID}/xvector-transform.json',
        },
        'sha256': '38ee28d4269c076cef254ee760bbd811f0738a92e0f01f9699ad372828c5de8f',
        'folder': 'community-1-plda',
        'members': None,
        'license': 'CC-BY-4.0 (pyannote community-1; PLDA by BUT Speech@FIT)',
    },
}
CHUNK = 1 << 20


def _varint(n: int) -> bytes:
    out = bytearray()
    while True:
        b = n & 0x7F
        n >>= 7
        out.append(b | (0x80 if n else 0))
        if not n:
            return bytes(out)


def onnx_metadata_bytes(items: dict[str, str]) -> bytes:
    """Encode ModelProto.metadata_props entries (field 14), which can be appended to an ONNX."""
    fields = []
    for key, value in items.items():
        k, v = key.encode(), value.encode()
        body = b'\x0a' + _varint(len(k)) + k + b'\x12' + _varint(len(v)) + v
        fields.append(b'\x72' + _varint(len(body)) + body)
    return b''.join(fields)


def sha256(path: Path) -> str:
    h = hashlib.sha256()
    with open(path, 'rb') as f:
        for chunk in iter(lambda: f.read(CHUNK), b''):
            h.update(chunk)
    return h.hexdigest()


def download(url: str, dest: Path, expected: str, *, accept: str | None = None) -> None:
    print(f'downloading {url}', file=sys.stderr)
    h = hashlib.sha256()
    request = urllib.request.Request(url, headers={'Accept': accept}) if accept else url
    with urllib.request.urlopen(request, timeout=60) as resp, open(dest, 'wb') as out:
        for chunk in iter(lambda: resp.read(CHUNK), b''):
            h.update(chunk)
            out.write(chunk)
    if h.hexdigest() != expected:
        raise SystemExit(f'{url}: SHA-256 {h.hexdigest()} does not match the pinned {expected}; nothing installed')


def unpack(archive: Path, members: set[str], dest: Path) -> None:
    """Extracts only the named regular files, flattened, with tarfile's 'data' safety filter."""
    found = set()
    with tarfile.open(archive, 'r:*') as tar:
        for m in tar:
            name = os.path.basename(m.name)
            if name in members and m.isfile():
                m.name = name
                tar.extract(m, dest, filter='data')
                found.add(name)
    missing = members - found
    if missing:
        raise SystemExit(f'{archive.name}: missing {sorted(missing)}')


def verify_files(folder: Path, expected: dict[str, str]) -> dict[str, str]:
    """Reject missing, unexpected, or changed runtime files before they can be installed."""
    actual = {p.name: sha256(p) for p in sorted(folder.iterdir()) if p.name != 'LICENSE'}
    if actual != expected:
        details = {name: {'expected': expected.get(name), 'actual': actual.get(name)}
                   for name in sorted(set(actual) | set(expected)) if actual.get(name) != expected.get(name)}
        raise SystemExit(f'final model files do not match their pinned SHA-256: {details}; nothing installed')
    return actual


def main(argv: list[str]) -> int:
    root = Path(argv[1] if len(argv) > 1 else '/srv/recap-models')
    root.parent.mkdir(parents=True, exist_ok=True)
    manifest = {'models': {}}
    with tempfile.TemporaryDirectory(dir=root.parent, prefix=f'.{root.name}.fetch-') as tmp:
        tmpdir = Path(tmp)
        staged_root = tmpdir / root.name
        staged_root.mkdir()
        for role, spec in MODELS.items():
            staging = staged_root / spec['folder']
            staging.mkdir()
            if spec.get('downloads'):  # several bare files, each checked against its own pin
                for name, url in spec['downloads'].items():
                    download(url, staging / name, PINNED_FILES[role][name])
                files = verify_files(staging, PINNED_FILES[role])
                entry = {'name': spec['name'], 'url': spec['url'], 'license': spec['license'],
                         'files': files, 'added_metadata': {}}
                if 'sha256' in spec:
                    entry['archive_sha256'] = spec['sha256']  # preserve the PLDA manifest field
                manifest['models'][role] = entry
                continue
            url = spec['url']
            if filename := spec.get('asset_filename'):
                download_to = tmpdir / filename
                archive_sha256 = PINNED_FILES[role][filename]
                download(url, download_to, archive_sha256, accept='application/octet-stream')
                data = download_to.read_bytes()
                suffix = onnx_metadata_bytes(spec['required_metadata'])
                if (not data.endswith(suffix)
                        or hashlib.sha256(data[:-len(suffix)]).hexdigest() != spec['raw_sha256']):
                    raise SystemExit(f'{url}: model does not match the original source pin; nothing installed')
            else:
                download_to = tmpdir / os.path.basename(url)
                archive_sha256 = spec['sha256']
                download(url, download_to, archive_sha256)
            if spec['members'] is None:
                shutil.move(str(download_to), staging / download_to.name)
            else:
                unpack(download_to, spec['members'], staging)
                download_to.unlink()
            files = verify_files(staging, PINNED_FILES[role])
            manifest['models'][role] = {'name': spec['name'], 'url': url, 'archive_sha256': archive_sha256,
                                        'license': spec['license'], 'files': files,
                                        'added_metadata': {}}
        (staged_root / 'manifest.json').write_text(json.dumps(manifest, indent=2) + '\n')
        for p in staged_root.rglob('*'):
            p.chmod(0o755 if p.is_dir() else 0o644)

        # Publish one complete generation. At no point can readers see a mixture of generations;
        # if the second rename fails, restore the old directory before surfacing the error.
        backup = tmpdir / f'{root.name}.previous'
        if root.exists():
            root.rename(backup)
        try:
            staged_root.rename(root)
        except BaseException:
            if backup.exists():
                backup.rename(root)
            raise
    print(f'models ready in {root}', file=sys.stderr)
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv))
