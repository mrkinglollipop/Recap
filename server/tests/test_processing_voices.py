"""Voiceprint documents, enrollment audio, deletion, per-account separation and the worker's naming call (contract 4).

Runs on migration 024 and 1.2's real store (`store.vault`: the account's key, `.rcp` files bound to their account and
logical id, purges through the purge runner).
"""
import base64
import hashlib
import json
import math
import uuid

import pytest
from cryptography.fernet import InvalidToken

from processing_helpers import files, remove_master_key
from processing_helpers import harness as processing_harness
from recap_server import db
from recap_server.processing import store as stores
from recap_server.processing import voice_quality as vq
from recap_server.processing import diarize
from recap_server.processing import forget as forget_module
from recap_server.processing import voices

@pytest.fixture
def harness(tmp_path):
    h = processing_harness(tmp_path)  # migration 024, a master key, and 1.3's `/v1/processing/` body limits
    h.vault = stores.vault(h.config)
    return h


def run_purges(harness):
    stores.run_purges(harness.config, now_ms=harness.clock.now_ms())


API = {'X-Recap-Processing-Api': '1'}
LIBRARY = str(uuid.uuid4())


def headers(person, **extra):
    return {**person.headers, **API, **extra}


def vector(axis, toward=None, cosine=1.0):
    v = [0.0] * 256
    v[axis] = vq.f32(cosine)
    if toward is not None:
        v[toward] = vq.f32(math.sqrt(vq.f32(1 - vq.f32(cosine * cosine))))
    return v


def b64(v):
    return vq.encode_b64(v)


def sample(key, v, *, kind='tagged', weight=10.0, turn=None, enrollment=None):
    return {'sample_key': key, 'kind': kind, 'weight': weight, 'embedding': b64(v), 'created_at': 1,
            'turn': turn, 'enrollment': enrollment}


def span(uid, start, end):
    return {'segment_uid': uid, 'start_ms': start, 'end_ms': end}


def document(samples, *, revision=1, kind='person', person='12', library=LIBRARY, rejected=()):
    """What the phone's `VoiceprintDocument` sends: the centroid and negatives computed from the samples."""
    positives = [(vq.decode_b64(s['embedding']), s['weight']) for s in samples if s['kind'] != 'negative']
    center = vq.centroid(positives)
    doc = {'library_id': library, 'revision': revision, 'kind': kind,
           'centroid': None if center is None else b64(center),
           'centroid_f32': None if center is None else vq.encode_f32_b64(center),
           'negatives': [s['embedding'] for s in samples if s['kind'] == 'negative'],
           'samples': samples, 'rejected_turns': list(rejected)}
    if kind == 'person':
        doc['person_key'] = person
    return doc


def put(client, person, key, doc, **extra):
    return client.put(f'/v1/processing/voices/profiles/{key}', content=json.dumps(doc), headers=headers(person, **extra))


def pcm(seconds=10, seed=1):
    data = bytes((i * seed) % 251 for i in range(seconds * 32000))
    return data


def put_audio(client, person, ident, data, *, digest=None, library=LIBRARY, **extra):
    return client.put(f'/v1/processing/voices/enrollments/{ident}/audio', content=data,
                      headers=headers(person, **{'X-Pcm-Sha256': digest or hashlib.sha256(data).hexdigest(),
                                                 'X-Recap-Library-Id': library}, **extra))


