"""WebAuthn ceremonies on SQLite.

Each ceremony runs under BEGIN IMMEDIATE. A deliberate refusal commits a spent challenge via Context.run;
no network or third-party callback runs here. Recap uses account events instead of notice email.
"""
import base64
import binascii
import hashlib
import hmac
import json
import re
import secrets
import uuid
from dataclasses import dataclass
from functools import lru_cache

from cryptography.hazmat.primitives.asymmetric import ec
from webauthn import (
    generate_authentication_options,
    generate_registration_options,
    verify_authentication_response,
    verify_registration_response,
)
from webauthn.helpers import (
    decode_credential_public_key,
    decoded_public_key_to_cryptography,
    encode_cbor,
    options_to_json_dict,
    parse_cbor,
)
from webauthn.helpers.cose import COSECRV, COSEKTY, COSEAlgorithmIdentifier
from webauthn.helpers.structs import (
    AttestationConveyancePreference,
    AuthenticatorSelectionCriteria,
    AuthenticatorTransport,
    PublicKeyCredentialDescriptor,
    ResidentKeyRequirement,
    UserVerificationRequirement,
)

from fastapi import Request
from fastapi.responses import Response
from starlette.concurrency import run_in_threadpool
from . import accounts, apple, events, sessions
from .config import MINUTE_MS
from .errors import Failure, invalid, not_found
from .objects import sessions_header

RP_NAME = 'Recap'
CHALLENGE_BYTES = HANDLE_BYTES = 32
MAX_PASSKEYS = 10
ID_BYTES = (16, 1023)
DEFAULT_NAME = 'iPhone'
TRANSPORTS = {t.value for t in AuthenticatorTransport}
_BASE64URL = re.compile(r'[A-Za-z0-9_-]+\Z')

def _decoded(value):
    """Strict base64url, unlike the standard decoder, which skips characters it doesn't know. None when it isn't."""
    if not isinstance(value, str) or not _BASE64URL.fullmatch(value):
        return None
    try:
        raw = base64.urlsafe_b64decode(value + '=' * (-len(value) % 4))
    except (ValueError, binascii.Error):
        return None
    return raw if base64.urlsafe_b64encode(raw).rstrip(b'=').decode() == value else None


def _hash(challenge):
    return hashlib.sha256(challenge).hexdigest()


def _client_data(credential):
    """(challenge, acceptable). The library doesn't look at crossOrigin or topOrigin, and it decodes the challenge
    loosely, so a challenge is only taken here, from its one exact spelling."""
    response = credential.get('response')
    raw = _decoded(response.get('clientDataJSON')) if isinstance(response, dict) else None
    if raw is None:
        return None, False
    try:
        data = apple.strict_json(raw)
    except (ValueError, RecursionError):
        return None, False
    if not isinstance(data, dict):
        return None, False
    challenge = _decoded(data.get('challenge'))
    if challenge is None or len(challenge) != CHALLENGE_BYTES:
        return None, False
    return challenge, data.get('crossOrigin', False) is False and 'topOrigin' not in data


@lru_cache(maxsize=1)
def _stand_in_key():
    numbers = ec.generate_private_key(ec.SECP256R1()).public_key().public_numbers()
    return encode_cbor({1: COSEKTY.EC2.value, 3: COSEAlgorithmIdentifier.ECDSA_SHA_256.value, -1: COSECRV.P256.value,
                        -2: numbers.x.to_bytes(32, 'big'), -3: numbers.y.to_bytes(32, 'big')})


def warm():
    """Make the stand-in key at start-up, so the first unknown passkey is not slower than the rest."""
    _stand_in_key()


def _checked_assertion(site_, credential, challenge, public_key, sign_count):
    """What the library verified, or None. Whatever it raises came from what a stranger sent, so the reason goes nowhere:
    its messages quote the request."""
    try:
        return verify_authentication_response(
            credential=credential, expected_challenge=challenge or b'', expected_rp_id=site_.rp_id,
            expected_origin=list(site_.origins), credential_public_key=public_key,
            credential_current_sign_count=sign_count, require_user_verification=True)
    except Exception:  # noqa: BLE001 - any failure at all is the one answer
        return None


