"""What the server holds for one account's processing (contract 6.4): counts by table and location, ids only.

    python -m recap_server.processing.audit <account_id>

reads RECAP_DATA_DIR like the server and prints one JSON object. It never decrypts anything and prints no content, no
names and no key: a row count per processing table, chunk counts by location, the files and bytes under the account's
directory, pending purges by location, whether a wrapped data key is stored and the forget states. A deleted account
shows zeros everywhere, no key, and only the purges still finishing.
"""
import json
import sys

from .. import db
from ..config import Config
from . import store as stores

TABLES = ('processing_settings', 'processing_segment', 'processing_upload', 'processing_chunk', 'processing_job',
          'processing_job_event', 'processing_result', 'processing_speech', 'processing_forget', 'processing_voice_profile',
          'processing_enrollment', 'processing_wake')


def counts(config, account_id):
    stores.account_id_checked(account_id)
    conn = db.connect(config.database_path)
    try:
        report = {'account_id': account_id,
                  'account': conn.execute('SELECT 1 FROM account WHERE id = ?', (account_id,)).fetchone() is not None,
                  'data_key': conn.execute('SELECT 1 FROM processing_account_key WHERE account_id = ?',
                                           (account_id,)).fetchone() is not None,
                  'rows': {t: conn.execute(f'SELECT count(*) FROM {t} WHERE account_id = ?', (account_id,)).fetchone()[0]
                           for t in TABLES},
                  'chunks_by_location': dict(conn.execute('SELECT location, count(*) FROM processing_chunk '
                                                          'WHERE account_id = ? GROUP BY location', (account_id,))),
                  'segments_by_tier': dict(conn.execute('SELECT tier, count(*) FROM processing_segment '
                                                        'WHERE account_id = ? GROUP BY tier', (account_id,))),
                  'forgets_by_state': dict(conn.execute('SELECT state, count(*) FROM processing_forget '
                                                        'WHERE account_id = ? GROUP BY state', (account_id,))),
                  'pending_purges': dict(conn.execute('SELECT location, count(*) FROM processing_purge '
                                                      'WHERE account_id = ? GROUP BY location', (account_id,)))}
    finally:
        conn.close()
    store = stores.Store(config)
    files = store.files(account_id)
    report['files'] = len(files)
    report['file_bytes'] = sum(store.account_dir(account_id).joinpath(f).stat().st_size for f in files)
    return report


def main(argv=None):
    args = sys.argv[1:] if argv is None else argv
    if len(args) != 1:
        raise SystemExit('usage: python -m recap_server.processing.audit <account_id>')
    try:
        report = counts(Config.from_env(), args[0])
    except ValueError:
        raise SystemExit('account id must be a lowercase UUID') from None
    print(json.dumps(report, sort_keys=True))
    return 0


if __name__ == '__main__':
    sys.exit(main())
