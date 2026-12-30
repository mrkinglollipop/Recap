"""PRF1 slice 5: people and pet profiles in the mirror.

The writer phone PUTs one document per person or pet: name, aliases, kind (person or pet) and each current detail
with its stable id, author (learned or owner), dates, revision and the conversation lines it came from. The owner's
own details (typed or corrected) are the owner's data and always go. A learned detail goes only with at least one
source in a conversation the phone mirrors. Reads check that again against the mirror as it is now: a source whose
conversation left the mirror is hidden, first/last seen come from the sources that remain, and a learned detail with
none left is withdrawn. A recap never changes because of a profile.

Old phones never send profiles; every person then reads as kind 'person' with no details. `version` names the
document contract, so a later phone can tell this server apart by its 422.
"""
import json

from fastapi import Request
from fastapi.responses import Response
from starlette.concurrency import run_in_threadpool

from . import mirror, registry, writers
from .errors import Failure, invalid, not_writer
from .objects import sessions_header

VERSION = 1
KINDS = ('person', 'pet')
AUTHORS = ('learned', 'owner')
MAX_FACTS = 2000
# Shared with the phone (`MirrorProfiles.maxSources`): a detail lists at most this many sources, newest first. The phone
# caps its projection; an older or longer list is truncated here to its newest rather than refusing the whole profile.
MAX_SOURCES = 200


def _optional_time(value, field):
    return None if value is None else mirror._time(value, field)


def _source(item):
    registry.exact_fields(item, ('conversation_id',), ('idx', 'start_ms', 'said_at', 'quote', 'speaker'))
    idx = item.get('idx')
    if idx is not None and (type(idx) is not int or not 0 <= idx < 2**31):
        raise invalid('idx')
    start = item.get('start_ms')
    if start is not None and (type(start) is not int or start < 0):
        raise invalid('start_ms')
    return {'conversation_id': mirror._id(item['conversation_id']), 'idx': idx, 'start_ms': start,
            'said_at': _optional_time(item.get('said_at'), 'said_at'),
            'quote': mirror._string(item.get('quote'), 'quote', nullable=True),
            'speaker': mirror._string(item.get('speaker'), 'speaker', nullable=True)}


def _sources(value, field):
    if not isinstance(value, list):
        raise invalid(field)
    sources = [_source(item) for item in value]
    if len(sources) > MAX_SOURCES:
        # Newest first; a source with no time sorts last.
        sources.sort(key=lambda s: (s['said_at'] is not None, s['said_at'] or 0), reverse=True)
        del sources[MAX_SOURCES:]
    return sources


def payload(raw, person_id):
    """Validate the entire replacement before any mutation."""
    body = registry.body(raw)
    registry.exact_fields(body, ('version', 'name', 'kind', 'facts'), ('id', 'aliases', 'updated_at'))
    mirror._id(person_id)
    if 'id' in body and body['id'] != person_id:
        raise invalid('id')
    if type(body['version']) is not int or body['version'] != VERSION:
        raise invalid('version')
    if body['kind'] not in KINDS:
        raise invalid('kind')
    aliases = body.get('aliases', [])
    if not isinstance(aliases, list):
        raise invalid('aliases')
    facts = body['facts']
    if not isinstance(facts, list) or len(facts) > MAX_FACTS:
        raise invalid('facts')
    result = {'id': person_id, 'name': mirror._string(body['name'], 'name'),
              'aliases': [mirror._string(alias, 'aliases') for alias in aliases], 'kind': body['kind'],
              'updated_at': mirror._time(body.get('updated_at', 0), 'updated_at'), 'facts': []}
    seen = set()
    for item in facts:
        registry.exact_fields(item, ('id', 'field', 'value', 'author', 'sources'),
                              ('unit', 'observed_on', 'first_seen', 'last_seen', 'revision', 'earlier_sources'))
        ident = mirror._id(item['id'])
        if ident in seen:
            raise invalid('facts')
        seen.add(ident)
        if item['author'] not in AUTHORS:
            raise invalid('author')
        revision = item.get('revision', 0)
        if type(revision) is not int:
            raise invalid('revision')
        field = mirror._string(item['field'], 'field')
        value = mirror._string(item['value'], 'value')
        if not field or not value:
            raise invalid('field' if not field else 'value')
        result['facts'].append({
            'id': ident, 'person_id': person_id, 'field': field, 'value': value,
            'unit': mirror._string(item.get('unit'), 'unit', nullable=True), 'author': item['author'],
            'observed_on': mirror._string(item.get('observed_on'), 'observed_on', nullable=True),
            'first_seen': _optional_time(item.get('first_seen'), 'first_seen'),
            'last_seen': _optional_time(item.get('last_seen'), 'last_seen'),
            'revision': revision, 'sources': _sources(item['sources'], 'sources'),
            'earlier_sources': _sources(item.get('earlier_sources', []), 'earlier_sources')})
    return result


