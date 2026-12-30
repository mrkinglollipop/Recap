"""Mirror route/replacement contract and the Python API MCP2b consumes."""
import json
import os
import pickle
import subprocess
import sys
import time
from dataclasses import replace
from pathlib import Path

import pytest

from conftest import Harness
from recap_server import db, mirror
from recap_server.config import Config
from recap_server.errors import Failure

PATH = '/v1/mirror/conversations/'


def conversation(**changes):
    result = {
        'started_at': '2026-01-10T10:00:00Z', 'ended_at': '2026-01-10T11:00:00Z',
        'updated_at': '2026-01-10T12:00:00Z', 'title': 'Planning Saturday', 'gist': 'Budget for the garden',
        'summary_sections': [{'heading': 'Decisions', 'body': 'Plant lavender near the shed'}],
        'lines': [{'idx': 1, 'start_ms': 1000, 'end_ms': 2000, 'speaker': 'Mark', 'text': 'Buy a wheelbarrow'},
                  {'idx': 0, 'start_ms': 0, 'end_ms': 1000, 'speaker': 'Jane', 'text': 'Hello there'}],
        'follow_ups': [{'id': 'f1', 'text': 'Order seeds', 'owner': 'Mark', 'person': 'p1',
                        'due': '2026-01-11', 'status': 'open'}],
        'people': [{'id': 'p1', 'name': 'Jane', 'aliases': ['J']}],
        'topics': [{'id': 't1', 'name': 'Garden'}],
    }
    result.update(changes)
    return result


def upload(client, account, id='c1', body=None):
    response = client.put(PATH + id, headers=account.headers, json=body if body is not None else conversation())
    assert response.status_code == 204, response.text


def store(harness, account):
    return mirror.Mirror(harness.config, account.account_id)


def test_writer_only_and_current_writer_changes(harness, client):
    writer = harness.account()
    reader = harness.session(writer)
    upload(client, writer)
    for method, path in (('PUT', PATH + 'c1'), ('DELETE', PATH + 'c1'), ('DELETE', '/v1/mirror')):
        response = client.request(method, path, content=b'invalid JSON', headers=reader.headers)
        assert response.status_code == 409 and response.json() == {'error': 'not-writer'}
    assert client.get('/v1/mirror/status', headers=reader.headers).json()['count'] == 1
    harness.make_writer(reader)
    assert client.put(PATH + 'c1', headers=writer.headers, json=conversation()).json() == {'error': 'not-writer'}
    upload(client, reader)
    assert client.delete(PATH + 'c1', headers=reader.headers).status_code == 204
    with db.transaction(harness.config.database_path) as conn:
        conn.execute('DELETE FROM writer WHERE account_id = ?', (writer.account_id,))
    assert client.delete('/v1/mirror', headers=reader.headers).json() == {'error': 'not-writer'}


@pytest.mark.parametrize('method,path', [('PUT', PATH + 'c1'), ('DELETE', PATH + 'c1'),
                                          ('DELETE', '/v1/mirror'), ('GET', '/v1/mirror/status')])
def test_authentication_required(client, method, path):
    response = client.request(method, path, json=conversation())
    assert response.status_code == 401 and response.json() == {'error': 'signed-out'}


def test_idempotent_whole_replacement_and_status(harness, client):
    account = harness.account()
    upload(client, account)
    first = store(harness, account).get_conversation('c1', True)
    upload(client, account)
    assert store(harness, account).get_conversation('c1', True) == first
    assert [r['idx'] for r in first['lines']] == [0, 1]
    assert harness.rows('SELECT count(*) FROM mirror_fts') == [(1,)]
    assert client.get('/v1/mirror/status', headers=account.headers).json() == {
        'count': 1, 'last_updated': mirror.timestamp('2026-01-10T12:00:00Z')}
    upload(client, account, body=conversation(title='Replacement', gist='', summary_sections=[], lines=[],
                                             follow_ups=[], people=[], topics=[]))
    updated = store(harness, account).get_conversation('c1', True)
    assert updated['title'] == 'Replacement'
    assert updated['lines'] == updated['follow_ups'] == updated['people'] == updated['topics'] == []
    assert store(harness, account).search('wheelbarrow') == []
    assert store(harness, account).search('Replacement')[0]['id'] == 'c1'
    assert store(harness, account).list_people() == store(harness, account).list_topics() == []


