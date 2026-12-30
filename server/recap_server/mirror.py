"""Account-scoped mirror storage and Python read API for MCP2b.

Use Mirror(config, account_id), or the module functions with (config, account_id, ...).
Wire fields use snake_case; timestamps are Unix milliseconds, date filters also accept
ISO dates/times (UTC if no offset). Ranges are [from_, to); weeks start Monday in UTC.
SQL sees only this account's decrypted, relational tables in an ephemeral in-memory
snapshot. It never runs against the server database. FTS text is deliberately plaintext.
"""
import hmac
import json
import logging
import os
import re
import sqlite3
import tempfile
import threading
import time
import uuid
from bisect import bisect_right
from contextlib import contextmanager
from datetime import datetime, timedelta, timezone
from pathlib import Path
from urllib.parse import quote

from cryptography.fernet import Fernet, InvalidToken, MultiFernet
from fastapi import Request
from fastapi.responses import Response
from starlette.concurrency import run_in_threadpool

from . import db, push, registry, server_audio, writers
from .errors import Failure, invalid, not_writer
from .objects import sessions_header
from .processing import keys as processing_keys

# Relational keys are plaintext; every other persisted value is encrypted JSON.
TABLES = {
    'conversations': (('id',), ('started_at', 'ended_at', 'title', 'gist', 'summary_sections', 'updated_at', 'bookmarked',
                               'transcript_timing', 'semantic_search_allowed', 'owner_signal', 'calendar')),
    'transcript_lines': (('conversation_id', 'idx'), ('start_ms', 'end_ms', 'speaker', 'text')),
    'follow_ups': (('id', 'conversation_id'), ('text', 'owner', 'person', 'due', 'status', 'quote', 'start_ms', 'direction')),
    'people': (('id',), ('name', 'aliases')),
    'topics': (('id',), ('name', 'group_name')),
    'conversation_people': (('conversation_id', 'person_id'), ()),
    'conversation_topics': (('conversation_id', 'topic_id'), ()),
    'collections': (('id',), ('uid', 'name', 'created_at')),
    'collection_items': (('collection_id', 'conversation_id'), ('added_at',)),
    'places': (('id',), ('name',)),
    'conversation_places': (('conversation_id',), ('place_id',)),
    'ask_files': (('uid',), ('name', 'mime_type', 'created_at', 'size', 'exchange_title', 'content')),
    'rules': (('id',), ('name', 'summary', 'active', 'private_level', 'transcriber')),
    'rule_intervals': (('rule_id', 'start_time'), ('end_time', 'private_level', 'transcriber')),
    'health': ((), ('value', 'updated_at')),
    # PRF1 slice 5 (mirror_profiles.py): one document per person or pet with profile details.
    'profiles': (('id',), ('name', 'aliases', 'kind', 'updated_at')),
    'profile_facts': (('id', 'person_id'), ('field', 'value', 'unit', 'author', 'observed_on', 'first_seen',
                                            'last_seen', 'revision', 'sources', 'earlier_sources')),
}
SQL_ROW_LIMIT = 1000
# SINCE1: how long the server remembers that a conversation left the mirror (ID and time only), and how many changed
# conversations one changes read returns before it asks the caller to continue from next_since.
TOMBSTONE_MS = 30 * 24 * 60 * 60 * 1000
CHANGES_LIMIT = 100
SQL_SECONDS = 2.0
# QRY1: building the decrypted copy a `query` reads has its own budget, apart from the statement's two seconds.
# Only the tables and columns the statement names are decrypted, so most queries build in a fraction of this; it bounds
# the worst case (every transcript line's text) on a library near the snapshot quota.
SQL_BUILD_SECONDS = 20.0
# SRV-1: memory bounds for `query`. Rows stop (truncated) once their values pass SQL_RESULT_BYTES, and one row has
# at most SQL_COLUMN_LIMIT values of at most config.mirror_body bytes each.
SQL_RESULT_BYTES = 8 * 1024 * 1024
SQL_COLUMN_LIMIT = 100
LOG = logging.getLogger(__name__)


# Every table whose values are sealed with the mirror key. While any has a row, a missing key is an error, never a
# reason to make a new one (the rows would become unreadable). test_mirror_key.py checks this against the migrations.
# mirror_account_projection holds only a plaintext generation, but a row there means the account's sealed
# projection was stored, so it counts too: refusing a fresh key is the safe answer.
SEALED_TABLES = tuple('mirror_' + table for table in TABLES) + ('mirror_audio', 'mirror_audio_chunks', 'mirror_server_audio',
                                                               'recap_share',
                                                               'mirror_account_projection', 'mirror_semantic_vectors',
                                                               'mirror_changes', 'mirror_handled')
_KEYS = {}
_KEYS_LOCK = threading.Lock()


class MirrorKeyError(RuntimeError):
    """The mirror key cannot be used safely. Messages name settings, never key bytes."""


def ensure_key(config):
    """The mirror cipher, resolved once per process (stage 0.2 of docs/handoff/briefs/cloud-processing.md).

    RECAP_MIRROR_KEY_FILE (the read-only secrets mount in production) wins. If it is absent the old copy on the data
    volume (RECAP_MIRROR_KEY_LEGACY_FILE) is used, with a warning. With neither, a key is created only while no sealed
    row exists; otherwise startup fails. Two different keys also fail. deploy/README.md, "Mirror key location".
    """
    paths = (Path(config.mirror_key_path), Path(config.mirror_key_legacy_path), Path(config.database_path))
    with _KEYS_LOCK:
        cipher = _KEYS.get(paths)
        if cipher is None:
            cipher = _KEYS[paths] = Fernet(_resolve_key(config, *paths[:2]))
        return cipher


def _where(config, path):
    data = Path(os.path.abspath(config.data_dir))
    return 'on the data volume' if Path(os.path.abspath(path)).is_relative_to(data) else 'outside the data volume'


def _read_key(path, setting):
    try:
        raw = path.read_bytes().strip()
    except FileNotFoundError:
        return None
    except OSError as error:
        raise MirrorKeyError(f'mirror key: {setting} exists but cannot be read ({error.strerror}).') from None
    if not raw:
        raise MirrorKeyError(f'mirror key: {setting} is empty.')
    return raw


def _has_sealed_rows(database):
    if not database.is_file():
        return False
    try:
        conn = sqlite3.connect(f'file:{quote(str(database))}?mode=ro', uri=True, timeout=10)
        try:
            present = {row[0] for row in conn.execute("SELECT name FROM sqlite_master WHERE type = 'table'")}
            return any(conn.execute(f'SELECT 1 FROM {table} LIMIT 1').fetchone()
                       for table in SEALED_TABLES if table in present)
        finally:
            conn.close()
    except sqlite3.Error as error:
        raise MirrorKeyError(f'mirror key: cannot check the database for sealed rows ({error}); not creating a key.') \
            from None


def _create_key(path):
    """Publish a complete mode-0600 key atomically; concurrent starts use the winner."""
    fd, temporary = tempfile.mkstemp(prefix='.mirror-key-', dir=path.parent)
    try:
        with os.fdopen(fd, 'wb') as out:
            out.write(Fernet.generate_key())
            out.flush()
            os.fsync(out.fileno())
        try:
            os.link(temporary, path)
            directory = os.open(path.parent, os.O_RDONLY)
            try:
                os.fsync(directory)
            finally:
                os.close(directory)
        except FileExistsError:
            pass
    finally:
        os.unlink(temporary)
    return path.read_bytes().strip()


def _resolve_key(config, preferred, legacy):
    one_place = os.path.abspath(preferred) == os.path.abspath(legacy)
    key = _read_key(preferred, 'RECAP_MIRROR_KEY_FILE')
    old = None if one_place else _read_key(legacy, 'RECAP_MIRROR_KEY_LEGACY_FILE')
    if key is not None:
        if old is not None and not hmac.compare_digest(key, old):
            raise MirrorKeyError('mirror key: RECAP_MIRROR_KEY_FILE and the old copy (RECAP_MIRROR_KEY_LEGACY_FILE) '
                                 'differ. Refusing to start: find which one sealed the data (deploy/README.md).')
        LOG.info('mirror key: using RECAP_MIRROR_KEY_FILE (%s)', _where(config, preferred))
        if old is not None:
            LOG.warning('mirror key: an identical old copy is still %s (RECAP_MIRROR_KEY_LEGACY_FILE); remove it '
                        'once this release reads the key from its new place', _where(config, legacy))
        elif _where(config, preferred) == 'on the data volume':
            LOG.warning('mirror key: the key is on the data volume with the data it protects; move it to the secrets '
                        'location (deploy/README.md, "Mirror key location")')
        return key
    if old is not None:
        LOG.warning('mirror key: RECAP_MIRROR_KEY_FILE is absent; using the old copy %s (RECAP_MIRROR_KEY_LEGACY_FILE). '
                    'Move it (deploy/README.md, "Mirror key location")', _where(config, legacy))
        return old
    if _has_sealed_rows(Path(config.database_path)):
        raise MirrorKeyError('mirror key: no key at RECAP_MIRROR_KEY_FILE or RECAP_MIRROR_KEY_LEGACY_FILE, but the '
                             'database holds mirror data sealed with one. Refusing to create a new key, which would '
                             'leave that data unreadable. Restore the key (deploy/README.md, "Mirror key location").')
    try:
        key = _create_key(preferred)
    except OSError as error:
        if one_place:
            raise
        LOG.warning('mirror key: cannot create it at RECAP_MIRROR_KEY_FILE (%s); creating it %s '
                    '(RECAP_MIRROR_KEY_LEGACY_FILE) instead', error.strerror, _where(config, legacy))
        return _create_key(legacy)
    LOG.info('mirror key: created a new key at RECAP_MIRROR_KEY_FILE (%s); no sealed data existed',
             _where(config, preferred))
    return key


def timestamp(value):
    if type(value) is int and 0 <= value <= 253402300799999:
        return value
    if isinstance(value, str):
        try:
            parsed = datetime.fromisoformat(value.replace('Z', '+00:00'))
            return timestamp(int(parsed.replace(tzinfo=parsed.tzinfo or timezone.utc).timestamp() * 1000))
        except (ValueError, OverflowError):
            pass
    raise ValueError('Expected Unix milliseconds or an ISO date/time')


def _string(value, field, *, nullable=False):
    if nullable and value is None:
        return value
    if not isinstance(value, str):
        raise invalid(field)
    # Reject surrogate escapes before encryption/FTS binding, rather than raising a 500.
    try:
        value.encode('utf-8')
    except UnicodeError:
        raise invalid(field) from None
    return value