def upsert(conn, config, account_id, profile):
    """Caller holds BEGIN IMMEDIATE and has authenticated/checked the writer. A stale retry is a no-op."""
    cipher = mirror.account_cipher(conn, config, account_id, create=True)
    current = conn.execute('SELECT updated_at FROM mirror_profiles WHERE account_id = ? AND id = ?',
                           (account_id, profile['id'])).fetchone()
    if current is not None and json.loads(cipher.decrypt(current[0])) > profile['updated_at']:
        return False
    conn.execute('SAVEPOINT mirror_profile_replacement')
    try:
        mirror._insert(conn, cipher, account_id, 'profiles', profile, upsert=True)
        conn.execute('DELETE FROM mirror_profile_facts WHERE account_id = ? AND person_id = ?',
                     (account_id, profile['id']))
        for fact in profile['facts']:
            # A moved detail keeps its id: only a strictly newer document takes it from the one holding it, so a
            # delayed retry of the old owner's document cannot steal it back.
            holder = conn.execute('SELECT p.id, p.updated_at FROM mirror_profile_facts f JOIN mirror_profiles p '
                                  'ON p.account_id = f.account_id AND p.id = f.person_id '
                                  'WHERE f.account_id = ? AND f.id = ?', (account_id, fact['id'])).fetchone()
            if holder is not None:
                if json.loads(cipher.decrypt(holder[1])) >= profile['updated_at']:
                    continue
                conn.execute('DELETE FROM mirror_profile_facts WHERE account_id = ? AND id = ?', (account_id, fact['id']))
            mirror._insert(conn, cipher, account_id, 'profile_facts', fact)
        rows, size = mirror._usage(conn, account_id)
        if rows > config.mirror_quota_rows or size > config.mirror_quota_bytes:
            conn.execute('ROLLBACK TO mirror_profile_replacement')
            raise Failure(507, 'quota')
    finally:
        conn.execute('RELEASE mirror_profile_replacement')
    return True


def withdraw(conn):
    """Apply source eligibility inside a decrypted account snapshot (`Mirror._snapshot`).

    Keeps only sources whose conversation is in the mirror now, recomputes first/last seen from them, drops a learned
    detail with no source left (an owner detail stays), and drops a profile-only person (not in any mirrored conversation) with no detail left.
    """
    mirrored = {row[0] for row in conn.execute('SELECT id FROM conversations')}
    # Snapshot tables have no keys: index them so this pass and later reads stay linear.
    conn.execute('CREATE INDEX IF NOT EXISTS profile_facts_id ON profile_facts(id)')
    conn.execute('CREATE INDEX IF NOT EXISTS profile_facts_person ON profile_facts(person_id)')
    conn.execute('CREATE INDEX IF NOT EXISTS profiles_id ON profiles(id)')
    removed, changed = [], []
    for ident, author, sources, earlier in conn.execute(
            'SELECT id, author, sources, earlier_sources FROM profile_facts').fetchall():
        sources, earlier = json.loads(sources), json.loads(earlier)
        kept = [s for s in sources if s.get('conversation_id') in mirrored]
        kept_earlier = [s for s in earlier if s.get('conversation_id') in mirrored]
        if not kept and author != 'owner':
            removed.append((ident,))
            continue
        if len(kept) == len(sources) and len(kept_earlier) == len(earlier):
            # Nothing hidden: keep the phone's dates, which cover sources beyond a capped list.
            continue
        times = [s['said_at'] for s in kept if s.get('said_at') is not None]
        changed.append((json.dumps(kept, ensure_ascii=False), json.dumps(kept_earlier, ensure_ascii=False),
                        min(times, default=None), max(times, default=None), ident))
    conn.executemany('DELETE FROM profile_facts WHERE id = ?', removed)
    conn.executemany('UPDATE profile_facts SET sources = ?, earlier_sources = ?, first_seen = ?, last_seen = ? '
                     'WHERE id = ?', changed)
    conn.execute('DELETE FROM profiles WHERE id NOT IN (SELECT id FROM people) '
                 'AND id NOT IN (SELECT person_id FROM profile_facts)')


def facts(rows):
    """Snapshot rows as the connector shows them, newest first within a field."""
    result = []
    for row in rows:
        fact = dict(row)
        fact.pop('account_id', None)
        for name in ('sources', 'earlier_sources'):
            fact[name] = json.loads(fact[name])
        result.append(fact)
    return result


def register(app, ctx):
    def writer(conn, header):
        session_id, account_id = ctx.authenticate(conn, header)
        if not writers.is_writer(conn, account_id, session_id):
            raise not_writer()
        return account_id

    @app.put('/v1/mirror/people/{id}')
    async def put_profile(request: Request):
        header, raw = sessions_header(request), await request.body()
        reservation = ctx.capacity.reserve(max(4096, len(raw) * 4), 0)

        def work(conn):
            account_id = writer(conn, header)
            ctx.capacity.check()
            upsert(conn, ctx.config, account_id, payload(raw, request.path_params['id']))
        try:
            await run_in_threadpool(ctx.run, work)
        finally:
            reservation.release()
        return Response(status_code=204)

    @app.delete('/v1/mirror/people/{id}')
    async def delete_profile(request: Request):
        header = sessions_header(request)

        def work(conn):
            account_id = writer(conn, header)
            conn.execute('DELETE FROM mirror_profiles WHERE account_id = ? AND id = ?',
                         (account_id, request.path_params['id']))
        await run_in_threadpool(ctx.run, work)
        return Response(status_code=204)
