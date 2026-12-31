"""Cloud processing 1.3, per-account separation (brief 3f, contract 1.1 and 8.8): no route or queue function returns
or touches another account's data, and every query names `account_id`.

Three kinds of check: the SQL in `processing/routes.py` and `processing/queue.py` read from the source; the import
rule (nothing outside `processing/` imports it, but `app.py` and `deletion.py`); and two accounts that share even a
segment uid driving every route at each other's ids. Runs against 1.2's real store, keys and forget."""
import ast
import json
import re
from pathlib import Path

import pytest

from processing_helpers import cipher, files, harness as processing_harness
from processing_helpers import T_START, base, begin, chunks, complete, headers, manifest, opuslog, put_chunk, \
    result_body, uid, upload
from recap_server import db
from recap_server.processing import queue

PACKAGE = Path(__file__).parent.parent / 'recap_server'
PROCESSING = PACKAGE / 'processing'
CHECKED = ('routes.py', 'queue.py')
ALL_ACCOUNTS = '/* all accounts: ids only */'
# The only functions that may read across accounts, each for ids only (fair pick, jobs left running, the worker's own
# state, a busy worker, the 7-day sweep when run for every account).
CROSS_ACCOUNT = {'pick', 'recover_running', 'status', 'abandon_stale_uploads'}
# Functions that take a connection but no account: the worker's own state, and the pick that chooses the account.
NO_ACCOUNT = {'pick', 'claim_next', 'recover_running', '_worker_state', 'abandon_stale_uploads'}
# `_account` is where a route gets its account: from the session, never from the request's body or path.
FROM_SESSION = {'_account'}


def _sql_of(call):
    """The SQL text of an `execute` call, with every literal piece joined (names in between become `?`)."""
    parts = []
    for node in ast.walk(call.args[0]):
        if isinstance(node, ast.Constant) and isinstance(node.value, str):
            parts.append(node.value)
    return ' '.join(parts)


def _executes():
    for name in CHECKED:
        tree = ast.parse((PROCESSING / name).read_text())
        for function in [n for n in ast.walk(tree) if isinstance(n, ast.FunctionDef)]:
            for node in ast.walk(function):
                if (isinstance(node, ast.Call) and isinstance(node.func, ast.Attribute) and node.func.attr == 'execute'
                        and node.args):
                    yield name, function.name, _sql_of(node)


def test_every_query_on_account_data_names_the_account():
    seen = 0
    for name, function, sql in _executes():
        tables = set(re.findall(r'\bprocessing_[a-z_]+\b', sql)) - {'processing_worker_state', 'processing_job_one_open'}
        if not tables:
            continue
        seen += 1
        if ALL_ACCOUNTS in sql:
            assert function in CROSS_ACCOUNT, (name, function)
            assert re.match(r'\s*/\*[^*]*\*/\s*SELECT\b', sql), (name, function)  # Read only.
            continue
        if sql.lstrip().upper().startswith('INSERT'):
            assert re.search(r'\(\s*(?:[a-z_]+,\s*)*account_id\b', sql) or 'account_id' in sql.split(')')[0], (name, sql)
            continue
        assert re.search(r'\baccount_id = \?', sql), (name, function, sql)
    assert seen > 40  # The check reads the real queries.


def test_every_function_that_takes_a_connection_takes_an_account():
    for name in CHECKED:
        tree = ast.parse((PROCESSING / name).read_text())
        for function in [n for n in ast.walk(tree) if isinstance(n, ast.FunctionDef)]:
            args = [a.arg for a in function.args.args] + [a.arg for a in function.args.kwonlyargs]
            if 'conn' not in args or function.name in NO_ACCOUNT | FROM_SESSION:
                continue
            if function.name == 'work':  # A route's transaction: its account comes from the session, first.
                first = function.body[0]
                calls = [n for n in ast.walk(first) if isinstance(n, ast.Call)]
                assert any(getattr(c.func, 'id', None) == '_account' or getattr(c.func, 'attr', None) == 'authenticate'
                           for c in calls), (name, function.lineno)
                continue
            assert {'account', 'account_id'} & set(args), (name, function.name)