def test_older_put_is_acknowledged_without_replacing_newer_data(harness, client):
    account = harness.account()
    upload(client, account, body=conversation(updated_at='2026-01-10T13:00:00Z', title='Newest'))

    response = client.put(PATH + 'c1', headers=account.headers,
                          json=conversation(updated_at='2026-01-10T12:00:00Z', title='Stale retry'))

    assert response.status_code == 204
    saved = store(harness, account).get_conversation('c1', True)
    assert saved['title'] == 'Newest'
    assert saved['updated_at'] == mirror.timestamp('2026-01-10T13:00:00Z')


def test_conditional_delete_does_not_remove_newer_recreated_conversation(harness, client):
    account = harness.account()
    upload(client, account, body=conversation(updated_at='2026-01-10T13:00:00Z', title='Recreated'))

    response = client.delete(PATH + 'c1', headers=account.headers,
                             params={'updated_at': '2026-01-10T12:00:00Z'})

    assert response.status_code == 204
    assert store(harness, account).get_conversation('c1')['title'] == 'Recreated'
    assert client.delete(PATH + 'c1', headers=account.headers,
                         params={'updated_at': '2026-01-10T13:00:00Z'}).status_code == 204
    assert store(harness, account).get_conversation('c1') is None


def test_conditional_delete_accepts_unix_milliseconds(harness, client):
    account = harness.account()
    upload(client, account, body=conversation(updated_at='2026-01-10T13:00:00Z', title='Recreated'))
    newer = mirror.timestamp('2026-01-10T13:00:00Z')

    assert client.delete(PATH + 'c1', headers=account.headers,
                         params={'updated_at': str(newer - 1)}).status_code == 204
    assert store(harness, account).get_conversation('c1')['title'] == 'Recreated'
    assert client.delete(PATH + 'c1', headers=account.headers,
                         params={'updated_at': str(newer)}).status_code == 204
    assert store(harness, account).get_conversation('c1') is None


def test_over_quota_replacement_restores_the_accepted_conversation(harness):
    account = harness.account()
    original = mirror.payload(json.dumps(conversation()).encode(), 'c1')
    replacement = mirror.payload(json.dumps(conversation(title='Rejected', lines=[{
        'idx': 0, 'start_ms': 0, 'end_ms': 1, 'speaker': 'Jane', 'text': 'x' * 2000,
    }])).encode(), 'c1')
    with db.transaction(harness.config.database_path) as conn:
        mirror.upsert(conn, harness.config, account.account_id, original)
        before = mirror._usage(conn, account.account_id)
        limited = replace(harness.config, mirror_quota_bytes=before[1] + 10)
        with pytest.raises(Failure) as refused:
            mirror.upsert(conn, limited, account.account_id, replacement)
        assert refused.value.status == 507
    saved = store(harness, account).get_conversation('c1', True)
    assert saved['title'] == conversation()['title']
    assert saved['lines'][0]['text'] == 'Hello there'


def test_usage_counts_legacy_conversation_with_nullable_new_fields(harness):
    account = harness.account()
    encrypted_fields = [b'x' * 100_000] * 6
    with db.transaction(harness.config.database_path) as conn:
        conn.execute(
            'INSERT INTO mirror_conversations '
            '(account_id, id, started_at, ended_at, title, gist, summary_sections, updated_at) '
            'VALUES (?, ?, ?, ?, ?, ?, ?, ?)',
            (account.account_id, 'legacy', *encrypted_fields),
        )
        assert mirror._usage(conn, account.account_id) == (1, len('legacy') + 600_000)


def test_delete_one_all_and_account_isolation(harness, client):
    a, b = harness.account(), harness.account()
    for account in (a, b):
        upload(client, account, 'c1')
        upload(client, account, 'c2', conversation(follow_ups=[]))
    api = store(harness, a)
    assert client.delete(PATH + 'c1', headers=a.headers).status_code == 204
    assert api.get_conversation('c1') is None
    assert api.get_person('p1')['conversations'][0]['id'] == 'c2'
    assert client.delete(PATH + 'c1', headers=a.headers).status_code == 204
    assert len(store(harness, b).search('wheelbarrow')) == 2
    assert client.delete('/v1/mirror', headers=a.headers).status_code == 204
    assert client.delete('/v1/mirror', headers=a.headers).status_code == 204
    for table in mirror.TABLES:
        assert harness.rows(f'SELECT count(*) FROM mirror_{table} WHERE account_id = ?', (a.account_id,)) == [(0,)]
    assert api.search('garden') == []
    assert api.query('SELECT count(*) FROM conversations')['rows'] == [[0]]
    assert client.get('/v1/mirror/status', headers=a.headers).json() == {'count': 0, 'last_updated': None}
    assert len(store(harness, b).list_conversations()) == 2
    assert harness.rows('SELECT count(*) FROM object') == [(0,)]


