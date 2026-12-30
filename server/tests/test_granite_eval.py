"""Retrieval prototype checks that need neither model files nor model dependencies."""

import json
import sqlite3
import unittest
from contextlib import closing
from pathlib import Path
from tempfile import TemporaryDirectory

from recap_server import db, migrate, mirror
from recap_server.config import Config
from tools.granite_eval import (
    BackupMirror, FixtureMirror, KeywordRanker, Passage, Question, fuse, in_scope, score, validate_labels,
)


ACCOUNT = '00000000-0000-4000-8000-000000000001'
OTHER = '00000000-0000-4000-8000-000000000002'
STARTED = 1_700_000_000_000


class GraniteEvalTests(unittest.TestCase):
    def test_grouped_keyword_search_and_member_scope(self):
        passages = [
            Passage('first', ACCOUNT, 'sam', 'call', 0, 1, 'The dentist called.'),
            Passage('second', ACCOUNT, 'sam', 'call', 1, 2, 'Noon is fine.'),
            Passage('same-account', ACCOUNT, 'jo', 'call', 2, 3, 'The dentist chose noon.'),
            Passage('other-account', OTHER, 'sam', 'call', 0, 1, 'The dentist chose noon.'),
        ]
        scope = ACCOUNT, 'sam'
        scoped = [passage for passage in passages if in_scope(passage, scope)]
        with closing(sqlite3.connect(':memory:')) as conn:
            ranker = KeywordRanker(FixtureMirror(conn, ACCOUNT, scoped), scoped)
            self.assertEqual(ranker.rank('dentist noon', 3), ['first', 'second'])
            self.assertEqual(ranker.rank('When did the dentist call?', 3), [])
            self.assertEqual(ranker.rank_any('When did the dentist call?', 3), ['first', 'second'])
            self.assertEqual(ranker.rank_any('When?', 3), [])

    def test_alternate_gold_and_scope_labels(self):
        passages = {
            id: Passage(id, ACCOUNT, None, 'call', n, n + 1, 'Text.')
            for n, id in enumerate(('one', 'two', 'alternate'))
        }
        question = Question('q', ACCOUNT, None, 'Which?', 'Keyword', ('one', 'two'), (('alternate',),),
                            ('irrelevant',), ('other-account',), 'evidence')
        all_ids = set(passages) | {'irrelevant', 'other-account'}
        validate_labels(question, set(passages), all_ids)
        with self.assertRaises(ValueError):
            validate_labels(question, {'one', 'two'}, all_ids)
        with self.assertRaises(ValueError):
            validate_labels(question, all_ids, all_ids)

        partial = score(question, ['one'], passages)
        self.assertTrue(partial['hit'])
        self.assertEqual(partial['recall'], 0.5)
        self.assertFalse(partial['complete'])
        alternate = score(question, ['alternate'], passages)
        self.assertEqual(alternate['recall'], 1)
        self.assertTrue(alternate['complete'])

    def test_reciprocal_rank_fusion_keeps_a_semantic_candidate(self):
        self.assertEqual(fuse(['keyword', 'seen-in-both'], ['semantic', 'seen-in-both'], 3),
                         ['seen-in-both', 'keyword', 'semantic'])

    def test_backup_uses_real_mirror_scope_search_and_timing(self):
        with TemporaryDirectory() as directory:
            config = Config(Path(directory))
            migrate.migrate(config.database_path)
            with db.transaction(config.database_path) as conn:
                for account in (ACCOUNT, OTHER):
                    conn.execute('INSERT INTO account(id, created_at) VALUES (?, ?)', (account, STARTED))
                self._write_mirror(conn, config, ACCOUNT, 'clock', 'clock', 'first clock evidence')
                self._write_mirror(conn, config, ACCOUNT, 'offset', 'offset', 'second offset evidence')
                self._write_mirror(conn, config, ACCOUNT, 'estimated', 'none', 'unreliable evidence')
                self._write_mirror(conn, config, OTHER, 'clock', 'clock', 'other tenant evidence')

            before = config.database_path.read_bytes()
            backup = BackupMirror(config, ACCOUNT)
            passages = backup.passages()
            self.assertEqual([clip.id for clip in passages], ['clock:0', 'offset:0'])
            self.assertEqual(passages[0].clock_start_ms, STARTED + 1_250)
            self.assertIsNone(passages[1].clock_start_ms)
            self.assertEqual([(clip.start_s, clip.end_s) for clip in passages], [(1.25, 2.5), (1.25, 2.5)])
            self.assertEqual([clip.text for clip in passages], ['first clock evidence', 'second offset evidence'])
            ranker = KeywordRanker(backup, passages)
            self.assertEqual(ranker.rank('first clock', 3), ['clock:0'])
            self.assertEqual(ranker.rank('other tenant', 3), [])
            self.assertEqual(ranker.rank_any('Where is the other tenant?', 3), [])
            self.assertEqual(ranker.rank('unreliable evidence', 3), [])
            self.assertEqual(config.database_path.read_bytes(), before)
            self.assertFalse(Path(f'{config.database_path}-wal').exists())

    def test_empty_backup_does_not_create_a_mirror_key(self):
        with TemporaryDirectory() as directory:
            config = Config(Path(directory))
            migrate.migrate(config.database_path)
            with self.assertRaisesRegex(ValueError, 'No mirrored conversations'):
                BackupMirror(config, ACCOUNT).passages()
            self.assertFalse(config.mirror_key_path.exists())

    @staticmethod
    def _write_mirror(conn, config, account, id, timing, text):
        document = {
            'started_at': STARTED,
            'title': id,
            'transcript_timing': timing,
            'lines': [{'idx': 0, 'start_ms': 1_250, 'end_ms': 2_500, 'text': text}],
        }
        mirror.upsert(conn, config, account, mirror.payload(json.dumps(document).encode(), id))


if __name__ == '__main__':
    unittest.main()