def _id(value):
    value = _string(value, 'id')
    if not value or len(value) > 200:
        raise invalid('id')
    return value


def _time(value, field, nullable=False):
    if value is None and nullable:
        return None
    try:
        return timestamp(value)
    except ValueError:
        raise invalid(field) from None


CALENDAR_ATTENDEES = 50


def _calendar(value):
    """CALU3: the phone calendar's meeting linked to this conversation; absent or null is none.

    Context the owner's calendar gave the recap, not a record of who spoke: attendees are invitees.
    """
    if value is None:
        return None
    if not isinstance(value, dict) or not {'title', 'started_at', 'ended_at', 'attendees'} <= set(value) \
            or not set(value) <= {'title', 'started_at', 'ended_at', 'attendees', 'location'}:
        raise invalid('calendar')
    attendees = value['attendees']
    if not isinstance(attendees, list) or len(attendees) > CALENDAR_ATTENDEES:
        raise invalid('calendar')
    result = {'title': _string(value['title'], 'calendar'),
              'started_at': _time(value['started_at'], 'calendar'),
              'ended_at': _time(value['ended_at'], 'calendar'),
              'attendees': [_string(name, 'calendar') for name in attendees],
              'location': _string(value.get('location'), 'calendar', nullable=True)}
    if result['ended_at'] < result['started_at']:
        raise invalid('calendar')
    return result


def payload(raw, conversation_id):
    """Validate the entire replacement before any mutation (Context.run commits Failure)."""
    body = registry.body(raw)
    registry.exact_fields(body, ('started_at', 'title'),
                          ('id', 'ended_at', 'gist', 'summary_sections', 'updated_at',
                           'lines', 'follow_ups', 'people', 'topics', 'bookmarked', 'transcript_timing',
                           'semantic_search_allowed', 'owner_signal', 'calendar',
                           'folders', 'place', 'account_projection', 'projection_updated_at', 'folder_catalog', 'ask_files', 'rules', 'rule_intervals', 'health',
                           'server_audio'))
    _id(conversation_id)
    if 'id' in body and body['id'] != conversation_id:
        raise invalid('id')
    result = {'id': conversation_id, 'started_at': _time(body['started_at'], 'started_at'),
              'ended_at': _time(body.get('ended_at'), 'ended_at', True),
              'title': _string(body['title'], 'title'), 'gist': _string(body.get('gist', ''), 'gist'),
              'summary_sections': body.get('summary_sections', []),
              'updated_at': _time(body.get('updated_at', body['started_at']), 'updated_at')}
    if type(body.get('bookmarked', False)) is not bool:
        raise invalid('bookmarked')
    result['bookmarked'] = body.get('bookmarked', False)
    if type(body.get('semantic_search_allowed', False)) is not bool:
        raise invalid('semantic_search_allowed')
    result['semantic_search_allowed'] = body.get('semantic_search_allowed', False)
    # IMP1: the owner's importance mark; absent or null is unmarked.
    if body.get('owner_signal') not in (None, 'matters', 'noise'):
        raise invalid('owner_signal')
    result['owner_signal'] = body.get('owner_signal')
    result['calendar'] = _calendar(body.get('calendar'))
    result['transcript_timing'] = body.get('transcript_timing', 'offset')
    if result['transcript_timing'] not in ('clock', 'offset', 'none'):
        raise invalid('transcript_timing')
    if result['ended_at'] is not None and result['ended_at'] < result['started_at']:
        raise invalid('ended_at')
    if not isinstance(result['summary_sections'], (list, dict)):
        raise invalid('summary_sections')
    try:
        json.dumps(result['summary_sections'], ensure_ascii=False).encode('utf-8')
    except (UnicodeError, ValueError, RecursionError):
        raise invalid('summary_sections') from None
    required = {'lines': ('idx', 'start_ms', 'end_ms', 'text'), 'follow_ups': ('id', 'text'),
                'people': ('id', 'name'), 'topics': ('id', 'name')}
    optional = {'lines': ('speaker',), 'follow_ups': ('owner', 'person', 'due', 'status', 'quote', 'start_ms', 'direction'),
                'people': ('aliases',), 'topics': ('group_name',)}
    for group in required:
        items = body.get(group, [])
        if not isinstance(items, list):
            raise invalid(group)
        result[group], seen = [], set()
        for item in items:
            registry.exact_fields(item, required[group], optional[group])
            if group == 'lines':
                idx = item['idx']
                if type(idx) is not int or not 0 <= idx < 2**31:
                    raise invalid('idx')
                row = {'idx': idx, 'start_ms': _time(item['start_ms'], 'start_ms'),
                       'end_ms': _time(item['end_ms'], 'end_ms'),
                       'speaker': _string(item.get('speaker'), 'speaker', nullable=True),
                       'text': _string(item['text'], 'text')}
                if row['end_ms'] < row['start_ms']:
                    raise invalid('end_ms')
                identity = idx
            else:
                identity = _id(item['id'])
                row = {'id': identity}
                if group == 'follow_ups':
                    row.update(text=_string(item['text'], 'text'),
                               owner=_string(item.get('owner'), 'owner', nullable=True),
                               person=_string(item.get('person'), 'person', nullable=True),
                               due=_time(item.get('due'), 'due', True),
                               status=_string(item.get('status', 'open'), 'status'),
                               # AGT1: where it was said (the spoken words, the offset into the conversation) and whose it is.
                               quote=_string(item.get('quote'), 'quote', nullable=True),
                               start_ms=_time(item.get('start_ms'), 'start_ms', True),
                               direction=_string(item.get('direction'), 'direction', nullable=True))
                    if row['direction'] not in (None, 'i_owe', 'owed_to_me', 'none'):
                        raise invalid('direction')
                else:
                    row['name'] = _string(item['name'], 'name')
                    if group == 'topics':
                        # TGRP1: the topic's parent group; absent or null means ungrouped.
                        row['group_name'] = _string(item.get('group_name'), 'group_name', nullable=True)
                    if group == 'people':
                        aliases = item.get('aliases', [])
                        if not isinstance(aliases, list):
                            raise invalid('aliases')
                        row['aliases'] = [_string(alias, 'aliases') for alias in aliases]
            if identity in seen:
                raise invalid(group)
            seen.add(identity)
            result[group].append(row)
    # Connector additions are optional so documents from older phones remain valid. Their
    # complete shapes are validated here rather than accepted as arbitrary JSON.
    shapes = {
        'folder_catalog': ({'id', 'uid', 'name', 'created_at'},),
        'folders': ({'id', 'uid', 'name', 'created_at', 'added_at'},),
        'ask_files': ({'uid', 'name', 'mime_type', 'created_at', 'size', 'exchange_title', 'content'},),
        'rules': ({'id', 'name', 'summary', 'active', 'private_level', 'transcriber'},),
        'rule_intervals': ({'rule_id', 'start_time', 'end_time', 'private_level', 'transcriber'},),
    }
    for group, (fields,) in shapes.items():
        value = body.get(group, [])
        if not isinstance(value, list) or any(not isinstance(item, dict) or set(item) != fields for item in value):
            raise invalid(group)
        # Folder creation times order a folder against catalog generations (upsert), so they must be numbers.
        if group in ('folder_catalog', 'folders') and any(
                not isinstance(item['id'], str) or type(item['created_at']) is not int for item in value):
            raise invalid(group)
        result[group] = value
    if type(body.get('account_projection', False)) is not bool:
        raise invalid('account_projection')
    result['account_projection'] = body.get('account_projection', False)
    result['projection_updated_at'] = _time(body.get('projection_updated_at', 0), 'projection_updated_at')
    place = body.get('place')
    if place is not None and (not isinstance(place, dict) or set(place) != {'id', 'name', 'lat', 'lon'}):
        raise invalid('place')
    if place is not None and (place['lat'] is not None or place['lon'] is not None):
        raise invalid('place')
    result['place'] = place
    health = body.get('health')
    if health is not None and not isinstance(health, dict):
        raise invalid('health')
    result['health'] = health
    # SRVAUD1: the server segments holding this conversation's audio (server_audio.py); absent is none.
    result['server_audio'] = server_audio.validate(body.get('server_audio'))
    return result


def account_payload(raw):
    """Validate a complete account projection that is not tied to a conversation."""
    body = registry.body(raw)
    registry.exact_fields(body, ('folder_catalog', 'ask_files', 'rules', 'rule_intervals', 'health'),
                          ('updated_at', 'projection_updated_at'))
    carrier = {'started_at': body.get('updated_at', 0), 'title': 'account', 'account_projection': True,
               'projection_updated_at': body.get('projection_updated_at', body.get('updated_at', 0)), **body}
    return payload(json.dumps(carrier).encode(), '_account')


def health_payload(raw):
    """Validate a health-only refresh: the phone's aggregate counts and ages, without the account sets."""
    body = registry.body(raw)
    registry.exact_fields(body, ('health',), ('updated_at',))
    if not isinstance(body['health'], dict):
        raise invalid('health')
    return body['health']


def _replace_account(conn, cipher, account_id, projection, *, received_at=None):
    """Replace a complete account projection unless a newer generation already won."""
    generation = projection['projection_updated_at']
    current = conn.execute('SELECT updated_at FROM mirror_account_projection WHERE account_id = ?',
                           (account_id,)).fetchone()
    if current is not None and current[0] > generation:
        return False
    conn.execute('DELETE FROM mirror_rule_intervals WHERE account_id = ?', (account_id,))
    conn.execute('DELETE FROM mirror_ask_files WHERE account_id = ?', (account_id,))
    conn.execute('DELETE FROM mirror_rules WHERE account_id = ?', (account_id,))
    catalog = projection['folder_catalog']
    catalog_ids = {folder['id'] for folder in catalog}
    for folder in catalog:
        _insert(conn, cipher, account_id, 'collections', folder, upsert=True)
    for folder_id, created_at in conn.execute('SELECT id, created_at FROM mirror_collections WHERE account_id = ?',
                                              (account_id,)).fetchall():
        if folder_id in catalog_ids:
            continue
        # A folder made after this catalog was read is not withdrawn by it. Keep it while a conversation
        # links it (see _accept_folder); an empty one goes, and the catalog that lists it brings it back.
        if json.loads(cipher.decrypt(created_at)) > generation and conn.execute(
                'SELECT 1 FROM mirror_collection_items WHERE account_id = ? AND collection_id = ?',
                (account_id, folder_id)).fetchone() is not None:
            continue
        conn.execute('DELETE FROM mirror_collections WHERE account_id = ? AND id = ?', (account_id, folder_id))
    for group in ('ask_files', 'rules', 'rule_intervals'):
        for item in projection[group]:
            _insert(conn, cipher, account_id, group, item, upsert=True)
    _withdraw_private_vectors(conn, cipher, account_id, projection['rule_intervals'])
    if projection.get('health') is not None:
        _insert(conn, cipher, account_id, 'health',
                {'value': projection['health'],
                 'updated_at': received_at if received_at is not None else int(time.time() * 1000)}, upsert=True)
    conn.execute('INSERT INTO mirror_account_projection(account_id, updated_at) VALUES (?, ?) '
                 'ON CONFLICT(account_id) DO UPDATE SET updated_at=excluded.updated_at', (account_id, generation))
    return True


