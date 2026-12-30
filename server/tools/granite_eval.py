"""Offline transcript retrieval benchmark using Recap's mirror search and a local Granite encoder."""

import argparse
import itertools
import json
import math
import os
import re
import sqlite3
import statistics
import sys
import time
import unicodedata
from collections import defaultdict
from contextlib import closing, contextmanager
from dataclasses import dataclass
from pathlib import Path

from cryptography.fernet import InvalidToken

# The script can run from a checkout with the server dependencies installed.
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from recap_server.config import Config
from recap_server.mirror import Mirror, MirrorKeyError

MODEL = 'ibm-granite/granite-embedding-english-r2'
RRF_K = 60
# Phone keyword search's English stop words (Core/Search/KeywordSearch.swift),
# with common short function words and possessive stems included.
STOP_WORDS = frozenset('''
    a am an as at be by do he i if in is it me my no of on or re s so t to up us we
    the and for are but not you all any can had her was one our out has him his how its may who did let she too use
    that with have this will your from they been some when here just than them were what which would there their
    about could other these those where while being does doing into then also each only over such very more most
    must should shall might upon onto off own same both few why yet nor per via don doesn didn isn wasn aren weren
    won wouldn couldn shouldn hasn haven hadn
'''.split())


@dataclass(frozen=True)
class Passage:
    id: str
    account_id: str
    family_member_id: str | None
    conversation_id: str
    start_s: float
    end_s: float
    text: str
    clock_start_ms: int | None = None
    recording_id: str | None = None

    def reference(self):
        result = {'id': self.id, 'conversation_id': self.conversation_id,
                  'start_s': self.start_s, 'end_s': self.end_s}
        if self.clock_start_ms is not None:
            result['clock_start_ms'] = self.clock_start_ms
        if self.recording_id is not None:
            result['recording_id'] = self.recording_id
        return result


@dataclass(frozen=True)
class Question:
    id: str
    account_id: str
    family_member_id: str | None
    question: str
    keyword_query: str
    expected_clip_ids: tuple[str, ...]
    alternate_expected_clip_sets: tuple[tuple[str, ...], ...]
    distractor_clip_ids: tuple[str, ...]
    forbidden_clip_ids: tuple[str, ...]
    category: str

    @property
    def scope(self):
        return self.account_id, self.family_member_id

    @property
    def gold_sets(self):
        return (self.expected_clip_ids, *self.alternate_expected_clip_sets) if self.expected_clip_ids else ()


def read_objects(path):
    with path.open(encoding='utf-8') as source:
        data = json.load(source)
    if not isinstance(data, list) or not data or any(not isinstance(row, dict) for row in data):
        raise ValueError('Expected a nonempty JSON array of objects')
    return data


def string(row, key, *, default=None, nullable=False):
    value = row.get(key, default)
    if value is None and nullable:
        return value
    if not isinstance(value, str) or not value.strip():
        raise ValueError(f'Expected a nonempty string in {key}')
    return value


def clip_ids(values, key):
    if (not isinstance(values, list)
            or any(not isinstance(value, str) or not value.strip() for value in values)
            or len(set(values)) != len(values)):
        raise ValueError(f'Expected distinct clip IDs in {key}')
    return tuple(values)


def require_unique_ids(items):
    if len({item.id for item in items}) != len(items):
        raise ValueError('Duplicate IDs in input')
    return items


def read_passages(path):
    passages = []
    for row in read_objects(path):
        clip_id = string(row, 'id')
        start, end = row.get('start_s'), row.get('end_s')
        if (type(start) not in (int, float) or type(end) not in (int, float)
                or not math.isfinite(start) or not math.isfinite(end) or not 0 <= start <= end):
            raise ValueError('Expected finite clip offsets with 0 <= start_s <= end_s')
        passages.append(Passage(
            clip_id, string(row, 'account_id'), string(row, 'family_member_id', nullable=True),
            string(row, 'conversation_id'), start, end, string(row, 'text'),
            recording_id=string(row, 'recording_id', nullable=True),
        ))
    return require_unique_ids(passages)


