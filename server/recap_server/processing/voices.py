"""Voiceprints on the server (cloud stage 1, track 1.5; contract section 4).

The writer phone sends one document per voice profile (`PUT /v1/processing/voices/profiles/{profile_key}`) and the
audio of each enrolled sample (`PUT /v1/processing/voices/enrollments/{id}/audio`). The server keeps them encrypted
under the account's data key and uses them for one thing: naming the voice turns of the account's own jobs with the
phone's own rule (`name_turns`, contract 4.4). In stage 1 those names are advisory (contract 0.4): the phone names
every turn itself from its own profiles, and nothing decided here overwrites a name a person gave by hand.

Per account, always: every query names `account_id`, documents are sealed with that account's key, and the matcher
loads one account's documents and drops them when it returns. One account's voiceprints are never read for another.

Deletion: a profile DELETE removes the document and the enrollment audio only it referenced; a library replace
removes every document and enrollment audio of the account; enrollment audio no document references goes an hour
after it arrived (`sweep_orphans`). A forget is 1.2's (`forget.py`): it drops every sample and rejected turn inside
the range from the stored documents (`forget.filter_profile`, the one copy of that rule) and then calls
`rebuild_after_forget` here. A document or enrollment that arrives after its forget is masked on arrival with the same
rule (`_mask`), so an upload in flight cannot bring forgotten audio back. Account deletion is 1.2's (the account cascade and its purge of the account's
directory and key).

Stores and keys are 1.2's (`processing/store.py`). This module reaches them through a small vault interface:

- `seal(conn, account_id, plaintext) -> bytes` and `unseal(conn, account_id, token) -> bytes`: the account key;
- `write_file(conn, account_id, path, data)` and `read_file(conn, account_id, path) -> bytes`: one `.rcp` file at
  `path` under the account's directory (contract 5.1), written atomically;
- `queue_purge(conn, account_id, location, path)`: deletes the file (and its remote object when tiered) after commit.

`default_vault(config)` asks `store.vault(config)` for it (`store.Vault`); while the master key is missing, voice
routes answer `processing-unavailable` and the worker gets `naming: null`.
"""
import base64
import binascii
import hashlib
import json
import logging
import math
import re
import secrets

from .. import db, registry
from ..errors import Failure, conflict, invalid
from . import voice_quality as vq

LOG = logging.getLogger(__name__)

RULE = 'match-v1'
PHONE_EMBEDDING_MODEL = 'wespeaker-resnet34-lm, phone front end v1 (FluidAudio 0.18.3 embedSpans)'
# PR 353: an automatic match never assigns the same person to two labels in one diarizer pass.
# Enabled on both server and phone (`SpeakerStore`); the switch lets both sides disable it together.
ONE_LABEL_PER_PASS = True
# MX1 (`SpeakerStore.nameClearTurnsInMixedVoices`, `Tuning.mixedTurn*`): inside a set-aside voice, a clean turn this long
# that matches one person at this score with this lead is named after them, never trained.
MIXED_TURN_MIN_MS = 2_000
MIXED_TURN_THRESHOLD = vq.f32(0.75)
MIXED_TURN_MARGIN = vq.f32(0.1)

KINDS = ('person', 'non_person', 'dismissed')  # Pets have no voice and are never sent (PRF1).
SAMPLE_KINDS = ('tagged', 'owner_auto', 'negative')
EMBEDDING_BYTES = 512  # 256 half floats.
MAX_SAMPLES = 1024  # The phone keeps at most 192 + 32 + 32 per profile, plus enrollments, which are never pruned.
MAX_NEGATIVES = 256
MAX_REJECTED = 10_000
PCM_RATE_BYTES = 32_000  # 16 kHz mono Int16.
MIN_PCM_BYTES = 8 * PCM_RATE_BYTES
MAX_PCM_BYTES = 120 * PCM_RATE_BYTES
MAX_MS = 253402300799999

ID = re.compile(r'[0-9]{1,19}')
UUID = re.compile(r'[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}')
SEGMENT_UID = re.compile(r'[A-Za-z0-9:._-]{1,128}')
ENROLLMENT_ID = re.compile(r'[A-Za-z0-9-]{1,64}')
HEX64 = re.compile(r'[0-9a-f]{64}')


def unavailable():
    return Failure(503, 'processing-unavailable')


def library_changed():
    return Failure(409, 'library-changed')


def stale():
    return Failure(409, 'stale')


def default_vault(config):
    """1.2's vault for `config`, or None while the store (or its master key) is not there."""
    try:
        from . import store
    except ImportError:
        return None
    factory = getattr(store, 'vault', None)
    if factory is None:
        return None
    try:
        return factory(config)
    except Exception:  # noqa: BLE001 - a missing master key is "unavailable", never a crash
        return None


def enrollment_path(enrollment_id):
    """A new file for each stored copy (contract 5.1 names `<enrollment_id>.rcp`; the row's `file` keeps the name). An
    enrollment whose reference moved between profiles can be deleted by one document and stored again by the next in
    the same sync pass; a fixed name would let the first copy's queued purge unlink the second."""
    return f'voices/enrollments/{enrollment_id}.{secrets.token_hex(8)}.rcp'


# -- Documents --------------------------------------------------------------------------------------------------------

def _id(value, field):
    if not isinstance(value, str) or not ID.fullmatch(value):
        raise invalid(field)
    return value