def test_search_all_indexed_fields_and_filters(harness, client):
    a, b = harness.account(), harness.account()
    upload(client, a)
    upload(client, b, 'other', conversation(title='Other account unique'))
    api = store(harness, a)
    for term in ('Saturday', 'budget', 'lavender', 'wheelbarrow', 'hello there'):
        assert [r['id'] for r in api.search(term)] == ['c1']
    assert api.search('unique') == []
    for person in ('p1', 'Jane', 'j'):
        assert len(api.search('garden', person=person, topic='garden', from_='2026-01-10', to='2026-01-11')) == 1
    assert api.search('garden', person='Nobody') == []
    assert api.search('garden', topic='Other') == []
    assert api.search('garden', from_='2026-01-11') == []
    assert api.search('garden', to='2026-01-10') == []
    assert api.search('" OR * ()') == []
    assert api.search('!!!') == []
    assert 'lines' not in api.get_conversation('c1')
    assert api.list_people()[0]['aliases'] == ['J']
    assert api.get_person('p1')['conversations'][0]['id'] == 'c1'
    assert api.list_topics()[0]['name'] == 'Garden'
    assert api.get_topic('t1')['conversations'][0]['id'] == 'c1'
    assert api.get_person('missing') is None and api.get_topic('missing') is None
    assert store(harness, b).get_conversation('c1') is None


def test_day_week_and_follow_up_filters(harness, client):
    a = harness.account()
    upload(client, a)
    upload(client, a, 'c2', conversation(started_at='2026-01-11', ended_at=None,
                                        follow_ups=[{'id': 'f2', 'text': 'Call', 'status': 'done', 'due': '2026-01-12'}]))
    upload(client, a, 'c3', conversation(started_at='2026-01-12', ended_at=None, follow_ups=[]))
    api = store(harness, a)
    assert [r['id'] for r in api.list_conversations('2026-01-10', '2026-01-11')] == ['c1']
    assert [r['id'] for r in api.get_day('2026-01-11')['conversations']] == ['c2']
    assert api.get_day('2026-01-11')['follow_ups'][0]['id'] == 'f1'
    week = api.get_week('2026-01-11')
    assert week['from'] == '2026-01-05' and week['to'] == '2026-01-12'
    assert len(week['days']) == 7
    assert [c['id'] for day in week['days'] for c in day['conversations']] == ['c1', 'c2']
    assert [f['id'] for f in api.list_follow_ups(status='open')] == ['f1']
    assert [f['id'] for f in api.list_follow_ups(from_='2026-01-12', to='2026-01-13')] == ['f2']


def test_sql_decrypted_joins_json_and_limits(harness, client):
    a = harness.account()
    upload(client, a)
    api = store(harness, a)
    result = api.query('SELECT c.title, l.text FROM conversations c JOIN transcript_lines l '
                       'ON l.conversation_id = c.id ORDER BY l.idx', row_limit=1)
    assert result == {'columns': ['title', 'text'], 'rows': [['Planning Saturday', 'Hello there']], 'truncated': True}
    assert api.query("SELECT json_extract(summary_sections, '$[0].heading') FROM conversations")['rows'] == [['Decisions']]
    assert api.query('WITH n AS (SELECT count(*) AS total FROM conversations) SELECT total FROM n')['rows'] == [[1]]
    with pytest.raises(ValueError):
        api.query('WITH RECURSIVE n(x) AS (VALUES(1) UNION ALL SELECT x+1 FROM n) SELECT sum(x) FROM n', seconds=0.05)
    with pytest.raises(ValueError):
        api.query('SELECT 1', row_limit=1001)


