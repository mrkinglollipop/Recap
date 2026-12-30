"""SHR1: family members and shared recaps.

A family is two accounts linked by a one-time invite code. An owner shares one recap with some of their family: the
owner's phone sends the recap as it lays it out (the document), and the transcript only when the owner chose to include
it. Audio is never copied: when the owner includes it, the recipient reads it from the owner's mirror audio.
Voiceprints never reach the server, so they can never be shared.

Every change to who sees a recap wakes the recipient's phone after the transaction commits. The phone owns refreshing.
Wire names are camelCase, like `/v1/me`.
"""
import hashlib
import json
import re
import secrets
import uuid

from fastapi import Request
from fastapi.responses import Response
from starlette.concurrency import run_in_threadpool

from . import mirror, mirror_audio, mirror_audio_bucket, push, registry, server_audio
from .config import JOURNAL_CAP
from .errors import Failure, invalid, not_found
from .objects import sessions_header

INVITE_MS = 24 * 3600 * 1000
# No 0/O, 1/I/L: a code is read off one phone and may be typed on another.
ALPHABET = 'ABCDEFGHJKMNPQRSTUVWXYZ23456789'
CODE_LENGTH = 8
NAME_LENGTH = 60
DOCUMENT_BYTES = 512 * 1024
MAX_LINES = 20_000
CONVERSATION = re.compile(r'[0-9]{1,19}')
# What one owner may keep shared, all members together (encrypted bytes, and rows).
SHARE_QUOTA_BYTES = 256 * 1024 * 1024
SHARE_QUOTA_ROWS = 5000


def _name(value):
    if not isinstance(value, str) or not value.strip() or len(value.strip()) > NAME_LENGTH:
        raise invalid('name')
    try:
        value.encode('utf-8')
    except UnicodeError:
        raise invalid('name') from None
    return value.strip()


def _uuid(value):
    try:
        if not isinstance(value, str) or str(uuid.UUID(value)) != value:
            raise ValueError
    except ValueError:
        raise not_found() from None
    return value


def _conversation(value):
    if not isinstance(value, str) or not CONVERSATION.fullmatch(value):
        raise not_found()
    return value


def _normal_code(value):
    if not isinstance(value, str):
        raise invalid('code')
    code = re.sub(r'[\s-]', '', value).upper()
    if len(code) != CODE_LENGTH or any(c not in ALPHABET for c in code):
        raise invalid('code')
    return code


def _hash(code):
    return hashlib.sha256(code.encode('ascii')).hexdigest()


def _encoded(value, field, limit):
    try:
        data = json.dumps(value, ensure_ascii=False, separators=(',', ':')).encode('utf-8')
    except (UnicodeError, ValueError, RecursionError):
        raise invalid(field) from None
    if len(data) > limit:
        raise invalid(field)
    return data


def _document(value):
    """The recap as the owner lays it out. Every field the app needs to read it back is checked here, so one bad share
    can never stop a recipient's iPhone from reading the rest."""
    def text(v, required=True, cap=20000):
        if v is None and not required:
            return
        if not isinstance(v, str) or len(v) > cap:
            raise invalid('document')

    def stamp(v):
        if type(v) is not int or not 0 <= v <= 253402300799999:
            raise invalid('document')

    if not isinstance(value, dict):
        raise invalid('document')
    title = value.get('title')
    text(title, cap=1000)
    if not title.strip():
        raise invalid('document')
    stamp(value.get('startedAt')); stamp(value.get('endedAt'))
    if type(value.get('timeKnown')) is not bool:
        raise invalid('document')
    text(value.get('placeName'), required=False); text(value.get('gist'), required=False)
    if value.get('updating') not in (None, True, False):
        raise invalid('document')
    sections = value.get('sections')
    if not isinstance(sections, list) or len(sections) > 200:
        raise invalid('document')
    for section in sections:
        if not isinstance(section, dict) or not isinstance(section.get('points'), list):
            raise invalid('document')
        text(section.get('title'), cap=1000)
        for point in section['points']:
            if not isinstance(point, dict) or not isinstance(point.get('subpoints'), list):
                raise invalid('document')
            text(point.get('text')); text(point.get('label'), required=False); text(point.get('attribution'), required=False)
            for sub in point['subpoints']:
                text(sub)
    return _encoded(value, 'document', DOCUMENT_BYTES)


