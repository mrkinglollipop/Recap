"""Best-effort silent APNs wakeups. The durable feed remains available when push is absent or fails."""
import base64
import json
import logging
import threading

import httpx
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.hazmat.primitives.asymmetric.utils import decode_dss_signature

from . import db

LOG = logging.getLogger(__name__)


def _base64(raw):
    return base64.urlsafe_b64encode(raw).rstrip(b'=').decode('ascii')


class APNs:
    def __init__(self, config, clock, *, transport=None):
        self.config, self.clock, self.transport = config, clock, transport
        self._jwt, self._issued = None, 0
        self._lock = threading.Lock()

    def provider_token(self):
        # Apple permits reuse for an hour and discourages rotating more than once per 20 minutes.
        now = self.clock.now_ms() // 1000
        with self._lock:
            if self._jwt is not None and 0 <= now - self._issued < 3000:
                return self._jwt
            header = _base64(json.dumps({'alg': 'ES256', 'kid': self.config.apns_key_id}).encode())
            claims = _base64(json.dumps({'iss': self.config.apns_team_id, 'iat': now}).encode())
            message = (header + '.' + claims).encode('ascii')
            key = serialization.load_pem_private_key(self.config.apns_key_file.read_bytes(), password=None)
            if not isinstance(key, ec.EllipticCurvePrivateKey) or not isinstance(key.curve, ec.SECP256R1):
                raise ValueError('APNs requires an ES256 key')
            r, s = decode_dss_signature(key.sign(message, ec.ECDSA(hashes.SHA256())))
            self._jwt = message.decode('ascii') + '.' + _base64(r.to_bytes(32, 'big') + s.to_bytes(32, 'big'))
            self._issued = now
            return self._jwt

    def __call__(self, account_id):
        config = self.config
        if not all((config.apns_key_file, config.apns_key_id, config.apns_team_id, config.apns_topic)):
            return
        conn = db.connect(config.database_path)
        try:
            # A stored token belongs to a session. A writer claim never wakes the previous writer.
            row = conn.execute('SELECT p.token, p.environment FROM device_push_token p '
                               'JOIN writer w ON w.account_id = p.account_id AND w.session_id = p.session_id '
                               'JOIN session s ON s.account_id = p.account_id AND s.id = p.session_id '
                               'WHERE p.account_id = ? AND s.ended_at IS NULL', (account_id,)).fetchone()
        finally:
            conn.close()
        if row is None:
            return
        token, environment = row
        origin = config.apns_sandbox_origin if environment == 'sandbox' else config.apns_origin
        with httpx.Client(http2=True, timeout=5.0, transport=self.transport) as client:
            response = client.post(origin + '/3/device/' + token,
                                   headers={'authorization': 'bearer ' + self.provider_token(),
                                            'apns-topic': config.apns_topic, 'apns-push-type': 'background',
                                            'apns-priority': '5', 'apns-collapse-id': 'recap-feed'},
                                   json={'aps': {'content-available': 1}})
        response.raise_for_status()


async def notify(ctx, account_id):
    from starlette.concurrency import run_in_threadpool
    try:
        await run_in_threadpool(ctx.push_notify, account_id)
    except Exception as error:
        # Never turn a committed addition into an apparent failure (a caller might retry it).
        LOG.warning('push failed: %s', type(error).__name__)