def enrollment(ident, data):
    return {'enrollment_id': ident, 'seconds': len(data) / 32000, 'recorded_start_ms': 1000,
            'recorded_end_ms': 1000 + len(data) // 32, 'pcm_sha256': hashlib.sha256(data).hexdigest()}


def batch(*turns):
    return {'batch_start_ms': turns[0]['start_ms'], 'turns': list(turns)}


def turn(label, start, seconds, v):
    return {'start_ms': start, 'end_ms': start + seconds * 1000, 'label': label, 'embedding': b64(v), 'mixed': False}


def name(harness, person, batches, segment_uid=None):
    with db.transaction(harness.config.database_path) as conn:
        return voices.name_turns(conn, person.account_id, batches, vault=harness.vault, segment_uid=segment_uid)


def stored_docs(harness, person):
    with db.transaction(harness.config.database_path) as conn:
        return {key: doc for key, doc in voices._each_document(conn, harness.vault, person.account_id)}


# -- Documents ---------------------------------------------------------------------------------------------------------

def test_a_document_is_stored_sealed_and_listed(harness, client):
    a = harness.account()
    doc = document([sample('1', vector(0), turn=span('seg-a', 1000, 6000))])
    response = put(client, a, '7', doc)
    assert response.status_code == 200, response.text
    assert response.json()['profile'] == {'profile_key': '7', 'revision': 1}
    listing = client.get('/v1/processing/voices', headers=headers(a)).json()
    assert listing['library_id'] == LIBRARY and listing['profiles'] == [{'profile_key': '7', 'revision': 1}]
    assert listing['unrebuildable'] == 1, 'the server has no audio for that turn'
    assert 'server_time_ms' in listing
    raw = harness.rows('SELECT body FROM processing_voice_profile')[0][0]
    assert doc['samples'][0]['embedding'].encode() not in raw and b'"12"' not in raw and b'seg-a' not in raw


def test_revision_wins_and_an_equal_revision_must_be_identical(harness, client):
    a = harness.account()
    doc = document([sample('1', vector(0))], revision=5)
    assert put(client, a, '7', doc).status_code == 200
    assert put(client, a, '7', doc).status_code == 200, 'an identical repeat answers 200'
    changed = document([sample('1', vector(1))], revision=5)
    assert put(client, a, '7', changed).json() == {'error': 'conflict'}
    older = document([sample('1', vector(1))], revision=4)
    response = put(client, a, '7', older)
    assert response.status_code == 409 and response.json() == {'error': 'stale'}
    assert put(client, a, '7', document([sample('1', vector(1))], revision=6)).status_code == 200
    assert stored_docs(harness, a)['7']['revision'] == 6


def test_a_new_library_needs_the_replace_header_which_removes_the_old_one(harness, client):
    a = harness.account()
    data = pcm()
    assert put_audio(client, a, 'e1', data).status_code == 200
    assert put(client, a, '7', document([sample('1', vector(0), enrollment=enrollment('e1', data))])).status_code == 200
    fresh = str(uuid.uuid4())
    response = put(client, a, '7', document([sample('1', vector(3))], revision=1, library=fresh))
    assert response.status_code == 409 and response.json() == {'error': 'library-changed'}
    assert client.put('/v1/processing/settings', json={'mode': 'server_only', 'library_id': LIBRARY},
                      headers=headers(a)).status_code == 200
    assert put(client, a, '3', document([sample('1', vector(3))], library=fresh),
               **{'X-Recap-Library-Replace': '1'}).status_code == 200
    assert set(stored_docs(harness, a)) == {'3'}
    assert harness.rows('SELECT count(*) FROM processing_enrollment')[0][0] == 0
    assert client.get('/v1/processing/settings', headers=headers(a)).json()['library_id'] == fresh
    assert client.put('/v1/processing/settings', json={'mode': 'iphone', 'library_id': fresh},
                      headers=headers(a)).status_code == 200
    run_purges(harness)
    assert files(harness) == []


def test_only_the_writer_may_send_and_every_request_names_the_api(harness, client):
    a = harness.account()
    other = harness.session(a)
    doc = document([sample('1', vector(0))])
    assert put(client, other, '7', doc).json() == {'error': 'not-writer'}
    assert client.get('/v1/processing/voices').json() == {'error': 'signed-out'}
    assert client.get('/v1/processing/voices', headers=a.headers).status_code == 422
    assert client.get('/v1/processing/voices', headers={**a.headers, 'X-Recap-Processing-Api': '0'}).status_code == 426


@pytest.mark.parametrize('change', [
    lambda d: d.update(kind='pet'),
    lambda d: d.pop('person_key'),
    lambda d: d.update(kind='non_person'),  # a non-person profile carries no person
    lambda d: d.update(centroid=base64.b64encode(b'\0' * 10).decode()),
    lambda d: d['samples'][0].update(kind='learned'),
    lambda d: d['samples'][0].update(turn=span('seg', 5, 5)),
    lambda d: d.update(library_id='not-a-uuid'),
    lambda d: d.update(extra=1),
])
def test_a_bad_document_is_refused_whole(harness, client, change):
    a = harness.account()
    doc = document([sample('1', vector(0))])
    change(doc)
    assert put(client, a, '7', doc).status_code == 422
    assert harness.rows('SELECT count(*) FROM processing_voice_profile')[0][0] == 0


def test_without_the_processing_store_voice_routes_are_unavailable(harness, client):
    remove_master_key(harness)
    a = harness.account()
    response = client.get('/v1/processing/voices', headers=headers(a))
    assert response.status_code == 503 and response.json() == {'error': 'processing-unavailable'}
    with db.transaction(harness.config.database_path) as conn:
        assert voices.name_turns(conn, a.account_id, [], config=harness.config) is None, 'the worker emits naming: null'


# -- Enrollment audio --------------------------------------------------------------------------------------------------

def test_enrollment_audio_is_stored_encrypted_and_never_changes(harness, client):
    a = harness.account()
    data = pcm()
    response = put_audio(client, a, 'e1', data)
    assert response.status_code == 200 and response.json()['enrollment']['stored'] is True
    (path,) = files(harness)
    assert data[:4096] not in path.read_bytes()
    assert put_audio(client, a, 'e1', data).json()['enrollment']['stored'] is False
    other = pcm(seed=3)
    assert put_audio(client, a, 'e1', other).json() == {'error': 'conflict'}
    assert put_audio(client, a, 'e2', data, digest='0' * 64).status_code == 422
    assert put_audio(client, a, 'e3', pcm(seconds=5)).status_code == 422, 'under 8 s'
    with db.transaction(harness.config.database_path) as conn:
        (file,) = conn.execute("SELECT file FROM processing_enrollment WHERE enrollment_id = 'e1'").fetchone()
        assert harness.vault.read_file(conn, a.account_id, file) == data


def test_deleting_a_profile_removes_the_enrollment_audio_only_it_referenced(harness, client):
    a = harness.account()
    one, two = pcm(seed=1), pcm(seed=2)
    put_audio(client, a, 'e1', one)
    put_audio(client, a, 'e2', two)
    put(client, a, '7', document([sample('1', vector(0), enrollment=enrollment('e1', one))]))
    put(client, a, '8', document([sample('2', vector(1), enrollment=enrollment('e2', two))], person='13'))
    assert client.delete('/v1/processing/voices/profiles/7', headers=headers(a)).json()['deleted'] is True
    assert [r[0] for r in harness.rows('SELECT enrollment_id FROM processing_enrollment')] == ['e2']
    run_purges(harness)
    assert [p.name.split('.')[0] for p in files(harness)] == ['e2']
    # A newer document that no longer has the enrollment sample (deleted on the phone) lets its audio go too.
    put(client, a, '8', document([sample('3', vector(1))], person='13', revision=2))
    run_purges(harness)
    assert files(harness) == [] and harness.rows('SELECT count(*) FROM processing_enrollment')[0][0] == 0


def test_an_enrollment_moving_between_profiles_survives_the_old_owners_document_arriving_first(harness, client):
    """Codex on #414: an Undo of a merge moves an enrollment back to a profile with a higher key. The old owner's
    document arrives first and lets the audio go; the phone sends the audio again before the new owner's document, and
    the first copy's purge must not take the second."""
    a = harness.account()
    data = pcm()
    put_audio(client, a, 'e1', data)
    put(client, a, '7', document([sample('1', vector(0), enrollment=enrollment('e1', data))]))
    put(client, a, '7', document([sample('2', vector(0))], revision=2))
    assert harness.rows('SELECT count(*) FROM processing_enrollment')[0][0] == 0
    assert put_audio(client, a, 'e1', data).json()['enrollment']['stored'] is True
    put(client, a, '8', document([sample('1', vector(0), enrollment=enrollment('e1', data))], person='13', revision=2))
    run_purges(harness)
    with db.transaction(harness.config.database_path) as conn:
        (file,) = conn.execute("SELECT file FROM processing_enrollment WHERE enrollment_id = 'e1'").fetchone()
        assert harness.vault.read_file(conn, a.account_id, file) == data
    assert len(files(harness)) == 1


# -- Forgetting --------------------------------------------------------------------------------------------------------

def forget(harness, person, uid, start, end):
    """1.2's forget, exactly as the forgets route applies it (one copy of the rule: `forget.filter_profile`, then
    1.5's `rebuild_after_forget`). Answers the forget's state."""
    with db.transaction(harness.config.database_path) as conn:
        return forget_module.apply(conn, harness.config, person.account_id,
                                   {'forget_id': str(uuid.uuid4()), 'segment_uid': uid, 'start_ms': start,
                                    'end_ms': end}, now_ms=harness.clock.now_ms())


def test_a_voice_whose_only_distinguishing_sample_is_forgotten_no_longer_names_turns(harness, client):
    """Coordinator's contract correction: the centroid and counter-examples are recomputed from what is left."""
    a = harness.account()
    common, distinct = vector(0), vector(5)
    # Ann's voice is axis 5; her profile also holds a weak common sample. The forgotten clip is the one that makes her.
    doc = document([sample('1', distinct, weight=10, turn=span('seg-a', 1000, 11000)),
                    sample('2', common, weight=0.5, turn=span('seg-b', 1000, 2000))])
    put(client, a, '7', doc)
    voice = batch(turn('S1', 50_000, 12, vector(5, toward=6, cosine=0.95)))
    assert name(harness, a, [voice])['turns'][0]['person_key'] == '12'
    assert forget(harness, a, 'seg-a', 5000, 6000) == 'done'
    assert name(harness, a, [voice])['turns'] == []
    stored = stored_docs(harness, a)['7']
    assert [s['sample_key'] for s in stored['samples']] == ['2']
    assert vq.decode_b64(stored['centroid']) == vq.decode(vq.encode(vq.centroid([(common, 0.5)])))


def test_rebuild_after_forget_recomputes_what_1_2_left_and_is_safe_to_repeat(harness, client):
    """1.2's call: it drops the forgotten sample itself (the centroid still holds it), then asks for the rebuild."""
    a = harness.account()
    put(client, a, '7', document([sample('1', vector(5), weight=10, turn=span('seg-a', 1000, 11000)),
                                  sample('2', vector(0), weight=0.5, turn=span('seg-b', 1000, 2000))]))
    voice = batch(turn('S1', 50_000, 12, vector(5, toward=6, cosine=0.95)))
    with db.transaction(harness.config.database_path) as conn:
        conn.execute("INSERT INTO processing_forget(account_id, forget_id, segment_uid, start_ms, end_ms, whole, state, "
                     "received_at) VALUES (?, 'f1', 'seg-a', 0, 20000, 0, 'pending', 0)", (a.account_id,))
        (blob,) = conn.execute('SELECT body FROM processing_voice_profile').fetchone()
        doc = json.loads(harness.vault.unseal(conn, a.account_id, blob))
        doc['samples'] = doc['samples'][1:]  # what 1.2 removes; centroid and negatives untouched
        conn.execute('UPDATE processing_voice_profile SET body = ?', (harness.vault.seal(conn, a.account_id, json.dumps(doc).encode()),))
    assert name(harness, a, [voice])['turns'], 'precondition: the stale centroid still names the voice'
    vault = harness.vault  # made while the master key was there
    key_file = harness.config.processing_master_key_file
    saved = key_file.read_bytes()
    remove_master_key(harness)
    with db.transaction(harness.config.database_path) as conn:
        with pytest.raises(voices.Failure):
            voices.rebuild_after_forget(conn, harness.config, a.account_id, ['7'], now_ms=5)  # no store: raises
    key_file.write_bytes(saved)
    harness.vault = vault
    for _ in range(2):
        with db.transaction(harness.config.database_path) as conn:
            assert voices.rebuild_after_forget(conn, harness.config, a.account_id, ['7', '404'], now_ms=5,
                                               vault=harness.vault) == 1
        assert name(harness, a, [voice])['turns'] == []
        stored = stored_docs(harness, a)['7']
        assert vq.decode_b64(stored['centroid']) == vq.decode(vq.encode(vq.centroid([(vector(0), 0.5)])))


def test_a_forgotten_counter_example_and_rejection_go_too(harness, client):
    a = harness.account()
    put(client, a, '7', document([sample('1', vector(0)), sample('2', vector(1), kind='negative',
                                                                  turn=span('seg-a', 0, 4000))],
                                 rejected=[span('seg-a', 0, 4000), span('seg-b', 0, 4000)]))
    forget(harness, a, 'seg-a', 0, 10_000)
    stored = stored_docs(harness, a)['7']
    assert stored['negatives'] == [] and stored['rejected_turns'] == [span('seg-b', 0, 4000)]


def test_a_document_or_audio_arriving_after_its_forget_is_masked(harness, client):
    """An upload in flight cannot bring forgotten audio back."""
    a = harness.account()
    data = pcm()
    put_audio(client, a, 'e1', data)
    forget(harness, a, 'enrollment:e1', 1000, 2000)
    run_purges(harness)
    assert files(harness) == []
    assert put_audio(client, a, 'e1', data).json() == {'error': 'segment-deleted'}
    forget(harness, a, 'seg-a', 0, 10_000)
    late = document([sample('1', vector(5), turn=span('seg-a', 1000, 2000)),
                     sample('2', vector(0), enrollment=enrollment('e1', data)),
                     sample('3', vector(9), weight=1, turn=span('seg-c', 0, 1000))], revision=3)
    assert put(client, a, '7', late).status_code == 200
    stored = stored_docs(harness, a)['7']
    assert [s['sample_key'] for s in stored['samples']] == ['3']
    assert vq.decode_b64(stored['centroid']) == vq.decode(vq.encode(vq.centroid([(vector(9), 1)])))


# -- Per account -------------------------------------------------------------------------------------------------------

def test_one_accounts_voiceprints_are_never_seen_or_used_for_the_other(harness, client):
    a, b = harness.account(), harness.account()
    put(client, a, '7', document([sample('1', vector(0))]))
    assert client.get('/v1/processing/voices', headers=headers(b)).json()['profiles'] == []
    voice = batch(turn('S1', 0, 12, vector(0, toward=1, cosine=0.95)))
    assert name(harness, a, [voice])['turns'][0]['profile_key'] == '7'
    assert name(harness, b, [voice]) == {'rule': 'match-v1', 'voices_revision': 0, 'turns': []}
    # The same key in the other account is another document; deleting it leaves the first.
    put(client, b, '7', document([sample('1', vector(3))], library=str(uuid.uuid4())))
    client.delete('/v1/processing/voices/profiles/7', headers=headers(b))
    assert set(stored_docs(harness, a)) == {'7'} and stored_docs(harness, b) == {}
    blob = harness.rows('SELECT body FROM processing_voice_profile WHERE account_id = ?', (a.account_id,))[0][0]
    with pytest.raises(InvalidToken), db.transaction(harness.config.database_path) as conn:
        harness.vault.unseal(conn, b.account_id, blob)


def test_account_deletion_cascades_every_voice_row(harness, client):
    """1.2 owns account deletion (contract 6.3); the rows here go with the account by the schema's cascade."""
    a = harness.account()
    data = pcm()
    put_audio(client, a, 'e1', data)
    put(client, a, '7', document([sample('1', vector(0), enrollment=enrollment('e1', data))]))
    b = harness.account()
    put(client, b, '7', document([sample('1', vector(3))], library=str(uuid.uuid4())))
    with db.transaction(harness.config.database_path) as conn:
        assert conn.execute('PRAGMA foreign_keys').fetchone()[0] == 1
        for table in [r[0] for r in conn.execute("SELECT name FROM sqlite_master WHERE type = 'table'")]:
            columns = [c[1] for c in conn.execute(f'PRAGMA table_info({table})')]
            if table != 'account' and 'account_id' in columns and table not in ('processing_voice_profile',
                                                                                'processing_enrollment', 'processing_purge'):
                conn.execute(f'DELETE FROM {table} WHERE account_id = ?', (a.account_id,))
        conn.execute('DELETE FROM account WHERE id = ?', (a.account_id,))
    for table in ('processing_voice_profile', 'processing_enrollment'):
        assert harness.rows(f'SELECT account_id FROM {table}') == ([(b.account_id,)] if table.endswith('profile') else [])


# -- The worker's call and rebuild -------------------------------------------------------------------------------------

def test_name_turns_gives_the_result_naming_object(harness, client):
    a = harness.account()
    put(client, a, '7', document([sample('1', vector(0))], revision=118))
    put(client, a, '9', document([sample('1', vector(20))], kind='non_person', revision=40))
    result = name(harness, a, [batch(turn('S1', 0, 12, vector(0, toward=1, cosine=0.95)),
                                     turn('S2', 12_000, 12, vector(20, toward=21, cosine=0.95)),
                                     turn('S3', 24_000, 12, vector(40)))])
    assert result['rule'] == 'match-v1' and result['voices_revision'] == 118
    assert [(t['start_ms'], t['person_key'], t['profile_key']) for t in result['turns']] == [(0, '12', '7'), (12_000, None, '9')]
    assert result['turns'][0]['confidence'] == pytest.approx(0.95, abs=0.001)


def test_phone_fingerprints_are_used_only_for_the_exact_phone_front_end_stamp(harness, client):
    assert voices.PHONE_EMBEDDING_MODEL == diarize.EMBEDDING_MODEL
    assert diarize.SHERPA_EMBEDDING_MODEL != voices.PHONE_EMBEDDING_MODEL, 'sherpa-onnx has its own front end'
    a = harness.account()
    put(client, a, '7', document([sample('1', vector(0))]))
    voice = [batch(turn('S1', 0, 12, vector(0, toward=1, cosine=0.95)))]
    with db.transaction(harness.config.database_path) as conn:
        exact = voices.name_turns(conn, a.account_id, voice, vault=harness.vault,
                                  embedding_model=voices.PHONE_EMBEDDING_MODEL)
        other = voices.name_turns(conn, a.account_id, voice, vault=harness.vault,
                                  embedding_model=diarize.SHERPA_EMBEDDING_MODEL)
    assert exact['turns'][0]['person_key'] == '12'
    assert other['turns'] == [], 'a different model or front end needs a matching rebuilt copy'


def test_the_phone_accepts_exactly_the_worker_stamp_whose_3d_check_was_accepted():
    """The app lets server fingerprints into its voice library only for the stamps on its compatible list (contract 3.5
    step 4). The worker's stamp is on the list (contract 4.5); a changed stamp must fail here until compatibility
    is verified again (VPAR1)."""
    import pathlib
    import re
    root = pathlib.Path(__file__).resolve().parents[2]
    swift = (root / 'Core' / 'ServerProcessing' / 'ServerProcessingSchema.swift').read_text()
    assert re.findall(r'static let workerEmbeddingModel = "([^"]*)"', swift) == [diarize.EMBEDDING_MODEL]
    assert 'compatibleEmbeddingModels: Set<String> = [workerEmbeddingModel]' in swift
    # The stamp names the worker's front end (`recap_worker.voiceprint.FRONT_END`): a change there changes the stamp.
    worker = (root / 'worker' / 'recap_worker' / 'voiceprint.py').read_text()
    assert re.findall(r"^FRONT_END = '([^']*)'", worker, re.M) == [diarize.EMBEDDING_MODEL.split(', ', 1)[1]]


def test_rebuild_refingerprints_from_server_audio_and_counts_what_it_cannot(harness, client):
    a = harness.account()
    data = pcm()
    put_audio(client, a, 'e1', data)
    put(client, a, '7', document([sample('1', vector(0), enrollment=enrollment('e1', data)),
                                  sample('2', vector(0), turn=span('gone', 0, 1000))]))
    seen = []

    def embed(audio):
        seen.append(audio)
        return vector(30)
    counts = voices.rebuild(harness.config.database_path, a.account_id, vault=harness.vault, embed=embed,
                            turn_audio=lambda *args: None, embedding_model='server-model')
    assert counts == {'rebuilt': 1, 'unrebuildable': 1, 'skipped': 0} and seen == [data]
    voice = [batch(turn('S1', 0, 12, vector(30, toward=31, cosine=0.95)))]
    with db.transaction(harness.config.database_path) as conn:
        assert voices.name_turns(conn, a.account_id, voice, vault=harness.vault)['turns'] == [], 'phone prints by default'
        rebuilt = voices.name_turns(conn, a.account_id, voice, vault=harness.vault, embedding_model='server-model')
    assert rebuilt['turns'][0]['person_key'] == '12'
    assert put(client, a, '7', document([sample('1', vector(0))], revision=2)).status_code == 200
    assert 'rebuilt' not in stored_docs(harness, a)['7'], 'a newer phone document replaces the server copy'


# -- Privacy review of PR 414. ------------------------------------------------------------------------------------------

def test_a_rebuild_never_overwrites_a_document_that_changed_while_the_model_ran(harness, client):
    """The model runs with no transaction open; a phone PUT and a forget commit meanwhile. The rebuild's copy is
    dropped: the newer document stands, the forgotten sample stays gone, and the phone's resend is an identical
    repeat."""
    a = harness.account()
    data = pcm()
    put_audio(client, a, 'e1', data)
    put(client, a, '7', document([sample('1', vector(0), enrollment=enrollment('e1', data)),
                                  sample('2', vector(1), turn=span('seg-a', 0, 1000))]))
    newer = document([sample('1', vector(0), enrollment=enrollment('e1', data)),
                      sample('3', vector(2), turn=span('seg-x', 0, 1000))], revision=2)

    def embed(audio):
        assert put(client, a, '7', newer).status_code == 200  # the phone's next document
        assert forget(harness, a, 'seg-x', 0, 2000) == 'done'  # and a forget of its new sample
        return vector(30)
    counts = voices.rebuild(harness.config.database_path, a.account_id, vault=harness.vault, embed=embed,
                            turn_audio=lambda *args: None, embedding_model='server-model')
    assert counts['skipped'] == 1 and counts['rebuilt'] == 0
    stored = stored_docs(harness, a)['7']
    assert stored['revision'] == 2 and 'rebuilt' not in stored
    assert [s['sample_key'] for s in stored['samples']] == ['1'], 'the forgotten sample never comes back'
    assert put(client, a, '7', newer).status_code == 200, "the phone's resend is still accepted"
    assert [s['sample_key'] for s in stored_docs(harness, a)['7']['samples']] == ['1']


def test_enrollment_audio_no_document_references_goes_after_an_hour(harness, client):
    a, b = harness.account(), harness.account()
    data = pcm()
    put_audio(client, a, 'e9', data)  # its document never lands
    put_audio(client, b, 'e9', data)
    put(client, a, '7', document([sample('1', vector(0))]))
    assert [r[0] for r in harness.rows('SELECT enrollment_id FROM processing_enrollment WHERE account_id = ?',
                                       (a.account_id,))] == ['e9'], 'within the hour: its document may be on the way'
    harness.clock.advance(voices.ORPHAN_GRACE_MS)
    assert client.get('/v1/processing/voices', headers=headers(a)).status_code == 200
    assert harness.rows('SELECT count(*) FROM processing_enrollment WHERE account_id = ?', (a.account_id,)) == [(0,)]
    assert harness.rows('SELECT count(*) FROM processing_enrollment WHERE account_id = ?', (b.account_id,)) == [(1,)]
    run_purges(harness)
    assert len(files(harness)) == 1, "B's audio is B's: only B's own requests sweep it"
    # A DELETE of a profile the server never had sweeps too.
    assert client.delete('/v1/processing/voices/profiles/404', headers=headers(b)).json()['deleted'] is False
    run_purges(harness)
    assert files(harness) == []


def test_the_maintenance_pass_sweeps_orphaned_enrollment_audio_without_any_voice_request(harness, client):
    from recap_server import deletion
    a, b = harness.account(), harness.account()
    data = pcm()
    put_audio(client, a, 'e9', data)  # its document never lands, and the app never asks again
    put_audio(client, b, 'e1', data)
    put(client, b, '7', document([sample('1', vector(0), enrollment=enrollment('e1', data))]))
    harness.clock.advance(voices.ORPHAN_GRACE_MS - 1)
    deletion.cleanup(harness.config, harness.storage, object_store=False, now_ms=harness.clock.now_ms())
    assert harness.rows('SELECT count(*) FROM processing_enrollment WHERE account_id = ?', (a.account_id,)) == [(1,)]
    harness.clock.advance(1)
    deletion.cleanup(harness.config, harness.storage, object_store=False, now_ms=harness.clock.now_ms())
    assert harness.rows('SELECT count(*) FROM processing_enrollment WHERE account_id = ?', (a.account_id,)) == [(0,)]
    assert harness.rows('SELECT count(*) FROM processing_enrollment WHERE account_id = ?', (b.account_id,)) == [(1,)], \
        'audio a voiceprint names stays'
    assert len(files(harness)) == 1, "the orphan's file is purged in the same pass; B's stays"


def test_a_resent_orphan_gets_a_fresh_grace_so_its_document_can_still_land(harness, client):
    from recap_server import deletion
    a = harness.account()
    data = pcm()
    put_audio(client, a, 'e1', data)  # its profile PUT fails, and the phone is offline past the hour
    harness.clock.advance(voices.ORPHAN_GRACE_MS + 5)
    put_audio(client, a, 'e1', data)  # the retry: identical, acknowledged without storing it twice
    deletion.cleanup(harness.config, harness.storage, object_store=False, now_ms=harness.clock.now_ms())
    assert harness.rows('SELECT count(*) FROM processing_enrollment WHERE account_id = ?', (a.account_id,)) == [(1,)]
    put(client, a, '7', document([sample('1', vector(0), enrollment=enrollment('e1', data))]))
    harness.clock.advance(voices.ORPHAN_GRACE_MS + 5)
    deletion.cleanup(harness.config, harness.storage, object_store=False, now_ms=harness.clock.now_ms())
    assert harness.rows('SELECT count(*) FROM processing_enrollment WHERE account_id = ?', (a.account_id,)) == [(1,)]
    assert len(files(harness)) == 1, 'the referenced audio stays'


def test_deleting_a_tiered_enrollment_queues_its_local_copy_and_its_object(harness, client):
    a = harness.account()
    data = pcm()
    put_audio(client, a, 'e1', data)
    put(client, a, '7', document([sample('1', vector(0), enrollment=enrollment('e1', data))]))
    with db.transaction(harness.config.database_path) as conn:
        conn.execute("UPDATE processing_enrollment SET location = 'remote'")
        (file,) = conn.execute('SELECT file FROM processing_enrollment').fetchone()
    assert client.delete('/v1/processing/voices/profiles/7', headers=headers(a)).json()['deleted'] is True
    assert sorted(harness.rows('SELECT location, path FROM processing_purge')) == [
        ('local', f'{a.account_id}/{file}'), ('remote', stores.remote_key(a.account_id, file))]