def _handle_matches(credential, stored):
    response = credential.get('response')
    handle = _decoded(response.get('userHandle')) if isinstance(response, dict) else None
    return handle is not None and stored is not None and hmac.compare_digest(handle, stored)


def _handle_fits_proof(credential, stored):
    """Proof's options name the account's passkeys, and WebAuthn lets a passkey leave the handle out then. The passkey was
    already looked up within this account. A handle that is sent must still be this account's."""
    response = credential.get('response')
    if isinstance(response, dict) and response.get('userHandle') is None:
        return True
    return _handle_matches(credential, stored)


def _is_p256(public_key):
    """ES256 means P-256, which the library takes on trust from the key's own alg. A point not on the curve raises."""
    decoded = decode_credential_public_key(public_key)
    decoded_public_key_to_cryptography(decoded)
    return (decoded.kty == COSEKTY.EC2 and decoded.alg == COSEAlgorithmIdentifier.ECDSA_SHA_256
            and decoded.crv == COSECRV.P256)


def _attestation_allowed(attestation):
    """`none`, which the options ask for, or packed self-attestation, which a client may keep anyway: only `alg` and `sig`,
    signed by the new key, and the library checks that signature. Looked at before the library sees it, so none of its
    certificate parsing, and no format it would have to trust a chain for, runs on what a stranger sent."""
    decoded = parse_cbor(attestation)
    statement = decoded['attStmt']
    if decoded['fmt'] == 'none':
        return statement == {}
    return decoded['fmt'] == 'packed' and isinstance(statement, dict) and set(statement) == {'alg', 'sig'}


def _checked_registration(site_, credential, challenge):
    """(what was verified, its transports), or None."""
    try:
        response = credential['response']
        attestation = _decoded(response['attestationObject'])
        if attestation is None or not _attestation_allowed(attestation):
            return None
        verified = verify_registration_response(
            credential=credential, expected_challenge=challenge, expected_rp_id=site_.rp_id,
            expected_origin=list(site_.origins), require_user_verification=True,
            supported_pub_key_algs=[COSEAlgorithmIdentifier.ECDSA_SHA_256])
        if (_decoded(credential.get('rawId')) != verified.credential_id
                or not ID_BYTES[0] <= len(verified.credential_id) <= ID_BYTES[1]
                or not _is_p256(verified.credential_public_key)):
            return None
    except Exception:  # noqa: BLE001 - any failure at all is the one refusal, and the reason quotes the request
        return None
    given = response.get('transports')
    transports = sorted({t for t in given if isinstance(t, str) and t in TRANSPORTS}) if isinstance(given, list) else []
    return verified, transports



def _new_challenge(conn, purpose, session_id, now):
    conn.execute('DELETE FROM passkey_challenge WHERE expires_at <= ?', (now,))
    if session_id is not None:
        conn.execute('DELETE FROM passkey_challenge WHERE purpose = ? AND session_id = ?', (purpose, session_id))
    if conn.execute('SELECT count(*) FROM passkey_challenge').fetchone()[0] >= 100_000:
        raise Failure(429, 'slowed')
    challenge = secrets.token_bytes(32)
    conn.execute('INSERT INTO passkey_challenge VALUES (?, ?, ?, ?)',
                 (_hash(challenge), purpose, session_id, now + (10 if purpose == 'sign-in' else 5) * MINUTE_MS))
    return challenge


def _take(conn, challenge, purpose, session_id, now):
    return challenge is not None and conn.execute(
        'DELETE FROM passkey_challenge WHERE challenge_hash = ? AND purpose = ? AND session_id IS ? '
        'AND expires_at > ? RETURNING 1', (_hash(challenge), purpose, session_id, now)).fetchone() is not None