def read_questions(path):
    questions = []
    for row in read_objects(path):
        question = string(row, 'question')
        expected = clip_ids(row.get('expected_clip_ids'), 'expected_clip_ids')
        alternatives = row.get('alternate_expected_clip_sets', [])
        if not isinstance(alternatives, list) or (alternatives and not expected):
            raise ValueError('Alternate evidence requires a primary expected clip set')
        alternatives = tuple(clip_ids(clips, 'alternate_expected_clip_sets') for clips in alternatives)
        if any(not clips for clips in alternatives):
            raise ValueError('An alternate evidence set cannot be empty')
        questions.append(Question(
            string(row, 'id'), string(row, 'account_id'), string(row, 'family_member_id', nullable=True),
            question, string(row, 'keyword_query', default=question), expected, alternatives,
            clip_ids(row.get('distractor_clip_ids', []), 'distractor_clip_ids'),
            clip_ids(row.get('forbidden_clip_ids', []), 'forbidden_clip_ids'),
            string(row, 'category', default='uncategorized'),
        ))
    return require_unique_ids(questions)


def in_scope(passage, scope):
    account, member = scope
    return passage.account_id == account and (member is None or passage.family_member_id == member)


class FixtureMirror(Mirror):
    """Supply the two read surfaces used by Mirror.search from an already-scoped fixture."""

    def __init__(self, conn, account_id, passages):
        super().__init__(None, account_id)
        self.conn = conn
        conn.row_factory = sqlite3.Row
        conn.execute(
            'CREATE VIRTUAL TABLE mirror_fts USING fts5('
            'account_id UNINDEXED, conversation_id UNINDEXED, title, gist, summary, transcript)'
        )
        conn.execute('CREATE TABLE conversations(id TEXT PRIMARY KEY, started_at INTEGER)')
        grouped = group_passages(passages)
        for conversation_id, clips in sorted(grouped.items()):
            conn.execute('INSERT INTO conversations VALUES (?, ?)', (conversation_id, int(clips[0].start_s * 1000)))
            conn.execute('INSERT INTO mirror_fts(account_id, conversation_id, transcript) VALUES (?, ?, ?)',
                         (account_id, conversation_id, '\n'.join(clip.text for clip in clips)))
        conn.execute('PRAGMA query_only=ON')

    @contextmanager
    def _source(self):
        yield self.conn

    @contextmanager
    def _snapshot(self, deadline=None, need=None, filters=None):
        yield self.conn


class BackupMirror(Mirror):
    """Existing mirror reads over a standalone, immutable local SQLite backup."""

    @contextmanager
    def _source(self):
        uri = self.config.database_path.resolve().as_uri() + '?mode=ro&immutable=1'
        with closing(sqlite3.connect(uri, uri=True, isolation_level=None)) as conn:
            conn.execute('PRAGMA query_only=ON')
            yield conn

    def passages(self):
        database = self.config.database_path.resolve()
        if not database.is_file() or Path(f'{database}-wal').exists():
            raise ValueError('Supply a standalone SQLite backup with no WAL sidecar')
        # Mirror's key resolver can create a key for an empty mirror. Check that this
        # immutable backup already holds sealed data for the specified account.
        with self._source() as conn:
            if conn.execute(
                'SELECT 1 FROM mirror_conversations WHERE account_id = ? LIMIT 1', (self.account_id,),
            ).fetchone() is None:
                raise ValueError('No mirrored conversations found for the specified account')
        with self._snapshot() as conn:
            rows = conn.execute(
                'SELECT c.id, c.started_at, c.transcript_timing, l.idx, l.start_ms, l.end_ms, l.text '
                'FROM conversations c JOIN transcript_lines l ON l.account_id = c.account_id '
                'AND l.conversation_id = c.id WHERE c.account_id = ? AND c.transcript_timing != ? '
                'ORDER BY c.id, l.idx', (self.account_id, 'none'),
            )
            return [
                Passage(f'{conversation_id}:{idx}', self.account_id, None, conversation_id,
                        start / 1000, end / 1000, text, started_at + start if timing == 'clock' else None)
                for conversation_id, started_at, timing, idx, start, end, text in rows if text.strip()
            ]


