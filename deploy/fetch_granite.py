#!/usr/bin/env python3
"""Download and verify the pinned public Granite snapshot on the host."""

import argparse
import errno
import sys
import tempfile
import urllib.request
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'server'))

from recap_server.granite_model import MODEL_FILES, verify_snapshot
from recap_server.granite_runtime import GRANITE_MODEL, GRANITE_REVISION


def download(destination):
    if destination.exists():
        verify_snapshot(destination)
        return
    destination.parent.mkdir(parents=True, exist_ok=True)
    url_prefix = f'https://huggingface.co/{GRANITE_MODEL}/resolve/{GRANITE_REVISION}/'
    with tempfile.TemporaryDirectory(prefix='.granite-', dir=destination.parent) as temp:
        staging = Path(temp) / 'snapshot'
        for name, (size, _) in MODEL_FILES.items():
            path = staging / name
            path.parent.mkdir(parents=True, exist_ok=True)
            with urllib.request.urlopen(url_prefix + name, timeout=60) as source, path.open('xb') as target:
                remaining = size
                while chunk := source.read(min(1024 * 1024, remaining + 1)):
                    remaining -= len(chunk)
                    if remaining < 0:
                        raise ValueError(f'Unexpected size for Granite model file {name}')
                    target.write(chunk)
        verify_snapshot(staging)
        for path in (staging, *staging.rglob('*')):
            path.chmod(0o755 if path.is_dir() else 0o644)
        try:
            staging.rename(destination)
        except OSError as error:
            if error.errno not in (errno.EEXIST, errno.ENOTEMPTY):
                raise
            verify_snapshot(destination)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('destination', type=Path)
    parser.add_argument('--verify-only', action='store_true')
    args = parser.parse_args()
    if args.verify_only:
        verify_snapshot(args.destination)
    else:
        download(args.destination)
    print(f'Verified {GRANITE_MODEL} at {GRANITE_REVISION}')
