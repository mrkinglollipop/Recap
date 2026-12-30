"""Semantic retrieval ownership, durability, freshness and privacy tests."""

import asyncio
import json
import socket
import threading
import time
import unittest
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from tempfile import TemporaryDirectory
from types import SimpleNamespace
from unittest.mock import patch

import numpy as np

from recap_server import db, migrate, mirror, semantic_search as semantic
from recap_server.config import Config

ACCOUNT = '00000000-0000-4000-8000-000000000001'
OTHER = '00000000-0000-4000-8000-000000000002'
STARTED = 1_700_000_000_000


class Encoder:
    model_version = 'semantic-engine-test-v1'

    def __init__(self):
        self.calls = []
        self.before_encode = None

    def encode(self, texts):
        self.calls.extend(texts)
        if self.before_encode is not None:
            self.before_encode(texts)
        return np.asarray([(1, 0) if 'question' not in text else (2, 0) for text in texts], dtype=np.float32)


class HitEncoder(Encoder):
    """Texts containing 'hit' (and the query) match strongly; everything else scores about 0.7."""
    model_version = 'semantic-engine-test-hit-v1'

    def encode(self, texts):
        return np.asarray([(1, 0) if 'hit' in text or text == 'question' else (0.7, 0.714) for text in texts],
                          dtype=np.float32)


