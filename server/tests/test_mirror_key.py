"""Stage 0.2: the mirror key moves off the data volume without losing or replacing it (mirror.ensure_key)."""
import logging
import shutil

import pytest

from conftest import Harness
from recap_server import app as app_module, mirror
from recap_server.config import Config
from test_mirror import conversation, store, upload


@pytest.fixture(autouse=True)
def fresh_process():
    """ensure_key resolves once per process; clearing its cache stands for a restart."""
    mirror._KEYS.clear()
    yield
    mirror._KEYS.clear()


def restart():
    mirror._KEYS.clear()


def secrets_harness(tmp_path):
    secrets = tmp_path / 'secrets'
    secrets.mkdir()
    return Harness(tmp_path, mirror_key_file=secrets / 'mirror.key'), secrets / 'mirror.key'


def no_key_bytes(caplog, *paths):
    for path in paths:
        if path.exists():
            assert path.read_bytes().strip().decode() not in caplog.text


def test_whole_move_keeps_existing_mirror_data_readable(tmp_path, caplog):
    caplog.set_level(logging.INFO, logger='recap_server.mirror')
    harness, secret = secrets_harness(tmp_path)
    legacy = harness.config.mirror_key_legacy_path
    # Before the move: the live server's only key is on the data volume. A fresh process in this harness
    # creates it there (the read-only mount in production cannot be written; here the file is absent).
    legacy.write_bytes(mirror.Fernet.generate_key())
    legacy.chmod(0o600)
    a = harness.account()
    with harness.client() as client:
        upload(client, a)
    assert not secret.exists()
    assert 'using the old copy on the data volume' in caplog.text
    original = legacy.read_bytes()

    # The host copies the key into the secrets location, byte-identical, and restarts.
    shutil.copyfile(legacy, secret)
    secret.chmod(0o400)
    restart()
    caplog.clear()
    assert store(harness, a).get_conversation('c1')['gist'] == 'Budget for the garden'
    assert 'using RECAP_MIRROR_KEY_FILE (outside the data volume)' in caplog.text
    assert 'identical old copy is still on the data volume' in caplog.text

    # Only then is the old file removed; the next start reads the secrets copy alone.
    legacy.unlink()
    restart()
    caplog.clear()
    assert store(harness, a).get_conversation('c1')['gist'] == 'Budget for the garden'
    assert 'using RECAP_MIRROR_KEY_FILE (outside the data volume)' in caplog.text
    assert 'WARNING' not in [record.levelname for record in caplog.records]
    assert secret.read_bytes() == original and not legacy.exists()
    no_key_bytes(caplog, secret)


def test_missing_key_with_sealed_data_fails_loudly_and_creates_nothing(tmp_path, caplog):
    harness, secret = secrets_harness(tmp_path)
    legacy = harness.config.mirror_key_legacy_path
    a = harness.account()
    with harness.client() as client:
        upload(client, a)
    used = (secret if secret.exists() else legacy).read_bytes()
    for path in (secret, legacy):
        path.unlink(missing_ok=True)
    restart()
    with pytest.raises(mirror.MirrorKeyError, match='Refusing to create a new key'):
        mirror.ensure_key(harness.config)
    with pytest.raises(mirror.MirrorKeyError):
        app_module.startup(harness.config, harness.storage)
    assert not secret.exists() and not legacy.exists()
    assert used.strip().decode() not in caplog.text


@pytest.mark.parametrize('table', ['mirror_audio', 'recap_share'])
def test_any_sealed_table_blocks_a_new_key(tmp_path, table):
    harness, secret = secrets_harness(tmp_path)
    with harness.connect() as conn:
        assert table in mirror.SEALED_TABLES
        conn.execute('PRAGMA foreign_keys = OFF')
        conn.execute('PRAGMA ignore_check_constraints = ON')
        sample = {'TEXT': 'x', 'INTEGER': 1, 'BLOB': b'x', 'REAL': 1.0}
        columns = [(row[1], sample[row[2].upper()]) for row in conn.execute(f'PRAGMA table_info({table})') if row[3]]
        conn.execute(f'INSERT INTO {table} ({", ".join(c for c, _ in columns)}) '
                     f'VALUES ({", ".join("?" * len(columns))})', [v for _, v in columns])
    restart()
    with pytest.raises(mirror.MirrorKeyError):
        mirror.ensure_key(harness.config)
    assert not secret.exists() and not harness.config.mirror_key_legacy_path.exists()


