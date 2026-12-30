import hashlib
import io
import json

import pytest

from recap_worker import models


def test_stamps_trust_code_pins_not_writable_manifest(tmp_path, monkeypatch):
    folder, names = models.LAYOUT['vad']
    model_dir = tmp_path / folder
    model_dir.mkdir()
    for name in names:
        (model_dir / name).write_bytes(b'placeholder')
    manifest_hash = '0' * 64
    (tmp_path / 'manifest.json').write_text(json.dumps({
        'models': {'vad': {'name': 'Silero', 'files': {names[0]: manifest_hash}}},
    }))

    monkeypatch.setattr(models, 'sha256', lambda _: manifest_hash)
    with pytest.raises(ValueError, match='pinned hash'):
        models.stamps(tmp_path, ('vad',))

    pinned = models.PINNED_FILES['vad'][names[0]]
    monkeypatch.setattr(models, 'sha256', lambda _: pinned)
    stamp = models.stamps(tmp_path, ('vad',))['vad']
    assert stamp.sha256 == pinned


def test_every_asr_model_has_a_layout_and_pins():
    import fetch_models
    assert models.ASR_MODELS['parakeet-v3'] == 'asr'  # the phone's model keeps the 'asr' folder role
    assert models.ASR_MODELS['parakeet-v2'] == 'asr-v2'  # the default model (pipeline.Config)
    for role in models.ASR_MODELS.values():
        folder, names = models.LAYOUT[role]
        assert set(names) == set(models.PINNED_FILES[role])
        assert all(len(h) == 64 for h in models.PINNED_FILES[role].values())
        assert fetch_models.MODELS[role]['folder'] == folder
        assert set(fetch_models.MODELS[role]['downloads']) == set(names)


def test_asr_install_checks_each_file_before_replacing_previous_bundle(tmp_path, monkeypatch):
    import fetch_models

    role = 'asr'
    spec = fetch_models.MODELS[role]
    original = {name: name.encode() for name in spec['downloads']}
    pins = {name: hashlib.sha256(data).hexdigest() for name, data in original.items()}
    monkeypatch.setattr(fetch_models, 'MODELS', {role: spec})
    monkeypatch.setattr(fetch_models, 'PINNED_FILES', {role: pins})
    corrupt = 'encoder.int8.onnx'
    by_url = {url: name for name, url in spec['downloads'].items()}
    downloads = dict(original)
    downloads[corrupt] = b'changed encoder'
    monkeypatch.setattr(fetch_models.urllib.request, 'urlopen',
                        lambda url, **_: io.BytesIO(downloads[by_url[url]]))
    root = tmp_path / 'models'
    root.mkdir()
    (root / 'previous').write_text('existing bundle')
    with pytest.raises(SystemExit, match='does not match the pinned'):
        fetch_models.main(['fetch_models.py', str(root)])
    assert list(root.iterdir()) == [root / 'previous']

    downloads[corrupt] = original[corrupt]
    assert fetch_models.main(['fetch_models.py', str(root)]) == 0
    installed = root / spec['folder']
    assert {p.name: p.read_bytes() for p in installed.iterdir()} == original
    stamp = json.loads((root / 'manifest.json').read_text())['models'][role]
    assert stamp['files'] == pins
    assert 'archive_sha256' not in stamp


@pytest.mark.parametrize('failure', [None, 'original source pin', 'does not match the pinned'])
def test_wespeaker_install_preserves_the_pinned_runtime_bytes(tmp_path, monkeypatch, failure):
    import fetch_models

    original = b'fixture model graph'
    packaged = original + b'\x72\x25\x0a\x16feature_normalize_type\x12\x0bglobal-mean'
    filename = 'embedding.onnx'
    asset_url = 'https://models.example.invalid/assets/123'
    spec = dict(fetch_models.MODELS['embedding'], url=asset_url, asset_filename=filename,
                raw_sha256=hashlib.sha256(original).hexdigest())
    if failure == 'original source pin':
        spec['raw_sha256'] = '0' * 64
    pinned = hashlib.sha256(packaged).hexdigest()
    monkeypatch.setattr(fetch_models, 'MODELS', {'embedding': spec})
    monkeypatch.setattr(fetch_models, 'PINNED_FILES', {'embedding': {filename: pinned}})

    def response(request, **_):
        assert request.full_url == asset_url
        assert request.get_header('Accept') == 'application/octet-stream'
        if failure == 'does not match the pinned':
            return io.BytesIO(b'{"message":"asset metadata, not the requested binary"}')
        return io.BytesIO(packaged)

    monkeypatch.setattr(fetch_models.urllib.request, 'urlopen', response)
    root = tmp_path / 'models'
    if failure:
        root.mkdir()
        (root / 'previous').write_text('existing bundle')
        with pytest.raises(SystemExit, match=failure):
            fetch_models.main(['fetch_models.py', str(root)])
        assert (root / 'previous').read_text() == 'existing bundle'
        return
    assert fetch_models.main(['fetch_models.py', str(root)]) == 0
    assert (root / spec['folder'] / filename).read_bytes() == packaged
    stamp = json.loads((root / 'manifest.json').read_text())['models']['embedding']
    assert stamp['files'] == {filename: pinned}
    assert stamp['archive_sha256'] == pinned
    assert stamp['url'] == asset_url


def test_unknown_asr_model_is_refused(tmp_path):
    pytest.importorskip('sherpa_onnx')
    with pytest.raises(ValueError, match='asr_model'):
        models.SpeechModel.load(tmp_path, asr_model='whisper')
