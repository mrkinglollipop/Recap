"""Processing keys (docs/architecture/cloud-processing-contract.md, section 5.2).

**Master key.** One Fernet key in the read-only secrets mount, named by `RECAP_PROCESSING_MASTER_KEY_FILE`
(`/run/recap-secrets/processing_master.key` in the container, `/etc/recap/secrets/processing_master.key` on the host,
owner 10001, mode 0400). The server reads it and never creates, replaces, copies or logs it. A path inside
`RECAP_DATA_DIR` is refused: the key must not sit with the data it protects or travel in the nightly backup. With no
usable master key the server still starts; processing is unavailable (`available(config)` is False, so capabilities say
`processing: false`, and every processing call answers 503 `processing-unavailable`). It is created once, by a root
step on the host with `python -m recap_server.processing.keys generate --out <path>`; nothing in the
server calls `generate`.

**Account data keys.** A Fernet key per account, made at the account's first use and stored only wrapped:
`processing_account_key.wrapped = Fernet(master).encrypt(JSON {"account_id", "key", "created_at"})`. Unwrapping checks
the account id, so a wrapped key copied to another account's row does not open. A stored key is never replaced: if the
master key does not open it (a different master key was installed), the call fails as unavailable rather than making a
new key, which would leave everything sealed with the old one unreadable. Deleting the row (Delete Account, deletion.py)
is crypto-shredding: from that commit nothing left behind under the account can be opened. Decrypted keys are returned
to the caller for one request or one job and are not cached here.
"""
import argparse
import hashlib
import json
import os
import stat
import sys
from pathlib import Path

from cryptography.fernet import Fernet, InvalidToken

from .. import clock as clocks
from ..errors import Failure

KEY_VERSION = 1


class Unavailable(Failure):
    """503 `processing-unavailable`. `reason` names a setting or a condition, never key bytes."""

    def __init__(self, reason):
        super().__init__(503, 'processing-unavailable')
        self.reason = reason

    def __str__(self):
        return f'processing-unavailable: {self.reason}'


def _inside(path, directory):
    return Path(os.path.realpath(path)).is_relative_to(Path(os.path.realpath(directory)))


def master(config):
    """The master key's Fernet, read from the file each time (so installing it needs no code path that creates it)."""
    path = config.processing_master_key_file
    if path is None:
        raise Unavailable('RECAP_PROCESSING_MASTER_KEY_FILE is not set')
    if _inside(path, config.data_dir):
        raise Unavailable('RECAP_PROCESSING_MASTER_KEY_FILE is inside RECAP_DATA_DIR; refusing to use it')
    try:
        raw = Path(path).read_bytes().strip()
    except FileNotFoundError:
        raise Unavailable('the master key file is missing') from None
    except OSError as error:
        raise Unavailable(f'the master key file cannot be read ({error.strerror})') from None
    try:
        return Fernet(raw)
    except (ValueError, TypeError):
        raise Unavailable('the master key file does not hold a Fernet key') from None


def available(config):
    """Whether processing can run at all (capabilities `processing`, contract 9)."""
    try:
        master(config)
    except Unavailable:
        return False
    return True


def wrap(master_key, account_id, key, created_at):
    return master_key.encrypt(json.dumps({'account_id': account_id, 'key': key.decode('ascii'),
                                          'created_at': created_at}).encode())


def unwrap(master_key, account_id, wrapped):
    try:
        value = json.loads(master_key.decrypt(wrapped))
    except (InvalidToken, ValueError, TypeError):
        raise Unavailable('the master key does not open this account key') from None
    if not isinstance(value, dict) or value.get('account_id') != account_id or not isinstance(value.get('key'), str):
        raise Unavailable('the wrapped key belongs to another account')
    return value['key'].encode('ascii')


def stored(conn, account_id):
    row = conn.execute('SELECT wrapped FROM processing_account_key WHERE account_id = ?', (account_id,)).fetchone()
    return row[0] if row else None


