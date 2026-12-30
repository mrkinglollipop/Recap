"""MCP OAuth authorization server: DCR, browser consent, PKCE, and opaque rotating tokens.

Apple verification happens outside transactions, through the existing AppleKeys/fetch seam. Browser consent
never creates an account or an iPhone session. The grant's account comes only from a live Apple identity.
"""
import base64
import hashlib
import hmac
import json
import logging
import re
import uuid
from html import escape
from urllib.parse import parse_qsl, urlencode, urlsplit, unquote

import anyio
from fastapi import Request
from fastapi.responses import HTMLResponse, JSONResponse, RedirectResponse, Response
from starlette.concurrency import run_in_threadpool

from . import apple, passkeys, sessions, tokens
from .config import APPLE_JS_URL, CURSOR_OAUTH_REDIRECTS, MINUTE_MS
from .errors import Failure, apple_refused, apple_unavailable, not_found
from .objects import sessions_header

SCOPE = 'recap'
REQUEST_MS = 10 * MINUTE_MS
CODE_MS = 5 * MINUTE_MS
COOKIE = 'recap_oauth'
VERIFIER = re.compile(r'[A-Za-z0-9._~-]{43,128}\Z', re.ASCII)
NO_STORE = {'Cache-Control': 'no-store', 'Pragma': 'no-cache'}
# Scheme, host and path of each exact callback a non-Claude client may register (any query is still kept as sent).
FIXED_REDIRECTS = frozenset(tuple(urlsplit(uri)[:3]) for uri in CURSOR_OAUTH_REDIRECTS)
LOG = logging.getLogger(__name__)


class OAuthError(Failure):
    def __init__(self, code='invalid_request', status=400):
        super().__init__(status, code)


def origin(config):
    value = config.oauth_issuer.rstrip('/')
    parsed = urlsplit(value)
    if (parsed.scheme not in ('https', 'http') or not parsed.hostname or parsed.username or parsed.password
            or parsed.path or parsed.query or parsed.fragment
            or (parsed.scheme == 'http' and parsed.hostname not in ('localhost', '127.0.0.1', '::1'))):
        raise ValueError('RECAP_OAUTH_ISSUER must be an HTTPS origin (HTTP loopback for development only).')
    return value


def resource(config):
    return origin(config) + '/mcp'


def one(conn, sql, params=()):
    cursor = conn.execute(sql, params)
    row = cursor.fetchone()
    return dict(zip((c[0] for c in cursor.description), row)) if row is not None else None