def _mirror_bucket_transport_import(node):
    permitted = {'processing.store': {'remote_client'}, 'processing.tiering': {'upload_verified'}}
    if not isinstance(node, ast.ImportFrom) or node.module not in permitted:
        return False
    assert {alias.name for alias in node.names} <= permitted[node.module], node.module
    return True


@pytest.mark.parametrize('statement', [
    'from .processing.store import remote_client, other',
    'from .processing.tiering import upload_verified, other',
    'from .processing.store import *',
])
def test_mirror_bucket_transport_allowance_rejects_other_symbols(statement):
    with pytest.raises(AssertionError):
        _mirror_bucket_transport_import(ast.parse(statement).body[0])


def test_nothing_outside_processing_imports_it_but_the_app_deletion_and_the_mirror_keys():
    # mirror.py: the per-account mirror keys are the processing data keys (contract 5.2), so it imports `keys`.
    # server_audio.py (SRVAUD1): get_audio plays the account's own processing segments; every query names account_id.
    # AUDKEEP1: it reads moved audio back from the bucket through `tiering.fetch` (account-scoped keys, checked).
    # The STT relay routes take the agent's token and touch only the sealed relay tables.
    # first_recaps / first_recap_requests: app.py registers their routes, runs their maintenance and lets the
    # request upload bound its own stream; both authenticate the account and writer themselves.
    # footnote_voices.py (Footnote voices; its phone routes share voice_routes' writer and API checks): matches against the account's own voice documents through `voices` and
    # `voice_quality` (the same rule, read-only); every read names the token's account_id.
    # Hosted job payloads use only the wrapped key for the isolated hosted storage scope, not processing storage or routes.
    allowed = {'hosted_jobs.py': {'keys'}, 'app.py': {'routes', 'voice_routes', 'worker_api', 'relay', 'first_recaps', 'first_recap_requests'}, 'deletion.py': None, 'mirror.py': {'keys'},
               'server_audio.py': {'opuslog', 'store', 'tiering'}, 'footnote_voices.py': {'voices', 'voice_quality', 'processing.voice_routes'}}
    for source in sorted(PACKAGE.rglob('*.py')):
        if PROCESSING in source.parents:
            continue
        for node in ast.walk(ast.parse(source.read_text())):
            # This bridge may import only the two transport functions, not their modules or other symbols.
            if source.name == 'mirror_audio_bucket.py' and _mirror_bucket_transport_import(node):
                continue
            names = []
            if isinstance(node, ast.ImportFrom) and node.module and 'processing' in node.module.split('.'):
                names = [alias.name for alias in node.names] if node.module.endswith('processing') else [node.module]
            elif isinstance(node, ast.Import):
                names = [alias.name for alias in node.names if 'processing' in alias.name.split('.')]
            if not names:
                continue
            assert source.name in allowed, source.name
            if allowed[source.name] is not None:
                assert set(names) <= allowed[source.name], (source.name, names)


@pytest.fixture
def two(tmp_path):
    harness = processing_harness(tmp_path)
    with harness.client() as client:
        yield harness, client, harness.account(), harness.account()


def _finish(harness, pieces):
    with db.transaction(harness.config.database_path) as conn:
        job = queue.claim_next(conn, harness.clock.now_ms())
        key = cipher(harness, conn, job['account_id'])
        body = key.encrypt(json.dumps(result_body(job['job_id'], job['segment_uid'], pieces)).encode())
        queue.store_result(conn, job['account_id'], job['job_id'], body, harness.clock.now_ms())
    return job


