"""Footnote voices: the live-captioning companion app asks Recap to identify one speaker.

Recap stays the one home for voices and does the matching. Footnote sends one speaker's WeSpeaker embedding, made with
the steps of `worker/recap_worker/voiceprint.py` (the phone's front end, parity >= 0.99), and gets back a person, a
short-lived pending voice, or "unclear". No tool returns a print or takes or returns audio, and nothing here says how
prints are kept.

- Its own MCP endpoint, `/mcp/voices`, so ordinary connector clients (Claude and the rest) never see these tools. A
  token works there only when its connection has `voice_access` switched on (`python -m recap_server.footnote_voices`),
  which nothing does by default, and such a connection then works only there: Footnote's token cannot read recaps. Every call is bound to that token's account; one account's prints are never read for
  another.
- Matching uses the phone's own pendant prints (read-only, the phone's documents are never changed) and this account's
  Footnote voices, kept beside them and never blended: a Footnote print never trains or overwrites a pendant print.
- Recap's naming rule (`processing/voices.py`, the phone's `SpeakerStore.match`): a name only for a clear match, 0.6
  with a 0.05 lead over the next person, never a near miss. Candidates are only suggestions for Footnote's own
  "Who's this?" sheet; nothing is named from one unless the user picks it (`name_voice`). `CANDIDATES` switches them off.
- A stranger is not remembered by default: a "new" voice is held for a day under a pending id that `name_voice` takes.
  With `remember: true` it is kept unnamed and dropped 30 days after it was last heard. Named voices never expire.
- Sealed under the account's data key (the voice store's vault), as the pendant prints are.
- The phone shows a voice named here in People (`GET /v1/processing/footnote-people`) and keeps which person it belongs
  to (`PUT /v1/processing/footnote-people/links`, its whole set). Its people's ids can be reused after a delete, so a link
  comes only from the phone's own set: a voice the phone let go (deleted, or Undo on its arrival) is dropped, never
  matched or listed, and swept 30 days later unless the phone takes it back.
"""
import base64
import hashlib
import json
import math
import re
import secrets
import struct
import threading
import time
from collections import deque
from typing import Annotated, Literal

from mcp.server import MCPServer
from mcp.server.auth.middleware.auth_context import get_access_token
from mcp.server.auth.settings import AuthSettings
from mcp.server.mcpserver.exceptions import ToolError
from mcp.types import ToolAnnotations
from pydantic import AnyHttpUrl, BaseModel, Field
from starlette.concurrency import run_in_threadpool

from . import mirror, oauth
from .errors import Failure
from .processing import voice_quality as vq
from .processing import voices

PATH = '/mcp/voices'
MODEL = 'wespeaker-resnet34-lm'
EMBEDDING_SIZE = 256
# A print is matched only from this much clear speech (MX1's clean-turn minimum) and stored only from this much (the
# phone's enrollment minimum, `voices.MIN_PCM_BYTES`). Footnote sends its first print at 8 s.
MIN_MATCH_SECONDS = 2.0
MIN_STORE_SECONDS = voices.MIN_PCM_BYTES / voices.PCM_RATE_BYTES
MAX_SECONDS = 24 * 3600.0
# Below this score nobody is close: only then is a voice new. Between it and a clear match the answer is unclear.
CANDIDATE_FLOOR = vq.f32(0.45)
CLOSE = vq.MATCH_THRESHOLD  # A candidate at least this close (but without the lead to be named) is "close".
CANDIDATES = True           # Footnote's "Who's this?" suggestions; False sends none.
MAX_CANDIDATES = 3
PENDING_MS = 24 * 3600 * 1000
UNNAMED_MS = 30 * 24 * 3600 * 1000
OPERATION_MS = 30 * 24 * 3600 * 1000
HISTORY = 20
RATE_CALLS, RATE_SECONDS = 60, 60.0  # Per connection: a misbehaving client cannot keep the matcher busy.

Embedding = Annotated[list[float], Field(min_length=EMBEDDING_SIZE, max_length=EMBEDDING_SIZE)]
OperationId = Annotated[str, Field(min_length=1, max_length=200, pattern=r'^[A-Za-z0-9._:-]+$')]
Name = Annotated[str, Field(min_length=1, max_length=200)]
Seconds = Annotated[float, Field(gt=0, le=MAX_SECONDS)]


class Candidate(BaseModel):
    person_id: str | None
    voice_id: str | None
    name: str
    closeness: Literal['close', 'possible']


class Identified(BaseModel):
    status: Literal['known', 'new', 'unclear']
    person_id: str | None
    voice_id: str | None
    name: str | None
    is_owner: bool
    pending_until: str | None
    candidates: list[Candidate]


class Named(BaseModel):
    voice_id: str
    person_id: str | None
    name: str
    is_owner: bool


