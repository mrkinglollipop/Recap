"""Integrity pins for the public IBM checkpoint used by Recap retrieval."""

import hashlib
from pathlib import Path

# Small files use the Git blob SHA-1 (including its header). The safetensors
# weights use the SHA-256 in their Git LFS pointer. See the pinned HF tree API.
MODEL_FILES = {
    '1_Pooling/config.json': (191, '019ba7c500eae108dcab029f5e8dbb2960285a81'),
    'config.json': (1307, '98a843e0b951639db6075f8933b667c793b0e5ea'),
    'model.safetensors': (298041696, '23bd9625b32680f180703408ed9d8d7b3a9c1efe4c950111e3ae9d9695b21b29'),
    'modules.json': (230, '2c787222b8b9fc64a5a5c6bcf7506e2c4906bec5'),
    'sentence_bert_config.json': (55, 'b3030f4edaca7791ed3d3bfd6dd41bb25b54718c'),
    'special_tokens_map.json': (694, '6bf65ea14185a88eef7e24b41c86a953a58dcbad'),
    'tokenizer.json': (3583228, '2f4d8583e507b7466d2490e2d6c045647a822698'),
    'tokenizer_config.json': (20836, 'd58c30c7a9f85b40896fd7973a11b24581ab60d7'),
}


def verify_snapshot(root: Path):
    if (root.is_symlink() or (root / '1_Pooling').is_symlink()
            or {str(item.relative_to(root)) for item in root.rglob('*')}
            != set(MODEL_FILES) | {'1_Pooling'}):
        raise ValueError('Unexpected Granite snapshot contents')
    for name, (size, expected) in MODEL_FILES.items():
        path = root / name
        if path.is_symlink() or not path.is_file() or path.stat().st_size != size:
            raise ValueError(f'Invalid Granite model file {name}')
        if len(expected) == 40:
            digest = hashlib.sha1(f'blob {size}\0'.encode(), usedforsecurity=False)
        else:
            digest = hashlib.sha256()
        with path.open('rb') as file:
            for chunk in iter(lambda: file.read(1024 * 1024), b''):
                digest.update(chunk)
        if digest.hexdigest() != expected:
            raise ValueError(f'Corrupt Granite model file {name}')