def _site(config):
    return Site(config.passkey_rp_id, (f'https://{config.passkey_rp_id}',))


@dataclass(frozen=True)
class Site:
    rp_id: str
    origins: tuple


def _descriptors(conn, account_id):
    return [PublicKeyCredentialDescriptor(id=c, transports=[AuthenticatorTransport(t) for t in json.loads(ts)])
            for c, ts in conn.execute('SELECT credential_id, transports FROM passkey WHERE account_id = ? '
                                      'ORDER BY created_at, id', (account_id,))]


def options(conn, config, purpose, account_id, session_id, now):
    site_ = _site(config)
    if purpose == 'add':
        sessions.require_fresh_proof(conn, session_id, now_ms=now)
        if conn.execute('SELECT count(*) FROM passkey WHERE account_id = ?', (account_id,)).fetchone()[0] >= MAX_PASSKEYS:
            raise Failure(409, 'too-many')
        if _account_over(conn, 'passkey-add', account_id, 5, now):
            raise Failure(429, 'slowed')
        handle = conn.execute('SELECT passkey_handle FROM account WHERE id = ?', (account_id,)).fetchone()[0]
        if handle is None:
            handle = secrets.token_bytes(32)
            conn.execute('UPDATE account SET passkey_handle = ? WHERE id = ?', (handle, account_id))
        challenge = _new_challenge(conn, purpose, session_id, now)
        return options_to_json_dict(generate_registration_options(
            rp_id=site_.rp_id, rp_name=RP_NAME, user_name=RP_NAME, user_display_name=RP_NAME, user_id=handle,
            challenge=challenge, timeout=5 * MINUTE_MS, attestation=AttestationConveyancePreference.NONE,
            authenticator_selection=AuthenticatorSelectionCriteria(resident_key=ResidentKeyRequirement.REQUIRED,
                user_verification=UserVerificationRequirement.REQUIRED), exclude_credentials=_descriptors(conn, account_id),
            supported_pub_key_algs=[COSEAlgorithmIdentifier.ECDSA_SHA_256]))
    allowed = _descriptors(conn, account_id) if purpose == 'proof' else []
    if purpose == 'proof' and not allowed:
        raise not_found()
    return options_to_json_dict(generate_authentication_options(
        rp_id=site_.rp_id, challenge=_new_challenge(conn, purpose, session_id, now),
        timeout=(10 if purpose == 'sign-in' else 5) * MINUTE_MS,
        allow_credentials=allowed, user_verification=UserVerificationRequirement.REQUIRED))


def _name(payload, default=None):
    value = payload.get('name', default)
    if not isinstance(value, str) or not 1 <= len(value.strip()) <= 100:
        raise invalid('name')
    return value.strip()


def _credential(payload):
    credential = payload.get('credential')
    if not isinstance(credential, dict):
        raise invalid('credential')
    return credential


def _notice(conn, account_id, session_id, kind, now):
    label = conn.execute('SELECT device_label FROM session WHERE id = ?', (session_id,)).fetchone()[0]
    events.record(conn, account_id, kind, now_ms=now, session_id=session_id, device_label=label)


def _shown(row):
    return dict(zip(('id', 'name', 'addedAt', 'lastUsedAt'), row))


def listed(conn, account_id):
    return {'passkeys': [_shown(row) for row in conn.execute(
        'SELECT id, name, created_at, last_used_at FROM passkey WHERE account_id = ? ORDER BY created_at, id', (account_id,))]}