# A transcript line starts within a week of the recording's start.
MAX_OFFSET_MS = 7 * 24 * 3600 * 1000


def _transcript(value):
    if value is None:
        return None
    if not isinstance(value, list) or len(value) > MAX_LINES:
        raise invalid('transcript')
    for line in value:
        if not isinstance(line, dict) or set(line) - {'speaker', 'text', 'startMs'} or 'text' not in line:
            raise invalid('transcript')
        if not isinstance(line['text'], str) or not (line.get('speaker') is None or isinstance(line['speaker'], str)):
            raise invalid('transcript')
        start = line.get('startMs')
        if start is not None and (type(start) is not int or not 0 <= start <= MAX_OFFSET_MS):
            raise invalid('transcript')
    # The whole PUT is held to the mirror's body cap (app.BodyLimit); the transcript is the bulk of it.
    return _encoded(value, 'transcript', JOURNAL_CAP)


def members(conn, account_id):
    """This account's family: one row per link, named as the other side named themselves."""
    rows = conn.execute('SELECT id, account_a, name_a, account_b, name_b, created_at FROM family_link '
                        'WHERE account_a = ? OR account_b = ? ORDER BY created_at, id', (account_id, account_id))
    result = []
    for link, a, name_a, b, name_b, created in rows:
        other, name = (b, name_b) if a == account_id else (a, name_a)
        result.append({'id': link, 'name': name, 'since': created, '_account': other})
    return result


def _public(member):
    return {k: v for k, v in member.items() if not k.startswith('_')}


def _owner_name(conn, link_id, owner_id):
    a, name_a, name_b = conn.execute('SELECT account_a, name_a, name_b FROM family_link WHERE id = ?',
                                     (link_id,)).fetchone()
    return name_a if a == owner_id else name_b


def _audio_ready(conn, cipher, owner_id, conversation_id):
    info = mirror_audio._status(conn, cipher, owner_id, conversation_id)
    return info if info is not None and info['complete'] else None


def _plays(conn, cipher, owner_id, conversation_id, audio, document):
    """The owner's audio, when they share it and the recap the family holds is not a placeholder. A placeholder
    (`updating`) stands in while a recap is written again after a Forget: the owner's audio may still hold the
    forgotten words until their phone replaces it, so none is served. The owner's audio choice stays stored, and the
    real recap brings it back (Audit 2).

    A copy the owner's phone handed off to the server's own recording plays for family only while Claude may play it
    (`server_audio.phone_copy_playable`): once a Forget covers it or Include Audio goes off, the family stops hearing
    it too (Hunt 3 SYNC-2)."""
    if not audio or document.get('updating') is True:
        return None
    if not server_audio.phone_copy_playable(conn, owner_id, conversation_id,
                                            server_audio.load(conn, cipher, owner_id, conversation_id)):
        return None
    return _audio_ready(conn, cipher, owner_id, conversation_id)


def _share_row(conn, account_id, share_id):
    row = conn.execute('SELECT id, owner_id, conversation_id, link_id, audio, document FROM recap_share '
                       'WHERE id = ? AND recipient_id = ?', (share_id, account_id)).fetchone()
    if row is None:
        raise not_found()
    return row