def _ms(value, field):
    if type(value) is not int or not 0 <= value <= MAX_MS:
        raise invalid(field)
    return value


def _number(value, field):
    if type(value) not in (int, float) or not math.isfinite(value) or value < 0:
        raise invalid(field)
    return float(value)


def _embedding(value, field, size=EMBEDDING_BYTES):
    if not isinstance(value, str):
        raise invalid(field)
    try:
        data = base64.b64decode(value, validate=True)
    except (binascii.Error, ValueError):
        raise invalid(field) from None
    if len(data) != size:
        raise invalid(field)
    values = vq.decode(data) if size == EMBEDDING_BYTES else list(vq.decode_f32_b64(value))
    if not all(math.isfinite(v) for v in values):
        raise invalid(field)
    return base64.b64encode(data).decode('ascii')


def _span(item, field):
    registry.exact_fields(item, ('segment_uid', 'start_ms', 'end_ms'))
    uid = item['segment_uid']
    if not isinstance(uid, str) or not SEGMENT_UID.fullmatch(uid):
        raise invalid(field)
    start, end = _ms(item['start_ms'], field), _ms(item['end_ms'], field)
    if end <= start:
        raise invalid(field)
    return {'segment_uid': uid, 'start_ms': start, 'end_ms': end}


def _enrollment(item):
    registry.exact_fields(item, ('enrollment_id', 'seconds', 'recorded_start_ms', 'recorded_end_ms', 'pcm_sha256'))
    ident = item['enrollment_id']
    if not isinstance(ident, str) or not ENROLLMENT_ID.fullmatch(ident):
        raise invalid('enrollment_id')
    digest = item['pcm_sha256']
    if not isinstance(digest, str) or not HEX64.fullmatch(digest):
        raise invalid('pcm_sha256')
    start, end = _ms(item['recorded_start_ms'], 'recorded_start_ms'), _ms(item['recorded_end_ms'], 'recorded_end_ms')
    if end <= start:
        raise invalid('recorded_end_ms')
    return {'enrollment_id': ident, 'seconds': _number(item['seconds'], 'seconds'), 'recorded_start_ms': start,
            'recorded_end_ms': end, 'pcm_sha256': digest}


def _sample(item):
    registry.exact_fields(item, ('sample_key', 'kind', 'weight', 'embedding', 'created_at'), ('turn', 'enrollment'))
    if item['kind'] not in SAMPLE_KINDS:
        raise invalid('kind')
    turn = item.get('turn')
    enrollment = item.get('enrollment')
    turn = None if turn is None else _span(turn, 'turn')
    enrollment = None if enrollment is None else _enrollment(enrollment)
    if turn is not None and enrollment is not None:
        raise invalid('turn')
    return {'sample_key': _id(item['sample_key'], 'sample_key'), 'kind': item['kind'],
            'weight': _number(item['weight'], 'weight'), 'embedding': _embedding(item['embedding'], 'embedding'),
            'created_at': _ms(item['created_at'], 'created_at'), 'turn': turn, 'enrollment': enrollment}