def _insert(conn, cipher, account_id, table, row, *, upsert=False):
    keys, fields = TABLES[table]
    columns = ('account_id',) + keys + fields
    values = [account_id] + [row[k] for k in keys]
    # Relational references must remain the schema's plaintext TEXT type.
    values += [None if f == 'semantic_search_allowed' and not row[f]
               else None if f in ('owner_signal', 'calendar', 'group_name', 'quote', 'start_ms', 'direction') and row[f] is None
               else row[f] if table == 'conversation_places' and f == 'place_id'
               else cipher.encrypt(json.dumps(row[f], ensure_ascii=False).encode()) for f in fields]
    sql = f'INSERT INTO mirror_{table} ({", ".join(columns)}) VALUES ({", ".join("?" for _ in columns)})'
    if upsert:
        sql += (f' ON CONFLICT(account_id, {", ".join(keys)}) DO UPDATE SET ' if keys else ' ON CONFLICT(account_id) DO UPDATE SET ')
        sql += ', '.join(f'{f} = excluded.{f}' for f in fields)
    conn.execute(sql, values)


def _catalog_generation(conn, account_id):
    """The generation of the newest complete folder catalog, or None before the first one."""
    row = conn.execute('SELECT updated_at FROM mirror_account_projection WHERE account_id = ?', (account_id,)).fetchone()
    return None if row is None else row[0]


def _linked_folders(conn, account_id, conversation_id):
    return {folder_id for (folder_id,) in conn.execute(
        'SELECT collection_id FROM mirror_collection_items WHERE account_id = ? AND conversation_id = ?',
        (account_id, conversation_id))}


def _drop_unlisted_folders(conn, cipher, account_id, folder_ids):
    """A folder newer than the catalog is kept only for its links (upsert). When a conversation lets go of
    one and nothing else links it, drop it, so a folder deleted on the phone before any catalog listed it
    does not linger. The catalog that lists it, empty or not, brings it back."""
    generation = _catalog_generation(conn, account_id)
    if generation is None:
        return
    for folder_id in sorted(folder_ids):
        row = conn.execute('SELECT created_at FROM mirror_collections c WHERE account_id = ? AND id = ? AND NOT EXISTS '
                           '(SELECT 1 FROM mirror_collection_items i WHERE i.account_id = c.account_id '
                           'AND i.collection_id = c.id)', (account_id, folder_id)).fetchone()
        if row is not None and json.loads(cipher.decrypt(row[0])) > generation:
            conn.execute('DELETE FROM mirror_collections WHERE account_id = ? AND id = ?', (account_id, folder_id))


def _prune(conn, account_id):
    for table, link, key in (('people', 'conversation_people', 'person_id'),
                             ('topics', 'conversation_topics', 'topic_id'),
                             ('places', 'conversation_places', 'place_id')):
        conn.execute(f'DELETE FROM mirror_{table} WHERE account_id = ? AND NOT EXISTS '
                     f'(SELECT 1 FROM mirror_{link} l WHERE l.account_id = mirror_{table}.account_id '
                     f'AND l.{key} = mirror_{table}.id)', (account_id,))


def withdraw_shares(conn, owner_id, conversation_id):
    """Stops every family share of a conversation the owner deleted. Returns the recipients to wake."""
    recipients = {r for (r,) in conn.execute('SELECT recipient_id FROM recap_share WHERE owner_id = ? AND conversation_id = ?',
                                             (owner_id, conversation_id))}
    conn.execute('DELETE FROM recap_share WHERE owner_id = ? AND conversation_id = ?', (owner_id, conversation_id))
    return recipients


def _usage(conn, account_id):
    """Conservative logical storage usage, including encrypted values, keys and the FTS copy."""
    rows = size = 0
    for table, (keys, fields) in TABLES.items():
        columns = keys + fields
        count, used = conn.execute(
            f'SELECT count(*), coalesce(sum({" + ".join(f"coalesce(length({c}), 0)" for c in columns)}), 0) '
            f'FROM mirror_{table} WHERE account_id = ?', (account_id,)).fetchone()
        rows += count
        size += used
    count, used = conn.execute(
        'SELECT count(*), coalesce(sum(length(conversation_id)+length(title)+length(gist)+length(summary)+'
        'length(transcript)), 0) FROM mirror_fts WHERE account_id = ?', (account_id,)).fetchone()
    return rows + count, size + used


def _withdraw_private_vectors(conn, cipher, account_id, intervals):
    """Apply the projected privacy intervals before committing the account update."""
    private = sorted((row['start_time'], max(row['start_time'] + 1, row['end_time'])
                      if row['end_time'] is not None else 2**63 - 1)
                     for row in intervals if row['private_level'] in ('noCloudAI', 'noCloudAIOrClaude'))
    if not private or conn.execute(
        'SELECT 1 FROM mirror_semantic_vectors WHERE account_id = ? LIMIT 1', (account_id,),
    ).fetchone() is None:
        return
    starts, latest_ends = [], []
    for low, high in private:
        starts.append(low)
        latest_ends.append(max(high, latest_ends[-1]) if latest_ends else high)
    for cid, sealed_start, sealed_end in conn.execute(
        'SELECT c.id, c.started_at, c.ended_at FROM mirror_conversations c WHERE c.account_id = ? '
        'AND EXISTS (SELECT 1 FROM mirror_semantic_vectors v WHERE v.account_id = c.account_id '
        'AND v.conversation_id = c.id)', (account_id,),
    ).fetchall():
        start, end = (json.loads(cipher.decrypt(value)) for value in (sealed_start, sealed_end))
        candidate = len(starts) - 1 if end is None else bisect_right(starts, end) - 1
        if candidate >= 0 and latest_ends[candidate] > start:
            conn.execute('DELETE FROM mirror_semantic_vectors WHERE account_id = ? AND conversation_id = ?',
                         (account_id, cid))


def _unchanged_indexed_lines(conn, cipher, account_id, conversation, current):
    """Reuse vectors only while their source line and conversation timing are exact."""
    if not conversation['semantic_search_allowed'] or current is None or current[1] is None:
        return set()
    _, allowed, started, ended, timing = current
    previous = tuple(json.loads(cipher.decrypt(value)) if value is not None else 'offset'
                     for value in (allowed, started, ended, timing))
    if previous != (True, conversation['started_at'], conversation['ended_at'], conversation['transcript_timing']):
        return set()
    expected = {row['idx']: row for row in conversation['lines']}
    unchanged = set()
    for idx, *values in conn.execute(
        'SELECT l.idx, l.start_ms, l.end_ms, l.speaker, l.text FROM mirror_transcript_lines l '
        'JOIN mirror_semantic_vectors v ON v.account_id = l.account_id '
        'AND v.conversation_id = l.conversation_id AND v.line_idx = l.idx '
        'WHERE l.account_id = ? AND l.conversation_id = ?', (account_id, conversation['id']),
    ):
        row = expected.get(idx)
        if row is not None and all(row[field] == json.loads(cipher.decrypt(value))
                                   for field, value in zip(TABLES['transcript_lines'][1], values)):
            unchanged.add(idx)
    return unchanged


def _note_change(conn, account_id, conversation_id, now_ms):
    """SINCE1: the server received a new or changed conversation. Clears a tombstone (a conversation put back keeps
    its first_seen_at, so it is not reported as new)."""
    conn.execute('INSERT INTO mirror_changes(account_id, conversation_id, first_seen_at, changed_at) VALUES (?, ?, ?, ?) '
                 'ON CONFLICT(account_id, conversation_id) DO UPDATE SET changed_at = excluded.changed_at, '
                 'deleted = 0, owner_deleted = 0', (account_id, conversation_id, now_ms, now_ms))
    _prune_tombstones(conn, account_id, now_ms)


def _note_removal(conn, account_id, conversation_id, now_ms, *, owner_deleted):
    """SINCE1: a conversation left the mirror. Only its ID, the time and whether the owner deleted it are kept."""
    conn.execute('INSERT INTO mirror_changes(account_id, conversation_id, first_seen_at, changed_at, deleted, owner_deleted) '
                 'VALUES (?, ?, 0, ?, 1, ?) ON CONFLICT(account_id, conversation_id) DO UPDATE SET '
                 'changed_at = excluded.changed_at, deleted = 1, owner_deleted = excluded.owner_deleted',
                 # Without a row it was mirrored before receipt times were kept: first seen is unknown (0), so a
                 # conversation put back is reported as changed, never as new.
                 (account_id, conversation_id, now_ms, int(owner_deleted)))
    _prune_tombstones(conn, account_id, now_ms)


def _prune_tombstones(conn, account_id, now_ms):
    conn.execute('DELETE FROM mirror_changes WHERE account_id = ? AND deleted = 1 AND changed_at < ?',
                 (account_id, now_ms - TOMBSTONE_MS))