def account_key(conn, config, account_id, *, create=True, now_ms=None):
    """The account's data key as a Fernet. With `create` (the caller holds a write transaction) a missing key is made
    and stored wrapped in the same transaction; without it a missing key answers None. Raises Unavailable when the
    master key is missing or does not open the stored key."""
    wrapped = stored(conn, account_id)
    if wrapped is None:
        if not create:
            return None
        master_key = master(config)
        # A wrong but valid master key (another file installed) must not quietly start making keys nothing else
        # can open beside the ones it cannot: it has to open the oldest stored key first.
        oldest = conn.execute('SELECT account_id, wrapped FROM processing_account_key ORDER BY created_at, account_id '
                              'LIMIT 1').fetchone()
        if oldest is not None:
            try:
                unwrap(master_key, oldest[0], oldest[1])
            except Unavailable:
                raise Unavailable('the master key does not match the stored keys') from None
        now = clocks.SYSTEM.now_ms() if now_ms is None else now_ms
        conn.execute('INSERT INTO processing_account_key(account_id, wrapped, key_version, created_at) '
                     'VALUES (?, ?, ?, ?) ON CONFLICT(account_id) DO NOTHING',
                     (account_id, wrap(master_key, account_id, Fernet.generate_key(), now), KEY_VERSION, now))
        wrapped = stored(conn, account_id)
    return Fernet(unwrap(master(config), account_id, wrapped))


def forget_account_key(conn, account_id):
    """Crypto-shredding (contract 6.3): in the caller's transaction, before the account row goes."""
    conn.execute('DELETE FROM processing_account_key WHERE account_id = ?', (account_id,))


# -- The one-time host step (not reachable from the server). -----------------------------------------------------------

def fingerprint(raw):
    """A short public label for comparing two copies of a key without showing either."""
    return hashlib.sha256(b'recap-processing-master-key\0' + raw.strip()).hexdigest()[:12]


def generate(out, *, data_dir=None):
    """Write a new master key to `out` (which must not exist), mode 0400, fsynced. Returns its fingerprint."""
    out = Path(out)
    if data_dir is not None and _inside(out.parent, data_dir):
        raise SystemExit('Refusing: the master key must not be inside RECAP_DATA_DIR.')
    try:
        fd = os.open(out, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o400)
    except FileExistsError:
        raise SystemExit(f'Refusing: {out} already exists. A master key is never replaced.') from None
    key = Fernet.generate_key()
    try:
        with os.fdopen(fd, 'wb') as file:
            file.write(key)
            file.flush()
            os.fsync(file.fileno())
        os.chmod(out, 0o400)
        directory = os.open(out.parent, os.O_RDONLY)
        try:
            os.fsync(directory)
        finally:
            os.close(directory)
    except BaseException:
        out.unlink(missing_ok=True)
        raise
    return fingerprint(key)


def check(path):
    """Validate a key file without printing it: (fingerprint, mode, uid, gid)."""
    path = Path(path)
    raw = path.read_bytes().strip()
    Fernet(raw)
    info = path.stat()
    return fingerprint(raw), stat.S_IMODE(info.st_mode), info.st_uid, info.st_gid


def main(argv=None):
    parser = argparse.ArgumentParser(prog='python -m recap_server.processing.keys')
    commands = parser.add_subparsers(dest='command', required=True)
    make = commands.add_parser('generate', help='create the processing master key once (host step, with the OK)')
    make.add_argument('--out', required=True)
    verify = commands.add_parser('check', help='validate a master key file; prints its fingerprint, never the key')
    verify.add_argument('path')
    args = parser.parse_args(argv)
    if args.command == 'generate':
        print(f'created {args.out} (mode 0400), fingerprint {generate(args.out, data_dir=os.environ.get("RECAP_DATA_DIR"))}')
    else:
        try:
            label, mode, uid, gid = check(args.path)
        except (OSError, ValueError, TypeError) as error:
            raise SystemExit(f'not a usable master key: {type(error).__name__}') from None
        print(f'ok: Fernet key, fingerprint {label}, mode {mode:04o}, owner {uid}:{gid}')
    return 0


if __name__ == '__main__':
    sys.exit(main())