def payload(raw, profile_key):
    """Validate a whole profile document before anything changes. Answers the stored form."""
    body = registry.body(raw)
    registry.exact_fields(body, ('library_id', 'revision', 'kind', 'centroid', 'negatives', 'samples', 'rejected_turns'),
                          ('person_key', 'centroid_f32', 'is_self'))
    _id(profile_key, 'profile_key')
    library = body['library_id']
    if not isinstance(library, str) or not UUID.fullmatch(library):
        raise invalid('library_id')
    if type(body['revision']) is not int or not 0 <= body['revision'] < 2**63:
        raise invalid('revision')
    kind = body['kind']
    if kind not in KINDS:
        raise invalid('kind')
    person = body.get('person_key')
    if kind == 'person':
        person = _id(person, 'person_key')
    elif person is not None:
        raise invalid('person_key')
    centroid = None if body['centroid'] is None else _embedding(body['centroid'], 'centroid')
    exact = body.get('centroid_f32')
    exact = None if exact is None else _embedding(exact, 'centroid_f32', size=4 * EMBEDDING_BYTES // 2)
    if exact is not None and centroid is None:
        raise invalid('centroid_f32')
    # Footnote voices: the phone marks the profile of the account's own person (`person.is_self`); absent is no.
    is_self = body.get('is_self', False)
    if type(is_self) is not bool or (is_self and kind != 'person'):
        raise invalid('is_self')
    negatives = body['negatives']
    if not isinstance(negatives, list) or len(negatives) > MAX_NEGATIVES:
        raise invalid('negatives')
    samples = body['samples']
    if not isinstance(samples, list) or len(samples) > MAX_SAMPLES:
        raise invalid('samples')
    rejected = body['rejected_turns']
    if not isinstance(rejected, list) or len(rejected) > MAX_REJECTED:
        raise invalid('rejected_turns')
    doc = {'profile_key': profile_key, 'library_id': library.lower(), 'revision': body['revision'], 'kind': kind,
           'person_key': person, 'centroid': centroid, 'centroid_f32': exact,
           'negatives': [_embedding(n, 'negatives') for n in negatives],
           'samples': [_sample(s) for s in samples],
           'rejected_turns': [_span(r, 'rejected_turns') for r in rejected]}
    if is_self:
        doc['is_self'] = True
    keys = [s['sample_key'] for s in doc['samples']]
    if len(set(keys)) != len(keys):
        raise invalid('samples')
    return doc


def _canonical(doc):
    return json.dumps({k: v for k, v in doc.items() if k != 'rebuilt'}, sort_keys=True, separators=(',', ':'))


def _seal(vault, conn, account_id, doc):
    return vault.seal(conn, account_id, json.dumps(doc, sort_keys=True, separators=(',', ':')).encode())


def _unseal(vault, conn, account_id, blob):
    return json.loads(vault.unseal(conn, account_id, bytes(blob)))


def _enrollment_ids(doc):
    return {s['enrollment']['enrollment_id'] for s in doc['samples'] if s['enrollment'] is not None}


def _recompute(doc):
    """The centroid and counter-examples the phone computes from these samples (`SpeakerStore.profiles`), after
    samples were dropped here for a forget: a centroid that still held forgotten audio would be derived data of it."""
    positives = [(vq.decode_b64(s['embedding']), s['weight']) for s in doc['samples'] if s['kind'] != 'negative']
    center = vq.centroid(positives)
    doc['centroid'] = None if center is None else vq.encode_b64(center)
    doc['centroid_f32'] = None if center is None else vq.encode_f32_b64(center)
    doc['negatives'] = [s['embedding'] for s in doc['samples'] if s['kind'] == 'negative']
    doc.pop('rebuilt', None)


def _forgets(conn, account_id):
    """The account's forget tombstones (1.2's `processing_forget`), by segment."""
    found = {}
    for uid, start, end in conn.execute('SELECT segment_uid, start_ms, end_ms FROM processing_forget WHERE account_id = ?',
                                        (account_id,)):
        found.setdefault(uid, []).append((start, end))
    return found


def _mask(conn, account_id, doc):
    """Removes from an arriving (or re-read) document whatever a forget already took (contract 6.1 step 1: tombstones
    mask later and in-flight uploads), recomputing the profile when a sample went. True when anything went.

    The rule is 1.2's own (`forget.filter_profile`, what a forget applies to stored documents), tombstone by
    tombstone, so the two can never disagree about what a forget covers."""
    from . import forget
    body, changed = doc, False
    for uid, ranges in sorted(_forgets(conn, account_id).items()):
        if uid.startswith('enrollment:'):
            body, hit = forget.filter_profile(body, None, (), uid[len('enrollment:'):])
        else:
            body, hit = forget.filter_profile(body, uid, ranges)
        changed = changed or hit
    if changed:
        lost_sample = len(body['samples']) != len(doc['samples'])
        doc['samples'], doc['rejected_turns'] = body['samples'], body['rejected_turns']
        if lost_sample:
            _recompute(doc)
    return changed


def library_of(conn, account_id):
    """The account's one voice library: the library of its stored documents and enrollment audio, or None."""
    row = conn.execute('SELECT library_id FROM processing_voice_profile WHERE account_id = ? '
                       'UNION SELECT library_id FROM processing_enrollment WHERE account_id = ? LIMIT 1',
                       (account_id, account_id)).fetchone()
    return None if row is None else row[0]


def _delete_enrollments(conn, vault, account_id, ids):
    for ident in sorted(ids):
        row = conn.execute('SELECT file, location FROM processing_enrollment WHERE account_id = ? AND enrollment_id = ?',
                           (account_id, ident)).fetchone()
        if row is None:
            continue
        conn.execute('DELETE FROM processing_enrollment WHERE account_id = ? AND enrollment_id = ?', (account_id, ident))
        vault.queue_purge(conn, account_id, row[1], row[0])


def _referenced(conn, vault, account_id, *, besides):
    """Enrollment ids any stored document of the logical account references, leaving out profile `besides`."""
    ids = set()
    for target in _accounts(conn, account_id):
        for key, blob in conn.execute('SELECT profile_key, body FROM processing_voice_profile WHERE account_id = ?',
                                      (target,)).fetchall():
            if key != besides:
                ids |= _enrollment_ids(_unseal(vault, conn, target, blob))
    return ids


ORPHAN_GRACE_MS = 60 * 60 * 1000  # the phone uploads an enrollment's audio just before the document that names it


def sweep_orphans(conn, vault, account_id, *, now_ms):
    """Enrollment audio that no stored document of the account references and that is older than an hour goes (its
    document never landed, or was replaced before it did). Run by `put_profile`, `delete_profile` and `listing`.
    Answers how many went."""
    ids = {row[0] for row in conn.execute('SELECT enrollment_id FROM processing_enrollment WHERE account_id = ? '
                                          'AND created_at <= ?', (account_id, now_ms - ORPHAN_GRACE_MS))}
    if not ids:
        return 0
    orphans = ids - _referenced(conn, vault, account_id, besides=None)
    _delete_enrollments(conn, vault, account_id, orphans)
    return len(orphans)


def sweep_all_orphans(config, *, now_ms, busy_timeout_ms=db.BUSY_TIMEOUT_MS):
    """The API maintenance pass's sweep, so orphaned enrollment audio goes after its hour even when the account makes
    no other voice request: each account with enrollment audio past the grace, in its own transaction. Nothing to do
    while the master key is not installed (the documents cannot be read to know what is referenced)."""
    conn = db.connect(config.database_path, busy_timeout_ms=busy_timeout_ms)
    try:
        accounts = [a for (a,) in conn.execute('/* all accounts: ids only */ SELECT DISTINCT account_id FROM '
                                               'processing_enrollment WHERE created_at <= ? ORDER BY account_id',
                                               (now_ms - ORPHAN_GRACE_MS,))]
    finally:
        conn.close()
    if not accounts:
        return 0
    vault = default_vault(config)
    if vault is None:
        return 0
    swept = 0
    for account_id in accounts:
        try:
            with db.transaction(config.database_path, busy_timeout_ms=busy_timeout_ms) as tx:
                swept += sweep_orphans(tx, vault, account_id, now_ms=now_ms)
        except Exception as error:  # noqa: BLE001 - one account never blocks the others
            LOG.warning('processing orphan sweep failed: %s', type(error).__name__)
    return swept


def replace_library(conn, vault, account_id, library):
    """`X-Recap-Library-Replace: 1`: every voiceprint and enrollment audio of the old library goes, in the caller's
    transaction."""
    conn.execute('DELETE FROM processing_voice_profile WHERE account_id = ?', (account_id,))
    ids = [row[0] for row in conn.execute('SELECT enrollment_id FROM processing_enrollment WHERE account_id = ?',
                                          (account_id,))]
    _delete_enrollments(conn, vault, account_id, ids)
    # Settings and voiceprints describe one library.  Keep replacement atomic so the phone can immediately mirror
    # its processing mode with the newly accepted library id.
    conn.execute('UPDATE processing_settings SET library_id = ? WHERE account_id = ?', (library, account_id))


def _check_library(conn, vault, account_id, library, replace):
    current = library_of(conn, account_id)
    if current is not None and current != library:
        if not replace:
            raise library_changed()
        replace_library(conn, vault, account_id, library)


def put_profile(conn, vault, account_id, doc, *, replace=False, now_ms):
    """Stores one document (contract 4.2: revision wins). Answers True when stored, False for an identical repeat."""
    _check_library(conn, vault, account_id, doc['library_id'], replace)
    _mask(conn, account_id, doc)
    row = conn.execute('SELECT revision, body FROM processing_voice_profile WHERE account_id = ? AND profile_key = ?',
                       (account_id, doc['profile_key'])).fetchone()
    previous = None
    if row is not None:
        previous = _unseal(vault, conn, account_id, row[1])
        if doc['revision'] < row[0]:
            raise stale()
        if doc['revision'] == row[0]:
            if _canonical(previous) == _canonical(doc):
                return False
            raise conflict()
    conn.execute('INSERT INTO processing_voice_profile(account_id, profile_key, library_id, revision, body, updated_at) '
                 'VALUES (?, ?, ?, ?, ?, ?) ON CONFLICT(account_id, profile_key) DO UPDATE SET '
                 'library_id = excluded.library_id, revision = excluded.revision, body = excluded.body, '
                 'updated_at = excluded.updated_at',
                 (account_id, doc['profile_key'], doc['library_id'], doc['revision'], _seal(vault, conn, account_id, doc),
                  now_ms))
    if previous is not None:
        dropped = _enrollment_ids(previous) - _enrollment_ids(doc)
        if dropped:
            unreferenced = dropped - _referenced(conn, vault, account_id, besides=None)
            for target in _accounts(conn, account_id):
                _delete_enrollments(conn, vault, target, unreferenced)
    sweep_orphans(conn, vault, account_id, now_ms=now_ms)
    return True


def delete_profile(conn, vault, account_id, profile_key, *, now_ms=None):
    """Contract 4.1 and 6.2: the document and every enrollment audio only it referenced (and, with `now_ms`, any
    enrollment audio older than an hour that no document references)."""
    row = conn.execute('SELECT body FROM processing_voice_profile WHERE account_id = ? AND profile_key = ?',
                       (account_id, profile_key)).fetchone()
    if row is not None:
        ids = _enrollment_ids(_unseal(vault, conn, account_id, row[0]))
        conn.execute('DELETE FROM processing_voice_profile WHERE account_id = ? AND profile_key = ?',
                     (account_id, profile_key))
        unreferenced = ids - _referenced(conn, vault, account_id, besides=profile_key)
        for target in _accounts(conn, account_id):
            _delete_enrollments(conn, vault, target, unreferenced)
    if now_ms is not None:
        sweep_orphans(conn, vault, account_id, now_ms=now_ms)
    return row is not None


def put_enrollment(conn, vault, account_id, enrollment_id, pcm, digest, library, *, replace=False, now_ms):
    """Stores one enrollment's PCM, encrypted (contract 4.1). Answers True when stored, False for a repeat."""
    if hashlib.sha256(pcm).hexdigest() != digest:
        raise invalid('X-Pcm-Sha256')
    if conn.execute("SELECT 1 FROM processing_forget WHERE account_id = ? AND segment_uid = ?",
                    (account_id, 'enrollment:' + enrollment_id)).fetchone() is not None:
        raise Failure(409, 'segment-deleted')
    _check_library(conn, vault, account_id, library, replace)
    row = conn.execute('SELECT pcm_sha256 FROM processing_enrollment WHERE account_id = ? AND enrollment_id = ?',
                       (account_id, enrollment_id)).fetchone()
    if row is not None:
        if row[0] != digest:
            raise conflict()  # Enrollment audio never changes; a re-recording has a new id.
        if enrollment_id not in _referenced(conn, vault, account_id, besides=None):
            # A resend whose document has not landed yet (its profile PUT failed): a fresh grace from now, so the
            # orphan sweep cannot take the audio the phone was just told is stored before that document arrives.
            conn.execute('UPDATE processing_enrollment SET created_at = ? WHERE account_id = ? AND enrollment_id = ? '
                         'AND created_at < ?', (now_ms, account_id, enrollment_id, now_ms))
        return False
    path = enrollment_path(enrollment_id)
    vault.write_file(conn, account_id, path, pcm)
    conn.execute('INSERT INTO processing_enrollment(account_id, enrollment_id, library_id, file, pcm_sha256, location, '
                 "created_at) VALUES (?, ?, ?, ?, ?, 'local', ?)",
                 (account_id, enrollment_id, library, path, digest, now_ms))
    return True


def _each_document(conn, vault, account_id):
    for key, blob in conn.execute('SELECT profile_key, body FROM processing_voice_profile WHERE account_id = ?',
                                  (account_id,)).fetchall():
        yield key, _unseal(vault, conn, account_id, blob)


def _accounts(conn, account_id):
    from .. import hosted_delete, hosted_invites
    scope = hosted_delete.processing_scope(conn, account_id)
    owner = hosted_invites.owner_for_storage(conn, account_id)
    if owner is not None and owner != scope:
        return (scope, owner)
    return (scope,) if scope != account_id else (account_id,)


def documents(conn, vault, account_id):
    """One logical account's profiles, newest revision per key, across its sign-in and hosted scopes."""
    chosen = {}
    for target in _accounts(conn, account_id):
        for key, blob in conn.execute('SELECT profile_key, body FROM processing_voice_profile WHERE account_id = ?',
                                      (target,)).fetchall():
            doc = _unseal(vault, conn, target, blob)
            if key not in chosen or doc['revision'] > chosen[key][0]['revision']:
                chosen[key] = (doc, target)
    for key, (doc, target) in chosen.items():
        yield target, key, doc


def rebuild_after_forget(conn, config, account_id, profile_keys, *, now_ms, vault=None):
    """1.2's `forget.py` calls this after it has removed forgotten samples from these profiles, in its transaction, and
    reports the forget done only once it returns. Each named document is masked again against every forget tombstone
    of the account (samples, enrollment samples and rejected turns inside one) and its centroid and counter-examples are
    recomputed from the samples left, exactly as the phone computes them; a server-side rebuilt copy is dropped.

    Deterministic and idempotent: calling it again with the same keys rewrites the same documents, so a call that
    raised (and left the forget pending) is safe to repeat. A key with no document is skipped. Raises
    `processing-unavailable` without a vault. Answers how many documents were rewritten."""
    vault = vault if vault is not None else default_vault(config)
    if vault is None:
        raise unavailable()
    rewritten = 0
    for key in sorted(set(profile_keys)):
        row = conn.execute('SELECT body FROM processing_voice_profile WHERE account_id = ? AND profile_key = ?',
                           (account_id, key)).fetchone()
        if row is None:
            continue
        doc = _unseal(vault, conn, account_id, row[0])
        _mask(conn, account_id, doc)
        _recompute(doc)
        conn.execute('UPDATE processing_voice_profile SET body = ?, updated_at = ? WHERE account_id = ? AND profile_key = ?',
                     (_seal(vault, conn, account_id, doc), now_ms, account_id, key))
        rewritten += 1
    return rewritten


def listing(conn, vault, account_id, *, now_ms=None):
    """`GET /v1/processing/voices`: the library, each profile's revision, and how many samples the server could not
    re-fingerprint from its own audio (contract 4.5). With `now_ms` (the route's write transaction), orphaned
    enrollment audio is swept first."""
    accounts = _accounts(conn, account_id)
    if now_ms is not None:
        for target in accounts:
            sweep_orphans(conn, vault, target, now_ms=now_ms)
    profiles, unrebuildable, library = [], 0, None
    for target, key, doc in documents(conn, vault, account_id):
        profiles.append({'profile_key': key, 'revision': doc['revision']})
        library = library or doc['library_id']
        for sample in doc['samples']:
            if _audio_of(conn, target, sample) is None:
                unrebuildable += 1
    if library is None:
        library = next((found for target in accounts if (found := library_of(conn, target)) is not None), None)
    profiles.sort(key=lambda p: int(p['profile_key']))
    return {'library_id': library, 'profiles': profiles, 'unrebuildable': unrebuildable}


def usage(conn, account_id):
    """For 1.3's `GET /v1/processing/usage`: this account's profile and enrollment counts (ids only)."""
    profiles = conn.execute('SELECT count(*) FROM processing_voice_profile WHERE account_id = ?', (account_id,)).fetchone()[0]
    enrollments = conn.execute('SELECT count(*) FROM processing_enrollment WHERE account_id = ?', (account_id,)).fetchone()[0]
    return {'profiles': profiles, 'enrollments': enrollments}


# -- Naming (contract 4.4: every gate of `SpeakerStore.match`) --------------------------------------------------------

class Profile:
    """What `SpeakerStore.profiles(db)` gives the matcher for one profile, read from the phone's document."""
    __slots__ = ('key', 'person_key', 'centroid', 'negatives', 'rejected')

    def __init__(self, key, person_key, centroid, negatives, rejected=()):
        self.key = key
        self.person_key = person_key
        self.centroid = None if centroid is None else vq.Vector(centroid)
        self.negatives = [vq.Vector(n) for n in negatives]
        self.rejected = list(rejected)

    @classmethod
    def from_document(cls, doc, embedding_model=None):
        rebuilt = doc.get('rebuilt') if embedding_model != PHONE_EMBEDDING_MODEL else None
        if rebuilt is not None and rebuilt.get('embedding_model') == embedding_model:
            centroid = None if rebuilt['centroid_f32'] is None else vq.decode_f32_b64(rebuilt['centroid_f32'])
            negatives = [vq.decode_b64(n) for n in rebuilt['negatives']]
        elif embedding_model in (None, PHONE_EMBEDDING_MODEL):
            # The phone's exact float centroid when sent; its half-float copy otherwise.
            if doc.get('centroid_f32') is not None:
                centroid = vq.decode_f32_b64(doc['centroid_f32'])
            else:
                centroid = None if doc['centroid'] is None else vq.decode_b64(doc['centroid'])
            negatives = [vq.decode_b64(n) for n in doc['negatives']]
        else:
            # Fingerprints are front-end specific. Until `rebuild` has made a copy for this worker stamp, refusing to
            # match is safer than comparing vectors from different models or audio front ends.
            centroid, negatives = None, []
        person = doc['person_key'] if doc['kind'] == 'person' else None
        return cls(doc['profile_key'], person, centroid, negatives, doc['rejected_turns'] if person is not None else ())


def _turn_vector(value):
    if value is None:
        return None
    if isinstance(value, str):
        return vq.decode_b64(value)
    return [float(v) for v in value]


def _prepare(batch, profiles, segment_uid):
    """The phone's `commit` before `match`: the turns it stores (`end > start`), each with the embedding it keeps
    (normalised, half floats), marked mixed by the quarter-overlap rule over the stored turns and by
    `VoiceQuality.nonPersonLabels` over every turn of the batch, with the profiles as known voices."""
    raw = [{'start_ms': t['start_ms'], 'end_ms': t['end_ms'], 'label': t['label'], 'vector': _turn_vector(t.get('embedding'))}
           for t in batch['turns']]
    known = vq.KnownVoices([(p.centroid, p.person_key is not None) for p in profiles if p.centroid is not None],
                           vq.MATCH_THRESHOLD, vq.MATCH_MARGIN)
    non_person = vq.non_person_turn_labels(raw, known)
    kept = [(t, r) for t, r in zip(batch['turns'], raw) if t['end_ms'] > t['start_ms']]
    spans = [(r['label'], r['start_ms'], r['end_ms']) for _, r in kept]
    turns = []
    for index, (t, r) in enumerate(kept):
        mixed = vq.is_overlapped(index, spans) or r['label'] in non_person or bool(t.get('mixed'))
        turns.append({
            'start_ms': r['start_ms'], 'end_ms': r['end_ms'], 'label': r['label'],
            'vector': None if r['vector'] is None else vq.stored_embedding(r['vector']),
            'mixed': mixed, 'training_blocked': mixed or bool(t.get('training_blocked')),
            # Stage 3 (turns the server already stored and the owner touched); absent on new turns.
            'person_key': t.get('person_key'), 'assignment': t.get('assignment', 'none') if t.get('person_key') else 'none',
            'suppressed_profile_key': t.get('suppressed_profile_key'),
            'suppression_owned': bool(t.get('suppression_owned')),
            'non_person_label': r['label'] in non_person, 'overlapped': vq.is_overlapped(index, spans),
            'owner_mixed': bool(t.get('mixed')),
            'segment_uid': batch.get('segment_uid', segment_uid)})
    for turn in turns:
        turn['vector'] = None if turn['vector'] is None else vq.Vector(turn['vector'])
    return turns


def _rejected_for(profile, group):
    for r in profile.rejected:
        for t in group:
            same = t['segment_uid'] is None or r['segment_uid'] == t['segment_uid']
            if same and r['start_ms'] < t['end_ms'] and r['end_ms'] > t['start_ms']:
                return True
    return False


def _match_group(group, profiles):
    """One batch voice, exactly `SpeakerStore.match`'s body (PPL3, VR2): the group picks the candidate, and every turn
    of the group with an embedding is named after it.
    Answers `{turn index in group: (profile, confidence)}`."""
    eligible = [p for p in profiles if p.person_key is None or not _rejected_for(p, group)]
    scores = []
    center = vq.centroid([(t['vector'], vq.seconds_weight(t['end_ms'] - t['start_ms']))
                          for t in group if not t['mixed'] and t['vector'] is not None])
    if center is not None:
        center = vq.Vector(center)
        for profile in eligible:
            if profile.centroid is None:
                continue
            score = vq.cosine(center, profile.centroid)
            if profile.negatives and max(vq.cosine(center, n) for n in profile.negatives) >= score:
                continue
            scores.append((profile, score))
    scores.sort(key=lambda s: -s[1])
    assignments = {}
    if not scores:
        return assignments
    best, best_score = scores[0]
    second = scores[1][1] if len(scores) > 1 else -1.0
    if not (best_score >= vq.MATCH_THRESHOLD and vq.f32(best_score - second) >= vq.MATCH_MARGIN):
        return assignments
    for index, turn in enumerate(group):
        vector = turn['vector']
        if vector is None or best.centroid is None:
            continue
        # VR2: the batch voice's decision names every clean turn of it; the turn's own score is its confidence.
        assignments[index] = (best, vq.cosine(vector, best.centroid))
    return assignments


def _clear_turns_in_mixed_voices(turns, profiles):
    """MX1, `SpeakerStore.nameClearTurnsInMixedVoices`: the clean turns of set-aside voices that clearly match one named
    person on their own. A voice whose clear turns point at two people names none; a batch carrying a stored mixed
    turn (the owner's "Mixed voices") names none. Answers `[(turn, profile, score)]`."""
    if any(t['owner_mixed'] for t in turns) or not any(p.person_key is not None and p.centroid is not None for p in profiles):
        return []
    hits = {}
    for turn in turns:
        vector = turn['vector']
        if (not turn['non_person_label'] or not turn['mixed'] or turn['overlapped'] or turn['person_key'] is not None
                or turn['suppressed_profile_key'] is not None or turn['suppression_owned'] or vector is None
                or turn['end_ms'] - turn['start_ms'] < MIXED_TURN_MIN_MS):
            continue
        scores = []
        for profile in profiles:
            if profile.centroid is None or (profile.person_key is not None and _rejected_for(profile, [turn])):
                continue
            score = vq.cosine(vector, profile.centroid)
            if profile.negatives and max(vq.cosine(vector, n) for n in profile.negatives) >= score:
                continue
            scores.append((profile, score))
        scores.sort(key=lambda s: -s[1])
        if not scores:
            continue
        best, best_score = scores[0]
        second = scores[1][1] if len(scores) > 1 else -1.0
        if best.person_key is None or not best_score >= MIXED_TURN_THRESHOLD or not vq.f32(best_score - second) >= MIXED_TURN_MARGIN:
            continue
        hits.setdefault(turn['label'], []).append((turn, best, best_score))
    return [hit for found in hits.values() if len({h[1].person_key for h in found}) == 1 for hit in found]


def _second_labels_of_one_pass(batch_turns, decided):
    """PR 353's `secondLabelsOfOnePass` for one pass (one batch): the labels whose new person match is refused because
    another label of the pass holds that person. A stored name reserves its label first; a decided group with no person
    match does not (it is about to be cleared); where the owner's own tags put a person under two labels, nothing is
    refused for them."""
    claims = []
    cleared = set()
    for label, (group, assignments) in decided.items():
        people = [assignments[i][0].person_key for i in sorted(assignments) if assignments[i][0].person_key is not None]
        if not people:
            cleared |= {id(t) for t in group}
            continue
        claims.append((people[0], label, max(float(a[1]) for a in assignments.values())))
    holders, owner_labels = {}, {}
    for t in batch_turns:
        if t['person_key'] is None or id(t) in cleared:
            continue
        holders.setdefault(t['person_key'], set()).add(t['label'])
        if t['assignment'] == 'owner':
            owner_labels.setdefault(t['person_key'], set()).add(t['label'])
    owner_joined = {person for person, labels in owner_labels.items() if len(labels) > 1}
    refused = set()
    # Highest score first; on a tie the lower label first (`($0.score, $1.label) > ($1.score, $0.label)`).
    for person, label, _score in sorted(claims, key=lambda c: (-c[2], c[1])):
        if person in owner_joined:
            continue
        labels = holders.get(person)
        if labels is not None and label not in labels:
            refused.add(label)
            continue
        holders.setdefault(person, set()).add(label)
    return refused


def match_batches(profiles, batches, segment_uid=None):
    """Names the turns of `batches` against `profiles` (contract 4.4 and PR 353). Pure: no database, no account.

    Each batch is `{batch_start_ms, turns: [{start_ms, end_ms, label, embedding, mixed?}]}` with `embedding` base64
    half floats (or a list of floats, or absent). Answers `naming.turns` entries for the named turns only."""
    profiles = sorted(profiles, key=lambda p: (len(p.key), p.key))
    named = []
    for batch in batches:
        turns = _prepare(batch, profiles, segment_uid)
        groups = {}
        for turn in turns:
            if not turn['mixed'] and not turn['training_blocked']:
                groups.setdefault(turn['label'], []).append(turn)
        decided = {}
        for label, group in groups.items():
            # Gate 2: a batch voice holding an owner tag or an owner's suppression is the owner's decision.
            if any(t['suppression_owned'] or (t['assignment'] == 'owner' and t['suppressed_profile_key'] is None)
                   for t in group):
                continue
            decided[label] = (group, _match_group(group, profiles))
        refused = _second_labels_of_one_pass(turns, decided) if ONE_LABEL_PER_PASS else set()
        for label, (group, assignments) in decided.items():
            if label in refused:
                continue
            for index in sorted(assignments):
                profile, score = assignments[index]
                turn = group[index]
                named.append({'batch_start_ms': batch['batch_start_ms'], 'start_ms': turn['start_ms'],
                              'person_key': profile.person_key, 'profile_key': profile.key, 'confidence': float(score)})
        for turn, profile, score in _clear_turns_in_mixed_voices(turns, profiles):
            named.append({'batch_start_ms': batch['batch_start_ms'], 'start_ms': turn['start_ms'],
                          'person_key': profile.person_key, 'profile_key': profile.key, 'confidence': float(score)})
    named.sort(key=lambda n: (n['batch_start_ms'], n['start_ms']))
    return named


def load_profiles(conn, vault, account_id, embedding_model=None):
    """One account's profiles for one job, and the newest revision among them."""
    profiles, revision = [], 0
    for _target, _key, doc in documents(conn, vault, account_id):
        profiles.append(Profile.from_document(doc, embedding_model))
        revision = max(revision, doc['revision'])
    return profiles, revision


def name_turns(conn, account_id, batches, *, vault=None, config=None, segment_uid=None, embedding_model=None):
    """For 1.4's worker: the result's `naming` object (contract 3.1) for one job's `batches`, from this account's
    voiceprints only. None when the vault is not available (the worker then emits `naming: null`). The caller's
    connection; no model work; the documents are dropped on return."""
    vault = vault if vault is not None else (default_vault(config) if config is not None else None)
    if vault is None:
        return None
    profiles, revision = load_profiles(conn, vault, account_id, embedding_model)
    return {'rule': RULE, 'voices_revision': revision,
            'turns': match_batches(profiles, batches, segment_uid) if profiles else []}


# -- Rebuild (contract 4.5) -------------------------------------------------------------------------------------------

def _audio_of(conn, account_id, sample):
    """Where the server could take a sample's audio from, or None: a stored segment covering its turn, or the
    enrollment's stored PCM, across the sign-in and hosted processing scopes."""
    for target in _accounts(conn, account_id):
        if sample['enrollment'] is not None:
            row = conn.execute('SELECT file FROM processing_enrollment WHERE account_id = ? AND enrollment_id = ?',
                               (target, sample['enrollment']['enrollment_id'])).fetchone()
            if row is not None:
                return ('enrollment', row[0], target)
            continue
        turn = sample['turn']
        if turn is None:
            continue
        row = conn.execute('SELECT 1 FROM processing_segment WHERE account_id = ? AND segment_uid = ? '
                           'AND start_ms <= ? AND end_ms >= ?',
                           (target, turn['segment_uid'], turn['start_ms'], turn['end_ms'])).fetchone()
        if row is not None:
            return ('segment', turn, target)
    return None


def rebuild(db_path, account_id, *, vault, embed, turn_audio, embedding_model, busy_timeout_ms=None):
    """Re-fingerprints every profile of the account from the server's own audio (contract 4.5), for when the server's
    fingerprints do not match the phone's. `embed(pcm_int16_le) -> [256 floats]` and `turn_audio(segment_uid,
    start_ms, end_ms) -> pcm bytes or None` are 1.4's model and reader. The copy is server-side only and is used by
    `name_turns` for jobs whose `embedding_model` matches; nothing on the phone is renamed. A newer document from the
    phone replaces it.

    Three steps, so a phone PUT or a forget that commits while the model runs is never overwritten (and a forgotten
    sample can never come back): one read transaction snapshots each document (its revision and canonical body) and
    the enrollment audio; the models run with no transaction open; then each profile is written in its own short
    BEGIN IMMEDIATE only if its revision and body are still the snapshot's (`UPDATE ... AND revision = ?`), after
    masking it against the forget tombstones of that moment. Answers `{rebuilt, unrebuildable, skipped}` counts."""
    options = {} if busy_timeout_ms is None else {'busy_timeout_ms': busy_timeout_ms}
    snapshot = []
    conn = db.connect(db_path)
    try:
        conn.execute('BEGIN')
        for key, revision, blob in conn.execute('SELECT profile_key, revision, body FROM processing_voice_profile '
                                                'WHERE account_id = ? ORDER BY profile_key', (account_id,)).fetchall():
            doc = _unseal(vault, conn, account_id, blob)
            sources = []
            for sample in doc['samples']:
                source = _audio_of(conn, account_id, sample)
                if source is not None and source[0] == 'enrollment':
                    source = ('pcm', vault.read_file(conn, source[2], source[1]))
                sources.append((sample, source))
            snapshot.append((key, revision, _canonical(doc), sources))
        conn.execute('COMMIT')
    finally:
        conn.close()
    rebuilt = unrebuildable = skipped = 0
    for key, revision, canonical, sources in snapshot:
        positives, negatives = [], []
        for sample, source in sources:
            pcm = None
            if source is not None and source[0] == 'pcm':
                pcm = source[1]
            elif source is not None:
                pcm = turn_audio(source[1]['segment_uid'], source[1]['start_ms'], source[1]['end_ms'])
            vector = None if pcm is None else vq.normalized(embed(pcm))
            del pcm
            if vector is None:
                unrebuildable += 1
                continue
            vector = vq.decode(vq.encode(vector))
            if sample['kind'] == 'negative':
                negatives.append(vector)
            else:
                positives.append((vector, sample['weight']))
        center = vq.centroid(positives)
        with db.transaction(db_path, **options) as conn:
            row = conn.execute('SELECT revision, body FROM processing_voice_profile WHERE account_id = ? '
                               'AND profile_key = ?', (account_id, key)).fetchone()
            doc = None if row is None or row[0] != revision else _unseal(vault, conn, account_id, row[1])
            if doc is None or _canonical(doc) != canonical or _mask(conn, account_id, doc):
                skipped += 1  # changed, deleted or forgotten meanwhile: the phone's (or the forget's) copy stands
                continue
            doc['rebuilt'] = {'embedding_model': embedding_model,
                              'centroid_f32': None if center is None else vq.encode_f32_b64(center),
                              'negatives': [vq.encode_b64(n) for n in negatives]}
            conn.execute('UPDATE processing_voice_profile SET body = ? WHERE account_id = ? AND profile_key = ? '
                         'AND revision = ?', (_seal(vault, conn, account_id, doc), account_id, key, revision))
            rebuilt += 1
    return {'rebuilt': rebuilt, 'unrebuildable': unrebuildable, 'skipped': skipped}