def upsert(conn, config, account_id, conversation, *, received_at=None):
    """Caller holds BEGIN IMMEDIATE and has authenticated/checked the writer."""
    cid = conversation['id']
    cipher = account_cipher(conn, config, account_id, create=True)
    current = conn.execute('SELECT updated_at, semantic_search_allowed, started_at, ended_at, transcript_timing '
                           'FROM mirror_conversations WHERE account_id = ? AND id = ?',
                           (account_id, cid)).fetchone()
    previous_updated_at = json.loads(cipher.decrypt(current[0])) if current is not None else None
    if previous_updated_at is not None and previous_updated_at > conversation['updated_at']:
        # A stale retry is acknowledged as a no-op. This keeps existing phones from
        # retrying a 409 forever while ensuring an equal-timestamp retry is idempotent.
        return False
    # A follow-up id belongs to one conversation. Refuse ambiguous replacement before writes.
    for item in conversation['follow_ups']:
        other = conn.execute('SELECT conversation_id FROM mirror_follow_ups WHERE account_id = ? AND id = ?',
                             (account_id, item['id'])).fetchone()
        if other is not None and other[0] != cid:
            raise invalid('follow_ups')
    # Context.run commits Failure responses, so keep the replacement behind a
    # savepoint and explicitly restore the accepted mirror when it exceeds quota.
    conn.execute('SAVEPOINT mirror_replacement')
    try:
        unchanged = _unchanged_indexed_lines(conn, cipher, account_id, conversation, current)
        # Refresh text without deleting the parent: MCP6s audio belongs to this conversation.
        _insert(conn, cipher, account_id, 'conversations', conversation, upsert=True)
        server_audio.save(conn, cipher, account_id, cid, conversation.get('server_audio'))
        previous_folders = _linked_folders(conn, account_id, cid)
        if unchanged:
            conn.execute('DELETE FROM mirror_transcript_lines WHERE account_id = ? AND conversation_id = ? '
                         'AND idx NOT IN (SELECT value FROM json_each(?))', (account_id, cid, json.dumps(sorted(unchanged))))
        else:
            conn.execute('DELETE FROM mirror_transcript_lines WHERE account_id = ? AND conversation_id = ?', (account_id, cid))
        for table in ('follow_ups', 'conversation_people', 'conversation_topics',
                      'collection_items', 'conversation_places', 'fts'):
            conn.execute(f'DELETE FROM mirror_{table} WHERE account_id = ? AND conversation_id = ?', (account_id, cid))
        for group, table in (('lines', 'transcript_lines'), ('follow_ups', 'follow_ups')):
            for row in conversation[group]:
                if group == 'lines' and row['idx'] in unchanged:
                    continue
                _insert(conn, cipher, account_id, table, {**row, 'conversation_id': cid})
        for table, link, key in (('people', 'conversation_people', 'person_id'),
                                 ('topics', 'conversation_topics', 'topic_id')):
            for row in conversation[table]:
                _insert(conn, cipher, account_id, table, row, upsert=True)
                _insert(conn, cipher, account_id, link, {'conversation_id': cid, key: row['id']})
        # Account-wide sets are replaced only by the explicitly complete projection. Ordinary
        # conversation documents and old phones cannot accidentally erase them.
        if conversation.get('account_projection'):
            projection_accepted = _replace_account(conn, cipher, account_id, conversation, received_at=received_at)
        else:
            projection_accepted = True
        # Once an account has supplied a complete catalog, conversation documents may link only to
        # folders which that catalog contains, or to folders made after it was read. A stale carrier
        # must neither recreate a withdrawn folder nor lose a still-valid membership, and a link must
        # not be lost when this upload lands before the account upload that lists its new folder (the
        # phone keeps its receipt and never resends this conversation).
        # A carrier whose catalog was just accepted was read with its folders, so that catalog is the
        # whole truth for it. Folder times and catalog generations are both the writer phone's clock.
        generation = _catalog_generation(conn, account_id)
        newer_folders_allowed = not (conversation.get('account_projection') and projection_accepted)
        for folder in conversation.get('folders', []):
            known = conn.execute('SELECT 1 FROM mirror_collections WHERE account_id = ? AND id = ?',
                                 (account_id, folder['id'])).fetchone() is not None
            if generation is None or (not known and newer_folders_allowed and folder['created_at'] > generation):
                _insert(conn, cipher, account_id, 'collections',
                        {k: folder[k] for k in ('id', 'uid', 'name', 'created_at')}, upsert=True)
                known = True
            if known:
                _insert(conn, cipher, account_id, 'collection_items',
                        {'collection_id': folder['id'], 'conversation_id': cid,
                         'added_at': folder['added_at']}, upsert=True)
        if conversation.get('place'):
            _insert(conn, cipher, account_id, 'places', conversation['place'], upsert=True)
            _insert(conn, cipher, account_id, 'conversation_places',
                    {'conversation_id': cid, 'place_id': conversation['place']['id']}, upsert=True)
        if conversation.get('health') is not None and projection_accepted and not conversation.get('account_projection'):
            _insert(conn, cipher, account_id, 'health',
                    {'value': conversation['health'],
                     'updated_at': received_at if received_at is not None else int(time.time() * 1000)}, upsert=True)
        elif received_at is not None:
            # Any successful recap upload proves the phone is actively syncing, even when the
            # stable health projection itself has not changed and therefore was not resent.
            conn.execute('UPDATE mirror_health SET updated_at = ? WHERE account_id = ?',
                         (cipher.encrypt(json.dumps(received_at).encode()), account_id))
        conn.execute('INSERT INTO mirror_fts(account_id, conversation_id, title, gist, summary, transcript) '
                     'VALUES (?, ?, ?, ?, ?, ?)',
                     (account_id, cid, conversation['title'], conversation['gist'],
                      json.dumps(conversation['summary_sections'], ensure_ascii=False),
                      '\n'.join(row['text'] for row in conversation['lines'])))
        _drop_unlisted_folders(conn, cipher, account_id, previous_folders)
        _prune(conn, account_id)
        if previous_updated_at != conversation['updated_at']:
            # An equal-timestamp retry changes nothing, so it is not a change to report.
            _note_change(conn, account_id, cid, received_at if received_at is not None else int(time.time() * 1000))
        rows, size = _usage(conn, account_id)
        if rows > config.mirror_quota_rows or size > config.mirror_quota_bytes:
            conn.execute('ROLLBACK TO mirror_replacement')
            raise Failure(507, 'quota')
    finally:
        conn.execute('RELEASE mirror_replacement')
    return True


def upsert_account(conn, config, account_id, projection, *, received_at=None):
    """Replace all complete account-wide sets without requiring a shareable recap."""
    cipher = account_cipher(conn, config, account_id, create=True)
    conn.execute('SAVEPOINT account_projection')
    try:
        _replace_account(conn, cipher, account_id, projection, received_at=received_at)
        rows, size = _usage(conn, account_id)
        if rows > config.mirror_quota_rows or size > config.mirror_quota_bytes:
            conn.execute('ROLLBACK TO account_projection')
            raise Failure(507, 'quota')
    finally:
        conn.execute('RELEASE account_projection')


def register(app, ctx):
    def writer(conn, header):
        session_id, account_id = ctx.authenticate(conn, header)
        if not writers.is_writer(conn, account_id, session_id):
            raise not_writer()
        return account_id

    @app.put('/v1/mirror/conversations/{id}')
    async def put_conversation(request: Request):
        header, raw = sessions_header(request), await request.body()
        reservation = ctx.capacity.reserve(max(4096, len(raw) * 4), 0)

        def work(conn):
            account_id = writer(conn, header)
            ctx.capacity.check()
            conversation = payload(raw, request.path_params['id'])
            upsert(conn, ctx.config, account_id, conversation, received_at=ctx.now())
        try:
            await run_in_threadpool(ctx.run, work)
        finally:
            reservation.release()
        return Response(status_code=204)

    @app.put('/v1/mirror/account')
    async def put_account(request: Request):
        header, raw = sessions_header(request), await request.body()
        reservation = ctx.capacity.reserve(max(4096, len(raw) * 4), 0)

        def work(conn):
            account_id = writer(conn, header)
            ctx.capacity.check()
            upsert_account(conn, ctx.config, account_id, account_payload(raw), received_at=ctx.now())
        try:
            await run_in_threadpool(ctx.run, work)
        finally:
            reservation.release()
        return Response(status_code=204)

    @app.put('/v1/mirror/health')
    async def put_health(request: Request):
        """Health ages change with the clock alone. This small refresh keeps them, and last_sync, current
        without resending the account sets or any recap."""
        header, raw = sessions_header(request), await request.body()
        reservation = ctx.capacity.reserve(max(4096, len(raw) * 4), 0)

        def work(conn):
            account_id = writer(conn, header)
            ctx.capacity.check()
            cipher = account_cipher(conn, ctx.config, account_id, create=True)
            # The same quota as every other mirror write: an over-quota account would make every connector read
            # fail, so a refused refresh keeps the readable mirror as it was.
            conn.execute('SAVEPOINT mirror_health')
            try:
                _insert(conn, cipher, account_id, 'health',
                        {'value': health_payload(raw), 'updated_at': ctx.now()}, upsert=True)
                rows, size = _usage(conn, account_id)
                if rows > ctx.config.mirror_quota_rows or size > ctx.config.mirror_quota_bytes:
                    conn.execute('ROLLBACK TO mirror_health')
                    raise Failure(507, 'quota')
            finally:
                conn.execute('RELEASE mirror_health')
        try:
            await run_in_threadpool(ctx.run, work)
        finally:
            reservation.release()
        return Response(status_code=204)

    @app.delete('/v1/mirror/conversations/{id}')
    async def delete_conversation(request: Request):
        """`X-Recap-Deleted: 1` says the owner deleted the conversation on the phone (not that it only left the mirror),
        so its family shares go in the same transaction and their recipients are woken (Audit 2)."""
        header = sessions_header(request)
        supplied = request.query_params.get('updated_at')
        deleted = request.headers.get('x-recap-deleted') == '1'

        def work(conn):
            account_id = writer(conn, header)
            if supplied is not None:
                try:
                    # A query value is text: digits are the same Unix milliseconds PUT accepts.
                    delete_at = timestamp(int(supplied) if supplied.isdigit() else supplied)
                except ValueError:
                    raise invalid('updated_at') from None
                row = conn.execute('SELECT updated_at FROM mirror_conversations WHERE account_id = ? AND id = ?',
                                   (account_id, request.path_params['id'])).fetchone()
                if row is not None and json.loads(account_cipher(conn, ctx.config, account_id).decrypt(row[0])) > delete_at:
                    return set()
            previous_folders = _linked_folders(conn, account_id, request.path_params['id'])
            removed = conn.execute('DELETE FROM mirror_conversations WHERE account_id = ? AND id = ?',
                                   (account_id, request.path_params['id'])).rowcount
            if removed:
                _note_removal(conn, account_id, request.path_params['id'], ctx.now(), owner_deleted=deleted)
            _drop_unlisted_folders(conn, account_cipher(conn, ctx.config, account_id), account_id, previous_folders)
            _prune(conn, account_id)
            # A conversation that only left the mirror (Recap in Claude turned off for it, stale audio being replaced)
            # stays shared: the share is the owner's separate choice.
            return withdraw_shares(conn, account_id, request.path_params['id']) if deleted else set()
        recipients = await run_in_threadpool(ctx.run, work)
        for account_id in sorted(recipients):
            ctx.supervisor.adopt(push.notify(ctx, account_id))
        return Response(status_code=204)

    @app.delete('/v1/mirror')
    async def delete_all(request: Request):
        header = sessions_header(request)

        def work(conn):
            account_id = writer(conn, header)
            conn.execute('DELETE FROM mirror_conversations WHERE account_id = ?', (account_id,))
            conn.execute('DELETE FROM mirror_profiles WHERE account_id = ?', (account_id,))
            conn.execute('DELETE FROM mirror_account_projection WHERE account_id = ?', (account_id,))
            # Turning Recap in Claude off leaves the connector nothing to read, so no tombstones are kept either.
            conn.execute('DELETE FROM mirror_changes WHERE account_id = ?', (account_id,))
            conn.execute('DELETE FROM mirror_handled WHERE account_id = ?', (account_id,))
            for table in ('collections', 'places', 'ask_files', 'rules', 'rule_intervals', 'health'):
                conn.execute(f'DELETE FROM mirror_{table} WHERE account_id = ?', (account_id,))
            _prune(conn, account_id)
        await run_in_threadpool(ctx.run, work)
        return Response(status_code=204)

    @app.get('/v1/mirror/status')
    async def status(request: Request):
        header = sessions_header(request)

        def work(conn):
            _, account_id = ctx.authenticate(conn, header)
            cipher = account_cipher(conn, ctx.config, account_id)
            values = [json.loads(cipher.decrypt(row[0])) for row in conn.execute(
                'SELECT updated_at FROM mirror_conversations WHERE account_id = ?', (account_id,))]
            return {'count': len(values), 'last_updated': max(values, default=None)}
        return await run_in_threadpool(ctx.run, work)