def add(conn, config, account_id, session_id, payload, now):
    sessions.require_fresh_proof(conn, session_id, now_ms=now)
    credential, name = _credential(payload), _name(payload, DEFAULT_NAME)
    challenge, acceptable = _client_data(credential)
    taken = _take(conn, challenge, 'add', session_id, now)
    checked = _checked_registration(_site(config), credential, challenge) if taken and acceptable else None
    if checked is None:
        raise Failure(400, 'passkey-refused')
    verified, transports = checked
    if conn.execute('SELECT count(*) FROM passkey WHERE account_id = ?', (account_id,)).fetchone()[0] >= MAX_PASSKEYS:
        raise Failure(409, 'too-many')
    if conn.execute('SELECT 1 FROM passkey WHERE credential_id = ?', (verified.credential_id,)).fetchone():
        raise Failure(400, 'passkey-refused')
    _account_rate(conn, 'passkey-add', account_id, 5, now)
    row = conn.execute('INSERT INTO passkey(id, account_id, credential_id, public_key, sign_count, transports, name, '
                       'created_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?) RETURNING id, name, created_at, last_used_at',
                       (str(uuid.uuid4()), account_id, verified.credential_id, verified.credential_public_key,
                        verified.sign_count, json.dumps(transports), name, now)).fetchone()
    # A method returning rescues only the automatic no-method deletion, never an explicit owner request.
    conn.execute('UPDATE account SET no_method_since = NULL WHERE id = ?', (account_id,))
    _notice(conn, account_id, session_id, 'passkey-added', now)
    return _shown(row)


def assertion(conn, config, payload, purpose, account_id, session_id, now):
    credential = _credential(payload)
    challenge, acceptable = _client_data(credential)
    taken = _take(conn, challenge, purpose, session_id, now)
    row = conn.execute('SELECT p.id, p.account_id, p.public_key, p.sign_count, a.passkey_handle '
                       'FROM passkey p JOIN account a ON a.id = p.account_id WHERE credential_id = ?',
                       (_decoded(credential.get('rawId')),)).fetchone()
    verified = _checked_assertion(_site(config), credential, challenge, row[2] if row else _stand_in_key(),
                                  row[3] if row else 0)
    handle_ok = (_handle_matches if purpose == 'sign-in' else _handle_fits_proof)(credential, row[4] if row else None)
    if not (taken and acceptable and row and verified and handle_ok
            and (purpose == 'sign-in' or row[1] == account_id)):
        raise Failure(401 if purpose == 'sign-in' else 403, 'no-passkey' if purpose == 'sign-in' else 'wrong-passkey')
    conn.execute('UPDATE passkey SET sign_count = ?, last_used_at = ? WHERE id = ?',
                 (verified.new_sign_count, now, row[0]))
    if purpose == 'proof':
        sessions.prove(conn, session_id, now_ms=now)
        return None
    label = payload.get('deviceLabel', '')
    if label is not None and not isinstance(label, str):
        raise invalid('deviceLabel')
    return accounts.sign_in_with_passkey(conn, row[1], label, now_ms=now)


def change(conn, account_id, session_id, target, payload, now):
    row = conn.execute('SELECT id FROM passkey WHERE id = ? AND account_id = ?', (target, account_id)).fetchone()
    if row is None:
        raise not_found()
    if payload is not None:
        return _shown(conn.execute('UPDATE passkey SET name = ? WHERE id = ? '
                                  'RETURNING id, name, created_at, last_used_at', (_name(payload), target)).fetchone())
    count = conn.execute('SELECT count(*) FROM passkey WHERE account_id = ?', (account_id,)).fetchone()[0]
    apple_live = conn.execute('SELECT 1 FROM apple_identity WHERE account_id = ? AND revoked_at IS NULL',
                              (account_id,)).fetchone()
    if count <= 1 and not apple_live:
        raise Failure(409, 'last-method')
    _account_rate(conn, 'passkey-remove', account_id, 10, now)
    conn.execute('DELETE FROM passkey WHERE id = ?', (target,))
    _notice(conn, account_id, session_id, 'passkey-removed', now)