def test_two_accounts_never_see_or_change_each_others_data(two):
    harness, client, a, b = two
    shared = uid()  # Even the same segment uid in both accounts stays two segments.
    a_job = upload(client, a, shared, opuslog(3000, seed=1))['job']
    b_job = upload(client, b, shared, opuslog(5000, seed=2))['job']
    b_only = uid()
    b_open = manifest(opuslog(1024 * 1024 + 1, seed=3))
    assert begin(client, b, b_only, b_open).status_code == 200
    put_chunk(client, b, b_only, b_open['upload_id'], 0, chunks(opuslog(1024 * 1024 + 1, seed=3))[0])
    finished = [_finish(harness, [{'start_ms': T_START + 1, 'end_ms': T_START + 2, 'text': 'only-' + n}])
                for n in ('x', 'y')]
    assert {j['account_id'] for j in finished} == {a.account_id, b.account_id}

    # A's view of the shared uid is A's segment.
    assert client.get(base(shared), headers=headers(a)).json()['segment']['bytes'] == 3000
    assert client.get(base(shared), headers=headers(b)).json()['segment']['bytes'] == 5000
    # Every route at B's ids answers A as if they did not exist.
    ha = headers(a)
    assert client.get(base(b_only), headers=ha).status_code == 404
    assert client.get(base(b_only) + '/uploads', params={'upload_id': b_open['upload_id']}, headers=ha).status_code == 404
    assert put_chunk(client, a, b_only, b_open['upload_id'], 1, b'x').status_code in (404, 422)
    assert complete(client, a, b_only, b_open['upload_id']).status_code == 404
    assert client.post(base(b_only) + '/jobs', json={'kind': 'improve'}, headers=ha).status_code == 404
    for suffix, method, body in (('/result', 'GET', None), ('/release', 'POST', {'reason': 'unreachable'}),
                                 ('/requeue', 'POST', {}), ('/ack', 'POST', {'outcome': 'applied'})):
        answer = client.request(method, f"/v1/processing/jobs/{b_job['job_id']}{suffix}", json=body, headers=ha)
        assert answer.status_code == 404, suffix
    assert 'only-' + ('y' if finished[0]['account_id'] == a.account_id else 'x') not in client.get(
        f"/v1/processing/jobs/{a_job['job_id']}/result", headers=ha).text
    # The feed, status and usage hold A's numbers only.
    feed = client.get('/v1/processing/jobs', headers=ha).json()['jobs']
    assert {j['job_id'] for j in feed} == {a_job['job_id']}
    usage = client.get('/v1/processing/usage', headers=headers(harness.session(a))).json()
    assert usage['audio']['segments'] == 1 and usage['pending_purges'] == 0
    assert usage['audio']['bytes'] == sum(p.stat().st_size for p in files(harness)
                                          if a.account_id in p.parts and 'audio' in p.parts)
    # A's forget of the shared uid and A's switch to This iPhone only leave B alone.
    upload(client, b, uid(), opuslog(3000, seed=4))
    forget = {'forget_id': 'fr-1-0-1', 'segment_uid': shared, 'start_ms': 0, 'end_ms': T_START + 10 ** 9}
    assert client.post('/v1/processing/forgets', json={'forgets': [forget]}, headers=ha).status_code == 200
    assert client.put('/v1/processing/settings', json={'mode': 'iphone'}, headers=ha).status_code == 200
    assert client.get(base(shared), headers=headers(b)).json()['segment']['present'] is True
    assert harness.rows("SELECT count(*) FROM processing_job WHERE account_id = ? AND state = 'queued'",
                        (b.account_id,)) == [(1,)]
    assert harness.rows('SELECT count(*) FROM processing_forget WHERE account_id = ?', (b.account_id,)) == [(0,)]
    assert client.get('/v1/processing/status', headers=headers(b)).json()['waiting'] == 1
    assert client.get('/v1/processing/status', headers=ha).json()['waiting'] == 0
    # The keys differ: A's key cannot open B's files.
    with db.transaction(harness.config.database_path) as conn:
        a_cipher = cipher(harness, conn, a.account_id)
    b_file = next(p for p in files(harness) if b.account_id in p.parts)
    with pytest.raises(Exception):
        a_cipher.decrypt(b_file.read_bytes())