def test_two_different_keys_refuse_to_start(tmp_path):
    secret = tmp_path / 'secrets' / 'mirror.key'
    secret.parent.mkdir()
    secret.write_bytes(mirror.Fernet.generate_key())
    legacy = tmp_path / 'mirror.key'
    legacy.write_bytes(mirror.Fernet.generate_key())
    config = Config(data_dir=tmp_path, mirror_key_file=secret)
    with pytest.raises(mirror.MirrorKeyError, match='differ'):
        mirror.ensure_key(config)


def test_unreadable_configured_key_fails_instead_of_falling_back(tmp_path):
    secret = tmp_path / 'secrets' / 'mirror.key'
    secret.mkdir(parents=True)  # A directory where the file should be: reading it fails with an OSError.
    (tmp_path / 'mirror.key').write_bytes(mirror.Fernet.generate_key())
    with pytest.raises(mirror.MirrorKeyError, match='cannot be read'):
        mirror.ensure_key(Config(data_dir=tmp_path, mirror_key_file=secret))


def test_trailing_newline_is_the_same_key(tmp_path):
    key = mirror.Fernet.generate_key()
    secret = tmp_path / 'secrets' / 'mirror.key'
    secret.parent.mkdir()
    secret.write_bytes(key + b'\n')
    (tmp_path / 'mirror.key').write_bytes(key)
    sealed = mirror.Fernet(key).encrypt(b'kept')
    assert mirror.ensure_key(Config(data_dir=tmp_path, mirror_key_file=secret)).decrypt(sealed) == b'kept'


def test_fresh_server_creates_its_key_in_the_configured_place(tmp_path, caplog):
    caplog.set_level(logging.INFO, logger='recap_server.mirror')
    harness, secret = secrets_harness(tmp_path)
    mirror.ensure_key(harness.config)
    assert secret.exists() and secret.stat().st_mode & 0o777 == 0o600
    assert not harness.config.mirror_key_legacy_path.exists()
    no_key_bytes(caplog, secret)


def test_fresh_server_with_unwritable_secrets_creates_on_data_volume(tmp_path, caplog):
    caplog.set_level(logging.INFO, logger='recap_server.mirror')
    # The production mount is read-only; a missing directory fails creation the same way (an OSError) even as root.
    config = Config(data_dir=tmp_path, mirror_key_file=tmp_path / 'absent' / 'mirror.key')
    cipher = mirror.ensure_key(config)
    assert config.mirror_key_legacy_path.stat().st_mode & 0o777 == 0o600
    assert 'creating it on the data volume' in caplog.text
    restart()
    sealed = cipher.encrypt(b'survives restart')
    assert mirror.ensure_key(config).decrypt(sealed) == b'survives restart'
    no_key_bytes(caplog, config.mirror_key_legacy_path)


def test_key_left_on_the_data_volume_is_flagged(tmp_path, caplog):
    caplog.set_level(logging.INFO, logger='recap_server.mirror')
    (tmp_path / 'mirror.key').write_bytes(mirror.Fernet.generate_key())
    # A host env file that still pins RECAP_MIRROR_KEY_FILE to the old place.
    mirror.ensure_key(Config(data_dir=tmp_path, mirror_key_file=tmp_path / 'mirror.key'))
    assert 'the key is on the data volume with the data it protects' in caplog.text


def test_sealed_tables_cover_every_mirror_table(harness):
    tables = {row[0] for row in harness.rows("SELECT name FROM sqlite_master WHERE type = 'table'")}
    # Migration 053 stores only object names and purge scheduling state, never live sealed content.
    columns = harness.rows('PRAGMA table_info(mirror_audio_purge)')
    assert [(row[1], row[2], row[3], row[4], row[5]) for row in columns] == [
        ('object', 'TEXT', 1, None, 1), ('not_before', 'INTEGER', 1, None, 0),
        ('claimed', 'INTEGER', 1, '0', 0),
    ]
    assert 'mirror_audio_purge' not in mirror.SEALED_TABLES
    mirror_tables = {t for t in tables if t.startswith('mirror_') and not t.startswith('mirror_fts')}
    mirror_tables -= {'mirror_audio_purge'}
    assert mirror_tables <= set(mirror.SEALED_TABLES)
    assert set(mirror.SEALED_TABLES) <= tables


def test_legacy_setting_from_env(tmp_path):
    config = Config.from_env({'RECAP_DATA_DIR': str(tmp_path), 'RECAP_MIRROR_KEY_FILE': '/run/s/mirror.key',
                              'RECAP_MIRROR_KEY_LEGACY_FILE': '/old/mirror.key'})
    assert (str(config.mirror_key_path), str(config.mirror_key_legacy_path)) == ('/run/s/mirror.key', '/old/mirror.key')
    default = Config.from_env({'RECAP_DATA_DIR': str(tmp_path)})
    assert default.mirror_key_path == default.mirror_key_legacy_path == tmp_path / 'mirror.key'