class Voice(BaseModel):
    person_id: str | None
    voice_id: str | None
    name: str
    is_owner: bool
    conversations: int
    footnote_matches: int
    last_heard_at: str | None


class Voices(BaseModel):
    voices: list[Voice]


def _refuse(message):
    """A refusal raised inside `ctx.run`: a Failure there is deliberate (anything else becomes a bare 500)."""
    return Failure(400, 'refused', message=message)


async def _run(ctx, work):
    try:
        return await run_in_threadpool(ctx.run, work)
    except Failure as error:
        raise ToolError(error.message or error.code) from None


def _iso(ms):
    if ms is None:
        return None
    return time.strftime('%Y-%m-%dT%H:%M:%S', time.gmtime(ms // 1000)) + '.%03dZ' % (ms % 1000)


def _vector(values):
    """A unit vector in the phone's stored form, or a ToolError for anything that is not a usable embedding."""
    if not all(isinstance(v, (int, float)) and not isinstance(v, bool) and math.isfinite(v) and abs(v) <= 1e6
               for v in values):
        raise ToolError('embedding must be 256 finite numbers')
    try:
        unit = vq.stored_embedding(values)
    except (OverflowError, ValueError):
        raise ToolError('embedding must be 256 finite numbers') from None
    if unit is None:
        raise ToolError('embedding must not be all zeros')
    return unit


def _check_model(model):
    if model != MODEL:
        raise ToolError(f'model must be "{MODEL}", made with the steps of Recap\'s worker/recap_worker/voiceprint.py')


def _f32_b64(values):
    return base64.b64encode(struct.pack('<%df' % len(values), *values)).decode('ascii')


# -- Storage ----------------------------------------------------------------------------------------------------------

def _seal(vault, conn, account_id, value):
    return vault.seal(conn, account_id, json.dumps(value, sort_keys=True, separators=(',', ':')).encode())


def _unseal(vault, conn, account_id, blob):
    return json.loads(vault.unseal(conn, account_id, bytes(blob)))


def _voices(conn, vault, account_id, now_ms, states=('unnamed', 'named')):
    rows = conn.execute('SELECT id, body, state, person_key, matches, last_heard_at, created_at, phone '
                        'FROM footnote_voice WHERE account_id = ? ORDER BY id', (account_id,)).fetchall()
    for ident, blob, state, person, matches, heard, created, phone in rows:
        if state not in states or phone == 'dropped' or _expired(state, created, heard, now_ms):
            continue
        body = _unseal(vault, conn, account_id, blob)
        yield {'id': ident, 'state': state, 'person_key': person, 'matches': matches, 'last_heard_at': heard,
               'created_at': created, 'phone': phone, 'body': body}


def _expired(state, created, heard, now_ms):
    if state == 'pending':
        return created + PENDING_MS <= now_ms
    return state == 'unnamed' and heard + UNNAMED_MS <= now_ms


def sweep(conn, now_ms):
    """Drops pending voices after a day, unnamed ones 30 days after they were last heard, ones the phone let go 30 days
    after it did, and old operations. Never a named voice the phone keeps, never a pendant print (those are the phone's
    documents, in another table)."""
    conn.execute("DELETE FROM footnote_voice WHERE (state = 'pending' AND created_at <= ?) "
                 "OR (state = 'unnamed' AND last_heard_at <= ?) OR (phone = 'dropped' AND phone_at <= ?)",
                 (now_ms - PENDING_MS, now_ms - UNNAMED_MS, now_ms - UNNAMED_MS))
    conn.execute('DELETE FROM footnote_voice_operation WHERE created_at <= ?', (now_ms - OPERATION_MS,))


def _new_id():
    return 'fv_' + secrets.token_hex(12)


def _insert(conn, vault, account_id, state, unit, seconds, now_ms, name=None, person=None):
    ident = _new_id()
    body = {'embedding': _f32_b64(unit), 'seconds': seconds, 'name': name, 'history': []}
    conn.execute('INSERT INTO footnote_voice(account_id, id, body, state, person_key, matches, created_at, '
                 'last_heard_at) VALUES (?, ?, ?, ?, ?, 0, ?, ?)',
                 (account_id, ident, _seal(vault, conn, account_id, body), state, person, now_ms, now_ms))
    return ident


# -- Matching ---------------------------------------------------------------------------------------------------------

class People(dict):
    """`{person id: name}` of this account's mirrored people, with every name each goes by (`names`)."""
    def __init__(self, rows=()):
        super().__init__()
        self.names = {}
        for row in rows:
            key = str(row['id'])
            self[key] = row['name']
            aliases = row.get('aliases') or []
            if isinstance(aliases, str):
                try:
                    aliases = json.loads(aliases)
                except ValueError:
                    aliases = []
            self.names[key] = {_fold(n) for n in [row['name'], *aliases] if isinstance(n, str)}

    def goes_by(self, key, name):
        """Whether the person with this id still goes by `name`: ids are reused after a delete on the phone."""
        return isinstance(name, str) and _fold(name) in self.names.get(key, set())


def _fold(name):
    return ' '.join(name.split()).casefold()


def _people(config, account_id):
    """This account's mirrored people who are people (not pets or places), by id."""
    return _mirror_view(config, account_id)[0]


def _mirror_view(config, account_id, counts=False):
    """`(people, recap)`: the people (as `mirror.Mirror.PEOPLE`: a person's own row, with its profile's kind; a profile
    with no person row) and, with `counts`, `{person id: (conversations, last started_at)}`. Read straight from the
    mirror tables, decrypting only these fields: the mirror's full snapshot decrypts every transcript of the account
    (which can take seconds in a large library), too slow for a live caller like Footnote."""
    m = mirror.Mirror(config, account_id)
    with m._source() as source:
        cipher = mirror.account_cipher(source, config, account_id)

        def value(blob):
            return None if blob is None else json.loads(cipher.decrypt(blob))
        rows = {}
        for ident, name_, aliases in source.execute('SELECT id, name, aliases FROM mirror_people WHERE account_id = ?',
                                                    (account_id,)):
            rows[ident] = {'id': ident, 'name': value(name_), 'aliases': value(aliases), 'kind': 'person'}
        for ident, name_, aliases, kind in source.execute('SELECT id, name, aliases, kind FROM mirror_profiles '
                                                          'WHERE account_id = ?', (account_id,)):
            if ident in rows:
                rows[ident]['kind'] = value(kind) or 'person'
            else:
                rows[ident] = {'id': ident, 'name': value(name_), 'aliases': value(aliases), 'kind': value(kind)}
        recap = {}
        if counts:
            started = {ident: value(at) for ident, at in source.execute(
                'SELECT id, started_at FROM mirror_conversations WHERE account_id = ?', (account_id,))}
            for conversation, person in source.execute('SELECT conversation_id, person_id FROM '
                                                       'mirror_conversation_people WHERE account_id = ?', (account_id,)):
                if conversation not in started:
                    continue
                count, last = recap.get(str(person), (0, None))
                at = started[conversation]
                recap[str(person)] = (count + 1, at if last is None or (at is not None and at > last) else last)
    people = People(r for r in sorted(rows.values(), key=lambda r: (r['name'] or '', r['id']))
                    if (r['kind'] or 'person') == 'person')
    return people, recap


def _identities(conn, vault, account_id, people, now_ms):
    """Everyone a print can be matched to: `{identity: entry}` where identity is ('person', key), ('voice', id) or
    ('other', profile key) for a voice the phone set aside as not a person. Each entry lists its prints."""
    found = {}
    for _target, _key, doc in voices.documents(conn, vault, account_id):
        profile = voices.Profile.from_document(doc)
        if profile.centroid is None:
            continue
        if profile.person_key is not None and profile.person_key in people:
            identity = ('person', profile.person_key)
        else:
            # A voice the phone set aside (not a person), or a person the mirror does not carry: it still competes, so
            # the lead over it counts, but it never gives a name or a suggestion.
            identity = ('other', profile.key)
        entry = found.setdefault(identity, {'prints': [], 'voice': None, 'is_self': False})
        entry['prints'].append((profile.centroid, profile.negatives))
        entry['is_self'] = entry['is_self'] or bool(doc.get('is_self'))
    for voice in _voices(conn, vault, account_id, now_ms):
        unit = vq.Vector(vq.decode_f32_b64(voice['body']['embedding']))
        identity = _voice_identity(voice, people)
        entry = found.setdefault(identity, {'prints': [], 'voice': None, 'is_self': False})
        entry['prints'].append((unit, []))
        if identity[0] == 'voice' or entry['voice'] is None:
            entry['voice'] = voice
    return found


def _voice_identity(voice, people):
    """('person', key), ('voice', id) or, for a voice that must not give a name, ('other', ...).

    A person id is trusted only while it is still someone by the name the voice carries (the phone sends its person's
    current name with every link; a rename or a merge keeps the old name as an alias): the phone reuses a deleted
    person's id, so the id alone could be someone else now, even while the mirror is ahead of the phone's links. A
    person the phone linked but the mirror does not carry (no conversations yet) is ('linked', key:name): every voice
    the phone gave that person answers together, by the name the phone sent, and an older link to the same id under
    another name (a restore, another database) stays apart from it. Footnote's pick of someone gone from the
    mirror (deleted or merged) gives no name until the phone takes the voice."""
    person = voice['person_key']
    if person is None:
        return ('voice', voice['id'])
    if people.goes_by(person, voice['body'].get('name')):
        return ('person', person)
    if voice['phone'] == 'linked' and person not in people:
        return ('linked', person + ':' + _fold(voice['body'].get('name') or ''))
    return ('other', 'fv:' + voice['id'])


def _score(vector, prints):
    best = None
    for centroid, negatives in prints:
        score = vq.cosine(vector, centroid)
        if negatives and max(vq.cosine(vector, n) for n in negatives) >= score:
            continue  # The phone's counter-example rule: this print said "not this voice".
        best = score if best is None else max(best, score)
    return best


def _name_of(identity, entry, people):
    if identity[0] == 'person':
        return people[identity[1]]
    # A voice the phone keeps for someone the mirror does not carry yet (no conversations): the name it was given.
    if identity[0] == 'linked' or (identity[0] == 'voice' and entry['voice']['state'] == 'named'):
        return entry['voice']['body']['name']
    return None


def _candidates(scored, people):
    if not CANDIDATES:
        return []
    found = []
    for score, identity, entry in scored:
        name = _name_of(identity, entry, people)
        if name is None or score < CANDIDATE_FLOOR:
            continue
        found.append({'person_id': identity[1] if identity[0] == 'person' else None,
                      'voice_id': entry['voice']['id'] if identity[0] in ('voice', 'linked') else None,
                      'name': name, 'closeness': 'close' if score >= CLOSE else 'possible'})
        if len(found) == MAX_CANDIDATES:
            break
    return found


def _touch(conn, account_id, voice, now_ms):
    conn.execute('UPDATE footnote_voice SET matches = matches + 1, last_heard_at = max(last_heard_at, ?) '
                 'WHERE account_id = ? AND id = ?', (now_ms, account_id, voice['id']))


def identify(conn, vault, account_id, people, unit, seconds, remember, now_ms):
    """One speaker's answer. `people` is `_people(...)`, read before this transaction."""
    answer = {'status': 'unclear', 'person_id': None, 'voice_id': None, 'name': None, 'is_owner': False,
              'pending_until': None, 'candidates': []}
    if seconds < MIN_MATCH_SECONDS:
        return answer
    vector = vq.Vector(unit)
    scored = []
    for identity, entry in _identities(conn, vault, account_id, people, now_ms).items():
        score = _score(vector, entry['prints'])
        if score is not None:
            scored.append((score, identity, entry))
    scored.sort(key=lambda s: (-s[0], s[1]))
    best = scored[0] if scored else None
    second = scored[1][0] if len(scored) > 1 else -1.0
    if best is not None and best[0] >= vq.MATCH_THRESHOLD and vq.f32(best[0] - second) >= vq.MATCH_MARGIN:
        _score_, identity, entry = best
        if identity[0] == 'other':
            return answer  # The phone set this voice aside (a TV, mixed voices): never a name.
        if entry['voice'] is not None:
            _touch(conn, account_id, entry['voice'], now_ms)
        name = _name_of(identity, entry, people)
        return {**answer, 'status': 'known' if name is not None else 'new',
                'person_id': identity[1] if identity[0] == 'person' else None,
                'voice_id': entry['voice']['id'] if entry['voice'] is not None else None,
                'name': name, 'is_owner': entry['is_self'],
                'candidates': [] if name is not None else _candidates(scored[1:], people)}
    candidates = _candidates(scored, people)
    if (best is None or best[0] < CANDIDATE_FLOOR) and seconds >= MIN_STORE_SECONDS:
        state = 'unnamed' if remember else 'pending'
        ident = _insert(conn, vault, account_id, state, unit, seconds, now_ms)
        return {**answer, 'status': 'new', 'voice_id': ident, 'candidates': candidates,
                'pending_until': None if remember else _iso(now_ms + PENDING_MS)}
    return {**answer, 'candidates': candidates}


def name(conn, vault, account_id, people, owners, *, voice_id, unit, seconds, person_id, new_name, now_ms):
    """Names a Footnote voice: attaches it to a person Recap has, or gives it a name of its own."""
    if person_id is not None and person_id not in people:
        raise _refuse('person_id is not a person in this Recap account')
    if voice_id is not None:
        row = conn.execute('SELECT body, state, person_key, created_at, last_heard_at, phone FROM footnote_voice '
                           'WHERE account_id = ? AND id = ?', (account_id, voice_id)).fetchone()
        if row is None or row[5] == 'dropped' or _expired(row[1], row[3], row[4], now_ms):
            raise _refuse('voice_id has expired or is unknown; call identify_voice again')
        if row[5] == 'linked':
            # The phone holds this voice: whose it is is Recap's to say (rename or merge there). The answer is Recap's.
            body = _unseal(vault, conn, account_id, row[0])
            kind, person = _voice_identity({'person_key': row[2], 'phone': row[5], 'body': body, 'id': voice_id}, people)
            return {'voice_id': voice_id, 'person_id': person if kind == 'person' else None,
                    'name': people[person] if kind == 'person' else body.get('name') or '',
                    'is_owner': kind == 'person' and person in owners}
        body = _unseal(vault, conn, account_id, row[0])
        body['history'] = (body.get('history', []) + [{'name': body.get('name'), 'person_key': row[2], 'state': row[1],
                                                        'at': now_ms}])[-HISTORY:]
    else:
        if seconds < MIN_STORE_SECONDS:
            raise _refuse(f'naming a voice from a print needs at least {MIN_STORE_SECONDS:g} s of clear speech')
        voice_id = _insert(conn, vault, account_id, 'pending', unit, seconds, now_ms)
        body = {'embedding': _f32_b64(unit), 'seconds': seconds, 'name': None, 'history': []}
    # The name goes with the voice either way: the phone matches a person by it when it takes the voice.
    body['name'] = people[person_id] if person_id is not None else new_name
    # Named again: the phone takes it afresh (phone 'new'), and keeps its own person if it already holds the voice.
    conn.execute("UPDATE footnote_voice SET body = ?, state = 'named', person_key = ?, phone = 'new', phone_at = NULL, "
                 'last_heard_at = max(last_heard_at, ?) WHERE account_id = ? AND id = ?',
                 (_seal(vault, conn, account_id, body), person_id, now_ms, account_id, voice_id))
    return {'voice_id': voice_id, 'person_id': person_id,
            'name': people[person_id] if person_id is not None else new_name,
            'is_owner': person_id is not None and person_id in owners}


# -- The phone's side --------------------------------------------------------------------------------------------------

VOICE_ID = re.compile(r'fv_[0-9a-f]{24}')
PERSON_KEY = re.compile(r'[0-9]{1,19}')
MAX_LINKS = 5000
MAX_NAME = 200


def phone_pending(conn, vault, account_id, now_ms):
    """Named voices for the phone: `[{voice_id, name, person_key, linked}]`. A voice it has not taken (linked false)
    carries the person Footnote picked, when it picked one; the phone checks it is still that person before using it.
    A voice it holds (linked true) carries the person and name it sent, so a phone that lost the link (a restore from
    an older snapshot) takes it back, and one whose link differs says so again."""
    return [{'voice_id': v['id'], 'name': v['body'].get('name'), 'person_key': v['person_key'],
             'linked': v['phone'] == 'linked'}
            for v in _voices(conn, vault, account_id, now_ms, states=('named',))
            if v['phone'] in ('new', 'linked') and v['body'].get('name')]


def phone_links(conn, vault, account_id, links, dropped, now_ms):
    """The phone's whole set `{voice_id: (person_key, name)}` and the ids it let go since its last send. A named voice
    in the set is linked to that person under the phone's name for them; one it let go is dropped. Nothing else
    changes: a phone that never held a voice (a new phone, a restore) cannot drop it by leaving it out. Returns the
    ids in the set that are not named voices here (expired or swept), so it can let them go."""
    rows = conn.execute("SELECT id, phone, body FROM footnote_voice WHERE account_id = ? AND state = 'named'",
                        (account_id,)).fetchall()
    known = {ident for ident, _phone, _body in rows}
    for ident, phone, blob in rows:
        if ident in links:
            person, name_ = links[ident]
            body = _unseal(vault, conn, account_id, blob)
            body['name'] = name_
            conn.execute("UPDATE footnote_voice SET phone = 'linked', person_key = ?, body = ?, phone_at = ? "
                         'WHERE account_id = ? AND id = ?',
                         (person, _seal(vault, conn, account_id, body), now_ms, account_id, ident))
        elif ident in dropped and phone == 'linked':
            conn.execute("UPDATE footnote_voice SET phone = 'dropped', person_key = NULL, phone_at = ? "
                         'WHERE account_id = ? AND id = ?', (now_ms, account_id, ident))
    return sorted(set(links) - known)


def _links_payload(raw):
    """`{links: [{voice_id, person_key, name}], dropped: [voice_id]}`, checked field by field."""
    from . import registry
    from .errors import invalid
    payload = registry.body(raw)
    registry.exact_fields(payload, ('links', 'dropped'))
    entries, dropped = payload['links'], payload['dropped']
    if not isinstance(entries, list) or len(entries) > MAX_LINKS:
        raise invalid('links')
    if not isinstance(dropped, list) or len(dropped) > MAX_LINKS:
        raise invalid('dropped')
    links = {}
    for entry in entries:
        if not isinstance(entry, dict) or set(entry) != {'voice_id', 'person_key', 'name'}:
            raise invalid('links')
        voice_id, person, name_ = entry['voice_id'], entry['person_key'], entry['name']
        if not isinstance(voice_id, str) or not VOICE_ID.fullmatch(voice_id) or voice_id in links:
            raise invalid('links')
        if not isinstance(person, str) or not PERSON_KEY.fullmatch(person):
            raise invalid('links')
        if not isinstance(name_, str) or not name_.strip() or len(name_) > MAX_NAME:
            raise invalid('links')
        links[voice_id] = (person, ' '.join(name_.split()))
    gone = set()
    for voice_id in dropped:
        if not isinstance(voice_id, str) or not VOICE_ID.fullmatch(voice_id) or voice_id in links or voice_id in gone:
            raise invalid('dropped')
        gone.add(voice_id)
    return links, gone


def register_phone_routes(app, ctx):
    """`GET /v1/processing/footnote-people` and `PUT /v1/processing/footnote-people/links`, writer only, under the
    `/v1/processing/` rules: `{server_time_ms, people: [...]}` and `{server_time_ms, unknown: [...]}`."""
    from fastapi import Request
    from . import writers
    from .errors import not_writer
    from .objects import sessions_header
    from .processing.voice_routes import _api, _vault

    def writer(conn, header, request):
        session_id, account_id = ctx.authenticate(conn, header)
        if not writers.is_writer(conn, account_id, session_id):
            raise not_writer()
        _api(request)
        return account_id

    @app.get('/v1/processing/footnote-people')
    async def footnote_people(request: Request):
        header = sessions_header(request)

        def work(conn):
            account_id = writer(conn, header, request)
            return {'server_time_ms': ctx.now(), 'people': phone_pending(conn, _vault(ctx), account_id, ctx.now())}
        return await run_in_threadpool(ctx.run, work)

    @app.put('/v1/processing/footnote-people/links')
    async def footnote_links(request: Request):
        header, raw = sessions_header(request), await request.body()

        def work(conn):
            account_id = writer(conn, header, request)  # Signed in first: nothing a stranger sends is read.
            links, dropped = _links_payload(raw)
            return {'server_time_ms': ctx.now(),
                    'unknown': phone_links(conn, _vault(ctx), account_id, links, dropped, ctx.now())}
        return await run_in_threadpool(ctx.run, work)


def owners(conn, vault, account_id):
    return {doc['person_key'] for _target, _key, doc in voices.documents(conn, vault, account_id)
            if doc.get('is_self') and doc.get('person_key') is not None}


def listing(conn, vault, account_id, people, recap, now_ms):
    """People of this account with a voice: pendant prints and named Footnote voices. `recap` is
    `{person id: (conversations, last conversation ms)}` from the mirror."""
    rows = {}
    for _target, _key, doc in voices.documents(conn, vault, account_id):
        person = doc.get('person_key')
        if doc['kind'] != 'person' or person not in people or doc.get('centroid') is None:
            continue
        row = rows.setdefault(('person', person), {'person_id': person, 'voice_id': None, 'name': people[person],
                                                   'is_owner': False, 'footnote_matches': 0, 'footnote_heard': None})
        row['is_owner'] = row['is_owner'] or bool(doc.get('is_self'))
    for voice in _voices(conn, vault, account_id, now_ms, states=('named',)):
        kind, person = _voice_identity(voice, people)
        if kind == 'other':
            continue
        if kind == 'person':
            row = rows.setdefault(('person', person), {'person_id': person, 'voice_id': None, 'name': people[person],
                                                       'is_owner': False, 'footnote_matches': 0, 'footnote_heard': None})
        elif voice['body'].get('name'):
            row = rows.setdefault((kind, person) if kind == 'linked' else ('voice', voice['id']), {'person_id': None, 'voice_id': voice['id'],
                                                           'name': voice['body']['name'], 'is_owner': False,
                                                           'footnote_matches': 0, 'footnote_heard': None})
        else:
            continue
        row['footnote_matches'] += voice['matches']
        row['footnote_heard'] = max(row['footnote_heard'] or 0, voice['last_heard_at'])
    result = []
    for row in rows.values():
        count, last = recap.get(row['person_id'], (0, None))
        heard = max([t for t in (last, row.pop('footnote_heard')) if t is not None], default=None)
        result.append({**row, 'conversations': count, 'last_heard_at': _iso(heard)})
    result.sort(key=lambda r: (not r['is_owner'], r['name'].casefold(), r['person_id'] or '', r['voice_id'] or ''))
    return result


def _recap_counts(config, account_id):
    return _mirror_view(config, account_id, counts=True)[1]


# -- Operations -------------------------------------------------------------------------------------------------------

def _request_hash(tool, args):
    return hashlib.sha256(json.dumps([tool, args], sort_keys=True, separators=(',', ':')).encode()).hexdigest()


def once(conn, vault, account_id, operation_id, tool, args, now_ms, work):
    """The stored answer for `operation_id`, or `work()`'s, stored. The same operation with another request is refused."""
    digest = _request_hash(tool, args)
    row = conn.execute('SELECT request_sha256, result FROM footnote_voice_operation WHERE account_id = ? '
                       'AND operation_id = ?', (account_id, operation_id)).fetchone()
    if row is not None:
        if row[0] != digest:
            raise _refuse('operation_id was already used for a different request; use a new operation_id')
        return _unseal(vault, conn, account_id, row[1])
    result = work()
    conn.execute('INSERT INTO footnote_voice_operation(account_id, operation_id, request_sha256, result, created_at) '
                 'VALUES (?, ?, ?, ?, ?)', (account_id, operation_id, digest, _seal(vault, conn, account_id, result), now_ms))
    return result


# -- Access -----------------------------------------------------------------------------------------------------------

class Limiter:
    """At most RATE_CALLS calls per connection in any RATE_SECONDS."""

    def __init__(self, calls=RATE_CALLS, seconds=RATE_SECONDS, clock=time.monotonic):
        self.calls, self.seconds, self.clock = calls, seconds, clock
        self.recent = {}
        self.lock = threading.Lock()

    def allow(self, key):
        now = self.clock()
        with self.lock:
            window = self.recent.setdefault(key, deque())
            while window and window[0] <= now - self.seconds:
                window.popleft()
            if len(window) >= self.calls:
                return False
            window.append(now)
            if len(self.recent) > 10_000:
                self.recent = {k: v for k, v in self.recent.items() if v}
            return True


def create_server(ctx, verifier):
    issuer, audience = oauth.origin(ctx.config), oauth.resource(ctx.config)
    server = MCPServer('Recap voices', instructions=INSTRUCTIONS, token_verifier=verifier,
                       auth=AuthSettings(issuer_url=AnyHttpUrl(issuer), resource_server_url=AnyHttpUrl(audience),
                                         required_scopes=[oauth.SCOPE], validate_token_resource=True))
    limiter = ctx.voice_limiter = getattr(ctx, 'voice_limiter', None) or Limiter()

    def caller():
        access = get_access_token()
        if access is None:
            raise ToolError('Authentication required')
        if not (access.claims or {}).get('voice_access'):
            raise ToolError('voice tools are not switched on for this connection')  # A claims-only connection.
        if not limiter.allow((access.claims or {}).get('connection_id') or access.subject):
            raise ToolError('Too many voice requests; wait a minute and try again')
        return access.subject

    def vault():
        found = voices.default_vault(ctx.config)
        if found is None:
            raise ToolError("Recap's voice store is unavailable right now; try again later")
        return found

    writes = ToolAnnotations(readOnlyHint=False, destructiveHint=False, idempotentHint=True, openWorldHint=False)

    @server.tool(annotations=writes)
    async def identify_voice(embedding: Embedding, model: str, seconds_of_audio: Seconds, operation_id: OperationId,
                             remember: bool = False) -> Identified:
        """Who is this speaker? Send one speaker's averaged embedding from clear speech by that speaker alone. Answers
        known (a clear match: use the name), new (nobody close: a voice_id to name later; held a day unless remember
        is true, then kept unnamed for 30 days after it was last heard) or unclear (show no name; try again later
        with more audio and a new operation_id). Candidates are suggestions for the user to pick from, never applied
        on their own. The same operation_id always gives the same answer."""
        account_id = caller()
        _check_model(model)
        unit = _vector(embedding)
        store = vault()
        people = await run_in_threadpool(_people, ctx.config, account_id)
        args = {'embedding': _f32_b64(unit), 'model': model, 'seconds': seconds_of_audio, 'remember': remember}

        def work(conn):
            return once(conn, store, account_id, operation_id, 'identify_voice', args, ctx.now(),
                        lambda: identify(conn, store, account_id, people, unit, seconds_of_audio, remember, ctx.now()))
        return Identified(**await _run(ctx, work))

    @server.tool(annotations=writes)
    async def name_voice(operation_id: OperationId, voice_id: str | None = None, person_id: str | None = None,
                         name: Name | None = None, embedding: Embedding | None = None, model: str | None = None,
                         seconds_of_audio: Seconds | None = None) -> Named:
        """Name a voice the user named in Footnote. Give the voice as voice_id (from identify_voice), or, when the
        user picked a suggestion after an unclear answer, as embedding with model and seconds_of_audio (at least 8 s).
        Give exactly one of person_id (someone Recap already has: from candidates or list_voices) or name (a new name).
        A Footnote print sits beside the person's pendant print and never changes it."""
        account_id = caller()
        if (voice_id is None) == (embedding is None):
            raise ToolError('give exactly one of voice_id or embedding')
        if (person_id is None) == (name is None):
            raise ToolError('give exactly one of person_id or name')
        if name is not None and not name.strip():
            raise ToolError('name must not be blank')
        unit = None
        if embedding is not None:
            _check_model(model)
            if seconds_of_audio is None:
                raise ToolError('seconds_of_audio is required with embedding')
            unit = _vector(embedding)
        store = vault()
        people = await run_in_threadpool(_people, ctx.config, account_id)
        args = {'voice_id': voice_id, 'person_id': person_id, 'name': name, 'seconds': seconds_of_audio,
                'embedding': None if unit is None else _f32_b64(unit)}

        def work(conn):
            def act():
                return name_(conn, store, account_id, people, owners(conn, store, account_id), voice_id=voice_id,
                             unit=unit, seconds=seconds_of_audio, person_id=person_id,
                             new_name=None if name is None else name.strip(), now_ms=ctx.now())
            return once(conn, store, account_id, operation_id, 'name_voice', args, ctx.now(), act)
        return Named(**await _run(ctx, work))

    @server.tool(annotations=ToolAnnotations(readOnlyHint=True, destructiveHint=False, idempotentHint=True,
                                             openWorldHint=False))
    async def list_voices() -> Voices:
        """People in this Recap account whose voice Recap knows, owner first: person_id (or voice_id for a voice named
        only in Footnote), name, is_owner, conversations (Recap conversations they are in), footnote_matches (times
        Footnote recognised them) and last_heard_at. Never a voice print."""
        account_id = caller()
        store = vault()
        people, recap = await run_in_threadpool(_mirror_view, ctx.config, account_id, True)
        return Voices(voices=await _run(
            ctx, lambda conn: listing(conn, store, account_id, people, recap, ctx.now())))

    from . import footnote_claims
    footnote_claims.register(server, ctx)  # check_claim, behind its own switch (claim_access).
    from . import footnote_conversations
    footnote_conversations.register(server, ctx)  # list_conversations, get_transcript (conversation_access).
    return server


name_ = name

INSTRUCTIONS = ('Recap voices and claim checks, for Footnote only. identify_voice once per new speaker in a session, with one averaged '
                'embedding from at least 8 s of clear speech by that speaker alone; cache the answer for the session '
                'and store nothing beyond it. Never show a name for "unclear". name_voice when the user names a '
                'speaker. No tool returns a voice print or audio. check_claim only for a sentence about the owner\'s own life; '
                'show a flag only for contradicted with high confidence. list_conversations and get_transcript only '
                'for a conversation the user picked to fact-check, one at a time.')


# -- Switching a connection on ----------------------------------------------------------------------------------------

def main(argv=None):
    """python -m recap_server.footnote_voices list | grant|revoke CONNECTION_ID (voice tools) |
    grant-claims|revoke-claims CONNECTION_ID (check_claim) |
    grant-conversations|revoke-conversations CONNECTION_ID (list_conversations, get_transcript). Each switch is separate."""
    import argparse
    from . import db
    from .config import Config
    parser = argparse.ArgumentParser(description=main.__doc__)
    parser.add_argument('action', choices=('list', 'grant', 'revoke', 'grant-claims', 'revoke-claims',
                                               'grant-conversations', 'revoke-conversations'))
    parser.add_argument('connection_id', nargs='?')
    args = parser.parse_args(argv)
    config = Config.from_env()
    with db.transaction(config.database_path) as conn:
        if args.action == 'list':
            for row in conn.execute('SELECT g.id, g.account_id, c.name, g.voice_access, g.claim_access, '
                                    'g.conversation_access, g.created_at, '
                                    'g.last_used_at FROM oauth_connection g JOIN oauth_client c ON c.id = g.client_id '
                                    'WHERE g.revoked_at IS NULL ORDER BY g.last_used_at DESC'):
                print(f'{row[0]}  account={row[1]}  client={row[2]!r}  voice_access={row[3]}  claim_access={row[4]}  '
                      f'conversation_access={row[5]}  created={_iso(row[6])}  last_used={_iso(row[7])}')
            return 0
        if not args.connection_id:
            parser.error('connection_id is required')
        column = {'claims': 'claim_access', 'conversations': 'conversation_access'}.get(
            args.action.partition('-')[2], 'voice_access')
        changed = conn.execute(f'UPDATE oauth_connection SET {column} = ? WHERE id = ? AND revoked_at IS NULL',
                               (1 if args.action.startswith('grant') else 0, args.connection_id)).rowcount
        if changed and args.action.startswith('revoke') and conn.execute(
                'SELECT voice_access + claim_access + conversation_access FROM oauth_connection WHERE id = ?',
                (args.connection_id,)).fetchone()[0] == 0:
            # Its last Footnote switch off: the connection ends rather than turning into an ordinary connector one
            # (with every switch off, /mcp would accept its token). Footnote signs in again to be switched back on.
            conn.execute('UPDATE oauth_connection SET revoked_at = coalesce(revoked_at, ?) WHERE id = ?',
                         (int(time.time() * 1000), args.connection_id))
            print('done; that was its last Footnote switch, so the connection is ended')
            return 0
        print('done' if changed else 'no such active connection')
        return 0 if changed else 1


if __name__ == '__main__':
    raise SystemExit(main())


def maintain(config, now_ms):
    """The server's maintenance pass: `sweep` in its own transaction."""
    from . import db
    with db.transaction(config.database_path) as conn:
        sweep(conn, now_ms)