class Mirror:
    """A read handle bound to exactly one account. Missing records return None."""

    def __init__(self, config, account_id):
        self.config, self.account_id = config, account_id

    @contextmanager
    def _source(self):
        uri = 'file:' + quote(str(Path(self.config.database_path).resolve()), safe='/') + '?mode=ro'
        conn = sqlite3.connect(uri, uri=True, isolation_level=None,
                               timeout=self.config.busy_timeout_ms / 1000)
        try:
            conn.execute('PRAGMA query_only=ON')
            conn.execute('BEGIN')
            yield conn
        finally:
            conn.close()

    @staticmethod
    def _columns(table):
        keys, fields = TABLES[table]
        if table == 'conversations':
            # This projection gate belongs to the semantic index, outside the existing mirror read schema.
            fields = tuple(field for field in fields if field != 'semantic_search_allowed')
        return keys, fields

    @classmethod
    def _plan(cls, sql, authorize):
        """QRY1: which snapshot tables and value columns `sql` reads, found by compiling it (never running it).

        The statement is prepared with EXPLAIN against an empty copy of the snapshot schema, so the authorizer sees
        every table and column it touches (a table used only for its row count reports the column as ''). Anything
        the query authorizer refuses is refused here first, before any value is decrypted.
        """
        reads = {}

        def record(action, arg1, arg2, database, source):
            verdict = authorize(action, arg1, arg2, database, source)
            if verdict == sqlite3.SQLITE_OK and action == sqlite3.SQLITE_READ and arg1 in TABLES:
                reads.setdefault(arg1, set()).add(arg2 or '')
            return verdict

        planner = sqlite3.connect(':memory:', isolation_level=None)
        try:
            for table in TABLES:
                keys, fields = cls._columns(table)
                planner.execute(f'CREATE TABLE {table} ({", ".join(("account_id",) + keys + fields)})')
            planner.setlimit(sqlite3.SQLITE_LIMIT_SQL_LENGTH, 64 * 1024)
            planner.setlimit(sqlite3.SQLITE_LIMIT_COLUMN, SQL_COLUMN_LIMIT)
            planner.set_authorizer(record)
            planner.execute('EXPLAIN ' + sql).fetchall()
        except sqlite3.Error:
            raise ValueError('SQL query refused, invalid, or exceeded its limits') from None
        finally:
            planner.close()
        return cls._need_for(reads)

    @classmethod
    def _need_for(cls, reads):
        """A snapshot plan ({table: value columns}), adding the rows profile withdrawal needs.

        `None` asks for every snapshot value column of that table; an empty set loads only its keys. Every table
        named is created and filled; unread tables stay empty.
        """
        need = {}
        for table, columns in reads.items():
            fields = cls._columns(table)[1]
            need[table] = set(fields) if columns is None else {column for column in columns if column in fields}
        if 'profiles' in need or 'profile_facts' in need:
            # mirror_profiles.withdraw prunes profile rows by which conversations and people are mirrored now.
            need.setdefault('profiles', set())
            need.setdefault('profile_facts', set()).update(('author', 'sources', 'earlier_sources'))
            need.setdefault('conversations', set())
            need.setdefault('people', set())
        return need

    @staticmethod
    def _filter(table, filters):
        """The extra equality condition a caller puts on one snapshot table, or nothing."""
        if not filters or table not in filters:
            return '', ()
        column, value = filters[table]
        return f' AND {column} = ?', (value,)

    def _snapshot_usage(self, conn, need, filters=None):
        """Rows and logical bytes this snapshot will decrypt, not the whole account.

        Counts only tables in `need` and the keys plus wanted value columns selected from each. The full-text copy
        (`mirror_fts`) is searched directly, never loaded into the snapshot.
        """
        rows = size = 0
        for table, columns in need.items():
            keys, fields = self._columns(table)
            selected = keys + tuple(field for field in fields if field in columns)
            used = ' + '.join(f'coalesce(length({column}), 0)' for column in selected) or '0'
            clause, args = self._filter(table, filters)
            count, total = conn.execute(
                f'SELECT count(*), coalesce(sum({used}), 0) FROM mirror_{table} WHERE account_id = ?{clause}',
                (self.account_id, *args)).fetchone()
            rows += count
            size += total
        return rows, size

    @contextmanager
    def _snapshot(self, deadline=None, need=None, filters=None):
        """Decrypt only this account into RAM; a separate connection executes caller SQL.

        With `need` ({table: value columns}), every table is created but only those tables are filled, and only the
        named value columns are decrypted; the rest stay NULL, which the caller's statement never reads (QRY1).
        Without `need` every table is loaded. `filters` may name one (column, value) equality per table to load only
        matching rows, and the size check measures exactly the rows and columns this snapshot will load.
        """
        uri = 'file:mirror-' + uuid.uuid4().hex + '?mode=memory&cache=shared'
        builder = sqlite3.connect(uri, uri=True, isolation_level=None)
        reader = None
        try:
            builder.execute('PRAGMA temp_store=MEMORY')
            with self._source() as source:
                cipher = account_cipher(source, self.config, self.account_id)
                need = (self._need_for(need) if need is not None
                        else self._need_for({table: None for table in TABLES}))
                rows, size = self._snapshot_usage(source, need, filters)
                if rows > self.config.mirror_quota_rows or size > self.config.mirror_snapshot_bytes:
                    raise ValueError('Mirror is too large to query safely')
                for table in TABLES:
                    if deadline is not None and time.monotonic() >= deadline:
                        raise ValueError('SQL query time limit exceeded')
                    keys, fields = self._columns(table)
                    columns = ('account_id',) + keys + fields
                    builder.execute(f'CREATE TABLE {table} ({", ".join(columns)})')
                    if table not in need:
                        continue
                    wanted = tuple(field for field in fields if field in need[table])
                    # Unwanted value columns are neither selected nor decrypted; they are inserted as NULL.
                    selected = ('account_id',) + keys + wanted
                    insert = (f'INSERT INTO {table} ({", ".join(selected)}) '
                              f'VALUES ({", ".join("?" for _ in selected)})')
                    prefix = len(keys) + 1
                    clause, args = self._filter(table, filters)
                    batch = []
                    for row in source.execute(
                            f'SELECT {", ".join(selected)} FROM mirror_{table} WHERE account_id = ?{clause}',
                            (self.account_id, *args)):
                        if deadline is not None and time.monotonic() >= deadline:
                            raise ValueError('SQL query time limit exceeded')
                        decoded = [value if table == 'conversation_places' and field == 'place_id'
                                   else False if field == "bookmarked" and value is None
                                   else None if field in ("owner_signal", "calendar", "group_name", "quote", "start_ms", "direction") and value is None
                                   else "offset" if field == "transcript_timing" and value is None
                                   else json.loads(cipher.decrypt(value))
                                   for field, value in zip(wanted, row[prefix:])]
                        # JSON remains usable with SQLite json_extract/json_each.
                        decoded = [json.dumps(v, ensure_ascii=False) if isinstance(v, (dict, list)) else v for v in decoded]
                        batch.append(list(row[:prefix]) + decoded)
                        if len(batch) >= 500:
                            builder.executemany(insert, batch)
                            batch.clear()
                    if batch:
                        builder.executemany(insert, batch)
            # Every read, SQL included, sees only profile sources whose conversation is mirrored now.
            from . import mirror_profiles
            mirror_profiles.withdraw(builder)
            reader = sqlite3.connect(uri, uri=True, isolation_level=None)
            reader.row_factory = sqlite3.Row
            reader.execute('PRAGMA temp_store=MEMORY')
            reader.execute('PRAGMA query_only=ON')
            yield reader
        finally:
            if reader is not None:
                reader.close()
            builder.close()

    @staticmethod
    def _rows(conn, sql, args=()):
        result = [dict(row) for row in conn.execute(sql, args)]
        for row in result:
            if 'bookmarked' in row:
                row['bookmarked'] = bool(row['bookmarked'])
            for field in ('summary_sections', 'aliases', 'sources', 'earlier_sources', 'calendar'):
                if field in row and row[field] is not None:
                    row[field] = json.loads(row[field])
        return result

    @staticmethod
    def _range(column, from_, to):
        clauses, args = [], []
        for op, bound in (('>=', from_), ('<', to)):
            if bound is not None:
                clauses.append(f'{column} {op} ?')
                args.append(timestamp(bound))
        return (' AND '.join(clauses) or '1'), args

    def list_conversations(self, from_=None, to=None):
        where, args = self._range('started_at', from_, to)
        with self._snapshot(need=self._need_for({'conversations': None})) as conn:
            return self._rows(conn, f'SELECT * FROM conversations WHERE {where} ORDER BY started_at, id', args)

    def get_conversation(self, id, include_transcript=False):
        reads = {'conversations': None, 'follow_ups': None,
                 'conversation_people': set(), 'people': None,
                 'conversation_topics': set(), 'topics': None}
        filters = {'follow_ups': ('conversation_id', id)}
        if include_transcript:
            reads['transcript_lines'] = None
            filters['transcript_lines'] = ('conversation_id', id)
        with self._snapshot(need=self._need_for(reads), filters=filters) as conn:
            rows = self._rows(conn, 'SELECT * FROM conversations WHERE id = ?', (id,))
            if not rows:
                return None
            result = rows[0]
            result['follow_ups'] = self._mark(
                self._rows(conn, 'SELECT * FROM follow_ups WHERE conversation_id = ? ORDER BY id', (id,)),
                'follow_up', self._handled())
            for table, link, key in (('people', 'conversation_people', 'person_id'),
                                     ('topics', 'conversation_topics', 'topic_id')):
                result[table] = self._rows(conn, f'SELECT t.* FROM {table} t JOIN {link} l ON t.id = l.{key} '
                                          'WHERE l.conversation_id = ? ORDER BY t.name, t.id', (id,))
            if include_transcript:
                result['lines'] = self._rows(conn, 'SELECT * FROM transcript_lines WHERE conversation_id = ? ORDER BY idx', (id,))
            return result

    def search(self, query, from_=None, to=None, person=None, topic=None):
        # Treat user words as text, not an FTS expression; punctuation-only queries have no hits.
        terms = re.findall(r'\w+', query, flags=re.UNICODE)
        if not terms:
            return []
        expression = ' AND '.join('"' + term + '"' for term in terms)
        with self._source() as source:
            ids = [row[0] for row in source.execute(
                'SELECT conversation_id FROM mirror_fts WHERE mirror_fts MATCH ? AND account_id = ? ORDER BY rank',
                (expression, self.account_id))]
        if not ids:
            return []
        where, args = self._range('c.started_at', from_, to)
        clauses = [where]
        for value, table, link, key in ((person, 'people', 'conversation_people', 'person_id'),
                                        (topic, 'topics', 'conversation_topics', 'topic_id')):
            if value is not None:
                name_clause = ' OR EXISTS (SELECT 1 FROM json_each(t.aliases) WHERE value = ? COLLATE NOCASE)' if table == 'people' else ''
                clauses.append(f'EXISTS (SELECT 1 FROM {link} l JOIN {table} t ON t.id = l.{key} '
                               f'WHERE l.conversation_id = c.id AND (t.id = ? OR t.name = ? COLLATE NOCASE{name_clause}))')
                args.extend([value, value] + ([value] if table == 'people' else []))
        reads = {'conversations': None}
        if person is not None:
            reads['people'] = {'name', 'aliases'}
            reads['conversation_people'] = set()
        if topic is not None:
            reads['topics'] = {'name'}
            reads['conversation_topics'] = set()
        with self._snapshot(need=self._need_for(reads)) as conn:
            candidates = self._rows(conn, 'SELECT c.* FROM conversations c WHERE ' + ' AND '.join(clauses), args)
        by_id = {row['id']: row for row in candidates}
        return [by_id[id] for id in ids if id in by_id]

    def _handled(self):
        """AGT1: {(kind, id): {'at', 'note'}} for the markers agents left, read with the mirror's own cipher."""
        with self._source() as source:
            cipher = account_cipher(source, self.config, self.account_id)
            return {(kind, ident): {'at': at, 'note': json.loads(cipher.decrypt(note)) if note is not None else None}
                    for kind, ident, at, note in source.execute(
                        'SELECT kind, item_id, handled_at, note FROM mirror_handled WHERE account_id = ?', (self.account_id,))}

    @staticmethod
    def _mark(items, kind, handled):
        """Give each item its `handled` marker: null, or the time (handled_at) an agent marked it and the note it left."""
        for item in items:
            found = handled.get((kind, item.get('id')))
            if found is not None:
                item['handled'] = {'handled_at': found['at'], 'note': found['note'], 'by': 'agent'}
            elif kind == 'follow_up' and item.get('status') == 'done':
                # The owner's Done on Today (the phone sets the commitment's status): read as handled, time unknown.
                item['handled'] = {'handled_at': None, 'note': 'Marked Done in Recap', 'by': 'owner'}
            else:
                item['handled'] = None
        return items

    def list_follow_ups(self, status=None, from_=None, to=None, handled=None):
        where, args = self._range('due', from_, to)
        if status is not None:
            where += ' AND status = ?'
            args.append(status)
        with self._snapshot(need=self._need_for({'follow_ups': None})) as conn:
            rows = self._rows(conn, f'SELECT * FROM follow_ups WHERE {where} ORDER BY due, id', args)
        self._mark(rows, 'follow_up', self._handled())
        return rows if handled is None else [row for row in rows if (row['handled'] is not None) == handled]

    @staticmethod
    def _key_details(sections):
        """The key details the phone mirrors in the first summary section; anything malformed is skipped."""
        first = sections[0] if isinstance(sections, list) and sections else None
        items = first.get('key_details') if isinstance(first, dict) else None
        result = []
        for item in items if isinstance(items, list) else []:
            if not isinstance(item, dict) or not isinstance(item.get('text'), str) or not item['text'].strip():
                continue
            start_ms = item.get('start_ms')
            ident, person = item.get('id'), item.get('person')
            result.append({
                'id': ident if isinstance(ident, str) else None,
                'text': item['text'],
                'kind': item['kind'] if isinstance(item.get('kind'), str) else None,
                'person': person if isinstance(person, str) else None,
                'person_name': item['person_name'] if isinstance(item.get('person_name'), str) else None,
                'quote': item['quote'] if isinstance(item.get('quote'), str) else None,
                'start_ms': start_ms if isinstance(start_ms, int) and not isinstance(start_ms, bool) else None})
        return result

    def list_key_details(self, from_=None, to=None, person=None, conversation_id=None, handled=None):
        where, args = self._range('started_at', from_, to)
        if conversation_id is not None:
            where += ' AND id = ?'
            args.append(conversation_id)
        need = self._need_for({'conversations': {'started_at', 'title', 'summary_sections'}})
        with self._snapshot(need=need) as conn:
            rows = self._rows(conn, 'SELECT id, title, started_at, summary_sections FROM conversations '
                                    f'WHERE {where} ORDER BY started_at, id', args)
        wanted = person.strip().casefold() if person is not None else None
        result = []
        for row in rows:
            for detail in self._key_details(row['summary_sections']):
                if wanted is not None and wanted not in ((detail['person'] or '').casefold(),
                                                         (detail['person_name'] or '').casefold()):
                    continue
                result.append({'conversation_id': row['id'], 'conversation_title': row['title'],
                               'started_at': row['started_at'], **detail})
        self._mark(result, 'key_detail', self._handled())
        return result if handled is None else [row for row in result if (row['handled'] is not None) == handled]

    def list_changes(self, since, now_ms, commitments_only=False, unhandled_only=False):
        """SINCE1: conversations new or changed in the mirror since `since`, and the ones that left it.

        Times are the server's receipt times (a phone that was offline uploads late, and a reader that passes back
        next_since still sees those). Conversations mirrored before receipt times were kept fall back to their own
        updated_at until their next upload. Ascending by change time, at most CHANGES_LIMIT (plus any sharing the last
        one's time, so paging always advances); next_since continues the read.

        AGT1: commitments_only returns the commitments of those conversations as one flat list (each with its source
        and conversation) instead of the conversations; unhandled_only leaves out those an agent has marked handled.
        """
        since_ms = timestamp(since)
        with self._source() as source:
            seen = {cid: (first, changed) for cid, first, changed in source.execute(
                'SELECT conversation_id, first_seen_at, changed_at FROM mirror_changes WHERE account_id = ? AND deleted = 0',
                (self.account_id,))}
            started = source.execute("SELECT applied_at FROM schema_migrations WHERE name = '030_mirror_changes.sql'").fetchone()
            known_since = max(now_ms - TOMBSTONE_MS, started[0] if started else now_ms)
            removed = [{'id': cid, 'removed_at': at, 'reason': 'deleted' if owner else 'removed_from_mirror'}
                       for cid, at, owner in source.execute(
                           'SELECT conversation_id, changed_at, owner_deleted FROM mirror_changes WHERE account_id = ? '
                           'AND deleted = 1 AND changed_at >= ? AND changed_at >= ? ORDER BY changed_at, conversation_id',
                           (self.account_id, since_ms, now_ms - TOMBSTONE_MS))]
        with self._snapshot(need=self._need_for({'conversations': None, 'follow_ups': None})) as conn:
            changed = []
            for row in self._rows(conn, 'SELECT * FROM conversations'):
                first, at = seen.get(row['id'], (None, row['updated_at']))
                if at < since_ms:
                    continue
                new = (first if first is not None else row['started_at']) >= since_ms
                changed.append({**row, 'change': 'new' if new else 'changed', 'changed_at': at})
            changed.sort(key=lambda row: (row['changed_at'], row['id']))
            total = len(changed)
            if total > CHANGES_LIMIT:
                last = changed[CHANGES_LIMIT - 1]['changed_at']
                changed = [row for row in changed if row['changed_at'] <= last]
            truncated = len(changed) < total
            if truncated:
                # The next page starts just after this one's last change, so later removals wait for it.
                removed = [item for item in removed if item['removed_at'] <= changed[-1]['changed_at']]
            for row in changed:
                row['key_details'] = self._key_details(row['summary_sections'])
                row['follow_ups'] = self._rows(conn, 'SELECT * FROM follow_ups WHERE conversation_id = ? ORDER BY id',
                                               (row['id'],))
        marks = self._handled()
        for row in changed:
            self._mark(row['follow_ups'], 'follow_up', marks)
            self._mark(row['key_details'], 'key_detail', marks)
        shown = {'conversations': changed}
        if commitments_only:
            shown = {'commitments': [
                {**item, 'conversation_id': row['id'], 'conversation_title': row['title'], 'started_at': row['started_at'],
                 'change': row['change'], 'changed_at': row['changed_at']}
                for row in changed for item in row['follow_ups'] if not unhandled_only or item['handled'] is None]}
        elif unhandled_only:
            for row in changed:
                row['follow_ups'] = [item for item in row['follow_ups'] if item['handled'] is None]
                row['key_details'] = [item for item in row['key_details'] if item['handled'] is None]
        return {'since': since_ms, **shown, 'removed': removed, 'truncated': truncated,
                # Every change at the last time returned is in this page, so the next one starts just after it.
                'next_since': changed[-1]['changed_at'] + 1 if truncated else now_ms,
                'removals_known_since': known_since, 'removals_complete': since_ms >= known_since}

    def get_day(self, date):
        start = datetime.fromtimestamp(timestamp(date) / 1000, timezone.utc).date()
        end = start + timedelta(days=1)
        conversations = self.list_conversations(start.isoformat(), end.isoformat())
        return {'date': start.isoformat(), 'conversations': conversations,
                'follow_ups': self.list_follow_ups(from_=start.isoformat(), to=end.isoformat())}

    def get_week(self, date):
        day = datetime.fromtimestamp(timestamp(date) / 1000, timezone.utc).date()
        start = day - timedelta(days=day.weekday())
        # Fetch the week's conversations and due follow-ups, then group in UTC.
        end = start + timedelta(days=7)
        conversations = self.list_conversations(start.isoformat(), end.isoformat())
        follow_ups = self.list_follow_ups(from_=start.isoformat(), to=end.isoformat())
        days = []
        for offset in range(7):
            current = start + timedelta(days=offset)
            low, high = timestamp(current.isoformat()), timestamp((current + timedelta(days=1)).isoformat())
            days.append({'date': current.isoformat(),
                         'conversations': [c for c in conversations if low <= c['started_at'] < high],
                         'follow_ups': [f for f in follow_ups if f['due'] is not None and low <= f['due'] < high]})
        return {'from': start.isoformat(), 'to': end.isoformat(), 'days': days}

    # A person's kind comes from its profile document; people without one (and every person an older phone
    # mirrored) are people. A profile-only person appears once it has a detail with a mirrored source.
    PEOPLE = ('SELECT p.account_id, p.id, p.name, p.aliases, coalesce(f.kind, \'person\') AS kind FROM people p '
              'LEFT JOIN profiles f ON f.id = p.id UNION ALL '
              'SELECT f.account_id, f.id, f.name, f.aliases, f.kind FROM profiles f WHERE f.id NOT IN (SELECT id FROM people)')

    def list_people(self):
        need = self._need_for({'people': {'name', 'aliases'}, 'profiles': {'name', 'aliases', 'kind'}})
        with self._snapshot(need=need) as conn:
            return self._rows(conn, f'SELECT * FROM ({self.PEOPLE}) ORDER BY name, id')

    def list_topics(self):
        with self._snapshot(need=self._need_for({'topics': None})) as conn:
            return self._rows(conn, 'SELECT * FROM topics ORDER BY name, id')

    def _entity(self, table, link, key, id):
        link_columns = {key} if key in self._columns(link)[1] else set()
        need = self._need_for({table: None, link: link_columns, 'conversations': None})
        with self._snapshot(need=need) as conn:
            rows = self._rows(conn, f'SELECT * FROM {table} WHERE id = ?', (id,))
            if not rows:
                return None
            return {**rows[0], 'conversations': self._rows(conn, f'SELECT c.* FROM conversations c JOIN {link} l '
                                                          f'ON l.conversation_id = c.id WHERE l.{key} = ? '
                                                          'ORDER BY c.started_at, c.id', (id,))}

    def get_person(self, id):
        """The person, its kind, linked conversations and current profile details (each with eligible sources)."""
        from . import mirror_profiles
        need = self._need_for({'people': {'name', 'aliases'}, 'profiles': {'name', 'aliases', 'kind'},
                               'conversation_people': set(), 'conversations': None, 'profile_facts': None})
        with self._snapshot(need=need) as conn:
            rows = self._rows(conn, f'SELECT * FROM ({self.PEOPLE}) WHERE id = ?', (id,))
            if not rows:
                return None
            # Return the list, not every recap: one person in a large library can make the reply too large to read.
            # get_conversation reads a recap in full.
            conversations = self._rows(conn, 'SELECT c.* FROM conversations c JOIN conversation_people l '
                                       'ON l.conversation_id = c.id WHERE l.person_id = ? ORDER BY c.started_at, c.id', (id,))
            for conversation in conversations:
                conversation.pop('summary_sections', None)
            facts = conn.execute('SELECT * FROM profile_facts WHERE person_id = ? '
                                 'ORDER BY field, coalesce(last_seen, 0) DESC, id', (id,)).fetchall()
            return {**rows[0], 'conversations': conversations, 'facts': mirror_profiles.facts(facts)}

    def get_topic(self, id):
        return self._entity('topics', 'conversation_topics', 'topic_id', id)

    def list_folders(self):
        need = self._need_for({'collections': {'name'}, 'collection_items': set()})
        with self._snapshot(need=need) as conn:
            return self._rows(conn, 'SELECT f.id,f.name,count(i.conversation_id) AS count FROM collections f LEFT JOIN collection_items i ON i.collection_id=f.id GROUP BY f.id,f.name ORDER BY f.name,f.id')

    def get_folder(self, id):
        need = self._need_for({'collections': {'name'}, 'collection_items': set(), 'conversations': None})
        with self._snapshot(need=need) as conn:
            rows = self._rows(conn, 'SELECT id,name FROM collections WHERE id=?', (id,))
            if not rows: return None
            conversations = self._rows(conn, 'SELECT c.*,\'filed\' AS via FROM conversations c JOIN collection_items i ON i.conversation_id=c.id WHERE i.collection_id=? ORDER BY c.started_at DESC,c.id', (id,))
            return {**rows[0], 'conversations': conversations}

    def list_places(self):
        with self._snapshot(need=self._need_for({'places': {'name'}})) as conn:
            return self._rows(conn, 'SELECT id,name FROM places ORDER BY name,id')

    def get_place(self, id):
        result = self._entity('places', 'conversation_places', 'place_id', id)
        if result is not None:
            result.pop('lat', None); result.pop('lon', None)
        return result

    def list_ask_files(self, from_=None, to=None):
        where,args=self._range('created_at',from_,to)
        need = self._need_for({'ask_files': {'name', 'mime_type', 'created_at', 'size', 'exchange_title'}})
        with self._snapshot(need=need) as conn:
            return self._rows(conn, f'SELECT uid,name,mime_type,created_at,size,exchange_title FROM ask_files WHERE {where} ORDER BY created_at DESC,uid',args)

    def read_ask_file(self, uid):
        with self._snapshot(need=self._need_for({'ask_files': None})) as conn:
            rows=self._rows(conn,'SELECT * FROM ask_files WHERE uid=?',(uid,)); return rows[0] if rows else None

    def list_rules(self):
        need = self._need_for({'rules': {'name', 'summary', 'active', 'private_level', 'transcriber'},
                               'rule_intervals': {'private_level', 'transcriber'}})
        with self._snapshot(need=need) as conn:
            return self._rows(conn, """SELECT id,name,summary,active,private_level,transcriber FROM rules
                UNION ALL SELECT DISTINCT i.rule_id AS id,i.rule_id AS name,
                    NULL AS summary,1 AS active,i.private_level,i.transcriber
                FROM rule_intervals i WHERE NOT EXISTS (SELECT 1 FROM rules r WHERE r.id=i.rule_id)
                ORDER BY name,id""")

    def explain_time(self, at):
        instant=timestamp(at)
        need = self._need_for({'rule_intervals': {'end_time', 'private_level', 'transcriber'}, 'rules': {'name'}})
        with self._snapshot(need=need) as conn:
            return self._rows(conn,'SELECT COALESCE(r.name,i.rule_id) AS name,i.private_level,i.transcriber FROM rule_intervals i LEFT JOIN rules r ON r.id=i.rule_id WHERE i.start_time<=? AND (i.end_time IS NULL OR i.end_time>?) ORDER BY name',(instant,instant))

    def explain_recording(self, conversation_id):
        need = self._need_for({'conversations': {'started_at', 'ended_at'},
                               'rule_intervals': {'end_time', 'private_level', 'transcriber'}, 'rules': {'name'}})
        with self._snapshot(need=need) as conn:
            row=conn.execute('SELECT started_at,ended_at FROM conversations WHERE id=?',(conversation_id,)).fetchone()
            if row is None: return []
            return self._rows(conn, 'SELECT COALESCE(r.name,i.rule_id) AS name,i.private_level,i.transcriber FROM rule_intervals i LEFT JOIN rules r ON r.id=i.rule_id WHERE i.start_time<? AND (i.end_time IS NULL OR i.end_time>?) ORDER BY name',
                              (row['ended_at'] if row['ended_at'] is not None else row['started_at'], row['started_at']))

    def get_recap_health(self):
        with self._snapshot(need=self._need_for({'health': {'value', 'updated_at'}})) as conn:
            row=conn.execute('SELECT value,updated_at FROM health LIMIT 1').fetchone()
            if row is None: return {'status':'empty','last_sync':None}
            value=json.loads(row['value']) if isinstance(row['value'],str) else row['value']
            stale=int(time.time()*1000)-row['updated_at']>15*60*1000
            return {**value,'last_sync':row['updated_at'],'status':'phone has not synced since' if stale else 'ok'}

    def query(self, sql, *, row_limit=SQL_ROW_LIMIT, seconds=SQL_SECONDS):
        """One SELECT/WITH statement; max 1000 rows/2 seconds/8 MiB of values. Refusals raise ValueError.

        Returns {columns, rows, truncated}; rows are arrays, preserving duplicate column names.
        QRY1: the two seconds are the statement's own. Building the account snapshot it reads has a separate
        SQL_BUILD_SECONDS budget, and decrypts only the tables and columns the statement names (`_plan`). Before, the
        build shared the two seconds and decrypted everything, so a grown library failed every query, a count included.
        """
        if (not isinstance(sql, str) or type(row_limit) is not int or not 1 <= row_limit <= SQL_ROW_LIMIT
                or not isinstance(seconds, (int, float)) or not 0 < seconds <= SQL_SECONDS):
            raise ValueError('Invalid SQL query limits')
        allowed = {sqlite3.SQLITE_SELECT, sqlite3.SQLITE_READ, sqlite3.SQLITE_FUNCTION, sqlite3.SQLITE_RECURSIVE}

        def authorize(action, arg1, arg2, database, source):
            if action not in allowed or (action == sqlite3.SQLITE_FUNCTION and (arg2 or '').lower() == 'load_extension'):
                return sqlite3.SQLITE_DENY
            return sqlite3.SQLITE_OK

        need = self._plan(sql, authorize)
        with self._snapshot(time.monotonic() + SQL_BUILD_SECONDS, need) as conn:
            deadline = time.monotonic() + seconds
            # SRV-1: the snapshot stays in RAM, but this statement's sorter and scratch tables (ORDER BY, DISTINCT,
            # GROUP BY, windows, CTE queues) spill to temporary files past the 2 MB page cache instead of growing
            # without bound in memory. In the container those files sit on the size-capped /tmp tmpfs, so a huge
            # sort ends with SQLITE_FULL (refused below) rather than an OOM kill of the whole API.
            conn.execute('PRAGMA temp_store=FILE')
            conn.setlimit(sqlite3.SQLITE_LIMIT_LENGTH, self.config.mirror_body)
            conn.setlimit(sqlite3.SQLITE_LIMIT_SQL_LENGTH, 64 * 1024)
            conn.setlimit(sqlite3.SQLITE_LIMIT_COLUMN, SQL_COLUMN_LIMIT)
            conn.set_authorizer(authorize)
            conn.set_progress_handler(lambda: int(time.monotonic() >= deadline), 1000)
            try:
                if time.monotonic() >= deadline:
                    raise ValueError('SQL query time limit exceeded')
                cursor = conn.execute(sql)
                if cursor.description is None:
                    raise ValueError('Expected a SELECT query')
                rows, size, truncated = [], 0, False
                # One row at a time, so the values held never pass SQL_RESULT_BYTES plus one row.
                while (row := cursor.fetchone()) is not None:
                    size += sum(len(value) if isinstance(value, (str, bytes)) else 8 for value in row)
                    if len(rows) == row_limit or size > SQL_RESULT_BYTES:
                        truncated = True
                        break
                    rows.append(list(row))
                if truncated and not rows:
                    raise ValueError('SQL query result row exceeds the size limit')
                return {'columns': [c[0] for c in cursor.description], 'rows': rows, 'truncated': truncated}
            except sqlite3.Error:
                raise ValueError('SQL query refused, invalid, or exceeded its limits') from None


