"""Exercise semantic search against the configured Granite socket and a disposable Recap database."""
import json
import logging
import os
import tempfile
import time
import uuid
from pathlib import Path

from fastapi.testclient import TestClient

from recap_server import clock, db, oauth, sessions, tokens, writers
from recap_server.app import create_app
from recap_server.config import Config, MINUTE_MS
from recap_server.migrate import migrate

ISSUER = 'http://localhost:8850'
PATH = '/v1/mirror/search/semantic'
QUESTION = 'Lodging reservation near Heathrow?'
EVIDENCE = 'Booked a hotel by the London airport for Friday evening.'
STARTED = 1768039200000  # 2026-01-10 10:00 UTC.
AT = 12_000


class SmokeFailure(Exception):
    pass


def require(condition, stage):
    if not condition:
        raise SmokeFailure(stage)


def bearer(value):
    return {'Authorization': f'Bearer {value}'}


def seed(config):
    now = clock.SYSTEM.now_ms()
    owner, other, connection = (str(uuid.uuid4()) for _ in range(3))
    access = tokens.new_token()
    with db.transaction(config.database_path) as conn:
        phone_tokens = []
        for account in (owner, other):
            conn.execute('INSERT INTO account(id, created_at) VALUES (?, ?)', (account, now))
            session = sessions.start(conn, account, 'apple', 'Synthetic smoke', now_ms=now)
            writers.assign(conn, account, session.session_id, now_ms=now)
            phone_tokens.append(session.token)
        conn.execute('INSERT INTO oauth_client(id, redirect_uris, name, grant_types, auth_method, created_at) '
                     "VALUES ('smoke', ?, 'Synthetic smoke', ?, 'none', ?)",
                     (json.dumps(['https://invalid.example/callback']), json.dumps(['authorization_code']), now))
        conn.execute('INSERT INTO oauth_connection(id, account_id, client_id, scope, resource, created_at, last_used_at) '
                     "VALUES (?, ?, 'smoke', ?, ?, ?, ?)",
                     (connection, owner, oauth.SCOPE, oauth.resource(config), now, now))
        conn.execute('INSERT INTO oauth_token(token_hash, account_id, connection_id, kind, expires_at) '
                     "VALUES (?, ?, ?, 'access', ?)", (tokens.hash_token(access), owner, connection, now + MINUTE_MS))
    phone, other_phone = phone_tokens
    return phone, other_phone, access


def upload(client, phone, cid, text, allowed=True):
    response = client.put(f'/v1/mirror/conversations/{cid}', headers=bearer(phone), json={
        'started_at': STARTED, 'title': 'Synthetic smoke', 'transcript_timing': 'clock',
        'semantic_search_allowed': allowed,
        'lines': [{'idx': 0, 'start_ms': AT, 'end_ms': AT + 2_000, 'text': text}],
    })
    require(response.status_code == 204, 'upload')


def mcp(client, access, method, parameters):
    return client.post('/mcp', headers={**bearer(access), 'Accept': 'application/json, text/event-stream',
                                       'Mcp-Protocol-Version': '2025-06-18'},
                       json={'jsonrpc': '2.0', 'id': 1, 'method': method, 'params': parameters})


def call(client, access, name, arguments):
    response = mcp(client, access, 'tools/call', {'name': name, 'arguments': arguments})
    require(response.status_code == 200, 'mcp-response')
    result = response.json().get('result', {})
    require('structuredContent' in result and not result.get('isError'), 'mcp-result')
    return result['structuredContent']


def phone_search(client, phone, fields):
    response = client.post(PATH, headers=bearer(phone), json={'query': QUESTION, **fields})
    require(response.status_code == 200, 'phone-response')
    return response.json()


def complete(search):
    deadline = time.monotonic() + 30
    while True:
        result = search()
        if result['status'] == 'ok':
            return result['passages']
        building = result['status'] == 'partial' or result.get('reason') in ('indexing', 'busy')
        require(building and time.monotonic() < deadline, 'index-ready')
        time.sleep(0.25)


def run(client, phone, other, access):
    for cid, text in (('hotel', EVIDENCE), ('airport', 'The airline moved check-in to Terminal 3.'),
                      ('garden', 'Water the tomato plants on Sunday.')):
        upload(client, phone, cid, text)
    upload(client, phone, 'protected', EVIDENCE, allowed=False)
    upload(client, other, 'other-account', QUESTION)

    args = {'query': QUESTION}
    require(client.post(PATH, json=args).status_code == 401, 'phone-auth')
    require(mcp(client, phone, 'tools/call', {'name': 'semantic_search', 'arguments': args}).status_code == 401,
            'mcp-auth')
    require(mcp(client, access, 'initialize', {
        'protocolVersion': '2025-06-18', 'capabilities': {},
        'clientInfo': {'name': 'recap-semantic-smoke', 'version': '1'},
    }).status_code == 200, 'mcp-initialize')
    require(not call(client, access, 'search', args)['conversations'], 'lexical-baseline')

    hits = complete(lambda: phone_search(client, phone, {'from': '2026-01-10', 'to': '2026-01-11', 'limit': 1}))
    require(len(hits) == 1, 'ranked-count')
    match = hits[0]
    require((match['conversation_id'], match['text'], match['started_at'], match['start_ms'], match['end_ms'],
             match['start_idx'], match['end_idx']) == ('hotel', EVIDENCE, STARTED, AT, AT + 2_000, 0, 0),
            'ranked-evidence')
    mcp_hits = complete(lambda: call(client, access, 'semantic_search', {**args, 'conversation_id': 'hotel'}))
    require(len(mcp_hits) == 1 and mcp_hits[0]['said_at'] == '2026-01-10T10:00:12.000Z', 'mcp-evidence')
    for cid in ('protected', 'other-account'):
        require(not complete(lambda: phone_search(client, phone, {'conversation_id': cid})), 'scope')
    require(client.delete('/v1/mirror', headers=bearer(phone)).status_code == 204, 'delete')
    result = call(client, access, 'semantic_search', args)
    require(result['status'] == 'ok' and not result['passages'], 'delete-scope')


def main():
    logging.disable(logging.CRITICAL)
    try:
        socket = Path(os.environ.get('RECAP_GRANITE_SOCKET', ''))
        require(socket.is_absolute() and socket.is_socket(), 'socket')
        with tempfile.TemporaryDirectory(prefix='recap-semantic-smoke-') as directory:
            config = Config(data_dir=Path(directory), granite_socket=socket, oauth_issuer=ISSUER,
                            disk_floor=0, inode_floor=0)
            migrate(config.database_path)
            phone, other, access = seed(config)
            with TestClient(create_app(config), base_url=ISSUER) as client:
                run(client, phone, other, access)
    except SmokeFailure as error:
        print(f'semantic_smoke=failed stage={error}')
        return 1
    except Exception as error:
        print(f'semantic_smoke=failed error={type(error).__name__}')
        return 1
    print('semantic_smoke=passed phone_auth=1 mcp_auth=1 lexical_hits=0 ranked_hits=1 protected_hits=0 isolated_hits=0 deleted_hits=0')
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