def unique_pairs(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise OAuthError()
        result[key] = value
    return result


async def form(request):
    if request.headers.get('content-type', '').split(';')[0] != 'application/x-www-form-urlencoded':
        raise OAuthError()
    try:
        return unique_pairs(parse_qsl((await request.body()).decode('utf-8'), keep_blank_values=True,
                                      max_num_fields=30))
    except (ValueError, UnicodeError):
        raise OAuthError() from None


def redirect_allowed(uri):
    if not isinstance(uri, str) or not 0 < len(uri) <= 2048 or any(ord(c) <= 32 for c in uri):
        return False
    try:
        parsed = urlsplit(uri)
        host = parsed.hostname or ''
        parsed.port  # Reject invalid ports before storing the URI.
        return bool(not parsed.username and not parsed.password and not parsed.fragment and
                    ((parsed.scheme == 'https' and
                      any(host == domain or host.endswith('.' + domain) for domain in ('claude.ai', 'claude.com')))
                     or (parsed.scheme == 'http' and host in ('localhost', '127.0.0.1', '::1'))
                     or tuple(parsed[:3]) in FIXED_REDIRECTS))
    except ValueError:
        return False


def redirect_summary(uri):
    """A refused redirect for the log: scheme, host and path only. Never its query, fragment, userinfo or port."""
    if not isinstance(uri, str):
        return 'not a string (' + type(uri).__name__ + ')'
    try:
        parsed = urlsplit(uri)
        host = parsed.hostname or ''
    except ValueError:
        return 'unparseable'
    # ascii() quotes and escapes control and non-ASCII characters, so one refused URI is always one log line.
    return 'scheme=%s host=%s path=%s' % (ascii(parsed.scheme[:40]), ascii(host[:255]), ascii(parsed.path[:300]))


def client_for(conn, request, params):
    """RFC 6749 client authentication, including public clients; no second authentication method."""
    client_id, secret = params.get('client_id'), params.get('client_secret')
    method = 'client_secret_post' if secret is not None else 'none'
    authorization = request.headers.get('authorization')
    if authorization is not None:
        if secret is not None or not authorization.lower().startswith('basic '):
            raise OAuthError('invalid_client', 401)
        try:
            basic = base64.b64decode(authorization[6:], validate=True).decode('utf-8').split(':', 1)
            if len(basic) != 2:
                raise ValueError
            basic_id, secret = (unquote(x) for x in basic)
        except (ValueError, UnicodeError):
            raise OAuthError('invalid_client', 401) from None
        if client_id is not None and client_id != basic_id:
            raise OAuthError('invalid_client', 401)
        client_id, method = basic_id, 'client_secret_basic'
    client = one(conn, 'SELECT * FROM oauth_client WHERE id = ?', (client_id,))
    if client is None or client['auth_method'] != method:
        raise OAuthError('invalid_client', 401)
    if method != 'none' and not hmac.compare_digest(client['secret_hash'], tokens.hash_token(secret)):
        raise OAuthError('invalid_client', 401)
    return client


def browser_request(conn, request, params, now):
    raw, browser = params.get('transaction'), request.cookies.get(COOKIE)
    if not tokens.well_formed(raw) or not tokens.well_formed(browser):
        raise OAuthError()
    pending = one(conn, 'SELECT * FROM oauth_request WHERE request_hash = ? AND expires_at > ?',
                  (tokens.hash_token(raw), now))
    if pending is None or not hmac.compare_digest(pending['browser_hash'], tokens.hash_token(browser)):
        raise OAuthError()
    return pending


def callback(pending, **values):
    pairs = list(values.items())
    if pending['state'] is not None:
        pairs.append(('state', pending['state']))
    uri = pending['redirect_uri']
    separator = '&' if '?' in uri else '?'
    return RedirectResponse(uri + separator + urlencode(pairs), status_code=303, headers=NO_STORE)


def page(body):
    return HTMLResponse('<!doctype html><html lang="en"><meta charset="utf-8">'
                        '<meta name="viewport" content="width=device-width, initial-scale=1">'
                        '<title>Recap · Connect Claude</title><style>'
                        'body{font:18px system-ui;max-width:30rem;margin:8vh auto;padding:1.5rem;line-height:1.5}'
                        'code{overflow-wrap:anywhere}'
                        'button{font:inherit;padding:.6rem 1rem;margin:.5rem .5rem 0 0;cursor:pointer}'
                        '</style><main><h1>Recap</h1>' + body + '</main></html>',
                        headers={**NO_STORE, 'Referrer-Policy': 'no-referrer', 'X-Frame-Options': 'DENY'})


def consent_page(raw):
    return page('<h2>Allow Claude to read and change your Recap</h2>'
                '<p>Signed in with the Apple Account you use in Recap.</p>'
                '<p>Claude will have full read and write access. You can revoke this connection in Recap.</p>'
                '<form method="post" action="/oauth/authorize">'
                '<input type="hidden" name="transaction" value="' + escape(raw, quote=True) + '">'
                '<button name="action" value="allow">Allow</button>'
                '<button name="action" value="deny">Deny</button></form>')


def signin_page(config, raw, nonce):
    # JSON encoded then HTML-sensitive characters escaped: this is script data, never executable request text.
    options = json.dumps({'clientId': config.apple_web_services_id, 'redirectURI': origin(config) + '/oauth/apple/callback',
                          'state': raw, 'nonce': apple.nonce_claim_for(nonce), 'usePopup': True}).replace('<', '\\u003c')
    body = ('<h2>Connect Claude</h2><p>Sign in with the Apple Account you already use in Recap.</p>'
            '<button id="apple-signin" type="button">Sign in with Apple</button><p id="status" role="status"></p>'
            '<form id="signin" method="post" action="/oauth/authorize">'
            '<input type="hidden" name="action" value="signin">'
            '<input type="hidden" name="transaction" value="' + escape(raw, quote=True) + '">'
            '<input type="hidden" name="nonce" value="' + escape(nonce, quote=True) + '">'
            '<input type="hidden" name="identityToken"><input type="hidden" name="appleState"></form>'
            '<script src="' + APPLE_JS_URL + '"></script>'
            '<script>AppleID.auth.init(' + options + ');'
            'document.getElementById("apple-signin").onclick=async()=>{try{'
            'const r=await AppleID.auth.signIn();const f=document.getElementById("signin");'
            'f.elements.identityToken.value=r.authorization.id_token;'
            'f.elements.appleState.value=r.authorization.state;f.submit();'
            '}catch(e){document.getElementById("status").textContent="Sign-in did not finish. Please try again."}};'
            '</script>')
    return page(body)


def issue_tokens(conn, grant, client, ctx):
    access, refresh = tokens.new_token(), tokens.new_token()
    issued = [(access, 'access', ctx.config.oauth_access_ms)]
    if 'refresh_token' in json.loads(client['grant_types']):
        issued.append((refresh, 'refresh', ctx.config.oauth_refresh_ms))
    for raw, kind, lifetime in issued:
        conn.execute('INSERT INTO oauth_token(token_hash, account_id, connection_id, kind, expires_at) '
                     'VALUES (?, ?, ?, ?, ?)',
                     (tokens.hash_token(raw), grant['account_id'], grant['id'], kind, ctx.now() + lifetime))
    answer = {'access_token': access, 'token_type': 'Bearer', 'expires_in': ctx.config.oauth_access_ms // 1000,
              'scope': grant['scope']}
    if len(issued) == 2:
        answer['refresh_token'] = refresh
    return answer


def register(app, ctx):
    issuer, audience = origin(ctx.config), resource(ctx.config)
    apple_limiter = anyio.CapacityLimiter(ctx.config.apple_threads)

    @app.exception_handler(OAuthError)
    async def oauth_error(_request, failure):
        headers = dict(NO_STORE)
        if failure.status == 401:
            headers['WWW-Authenticate'] = 'Basic realm="Recap OAuth"'
        return JSONResponse(failure.body(), status_code=failure.status, headers=headers)

    @app.get('/.well-known/oauth-protected-resource')
    @app.get('/.well-known/oauth-protected-resource/mcp')
    async def protected_resource():
        return {'resource': audience, 'authorization_servers': [issuer], 'scopes_supported': [SCOPE],
                'bearer_methods_supported': ['header'], 'resource_name': 'Recap'}

    @app.get('/.well-known/oauth-authorization-server')
    async def authorization_server():
        return {'issuer': issuer, 'authorization_endpoint': issuer + '/oauth/authorize',
                'token_endpoint': issuer + '/oauth/token', 'registration_endpoint': issuer + '/oauth/register',
                'revocation_endpoint': issuer + '/oauth/revoke', 'scopes_supported': [SCOPE],
                'response_types_supported': ['code'], 'response_modes_supported': ['query'],
                'grant_types_supported': ['authorization_code', 'refresh_token'],
                'token_endpoint_auth_methods_supported': ['none', 'client_secret_post', 'client_secret_basic'],
                'revocation_endpoint_auth_methods_supported': ['none', 'client_secret_post', 'client_secret_basic'],
                'code_challenge_methods_supported': ['S256']}

    @app.post('/oauth/register')
    async def registration(request: Request):
        try:
            data = apple.strict_json(await request.body())
        except (ValueError, RecursionError):
            raise OAuthError('invalid_client_metadata') from None
        if not isinstance(data, dict):
            raise OAuthError('invalid_client_metadata')
        redirects = data.get('redirect_uris')
        if not isinstance(redirects, list) or not 1 <= len(redirects) <= 20:
            LOG.warning('oauth register: refused redirect_uris: %s', 'missing' if redirects is None else
                        f'{len(redirects)} given' if isinstance(redirects, list) else type(redirects).__name__)
            raise OAuthError('invalid_redirect_uri')
        refused = [uri for uri in redirects if not redirect_allowed(uri)]
        if refused:
            LOG.warning('oauth register: refused redirect %s (%d of %d refused)',
                        redirect_summary(refused[0]), len(refused), len(redirects))
            raise OAuthError('invalid_redirect_uri')
        method = data.get('token_endpoint_auth_method', 'client_secret_basic')
        grants = data.get('grant_types', ['authorization_code'])
        name = data.get('client_name', 'Claude')
        if (method not in ('none', 'client_secret_post', 'client_secret_basic')
                or not isinstance(grants, list) or 'authorization_code' not in grants
                or any(g not in ('authorization_code', 'refresh_token') for g in grants)
                or data.get('response_types', ['code']) != ['code']
                or not isinstance(name, str) or not 1 <= len(name) <= 100
                or data.get('scope', SCOPE) != SCOPE):
            raise OAuthError('invalid_client_metadata')
        client_id, secret = tokens.new_token(), tokens.new_token() if method != 'none' else None

        def work(conn):
            now = ctx.now()
            # DCR clients that never reached authorization are disposable. Bound this public table
            # independently of account deletion and refuse writes when disk headroom is exhausted.
            conn.execute('DELETE FROM oauth_client WHERE created_at < ? '
                         'AND NOT EXISTS (SELECT 1 FROM oauth_request WHERE client_id = oauth_client.id) '
                         'AND NOT EXISTS (SELECT 1 FROM oauth_connection WHERE client_id = oauth_client.id)',
                         (now - 24 * 60 * MINUTE_MS,))
            if conn.execute('SELECT count(*) FROM oauth_client').fetchone()[0] >= 10_000:
                raise OAuthError('temporarily_unavailable', 503)
            source = request.client.host if request.client else ''
            passkeys._rate(conn, 'oauth-registration', source, ctx.passkey_rate_key,
                           100, 24 * 60 * MINUTE_MS, now)
            ctx.capacity.check()
            conn.execute('INSERT INTO oauth_client VALUES (?, ?, ?, ?, ?, ?, ?)',
                         (client_id, json.dumps(redirects), name, json.dumps(grants), method,
                          tokens.hash_token(secret) if secret else None, now))
        await run_in_threadpool(ctx.run, work)
        answer = {'client_id': client_id, 'client_id_issued_at': ctx.now() // 1000, 'client_name': name,
                  'redirect_uris': redirects, 'grant_types': grants, 'response_types': ['code'],
                  'token_endpoint_auth_method': method, 'scope': SCOPE}
        if secret:
            answer.update(client_secret=secret, client_secret_expires_at=0)
        return JSONResponse(answer, status_code=201, headers=NO_STORE)

    @app.get('/oauth/authorize')
    async def authorize(request: Request):
        params = unique_pairs(request.query_params.multi_items())
        if not ctx.config.apple_web_services_id:
            return JSONResponse({'error': 'temporarily_unavailable'}, status_code=503, headers=NO_STORE)
        raw, nonce, browser = tokens.new_token(), tokens.new_token(), tokens.new_token()

        def work(conn):
            client = one(conn, 'SELECT * FROM oauth_client WHERE id = ?', (params.get('client_id'),))
            if client is None:
                raise OAuthError('invalid_client')
            if params.get('redirect_uri') not in json.loads(client['redirect_uris']):
                raise OAuthError('invalid_request')  # Never redirect to an unregistered address.
            if params.get('response_type') != 'code':
                raise OAuthError('unsupported_response_type')
            if params.get('code_challenge_method') != 'S256' or not tokens.well_formed(params.get('code_challenge')):
                raise OAuthError()
            if params.get('resource') != audience:
                raise OAuthError('invalid_target')
            if params.get('scope', SCOPE) != SCOPE:
                raise OAuthError('invalid_scope')
            conn.execute('DELETE FROM oauth_request WHERE expires_at <= ?', (ctx.now(),))
            conn.execute('INSERT INTO oauth_request(request_hash, browser_hash, nonce_hash, client_id, redirect_uri, '
                         'state, challenge, resource, scope, expires_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
                         (tokens.hash_token(raw), tokens.hash_token(browser), tokens.hash_token(nonce), client['id'],
                          params['redirect_uri'], params.get('state'), params['code_challenge'], audience, SCOPE,
                          ctx.now() + REQUEST_MS))
        await run_in_threadpool(ctx.run, work)
        response = signin_page(ctx.config, raw, nonce)
        response.set_cookie(COOKIE, browser, max_age=REQUEST_MS // 1000, httponly=True,
                            secure=issuer.startswith('https:'), samesite='lax', path='/oauth')
        return response

    @app.post('/oauth/authorize')
    async def consent(request: Request):
        params = await form(request)
        action = params.get('action')
        if action not in ('signin', 'allow', 'deny'):
            raise OAuthError()
        pending = await run_in_threadpool(ctx.run, lambda conn: browser_request(conn, request, params, ctx.now()))
        if action == 'signin':
            nonce = params.get('nonce')
            if (pending['account_id'] is not None or not tokens.well_formed(nonce)
                    or tokens.hash_token(nonce) != pending['nonce_hash']
                    or params.get('appleState') != params['transaction']):
                raise OAuthError()
            try:
                identity = await anyio.to_thread.run_sync(
                    lambda: apple.verify_identity_token(params.get('identityToken'), nonce, keys=ctx.apple_keys,
                        audience=ctx.config.apple_web_services_id, now_ms=ctx.now(), config=ctx.config),
                    limiter=apple_limiter)
            except apple.Refused:
                raise apple_refused() from None
            except apple.AppleUnavailable:
                raise apple_unavailable() from None

            def signed_in(conn):
                current = browser_request(conn, request, params, ctx.now())
                if current['account_id'] is not None:
                    raise OAuthError()
                owner = one(conn, 'SELECT account_id FROM apple_identity WHERE sub = ? AND revoked_at IS NULL',
                            (identity.sub,))
                if owner is None:
                    raise Failure(403, 'recap-account-required', message='Open Recap on your iPhone and sign in first.')
                conn.execute('UPDATE oauth_request SET account_id = ? WHERE request_hash = ?',
                             (owner['account_id'], current['request_hash']))
                return owner['account_id']
            await run_in_threadpool(ctx.run, signed_in)
            return consent_page(params['transaction'])

        def decide(conn):
            current = browser_request(conn, request, params, ctx.now())
            if action == 'allow' and current['account_id'] is None:
                raise OAuthError('access_denied')
            conn.execute('DELETE FROM oauth_request WHERE request_hash = ?', (current['request_hash'],))
            if action == 'deny':
                return callback(current, error='access_denied')
            connection_id, code = str(uuid.uuid4()), tokens.new_token()
            conn.execute('INSERT INTO oauth_connection(id, account_id, client_id, scope, resource, created_at, '
                         'last_used_at) VALUES (?, ?, ?, ?, ?, ?, ?)',
                         (connection_id, current['account_id'], current['client_id'], current['scope'],
                          current['resource'], ctx.now(), ctx.now()))
            conn.execute('INSERT INTO oauth_code(code_hash, account_id, connection_id, redirect_uri, challenge, expires_at) '
                         'VALUES (?, ?, ?, ?, ?, ?)',
                         (tokens.hash_token(code), current['account_id'], connection_id, current['redirect_uri'],
                          current['challenge'], ctx.now() + CODE_MS))
            return callback(current, code=code)
        return await run_in_threadpool(ctx.run, decide)

    @app.get('/oauth/apple/callback')
    async def apple_callback():
        # Sign in with Apple JS uses web_message (popup); its result is posted by the opener to /oauth/authorize.
        return page('<p>Return to the Recap sign-in window to finish connecting Claude.</p>')

    @app.post('/oauth/token')
    async def token(request: Request):
        params = await form(request)

        def work(conn):
            client = client_for(conn, request, params)
            if params.get('resource') != audience:
                raise OAuthError('invalid_target')
            kind = params.get('grant_type')
            if kind not in json.loads(client['grant_types']):
                raise OAuthError('unauthorized_client' if kind in ('authorization_code', 'refresh_token')
                                 else 'unsupported_grant_type')
            if kind == 'authorization_code':
                code = one(conn, 'SELECT * FROM oauth_code WHERE code_hash = ?',
                           (tokens.hash_token(params.get('code', '')),))
                if code is None:
                    raise OAuthError('invalid_grant')
                grant = one(conn, 'SELECT * FROM oauth_connection WHERE id = ?', (code['connection_id'],))
                if code['consumed_at'] is not None:
                    conn.execute('UPDATE oauth_connection SET revoked_at = coalesce(revoked_at, ?) WHERE id = ?',
                                 (ctx.now(), grant['id']))
                    raise OAuthError('invalid_grant')  # Context.run commits the replay's revocation.
                if code['expires_at'] <= ctx.now():
                    raise OAuthError('invalid_grant')
                verifier = params.get('code_verifier', '')
                challenge = base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).rstrip(b'=').decode()
                if (grant['client_id'] != client['id'] or grant['revoked_at'] is not None
                        or params.get('redirect_uri') != code['redirect_uri'] or not VERIFIER.fullmatch(verifier)
                        or not hmac.compare_digest(challenge, code['challenge'])):
                    raise OAuthError('invalid_grant')
                conn.execute('UPDATE oauth_code SET consumed_at = ? WHERE code_hash = ?',
                             (ctx.now(), code['code_hash']))
            elif kind == 'refresh_token':
                old = one(conn, 'SELECT * FROM oauth_token WHERE token_hash = ? AND kind = \'refresh\'',
                          (tokens.hash_token(params.get('refresh_token', '')),))
                if old is None:
                    raise OAuthError('invalid_grant')
                grant = one(conn, 'SELECT * FROM oauth_connection WHERE id = ?', (old['connection_id'],))
                if grant['client_id'] != client['id'] or grant['revoked_at'] is not None or old['expires_at'] <= ctx.now():
                    raise OAuthError('invalid_grant')
                if old['consumed_at'] is not None:
                    conn.execute('UPDATE oauth_connection SET revoked_at = ? WHERE id = ?', (ctx.now(), grant['id']))
                    raise OAuthError('invalid_grant')  # Context.run commits the replay's revocation.
                if params.get('scope', grant['scope']) != grant['scope']:
                    raise OAuthError('invalid_scope')
                conn.execute('UPDATE oauth_token SET consumed_at = ? WHERE token_hash = ?', (ctx.now(), old['token_hash']))
            else:
                raise OAuthError('unsupported_grant_type')
            if grant['resource'] != audience:
                raise OAuthError('invalid_target')
            return issue_tokens(conn, grant, client, ctx)
        return JSONResponse(await run_in_threadpool(ctx.run, work), headers=NO_STORE)

    @app.post('/oauth/revoke')
    async def revoke(request: Request):
        params = await form(request)
        if not params.get('token'):
            raise OAuthError()

        def work(conn):
            client = client_for(conn, request, params)
            conn.execute('UPDATE oauth_connection SET revoked_at = coalesce(revoked_at, ?) WHERE client_id = ? AND '
                         'id IN (SELECT connection_id FROM oauth_token WHERE token_hash = ?)',
                         (ctx.now(), client['id'], tokens.hash_token(params.get('token', ''))))
        await run_in_threadpool(ctx.run, work)
        return Response(status_code=200, headers=NO_STORE)

    @app.get('/v1/me/connections')
    async def connections(request: Request):
        header = sessions_header(request)

        def work(conn):
            _, account_id = ctx.authenticate(conn, header)
            rows = conn.execute('SELECT g.id, c.name, g.scope, g.created_at, g.last_used_at FROM oauth_connection g '
                                'JOIN oauth_client c ON c.id = g.client_id WHERE g.account_id = ? '
                                'AND g.revoked_at IS NULL ORDER BY g.created_at DESC, g.id', (account_id,)).fetchall()
            return {'connections': [{'id': i, 'clientName': n, 'scope': s, 'createdAt': c, 'lastUsedAt': u}
                                    for i, n, s, c, u in rows]}
        return await run_in_threadpool(ctx.run, work)

    @app.delete('/v1/me/connections/{connection_id}')
    async def disconnect(request: Request):
        header = sessions_header(request)

        def work(conn):
            session_id, account_id = ctx.authenticate(conn, header)
            sessions.require_fresh_proof(conn, session_id, now_ms=ctx.now())
            row = one(conn, 'SELECT id FROM oauth_connection WHERE id = ? AND account_id = ?',
                      (request.path_params['connection_id'], account_id))
            if row is None:
                raise not_found()
            conn.execute('UPDATE oauth_connection SET revoked_at = coalesce(revoked_at, ?) WHERE id = ?',
                         (ctx.now(), row['id']))
        await run_in_threadpool(ctx.run, work)
        return Response(status_code=204)