def test_sql_decrypts_only_what_it_reads_and_build_has_its_own_budget(harness, client, monkeypatch):
    # QRY1: decrypting a large library inside the statement timeout can make even a row count time out.
    a = harness.account()
    upload(client, a)
    api = store(harness, a)
    real = mirror.account_cipher
    opened = []

    class Slow:
        def __init__(self, cipher):
            self.cipher = cipher

        def decrypt(self, value):
            opened.append(value)
            time.sleep(0.02)
            return self.cipher.decrypt(value)

    monkeypatch.setattr(mirror, 'account_cipher', lambda *args: Slow(real(*args)))
    # Building takes longer than the statement's budget, and the statement still runs.
    assert api.query('SELECT count(*) FROM transcript_lines', seconds=0.01)['rows'] == [[2]]
    assert opened == []  # a count decrypts nothing
    assert api.query('SELECT title FROM conversations', seconds=0.01)['rows'] == [['Planning Saturday']]
    assert len(opened) == 1  # only the title
    full = api.query('SELECT * FROM conversations')
    assert full['rows'][0][full['columns'].index('gist')] == 'Budget for the garden'
    before = len(opened)
    assert mirror.Mirror._plan('SELECT p.name FROM topics t, people p', lambda *args: 0) == {
        'topics': set(), 'people': {'name'}}
    assert set(mirror.Mirror._plan('SELECT count(*) FROM profile_facts', lambda *args: 0)) == {
        'profile_facts', 'profiles', 'conversations', 'people'}
    with pytest.raises(ValueError):
        api.query('SELECT * FROM nowhere')
    with pytest.raises(ValueError):
        api.query('DELETE FROM conversations')
    assert len(opened) == before  # refused statements decrypt nothing


# SRV-1: in a fresh process, how much a refused or truncated query grows peak memory. Before the fix the sort below
# held every 1 MB row in RAM (about 1.4-1.9 GB) and the wide select materialized 20 MB rows by the thousand.
MEMORY_PROBE = """
import json, pickle, resource, sys
from pathlib import Path
from recap_server import mirror

def peak_mb():
    value = resource.getrusage(resource.RUSAGE_SELF).ru_maxrss
    return value / (1 << 20 if sys.platform == 'darwin' else 1 << 10)

api = mirror.Mirror(pickle.loads(Path(sys.argv[1]).read_bytes()), sys.argv[2])
api.query('SELECT 1')
before = peak_mb()
try:
    result = api.query(sys.argv[3])
    outcome = {'rows': len(result['rows']), 'truncated': result['truncated']}
except ValueError as error:
    outcome = {'refused': str(error)}
print(json.dumps({**outcome, 'grew_mb': peak_mb() - before}))
"""
HUGE_SORT = ('WITH RECURSIVE r(i,b) AS (SELECT 1, zeroblob(1000000) UNION ALL SELECT i+1, zeroblob(1000000) FROM r '
             'WHERE i<3000) SELECT i FROM r ORDER BY b||i')
WIDE_ROWS = ('WITH RECURSIVE r(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM r WHERE i<1000) SELECT '
             + ', '.join(['zeroblob(1000000)'] * 20) + ' FROM r')


@pytest.mark.parametrize('sql,refusal', [(HUGE_SORT, 'exceeded its limits'), (WIDE_ROWS, 'size limit')])
def test_sql_memory_is_bounded(harness, client, sql, refusal):
    a = harness.account()
    upload(client, a)
    config = harness.root / 'probe-config.pickle'
    config.write_bytes(pickle.dumps(harness.config))
    env = {k: v for k, v in os.environ.items() if not k.startswith('RECAP_')}
    env['PYTHONPATH'] = os.pathsep.join([str(Path(__file__).parent.parent), env.get('PYTHONPATH', '')])
    done = subprocess.run([sys.executable, '-c', MEMORY_PROBE, str(config), a.account_id, sql],
                          env=env, capture_output=True, text=True, timeout=120)
    assert done.returncode == 0, done.stderr
    result = json.loads(done.stdout)
    assert refusal in result.get('refused', ''), result
    assert result['grew_mb'] < 150, result


def test_sql_result_bytes_truncate_and_normal_queries_still_work(harness, client):
    a = harness.account()
    upload(client, a)
    api = store(harness, a)
    result = api.query('WITH RECURSIVE r(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM r WHERE i<20) '
                       'SELECT i, zeroblob(1000000) FROM r')
    assert [row[0] for row in result['rows']] == list(range(1, 9)) and result['truncated'] is True
    assert api.query('SELECT title FROM conversations ORDER BY title') == {
        'columns': ['title'], 'rows': [['Planning Saturday']], 'truncated': False}
    assert api.query('SELECT DISTINCT speaker FROM transcript_lines ORDER BY speaker')['rows'] == [['Jane'], ['Mark']]
    with pytest.raises(ValueError):
        api.query('SELECT ' + ', '.join(['1'] * (mirror.SQL_COLUMN_LIMIT + 1)))