def group_passages(passages):
    grouped = defaultdict(list)
    for passage in passages:
        grouped[passage.conversation_id].append(passage)
    for clips in grouped.values():
        clips.sort(key=lambda clip: (clip.start_s, clip.id))
    return grouped


def terms(text):
    # Align passage tie-breaking with FTS5's case- and accent-insensitive matching.
    folded = unicodedata.normalize('NFD', text.casefold())
    folded = ''.join(char for char in folded if unicodedata.category(char) != 'Mn')
    return set(re.findall(r'[^\W_]+', folded))


class KeywordRanker:
    def __init__(self, mirror, passages):
        self.mirror = mirror
        self.grouped = group_passages(passages)
        self.terms_by_id = {clip.id: terms(clip.text) for clip in passages}

    def rank(self, query, limit):
        conversations = (result['id'] for result in self.mirror.search(query))
        return self._passages(conversations, terms(query), limit)

    def rank_any(self, query, limit):
        keywords = terms(query) - STOP_WORDS
        if not keywords:
            return []
        expression = ' OR '.join(f'"{term}"' for term in sorted(keywords))
        with self.mirror._source() as source:
            conversations = (row[0] for row in source.execute(
                'SELECT conversation_id FROM mirror_fts WHERE mirror_fts MATCH ? AND account_id = ? '
                'ORDER BY rank, conversation_id', (expression, self.mirror.account_id),
            ))
            return self._passages(conversations, keywords, limit)

    def _passages(self, conversations, keywords, limit):
        # Mirror.search ranks conversations. Order passages within each result by
        # matched terms and then by position, and interleave conversation results.
        ranked = [
            sorted(self.grouped[conversation_id],
                   key=lambda clip: (-len(keywords & self.terms_by_id[clip.id]), clip.start_s, clip.id))
            for conversation_id in conversations if conversation_id in self.grouped
        ]
        stream = (clip.id for row in itertools.zip_longest(*ranked) for clip in row if clip is not None)
        return list(itertools.islice(stream, limit))


class GraniteEncoder:
    """IBM's Sentence Transformers pooling and normalized dot-product scoring on CPU."""

    def __init__(self, path, batch_size):
        if not path.is_dir():
            raise ValueError('Supply a local Granite model snapshot directory')
        os.environ.update(HF_HUB_OFFLINE='1', TRANSFORMERS_OFFLINE='1', HF_HUB_DISABLE_TELEMETRY='1')
        try:
            from sentence_transformers import SentenceTransformer
        except ImportError:
            raise ValueError('Install sentence-transformers or run with --keyword-only') from None
        self.model = SentenceTransformer(
            str(path.resolve()), device='cpu', local_files_only=True, trust_remote_code=False,
            model_kwargs={'use_safetensors': True},
        )
        self.batch_size = batch_size
        self.revision = path.resolve().name if re.fullmatch(r'[a-f0-9]{40}', path.resolve().name) else None

    def encode(self, inputs):
        return self.model.encode(
            inputs, batch_size=self.batch_size, normalize_embeddings=True, show_progress_bar=False,
        )


class DenseRanker:
    def __init__(self, encoder, passages):
        self.encoder = encoder
        self.ids = [clip.id for clip in passages]
        self.matrix = encoder.encode([clip.text for clip in passages]) if passages else None

    def rank(self, question, limit):
        if self.matrix is None:
            return []
        query_vector = self.encoder.encode([question])[0]
        similarities = self.matrix @ query_vector
        ranked = sorted(zip(self.ids, similarities), key=lambda item: (-float(item[1]), item[0]))
        return [clip_id for clip_id, _ in ranked[:limit]]