# Explicit module-level API; no global account, connection or decrypted cache.
def search(config, account_id, query, from_=None, to=None, person=None, topic=None):
    return Mirror(config, account_id).search(query, from_, to, person, topic)


def list_conversations(config, account_id, from_=None, to=None):
    return Mirror(config, account_id).list_conversations(from_, to)


def get_conversation(config, account_id, id, include_transcript=False):
    return Mirror(config, account_id).get_conversation(id, include_transcript)


def get_day(config, account_id, date):
    return Mirror(config, account_id).get_day(date)


def get_week(config, account_id, date):
    return Mirror(config, account_id).get_week(date)


def list_follow_ups(config, account_id, status=None, from_=None, to=None, handled=None):
    return Mirror(config, account_id).list_follow_ups(status, from_, to, handled)


def list_key_details(config, account_id, from_=None, to=None, person=None, conversation_id=None, handled=None):
    return Mirror(config, account_id).list_key_details(from_, to, person, conversation_id, handled)


def list_people(config, account_id):
    return Mirror(config, account_id).list_people()


def get_person(config, account_id, id):
    return Mirror(config, account_id).get_person(id)


def list_topics(config, account_id):
    return Mirror(config, account_id).list_topics()


def get_topic(config, account_id, id):
    return Mirror(config, account_id).get_topic(id)