@pytest.mark.parametrize('sql', [
    'DELETE FROM conversations', "UPDATE conversations SET title = 'changed'", 'DROP TABLE people',
    'CREATE TABLE x(a)', "INSERT INTO topics VALUES ('a', 'b', 'c')", "ATTACH DATABASE ':memory:' AS other",
    'PRAGMA query_only=OFF', 'PRAGMA writable_schema=ON', 'BEGIN', 'VACUUM',
    "SELECT load_extension('x')", 'SELECT * FROM session', 'SELECT 1; DELETE FROM people',
    "WITH x AS (SELECT 1) DELETE FROM conversations",
])
def test_sql_refuses_mutations_and_server_tables(harness, client, sql):
    a = harness.account()
    upload(client, a)
    with pytest.raises(ValueError):
        store(harness, a).query(sql)
    assert store(harness, a).get_conversation('c1')['title'] == 'Planning Saturday'


@pytest.mark.parametrize('change', [
    {'started_at': True}, {'ended_at': 1}, {'lines': [{'idx': -1, 'start_ms': 0, 'end_ms': 1, 'text': 'x'}]},
    {'people': [{'id': 'p', 'name': 'Jane', 'aliases': 'J'}]}, {'summary_sections': 'wrong'},
    {'id': 'wrong'}, {'unknown': 1}, {'title': '\ud800'},
])
def test_invalid_replacement_leaves_existing_conversation(harness, client, change):
    a = harness.account()
    upload(client, a)
    before = store(harness, a).get_conversation('c1', True)
    response = client.put(PATH + 'c1', headers=a.headers, content=json.dumps(conversation(**change)).encode())
    assert response.status_code == 422
    assert store(harness, a).get_conversation('c1', True) == before


def test_follow_up_id_conflict_refused_before_replacement(harness, client):
    a = harness.account()
    upload(client, a)
    upload(client, a, 'c2', conversation(follow_ups=[]))
    response = client.put(PATH + 'c2', headers=a.headers, json=conversation(title='Wrong replacement'))
    assert response.status_code == 422
    assert store(harness, a).get_conversation('c2')['title'] == 'Planning Saturday'


def test_mirror_body_has_a_bounded_transcript_sized_limit(tmp_path):
    harness = Harness(tmp_path, mirror_body=10_000)
    a = harness.account()
    with harness.client() as client:
        upload(client, a, body=conversation(gist='x' * 5000))
        response = client.put(PATH + 'c1', headers=a.headers, json=conversation(gist='x' * 10000))
        assert response.status_code == 413 and response.json() == {'error': 'too-large'}
        assert store(harness, a).get_conversation('c1')['gist'] == 'x' * 5000
        assert client.get('/v1/me', headers=a.headers).status_code == 200


def test_account_projection_uses_the_mirror_body_limit(tmp_path):
    harness = Harness(tmp_path, small_body=4096, mirror_body=10_000)
    a = harness.account()
    projection = {'folder_catalog': [], 'ask_files': [], 'rules': [], 'rule_intervals': [],
                  'health': {'generated_at': 1, 'padding': 'x' * 5000}}
    with harness.client() as client:
        assert client.put('/v1/mirror/account', headers=a.headers, json=projection).status_code == 204
        too_large = dict(projection, health={'generated_at': 1, 'padding': 'x' * 10_000})
        response = client.put('/v1/mirror/account', headers=a.headers, json=too_large)
        assert response.status_code == 413 and response.json() == {'error': 'too-large'}


def test_key_config_and_restart(tmp_path):
    config = Config.from_env({'RECAP_DATA_DIR': str(tmp_path), 'RECAP_MIRROR_KEY_FILE': str(tmp_path / 'custom.key')})
    assert config.mirror_key_path == tmp_path / 'custom.key'
    first = mirror.ensure_key(config)
    sealed = first.encrypt(b'example')
    mirror._KEYS.clear()  # a restart reads the file again
    assert mirror.ensure_key(config).decrypt(sealed) == b'example'
    assert config.mirror_key_path.stat().st_mode & 0o777 == 0o600


def test_account_cascade_cleans_fts(harness, client):
    a, b = harness.account(), harness.account()
    upload(client, a)
    upload(client, b)
    with db.transaction(harness.config.database_path) as conn:
        conn.execute('DELETE FROM account WHERE id = ?', (a.account_id,))
    assert harness.rows('SELECT account_id FROM mirror_fts') == [(b.account_id,)]
    assert harness.rows('PRAGMA foreign_key_check') == []