class SemanticSearchTests(unittest.TestCase):
    def setUp(self):
        directory = TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.config = Config(Path(directory.name), disk_floor=0)
        migrate.migrate(self.config.database_path)
        with db.transaction(self.config.database_path) as conn:
            for account in (ACCOUNT, OTHER):
                conn.execute('INSERT INTO account(id, created_at) VALUES (?, ?)', (account, 0))
        self.encoder = Encoder()
        self.service = self.new_service()

    def new_service(self, encoder=None):
        service = semantic.SemanticSearch(self.config, encoder or self.encoder)
        self.addCleanup(service.close)
        return service

    def put(self, id, *texts, account=ACCOUNT, allowed=True, started=STARTED, mode='clock'):
        document = {
            'started_at': started, 'ended_at': started + 9_000, 'title': id,
            'updated_at': STARTED + 30_000, 'transcript_timing': mode,
            'lines': [{'idx': idx, 'start_ms': 500 + idx * 1_000, 'end_ms': 750 + idx * 1_000,
                       'speaker': 'Jamie', 'text': text} for idx, text in enumerate(texts)],
            'people': [{'id': 'jamie', 'name': 'Jamie', 'aliases': ['Jay']}],
            'topics': [{'id': 'calendar', 'name': 'Calendar'}],
        }
        if allowed is not None:
            document['semantic_search_allowed'] = allowed
        with db.transaction(self.config.database_path) as conn:
            mirror.upsert(conn, self.config, account, mirror.payload(json.dumps(document).encode(), id))

    def rows(self, account=ACCOUNT):
        with mirror.Mirror(self.config, account)._source() as source:
            return dict(source.execute(
                "SELECT conversation_id || ':' || CAST(line_idx AS TEXT), body "
                'FROM mirror_semantic_vectors WHERE account_id = ?',
                (account,),
            ))

    def await_build(self, service=None):
        service = service or self.service
        service._executor.submit(lambda: None).result(timeout=10)

    def retrieve(self, account=ACCOUNT, service=None, **filters):
        service = service or self.service
        self.await_build(service)
        service.search(account, 'question', **filters)
        self.await_build(service)
        return service.search(account, 'question', **filters)

    def forget(self, start, end, account=ACCOUNT):
        with db.transaction(self.config.database_path) as conn:
            conn.execute(
                'INSERT INTO processing_forget(account_id, forget_id, segment_uid, start_ms, end_ms, whole, state, '
                'received_at) VALUES (?, ?, ?, ?, ?, 0, ?, ?)',
                (account, f'{start}:{end}', 'segment', start, end, 'pending', 0),
            )

    def test_weak_matches_are_dropped(self):
        self.put('c', 'a line', 'hit line')
        encoder = HitEncoder()
        service = self.new_service(encoder)
        self.assertEqual([p['text'] for p in self.retrieve(service=service)['passages']], ['hit line'])

    def test_context_lines_skip_forgotten_and_stay_in_conversation(self):
        self.put('c', 'zero', 'one', 'hit question', 'three', 'four', 'five')
        self.put('d', 'other conversation')
        self.forget(STARTED + 500 + 3_000, STARTED + 750 + 3_000)  # line 3
        service = self.new_service(HitEncoder())
        results = self.retrieve(service=service, conversation_id='c', context=2, limit=1)
        hit = results['passages'][0]
        self.assertEqual(hit['text'], 'hit question')
        self.assertEqual([line['text'] for line in hit['before']], ['zero', 'one'])
        self.assertEqual([line['text'] for line in hit['after']], ['four', 'five'])
        self.assertNotIn('before', self.retrieve(service=service, conversation_id='c', context=0, limit=1)['passages'][0])
        with self.assertRaises(ValueError):
            self.service.search(ACCOUNT, 'question', context=6)

    def test_default_deny_timing_filters_and_account_scope(self):
        self.put('same-id', '  current exact quote  ', mode='offset')
        self.put('same-id', 'other account private to it', account=OTHER)
        self.put('legacy', 'old device never opted in', allowed=None)
        self.put('estimated', 'timing is estimated', mode='none')
        self.put('explicit-deny', 'phone marked private', allowed=False)

        results = self.retrieve(conversation_id='same-id', from_=STARTED, to=STARTED + 1,
                                person='JAY', topic='Calendar')
        self.assertEqual(results['status'], 'ready')
        passage, = results['passages']
        self.assertEqual(
            {name: passage[name] for name in passage if name != 'score'},
            {'conversation_id': 'same-id', 'line_start_idx': 0, 'line_end_idx': 0,
             'start_ms': 500, 'end_ms': 750, 'conversation_started_at': STARTED,
             'transcript_timing': 'offset', 'text': '  current exact quote  ', 'speaker': 'Jamie'},
        )
        self.assertEqual(self.retrieve(to=STARTED), {'status': 'ready', 'passages': []})
        self.assertEqual(self.retrieve(conversation_id='legacy'), {'status': 'ready', 'passages': []})
        self.assertNotIn('other account private to it', self.encoder.calls)
        self.assertNotIn('old device never opted in', self.encoder.calls)
        self.assertNotIn('timing is estimated', self.encoder.calls)
        self.assertNotIn('phone marked private', self.encoder.calls)
        self.assertEqual(self.retrieve(OTHER)['passages'][0]['text'], 'other account private to it')

    def test_sealed_vectors_survive_restart_and_unchanged_lines_survive_edit(self):
        self.put('recap', 'keep this', 'replace this')
        self.retrieve()
        first = self.rows()
        self.assertEqual(set(first), {'recap:0', 'recap:1'})
        self.assertTrue(all(b'keep this' not in value for value in first.values()))
        self.service.close()

        restarted = self.new_service(Encoder())
        self.assertEqual(len(self.retrieve(service=restarted)['passages']), 2)
        self.assertNotIn('keep this', restarted._encoder.calls)
        self.assertNotIn('replace this', restarted._encoder.calls)
        self.put('recap', 'keep this', 'replacement revision')
        self.assertEqual(self.rows(), {'recap:0': first['recap:0']})
        results = self.retrieve(service=restarted)
        self.assertEqual({row['text'] for row in results['passages']}, {'keep this', 'replacement revision'})
        self.assertNotIn('keep this', restarted._encoder.calls)
        self.assertIn('replacement revision', restarted._encoder.calls)

    def test_later_historical_private_rule_withdraws_vector_on_projection_commit(self):
        self.put('old-recap', 'now private', started=100)
        self.put('outside', 'still allowed', started=10_000)
        self.retrieve()
        self.assertIn('old-recap:0', self.rows())
        projection = {
            'folder_catalog': [], 'ask_files': [], 'rules': [], 'health': None,
            'rule_intervals': [{'rule_id': 'private-rule', 'start_time': 9_100, 'end_time': 9_200,
                                'private_level': 'noCloudAI', 'transcriber': None}],
            'projection_updated_at': STARTED,
        }
        with db.transaction(self.config.database_path) as conn:
            mirror.upsert_account(conn, self.config, ACCOUNT, mirror.account_payload(json.dumps(projection).encode()))
        self.assertEqual(set(self.rows()), {'outside:0'})
        self.assertEqual(self.retrieve()['passages'][0]['text'], 'still allowed')
        self.assertEqual(self.encoder.calls.count('now private'), 1)

    def test_opt_out_delete_and_processing_forget_remove_vectors(self):
        self.put('recap', 'line erased', 'line remains')
        self.put('other', 'other erased', account=OTHER)
        self.retrieve()
        self.retrieve(OTHER)
        self.forget(STARTED + 600, STARTED + 700)
        self.assertEqual(self.rows(), {})
        self.assertEqual(set(self.rows(OTHER)), {'other:0'})
        self.assertEqual([row['text'] for row in self.retrieve()['passages']], ['line remains'])
        self.put('recap', 'line erased', 'line remains', allowed=False)
        self.assertEqual(self.rows(), {})
        self.assertEqual(self.retrieve()['passages'], [])
        self.put('recap', 'line erased', 'line remains')
        self.retrieve()
        with db.transaction(self.config.database_path) as conn:
            conn.execute('DELETE FROM mirror_conversations WHERE account_id = ?', (ACCOUNT,))
        self.assertEqual(self.rows(), {})
        self.assertEqual(self.service.search(ACCOUNT, 'question')['passages'], [])
        with db.transaction(self.config.database_path) as conn:
            self.assertEqual(dict(conn.execute('SELECT account_id, count FROM semantic_vector_usage')),
                             {ACCOUNT: 0, OTHER: 1})
            conn.execute('DELETE FROM account WHERE id = ?', (OTHER,))
            self.assertEqual(dict(conn.execute('SELECT account_id, count FROM semantic_vector_usage')),
                             {ACCOUNT: 0})
            self.assertEqual(conn.execute('PRAGMA foreign_key_check').fetchall(), [])
        self.assertEqual(self.rows(OTHER), {})
        self.assertEqual(self.service.search(OTHER, 'question'), {'status': 'ready', 'passages': []})

    def test_processing_forget_during_build_stops_later_batches_and_unsafe_commit(self):
        self.put('recap', 'first in progress', 'next batch')
        entered, release = threading.Event(), threading.Event()
        self.addCleanup(release.set)

        def hold(texts):
            if texts == ['first in progress']:
                entered.set()
                if not release.wait(10):
                    raise RuntimeError('test synchronization failed')

        self.encoder.before_encode = hold
        with patch.object(semantic, 'BATCH_SIZE', 1):
            self.assertEqual(self.service.search(ACCOUNT, 'question')['status'], 'indexing')
            self.assertTrue(entered.wait(10))
            self.forget(STARTED, STARTED + 3_000)
            release.set()
            self.await_build()
        self.assertNotIn('next batch', self.encoder.calls)
        self.assertEqual(self.rows(), {})
        self.assertEqual(self.retrieve()['passages'], [])

    def test_edit_during_query_does_not_return_old_quote(self):
        self.put('recap', 'current quote')
        self.retrieve()

        def edit_in_query(texts):
            if texts == ['question']:
                self.encoder.before_encode = None
                self.put('recap', 'edited while ranking')

        self.encoder.before_encode = edit_in_query
        result = self.service.search(ACCOUNT, 'question')
        self.assertEqual(result, {'status': 'partial', 'passages': []})
        self.await_build()
        self.assertEqual(self.service.search(ACCOUNT, 'question')['passages'][0]['text'], 'edited while ranking')

    def test_corpus_limit_keeps_searchable_recent_data_with_partial_status(self):
        with patch.object(semantic, 'MAX_LINES', 2):
            self.put('old', 'older evidence', started=1)
            self.put('middle', 'middle evidence', started=2)
            self.put('new', 'new evidence', started=3)
            result = self.retrieve()
            self.assertEqual(result['status'], 'partial')
            self.assertEqual({clip['conversation_id'] for clip in result['passages']}, {'middle', 'new'})
            self.assertEqual(set(self.rows()), {'middle:0', 'new:0'})
            self.assertNotIn('older evidence', self.encoder.calls)
            archived = self.retrieve(conversation_id='old')
            self.assertEqual(archived['status'], 'ready')
            self.assertEqual([clip['text'] for clip in archived['passages']], ['older evidence'])
            by_date = self.retrieve(from_=1, to=2)
            self.assertEqual(by_date['status'], 'ready')
            self.assertEqual([clip['conversation_id'] for clip in by_date['passages']], ['old'])
            self.assertEqual(self.encoder.calls.count('older evidence'), 1)
            self.assertEqual(set(self.rows()), {'old:0', 'middle:0', 'new:0'})

    def test_unrelated_mirror_update_keeps_committed_index_progress(self):
        self.put('recap', 'first message', 'second message')

        def put_during_build(texts):
            if texts == ['first message']:
                self.put('new-sync', 'later synced clip')

        self.encoder.before_encode = put_during_build
        with patch.object(semantic, 'BATCH_SIZE', 1):
            self.service.search(ACCOUNT, 'question')
            self.await_build()
            self.assertEqual(set(self.rows()), {'recap:0', 'recap:1'})
            result = self.retrieve()
        self.assertEqual(result['status'], 'ready')
        self.assertEqual(set(self.rows()), {'new-sync:0', 'recap:0', 'recap:1'})
        self.assertEqual(self.encoder.calls.count('first message'), 1)
        self.assertEqual(self.encoder.calls.count('second message'), 1)

    def test_idle_backfill_embeds_every_account_without_a_search(self):
        self.put('recap', 'first message', 'second message', 'third message')
        self.put('other', 'other account line', account=OTHER)
        self.put('legacy', 'old device never opted in', allowed=None)
        # Backfill defers to a loaded or low-memory host; this test is about what it embeds, not when,
        # so it must not depend on the machine running the suite (test_backfill_waits_... covers the wait).
        with patch.object(semantic, 'BATCH_SIZE', 1), patch.object(semantic, 'BACKFILL_PACE_SECONDS', 0), \
                patch.object(self.service, '_host_is_quiet', return_value=True):
            for _ in range(6):
                self.service.backfill_tick()
                self.await_build()
        self.assertEqual(set(self.rows()), {'recap:0', 'recap:1', 'recap:2'})
        self.assertEqual(set(self.rows(OTHER)), {'other:0'})
        self.assertNotIn('old device never opted in', self.encoder.calls)
        calls = len(self.encoder.calls)
        with patch.object(self.service, '_host_is_quiet', return_value=True):
            self.service.backfill_tick()
        self.await_build()
        self.assertEqual(len(self.encoder.calls), calls)

    def test_backfill_waits_while_the_host_is_busy(self):
        self.put('recap', 'first message')
        with patch.object(self.service, '_host_is_quiet', return_value=False):
            self.service.backfill_tick()
            self.await_build()
        self.assertEqual(self.rows(), {})
        self.assertEqual(self.encoder.calls, [])

    def test_index_deadline_retains_timeout_instead_of_model_failure(self):
        self.put('recap', 'ready to index')

        def fail(_texts):
            raise TimeoutError('simulated native deadline')

        self.encoder.before_encode = fail
        with patch.object(semantic, 'TIMEOUT_RETRY_SECONDS', 30):
            self.assertEqual(self.service.search(ACCOUNT, 'question')['status'], 'indexing')
            self.await_build()
            with self.assertRaisesRegex(TimeoutError, '^Granite indexing timed out$'):
                self.service.search(ACCOUNT, 'question')