def query(config, account_id, sql, **limits):
    return Mirror(config, account_id).query(sql, **limits)


# -- Per-account keys (cloud processing contract 5.2). -------------------------------------------------------------------
#
# The mirror used to seal every account's values with one shared key (`ensure_key`, mirror.key). Each account can now
# have its own data key, wrapped by the processing master key (processing/keys.py). `account_cipher` is what every
# mirror, audio, profile and share value is sealed and opened with:
#
# - `RECAP_MIRROR_ACCOUNT_KEYS` off (the default, config.mirror_account_keys): it encrypts with the shared key, exactly
#   as before stage 1, so an older release can still read every row and a rollback stays possible, and `rewrap` does
#   not run. It still opens a value sealed with the account's key, when the master key is there;
# - on: older releases without account-key support cannot run on this database. This mode
#   encrypts with the account's key when the master key is installed, else with the shared key;
# - it decrypts with the account's key first and the shared key second, so every row sealed before this change, or
#   while the master key was absent, stays readable. The shared key is never retired: it stays the fallback for old
#   rows and seals server-wide values (mirror_audio's download tickets), so PR 407's rules for finding mirror.key and
#   never recreating it while sealed rows exist keep protecting all of it;
# - once an account has a stored data key, a missing or wrong master key is an error (503 processing-unavailable),
#   never a silent fall back, because values sealed with that key could not be opened.
#
# `rewrap` moves existing rows to their account's key in bounded, resumable steps (deletion.run_due calls it at startup
# and on every maintenance pass). A row is rewritten only after its new value decrypts back to the same bytes, and only
# if it is unchanged since it was read, so a crash or a concurrent write never loses a value.