def register(app, ctx):
    def route(path, method, operation, *, public=False, fresh=False, body=False):
        async def handler(request: Request):
            raw = await request.body() if body else None
            header = sessions_header(request)
            def work(conn):
                sid, aid = (None, None) if public else ctx.authenticate(conn, header)
                if public or path in ('/v1/me/proof', '/v1/me/proof/options'):
                    # Public sign-in is source-scoped at the trusted proxy boundary. Authenticated
                    # proof is account/session-scoped so one caller cannot exhaust every account.
                    address = (request.client.host if request.client else '') if public else f'{aid}:{sid}'
                    scope = 'passkey-options' if path.endswith('/options') else 'passkey-sign-in'
                    _rate(conn, scope, address, ctx.passkey_rate_key, 120, 15 * MINUTE_MS, ctx.now())
                if fresh:
                    sessions.require_fresh_proof(conn, sid, now_ms=ctx.now())
                payload = None
                if body:
                    from .registry import body as parse_body
                    payload = parse_body(raw)
                result = operation(conn, aid, sid, payload, request)
                if result is None:
                    return Response(status_code=204)
                if path == '/v1/me/passkeys' and method == 'POST':
                    from fastapi.responses import JSONResponse
                    return JSONResponse(result, status_code=201)
                return result
            return await run_in_threadpool(ctx.run, work)
        app.add_api_route(path, handler, methods=[method])

    route('/v1/passkeys/sign-in/options', 'POST', lambda c,a,s,p,r: options(c,ctx.config,'sign-in',a,s,ctx.now()), public=True)
    route('/v1/passkeys/sign-in', 'POST', lambda c,a,s,p,r: assertion(c,ctx.config,p,'sign-in',a,s,ctx.now()), public=True,body=True)
    route('/v1/me/proof/options', 'POST', lambda c,a,s,p,r: options(c,ctx.config,'proof',a,s,ctx.now()))
    route('/v1/me/proof', 'POST', lambda c,a,s,p,r: assertion(c,ctx.config,p,'proof',a,s,ctx.now()),body=True)
    route('/v1/me/passkeys', 'GET', lambda c,a,s,p,r: listed(c,a))
    route('/v1/me/passkeys/options', 'POST', lambda c,a,s,p,r: options(c,ctx.config,'add',a,s,ctx.now()),fresh=True)
    route('/v1/me/passkeys', 'POST', lambda c,a,s,p,r: add(c,ctx.config,a,s,p,ctx.now()),fresh=True,body=True)
    route('/v1/me/passkeys/{passkey_id}', 'PATCH', lambda c,a,s,p,r: change(c,a,s,r.path_params['passkey_id'],p,ctx.now()),body=True)
    route('/v1/me/passkeys/{passkey_id}', 'DELETE', lambda c,a,s,p,r: change(c,a,s,r.path_params['passkey_id'],None,ctx.now()))


def _rate(conn, scope, value, key, limit, window_ms, now):
    digest = hmac.new(key, value.encode(), hashlib.sha256).hexdigest()
    start = now // window_ms * window_ms
    conn.execute('DELETE FROM rate_limit WHERE window_start < ?', (now - 86400000,))
    row = conn.execute('SELECT attempts FROM rate_limit WHERE scope = ? AND key_hash = ? AND window_start = ?',
                       (scope, digest, start)).fetchone()
    if row is not None and row[0] >= limit:
        raise Failure(429, 'slowed')
    conn.execute('INSERT INTO rate_limit VALUES (?, ?, ?, 1) ON CONFLICT(scope, key_hash, window_start) '
                 'DO UPDATE SET attempts = attempts + 1', (scope, digest, start))


def _account_rate(conn, scope, account_id, limit, now):
    _rate(conn, scope, account_id, b'recap/account-limits', limit, 86400000, now)


def _account_over(conn, scope, account_id, limit, now):
    digest = hmac.new(b'recap/account-limits', account_id.encode(), hashlib.sha256).hexdigest()
    row = conn.execute('SELECT attempts FROM rate_limit WHERE scope = ? AND key_hash = ? AND window_start = ?',
                       (scope, digest, now // 86400000 * 86400000)).fetchone()
    return row is not None and row[0] >= limit