def test_socket_deadline_reaches_shared_api_fallback(only_loopback):
    from recap_server import granite_runtime, semantic_routes
    from recap_server.granite_worker import _handle

    class Model:
        def encode(self, texts, **_):
            return np.ones((len(texts), granite_runtime.GRANITE_DIMENSIONS), dtype=np.float32)

    with TemporaryDirectory() as directory, socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as listener:
        root = Path(directory)
        path = str(root / 'g.sock')
        config = Config(root, granite_socket=Path(path), disk_floor=0)
        migrate.migrate(config.database_path)
        with db.transaction(config.database_path) as conn:
            conn.execute('INSERT INTO account(id, created_at) VALUES (?, ?)', (ACCOUNT, 0))
            document = {
                'started_at': STARTED, 'ended_at': STARTED + 5_000, 'title': 'recap',
                'semantic_search_allowed': True,
                'lines': [{'idx': 0, 'start_ms': 100, 'end_ms': 200, 'text': 'Bring the wheelbarrow.'}],
            }
            mirror.upsert(conn, config, ACCOUNT, mirror.payload(json.dumps(document).encode(), 'recap'))

        listener.bind(path)
        listener.listen(1)
        listener.settimeout(5)
        only_loopback.add(path)
        service = semantic.SemanticSearch(config)
        request_received, deadline_checked = threading.Event(), threading.Event()
        receive_frame = granite_runtime.recv_frame

        async def search():
            context = SimpleNamespace(semantic_engine=service, semantic_slot=asyncio.Lock(),
                                      supervisor=SimpleNamespace(adopt=asyncio.create_task))
            return await semantic_routes.search(context, ACCOUNT, 'What should I bring?')

        def serve():
            connection, _ = listener.accept()
            with connection:
                _handle(connection, Model())  # Index the transcript.
            connection, _ = listener.accept()
            with connection:
                deadline = time.monotonic() + 5
                receive_frame(connection, granite_runtime.MAX_REQUEST_BYTES, deadline)
                request_received.set()
                # Withhold the response until the caller closes on its deadline.
                assert connection.recv(1) == b''

        def expire_response(sock, maximum, deadline):
            assert request_received.wait(10)

            def expired():
                deadline_checked.set()
                return deadline

            with patch.object(granite_runtime, 'time', SimpleNamespace(monotonic=expired)):
                return receive_frame(sock, maximum, deadline)

        try:
            with ThreadPoolExecutor(max_workers=1) as worker:
                served = worker.submit(serve)
                assert service.search(ACCOUNT, 'question')['status'] == 'indexing'
                service._executor.submit(lambda: None).result(timeout=10)
                assert granite_runtime.SOCKET_TIMEOUT < semantic_routes.SEARCH_SECONDS
                with patch.object(granite_runtime, 'recv_frame', expire_response):
                    result = asyncio.run(search())
                served.result(timeout=5)

            assert deadline_checked.is_set()
            assert result == {'status': 'unavailable', 'reason': 'timeout', 'passages': []}
            assert [row['id'] for row in mirror.Mirror(config, ACCOUNT).search('wheelbarrow')] == ['recap']
        finally:
            service.close()


if __name__ == '__main__':
    unittest.main()