def account_cipher(conn, config, account_id, *, create=False, now_ms=None):
    """The cipher for one account's mirror values: it encrypts with its first key and decrypts with either. With
    `RECAP_MIRROR_ACCOUNT_KEYS` on, `create` (a write transaction) makes the account's data key when the master key is
    installed and the account has none yet, and new values are sealed with it. Off, new values are sealed with the
    shared key and no key is made here."""
    shared = ensure_key(config)
    if not config.mirror_account_keys:
        try:
            own = processing_keys.account_key(conn, config, account_id, create=False, now_ms=now_ms)
        except processing_keys.Unavailable:
            own = None  # Nothing was sealed with it while the flag was off: the shared key serves, as before.
        return MultiFernet([shared, own] if own is not None else [shared])
    try:
        own = processing_keys.account_key(conn, config, account_id, create=create, now_ms=now_ms)
    except processing_keys.Unavailable:
        if processing_keys.stored(conn, account_id) is not None:
            raise
        own = None  # No master key and no account key: the shared key serves, as before stage 1.
    return MultiFernet([own, shared] if own is not None else [shared])


def sealed_columns():
    """(table, account column, sealed columns) for every value sealed with a mirror cipher."""
    # conversation_places.place_id is a plaintext relational key (see _insert), not a sealed value.
    found = [(f'mirror_{table}', 'account_id', fields) for table, (_keys, fields) in TABLES.items()
             if fields and table != 'conversation_places']
    return found + [('mirror_audio', 'account_id', ('metadata',)),
                    ('mirror_audio_chunks', 'account_id', ('bounds', 'data')),
                    ('mirror_server_audio', 'account_id', ('descriptor',)),
                    ('mirror_semantic_vectors', 'account_id', ('body',)),
                    ('recap_share', 'owner_id', ('document', 'transcript'))]


# Per process and database: tables whose last full pass found nothing left to move, and where each unfinished pass
# has got to ({(database, table): [after_rowid, rows_changed_in_this_pass]}), so a large table always advances.
# A restart scans again.
_REWRAPPED = set()
_CURSORS = {}


REWRAP_BATCH_BYTES = 8 * 1024 * 1024  # sealed bytes per transaction: one mirror_audio_chunks row can be megabytes


def _rewrap_rows(conn, table, owner, columns, after, batch, max_bytes):
    """The next rows to rewrap: at most `batch`, and at most `max_bytes` of sealed values (always at least one row),
    so one transaction stays well inside the busy timeout whatever the rows hold."""
    sizes = conn.execute(f'SELECT rowid, {" + ".join(f"coalesce(length({c}), 0)" for c in columns)} FROM {table} '
                         'WHERE rowid > ? ORDER BY rowid LIMIT ?', (after, batch)).fetchall()
    chosen, total = [], 0
    for rowid, size in sizes:
        if chosen and total + size > max_bytes:
            break
        chosen.append(rowid)
        total += size
    return chosen, len(sizes) < batch and len(chosen) == len(sizes)


def rewrap(config, *, now_ms, budget_seconds=2.0, batch=100, max_bytes=REWRAP_BATCH_BYTES):
    """Move a bounded share of shared-key values to their account's key. Returns {'moved', 'unreadable', 'done'}.
    Runs only with `RECAP_MIRROR_ACCOUNT_KEYS` on (otherwise answers done without touching anything).

    Raises processing_keys.Unavailable, before touching anything, when the master key is missing. A value that opens
    with neither key is counted and left exactly as it is. Each transaction holds at most `batch` rows and
    `max_bytes` of sealed values, and the time budget is checked before every row."""
    if not config.mirror_account_keys:
        return {'moved': 0, 'unreadable': 0, 'done': True, 'off': True}
    processing_keys.master(config)
    shared = ensure_key(config)
    deadline = time.monotonic() + budget_seconds
    moved = unreadable = 0
    for table, owner, columns in sealed_columns():
        place = (str(config.database_path), table)
        if place in _REWRAPPED:
            continue
        cursor = _CURSORS.setdefault(place, [0, 0])
        while True:
            if time.monotonic() >= deadline:
                return {'moved': moved, 'unreadable': unreadable, 'done': False}
            after = cursor[0]
            with db.transaction(config.database_path, busy_timeout_ms=config.busy_timeout_ms) as conn:
                chosen, last = _rewrap_rows(conn, table, owner, columns, after, batch, max_bytes)
                ciphers = {}
                out_of_time = False
                for rowid in chosen:
                    if time.monotonic() >= deadline:
                        out_of_time = True
                        break
                    row = conn.execute(f'SELECT {owner}, {", ".join(columns)} FROM {table} WHERE rowid = ?',
                                       (rowid,)).fetchone()
                    cursor[0] = rowid
                    if row is None:
                        continue
                    account_id, *values = row
                    if account_id not in ciphers:
                        ciphers[account_id] = processing_keys.account_key(conn, config, account_id, now_ms=now_ms)
                    own, updates = ciphers[account_id], []
                    for column, value in zip(columns, values):
                        # b'': a chunk moved to the bucket (mirror_audio_bucket). Its object keeps the key it was
                        # sealed with, which the account's cipher still opens (both keys decrypt).
                        if value is None or value == b'':
                            continue
                        try:
                            own.decrypt(value)
                            continue  # already under the account key
                        except InvalidToken:
                            pass
                        try:
                            plain = shared.decrypt(value)
                        except InvalidToken:
                            unreadable += 1
                            continue
                        new = own.encrypt(plain)
                        if own.decrypt(new) != plain:
                            raise RuntimeError('rewrap check failed')
                        updates.append((column, value, new))
                    if updates:
                        result = conn.execute(
                            f'UPDATE {table} SET {", ".join(f"{c} = ?" for c, _, _ in updates)} '
                            f'WHERE rowid = ? AND {" AND ".join(f"{c} = ?" for c, _, _ in updates)}',
                            [n for _, _, n in updates] + [rowid] + [o for _, o, _ in updates])
                        if result.rowcount:
                            moved += len(updates)
                            cursor[1] += 1
            if out_of_time:
                return {'moved': moved, 'unreadable': unreadable, 'done': False}
            if last:
                break
        # The pass reached the end. Nothing moved in it: the table is done. Otherwise one more pass confirms it.
        if not cursor[1]:
            _REWRAPPED.add(place)
        _CURSORS[place] = [0, 0]
    done = all((str(config.database_path), table) in _REWRAPPED for table, _owner, _columns in sealed_columns())
    return {'moved': moved, 'unreadable': unreadable, 'done': done}