def fuse(keyword, dense, limit):
    scores = defaultdict(float)
    for ranking in (keyword, dense):
        for rank, clip_id in enumerate(ranking, 1):
            scores[clip_id] += 1 / (RRF_K + rank)
    return sorted(scores, key=lambda clip_id: (-scores[clip_id], clip_id))[:limit]


def validate_labels(question, candidates, known_ids):
    expected = set(itertools.chain.from_iterable(question.gold_sets))
    distractors, forbidden = set(question.distractor_clip_ids), set(question.forbidden_clip_ids)
    if (expected | distractors | forbidden) - known_ids:
        raise ValueError('Question labels reference unknown clip IDs')
    if expected - candidates or forbidden & candidates or expected & distractors:
        raise ValueError('Question labels conflict with passage scope or relevance labels')


def score(question, ranking, passages):
    gold = question.gold_sets
    expected = set(itertools.chain.from_iterable(gold))
    first = next((rank for rank, clip_id in enumerate(ranking, 1) if clip_id in expected), None)
    retrieved = set(ranking)
    recall = max((len(retrieved.intersection(clips)) / len(clips) for clips in gold), default=None)
    return {
        'passages': [passages[clip_id].reference() for clip_id in ranking],
        'hit': first is not None if gold else None,
        'recall': recall,
        'complete': recall == 1 if gold else None,
        'reciprocal_rank': 1 / first if first else (0.0 if gold else None),
        'distractor_hits': len(set(question.distractor_clip_ids).intersection(ranking)),
        'forbidden_hits': len(set(question.forbidden_clip_ids).intersection(ranking)),
    }


def measured(call, *args):
    started = time.perf_counter()
    result = call(*args)
    return result, (time.perf_counter() - started) * 1000


def evaluate_scope(mirror, passages, questions, known_ids, top_k, candidate_k, encoder):
    by_id = {clip.id: clip for clip in passages}
    candidates = set(by_id)
    for question in questions:
        validate_labels(question, candidates, known_ids)
    keyword_ranker = KeywordRanker(mirror, passages)
    dense_ranker, index_ms = measured(DenseRanker, encoder, passages) if encoder else (None, None)
    results = []
    for question in questions:
        lexical = {
            '': measured(keyword_ranker.rank, question.keyword_query, candidate_k),
            '_question': measured(keyword_ranker.rank, question.question, candidate_k),
            '_any': measured(keyword_ranker.rank_any, question.question, candidate_k),
        }
        rankings = {f'keyword{suffix}': rank[:top_k] for suffix, (rank, _) in lexical.items()}
        timings = {f'keyword{suffix}': elapsed for suffix, (_, elapsed) in lexical.items()}
        if dense_ranker is not None:
            dense, dense_ms = measured(dense_ranker.rank, question.question, candidate_k)
            rankings['dense'], timings['dense'] = dense[:top_k], dense_ms
            for suffix, (keyword, keyword_ms) in lexical.items():
                hybrid, fusion_ms = measured(fuse, keyword, dense, top_k)
                rankings[f'hybrid{suffix}'] = hybrid
                timings[f'hybrid{suffix}'] = keyword_ms + dense_ms + fusion_ms
        results.append({
            'id': question.id, 'category': question.category,
            'answerable': bool(question.expected_clip_ids),
            'rankings': {name: {'latency_ms': timings[name], **score(question, rank, by_id)}
                         for name, rank in rankings.items()},
        })
    return results, index_ms


def summarize(results):
    summary = {}
    for method in results[0]['rankings']:
        overall = [row['rankings'][method] for row in results]
        answerable = [row for row in overall if row['hit'] is not None]
        unanswerable = [row for row in overall if row['hit'] is None]
        summary[method] = {
            'hit_rate_at_k': statistics.mean(row['hit'] for row in answerable) if answerable else None,
            'recall_at_k': statistics.mean(row['recall'] for row in answerable) if answerable else None,
            'complete_rate_at_k': statistics.mean(row['complete'] for row in answerable) if answerable else None,
            'mrr_at_k': statistics.mean(row['reciprocal_rank'] for row in answerable) if answerable else None,
            'unanswerable_with_results': sum(bool(row['passages']) for row in unanswerable),
            'distractor_hits': sum(row['distractor_hits'] for row in overall),
            'forbidden_hits': sum(row['forbidden_hits'] for row in overall),
            'median_query_ms': statistics.median(row['latency_ms'] for row in overall),
        }
    return summary