def register(app, ctx):
    def account(conn, header):
        return ctx.authenticate(conn, header)[1]

    async def wake(accounts):
        for account_id in sorted(accounts):
            ctx.supervisor.adopt(push.notify(ctx, account_id))

    @app.post('/v1/family/invites')
    async def invite(request: Request):
        header, raw = sessions_header(request), await request.body()

        def work(conn):
            account_id = account(conn, header)
            body = registry.body(raw)
            registry.exact_fields(body, ('name',))
            name, now = _name(body['name']), ctx.now()
            code = ''.join(secrets.choice(ALPHABET) for _ in range(CODE_LENGTH))
            # One live invite per account: a new one replaces the last.
            conn.execute('DELETE FROM family_invite WHERE account_id = ? OR expires_at <= ?', (account_id, now))
            conn.execute('INSERT INTO family_invite(code_hash, account_id, name, created_at, expires_at) '
                         'VALUES (?, ?, ?, ?, ?)', (_hash(code), account_id, name, now, now + INVITE_MS))
            return {'code': code, 'expiresAt': now + INVITE_MS}
        return await run_in_threadpool(ctx.run, work)

    @app.post('/v1/family/join')
    async def join(request: Request):
        header, raw = sessions_header(request), await request.body()

        def work(conn):
            account_id = account(conn, header)
            body = registry.body(raw)
            registry.exact_fields(body, ('code', 'name'))
            code, name, now = _normal_code(body['code']), _name(body['name']), ctx.now()
            row = conn.execute('SELECT account_id, name FROM family_invite WHERE code_hash = ? AND expires_at > ?',
                               (_hash(code), now)).fetchone()
            # One answer for a wrong, used or expired code.
            if row is None:
                raise Failure(404, 'invite-not-found')
            inviter, inviter_name = row
            if inviter == account_id:
                raise Failure(409, 'own-invite')
            conn.execute('DELETE FROM family_invite WHERE code_hash = ?', (_hash(code),))
            (a, name_a), (b, name_b) = sorted(((inviter, inviter_name), (account_id, name)))
            existing = conn.execute('SELECT id FROM family_link WHERE account_a = ? AND account_b = ?',
                                    (a, b)).fetchone()
            if existing is None:
                conn.execute('INSERT INTO family_link(id, account_a, name_a, account_b, name_b, created_at) '
                             'VALUES (?, ?, ?, ?, ?, ?)', (str(uuid.uuid4()), a, name_a, b, name_b, now))
            else:
                # Joining again refreshes both names; the link and its shares stay.
                conn.execute('UPDATE family_link SET name_a = ?, name_b = ? WHERE id = ?', (name_a, name_b, existing[0]))
            member = next(m for m in members(conn, account_id) if m['_account'] == inviter)
            return {'member': _public(member)}, inviter
        result, inviter = await run_in_threadpool(ctx.run, work)
        await wake({inviter})
        return result

    @app.get('/v1/family')
    async def family(request: Request):
        header = sessions_header(request)

        def work(conn):
            return {'members': [_public(m) for m in members(conn, account(conn, header))]}
        return await run_in_threadpool(ctx.run, work)

    @app.put('/v1/family/name')
    async def rename(request: Request):
        """The name this account's family sees, on every link and on a live invite."""
        header, raw = sessions_header(request), await request.body()

        def work(conn):
            account_id = account(conn, header)
            body = registry.body(raw)
            registry.exact_fields(body, ('name',))
            name = _name(body['name'])
            conn.execute('UPDATE family_link SET name_a = ? WHERE account_a = ? AND name_a != ?', (name, account_id, name))
            changed = conn.execute('SELECT changes()').fetchone()[0]
            conn.execute('UPDATE family_link SET name_b = ? WHERE account_b = ? AND name_b != ?', (name, account_id, name))
            changed += conn.execute('SELECT changes()').fetchone()[0]
            conn.execute('UPDATE family_invite SET name = ? WHERE account_id = ?', (name, account_id))
            others = {m['_account'] for m in members(conn, account_id)} if changed else set()
            return {'name': name}, others
        result, others = await run_in_threadpool(ctx.run, work)
        await wake(others)
        return result

    @app.delete('/v1/family/{id}')
    async def leave(request: Request):
        header = sessions_header(request)

        def work(conn):
            account_id = account(conn, header)
            link = _uuid(request.path_params['id'])
            member = next((m for m in members(conn, account_id) if m['id'] == link), None)
            if member is None:
                raise not_found()
            # Shares go with the link (ON DELETE CASCADE), both ways.
            conn.execute('DELETE FROM family_link WHERE id = ?', (link,))
            return member['_account']
        other = await run_in_threadpool(ctx.run, work)
        await wake({other})
        return Response(status_code=204)

    @app.get('/v1/shares')
    async def outgoing(request: Request):
        header = sessions_header(request)

        def work(conn):
            account_id = account(conn, header)
            grouped = {}
            for cid, link, transcript, audio, updated in conn.execute(
                    'SELECT conversation_id, link_id, transcript IS NOT NULL, audio, updated_at FROM recap_share '
                    'WHERE owner_id = ? ORDER BY conversation_id, link_id', (account_id,)):
                entry = grouped.setdefault(cid, {'conversationId': cid, 'members': [], 'transcript': bool(transcript),
                                                 'audio': bool(audio), 'updatedAt': updated})
                entry['members'].append(link)
            return {'shares': list(grouped.values())}
        return await run_in_threadpool(ctx.run, work)

    @app.put('/v1/shares/{id}')
    async def share(request: Request):
        """Sets exactly who sees this recap, and what. An empty `members` stops sharing it. Sending the same content
        again changes nothing and wakes nobody."""
        header, raw = sessions_header(request), await request.body()

        def work(conn):
            account_id = account(conn, header)
            cid = _conversation(request.path_params['id'])
            body = registry.body(raw)
            registry.exact_fields(body, ('members',), ('document', 'transcript', 'audio'))
            wanted = body['members']
            if not isinstance(wanted, list) or len(wanted) > 20 or any(not isinstance(m, str) for m in wanted):
                raise invalid('members')
            family = {m['id']: m for m in members(conn, account_id)}
            if any(m not in family for m in wanted) or len(set(wanted)) != len(wanted):
                raise invalid('members')
            audio = body.get('audio', False)
            if type(audio) is not bool:
                raise invalid('audio')
            if wanted and 'document' not in body:
                raise invalid('document')
            cipher = mirror.account_cipher(conn, ctx.config, account_id, create=True)
            document = _document(body['document']) if wanted else None
            transcript = _transcript(body.get('transcript')) if wanted else None
            now, touched = ctx.now(), set()
            if wanted:
                # Bound what one owner keeps here, all recaps and members together, and leave the disk its floor.
                size = len(document) + len(transcript or b'') + 256
                rows, used = conn.execute('SELECT count(*), coalesce(sum(length(document) + coalesce(length(transcript), 0)), 0) '
                                          'FROM recap_share WHERE owner_id = ? AND conversation_id != ?',
                                          (account_id, cid)).fetchone()
                if rows + len(wanted) > SHARE_QUOTA_ROWS or used + size * len(wanted) > SHARE_QUOTA_BYTES:
                    raise Failure(507, 'quota')
                held.append(ctx.capacity.reserve(2 * size * len(wanted), 0))
            current = {link: (sid, doc, text, flag) for sid, link, doc, text, flag in conn.execute(
                'SELECT id, link_id, document, transcript, audio FROM recap_share WHERE owner_id = ? AND conversation_id = ?',
                (account_id, cid))}
            for link, (sid, *_rest) in current.items():
                if link not in wanted:
                    conn.execute('DELETE FROM recap_share WHERE id = ?', (sid,))
                    touched.add(family[link]['_account'] if link in family else None)
            for link in wanted:
                recipient = family[link]['_account']
                sealed_doc = cipher.encrypt(document)
                sealed_text = cipher.encrypt(transcript) if transcript is not None else None
                if link in current:
                    sid, old_doc, old_text, old_audio = current[link]
                    same = (cipher.decrypt(old_doc) == document and bool(old_audio) == audio
                            and (old_text is None) == (transcript is None)
                            and (old_text is None or cipher.decrypt(old_text) == transcript))
                    if same:
                        continue
                    conn.execute('UPDATE recap_share SET document = ?, transcript = ?, audio = ?, updated_at = ? '
                                 'WHERE id = ?', (sealed_doc, sealed_text, int(audio), now, sid))
                else:
                    conn.execute('INSERT INTO recap_share(id, owner_id, conversation_id, recipient_id, link_id, '
                                 'document, transcript, audio, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
                                 (str(uuid.uuid4()), account_id, cid, recipient, link, sealed_doc, sealed_text,
                                  int(audio), now, now))
                touched.add(recipient)
            return {'conversationId': cid, 'members': list(wanted), 'transcript': transcript is not None,
                    'audio': audio and bool(wanted)}, touched - {None}
        # The disk reservation is held until the write has committed, so concurrent uploads see it.
        held = []
        try:
            result, touched = await run_in_threadpool(ctx.run, work)
        finally:
            for reservation in held:
                reservation.release()
        await wake(touched)
        return result

    @app.get('/v1/shared')
    async def incoming(request: Request):
        header = sessions_header(request)

        def work(conn):
            account_id = account(conn, header)
            ciphers = {}  # each share is sealed with its owner's key
            result = []
            for sid, owner, cid, link, doc, text, audio, created, updated in conn.execute(
                    'SELECT id, owner_id, conversation_id, link_id, document, transcript, audio, created_at, updated_at '
                    'FROM recap_share WHERE recipient_id = ? ORDER BY created_at DESC, id', (account_id,)).fetchall():
                if owner not in ciphers:
                    ciphers[owner] = mirror.account_cipher(conn, ctx.config, owner)
                cipher = ciphers[owner]
                document = json.loads(cipher.decrypt(doc))
                result.append({'id': sid, 'from': _owner_name(conn, link, owner), 'memberId': link,
                               'sharedAt': created, 'updatedAt': updated,
                               'document': document,
                               'transcript': json.loads(cipher.decrypt(text)) if text is not None else None,
                               'audio': _plays(conn, cipher, owner, cid, audio, document) is not None})
            return {'shared': result}
        return await run_in_threadpool(ctx.run, work)

    @app.get('/v1/shared/{id}/audio')
    async def audio_manifest(request: Request):
        header = sessions_header(request)

        def work(conn):
            account_id = account(conn, header)
            sid, owner, cid, _link, audio, doc = _share_row(conn, account_id, _uuid(request.path_params['id']))
            cipher = mirror.account_cipher(conn, ctx.config, owner)
            info = _plays(conn, cipher, owner, cid, audio, json.loads(cipher.decrypt(doc)))
            if info is None:
                raise not_found()
            segments = [{'index': index, **mirror_audio._unpack(cipher, bounds)} for index, bounds in conn.execute(
                'SELECT idx, bounds FROM mirror_audio_chunks WHERE account_id = ? AND conversation_id = ? ORDER BY idx',
                (owner, cid))]
            return {'contentType': info['content_type'], 'durationMs': info['duration_ms'], 'uploadId': info['upload_id'],
                    'segments': [{'index': s['index'], 'startMs': s['start_ms'], 'endMs': s['end_ms']} for s in segments]}
        return await run_in_threadpool(ctx.run, work)

    @app.get('/v1/shared/{id}/audio/{index}')
    async def audio_segment(request: Request):
        header = sessions_header(request)

        def work(conn):
            account_id = account(conn, header)
            sid, owner, cid, _link, audio, doc = _share_row(conn, account_id, _uuid(request.path_params['id']))
            index = request.path_params['index']
            if not re.fullmatch(r'[0-9]{1,5}', index):
                raise not_found()
            cipher = mirror.account_cipher(conn, ctx.config, owner)
            info = _plays(conn, cipher, owner, cid, audio, json.loads(cipher.decrypt(doc)))
            if info is None:
                raise not_found()
            row = conn.execute('SELECT data, object, object_sha256 FROM mirror_audio_chunks WHERE account_id = ? '
                               'AND conversation_id = ? AND idx = ?', (owner, cid, int(index))).fetchone()
            if row is None:
                raise not_found()
            return (cipher, mirror_audio_bucket.stored(*row)), info['content_type']
        (cipher, kept), content_type = await run_in_threadpool(ctx.run, work)
        try:  # after commit: a moved chunk (mirror_audio_bucket) is fetched from the bucket into memory
            data = cipher.decrypt(await run_in_threadpool(mirror_audio_bucket.data_of, kept))
        except mirror_audio_bucket.Missing:
            raise not_found() from None
        return Response(data, media_type=content_type, headers={
            'Cache-Control': 'no-store', 'X-Content-Type-Options': 'nosniff'})