def benchmark(args, questions, encoder):
    passage_load_started = time.perf_counter()
    if args.mirror_account is None:
        passages = read_passages(args.passages)
        backup = None
    else:
        if any(question.scope != (args.mirror_account, None) for question in questions):
            raise ValueError('Backup questions must use the explicitly selected account and a null family_member_id')
        backup = BackupMirror(Config.from_env(), args.mirror_account)
        passages = backup.passages()
    load_ms = (time.perf_counter() - passage_load_started) * 1000

    known_ids = {clip.id for clip in passages}
    by_scope = defaultdict(list)
    for question in questions:
        by_scope[question.scope].append(question)

    results, scopes = [], []
    for scope, scoped_questions in by_scope.items():
        # Form the scope before constructing the FTS index or sending text to the encoder.
        scoped_passages = [clip for clip in passages if in_scope(clip, scope)]
        with closing(sqlite3.connect(':memory:')) as conn:
            if backup is None:
                mirror, fixture_ms = measured(FixtureMirror, conn, scope[0], scoped_passages)
            else:
                mirror, fixture_ms = backup, None
            rows, index_ms = evaluate_scope(
                mirror, scoped_passages, scoped_questions, known_ids, args.top_k, args.candidate_k, encoder,
            )
        results.extend(rows)
        scopes.append({'passages': len(scoped_passages), 'questions': len(scoped_questions),
                       'fixture_fts_build_ms': fixture_ms, 'dense_index_build_ms': index_ms})
    return {
        'source': 'offline_mirror_backup' if backup else 'fixture',
        'top_k': args.top_k,
        'candidate_k': args.candidate_k,
        'passage_load_ms': load_ms,
        'question_count': len(results),
        'answerable_count': sum(row['answerable'] for row in results),
        'scopes': scopes,
        'summary': summarize(results),
        'questions': results,
    }


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    sources = parser.add_mutually_exclusive_group(required=True)
    sources.add_argument('--passages', type=Path, help='Synthetic timestamped fixture JSON array')
    sources.add_argument('--mirror-account', help='One account in a standalone local backup, using RECAP_DATA_DIR')
    parser.add_argument('--questions', type=Path, required=True, help='Scoped, labelled question JSON array')
    models = parser.add_mutually_exclusive_group(required=True)
    models.add_argument('--model-path', type=Path, help='Local IBM Granite Sentence Transformers snapshot')
    models.add_argument('--keyword-only', action='store_true', help='Run mirror search without an embedding model')
    parser.add_argument('--top-k', type=int, default=3)
    parser.add_argument('--candidate-k', type=int, default=20)
    parser.add_argument('--batch-size', type=int, default=16)
    args = parser.parse_args(argv)
    if not 1 <= args.top_k <= args.candidate_k or args.batch_size < 1:
        parser.error('Require 1 <= --top-k <= --candidate-k and a positive batch size')
    try:
        questions = read_questions(args.questions)
        encoder, model_ms = None, None
        if args.model_path is not None:
            encoder, model_ms = measured(GraniteEncoder, args.model_path, args.batch_size)
        result = benchmark(args, questions, encoder)
    except InvalidToken:
        parser.exit(2, 'The configured mirror keys could not open the backup\n')
    except (ValueError, OverflowError, OSError, sqlite3.Error, MirrorKeyError) as error:
        parser.exit(2, f'{error}\n')

    result['model'] = None if encoder is None else {
        'name': MODEL, 'snapshot_revision': encoder.revision, 'load_ms': model_ms,
        'dimensions': encoder.model.get_sentence_embedding_dimension(),
        'max_seq_length': encoder.model.max_seq_length,
    }
    print(json.dumps(result, indent=2, allow_nan=False))
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
