"""Settings from the environment. Names appear here and in `__main__`; values are never logged.

Every size is in binary units (KiB, MiB, GiB), so a phone that counts in decimal never goes over a cap it was told in
decimal. The caps, quota, free-disk floor and lock durations are named defaults (accounts-addendum.md, section 14).
SV4 supplies the addendum's relying-party default.

Apple's issuer, key-set, token and revoke addresses live here. Tests change them through Config; production cannot
redirect them through environment settings.
"""
import os
import re
from dataclasses import dataclass, field
from pathlib import Path

HOSTED_REASONING_EFFORTS = ('none', 'low', 'medium', 'high', 'xhigh', 'max')
HOSTED_PROVIDER_SLUG = re.compile(r'[a-z0-9][a-z0-9._-]*(?:/[a-z0-9][a-z0-9._-]*){0,4}')
HOSTED_PROVIDERS_MAX = 16

KIB = 1024
MIB = 1024 * KIB
GIB = 1024 * MIB
SECOND_MS = 1000
MINUTE_MS = 60 * SECOND_MS
HOUR_MS = 3600 * SECOND_MS
DAY_MS = 24 * HOUR_MS

DEFAULT_HOST = '127.0.0.1'
DEFAULT_PORT = 8850
DATABASE_NAME = 'recap-server.sqlite'
OBJECTS_NAME = 'objects'
PROCESSING_NAME = 'processing'
QUARANTINE_NAME = 'quarantine'  # Beside objects/, so on the same file system (R132).

# Exact live endpoints in the phone's ProcessingWire. The phone still selects the route.
FIRST_RECAP_ENDPOINTS = {
    'anthropic': 'https://api.anthropic.com/v1/messages',
    'openai': 'https://api.openai.com/v1/responses',
    'google': 'https://generativelanguage.googleapis.com/v1beta/openai/chat/completions',
    'xai': 'https://api.x.ai/v1/responses',
    'openrouter': 'https://openrouter.ai/api/v1/chat/completions',
}
ANTHROPIC_BATCH_CREATE = 'https://api.anthropic.com/v1/messages/batches'

# The caps per kind (addendum 4.2), the quota (1.2) and the floor (4.2).
JOURNAL_CAP = 1 * MIB
META_CAP = 64 * KIB
SNAPSHOT_CAP = 2 * GIB
ACCOUNT_QUOTA = 20 * GIB
DISK_FLOOR = 15 * GIB
# What one object costs against the quota. A file holds whole filesystem blocks and an
# inode, and its row costs index and table space, so each object is charged its size rounded up to whole blocks
# (at least one) plus a fixed overhead. Charging logical bytes would let a writer token fill the disk and the inodes
# with empty journal objects, which can never be deleted (SV1 fix 1).
BLOCK_BYTES = 4096
OBJECT_OVERHEAD_BYTES = 1024
MAX_OBJECTS_PER_ACCOUNT = 2_000_000  # Tens of journal objects a day is about 10,000 a year.
INODE_FLOOR = 100_000  # Free inodes below this read as disk-low, like the byte floor.
# The smallest sealed RCA1 object: the 16-byte header and one chunk of a 12-byte nonce, no ciphertext and a 16-byte
# tag (accounts-and-archive.md 2.4; Core/Archive/ArchiveCrypto.swift, RCA1Header and sealedSize: a 0-byte plaintext
# still has one chunk). The two plaintext kinds, meta/profile.rcp and meta/keycheck-*.rcp, are JSON of about 119 bytes.
MIN_OBJECT_BYTES = 16 + 12 + 16
# Lock durations (addendum 4.4). "Deletable after" means now >= stored_at + duration.
ANCHOR_LOCK_MS = 35 * DAY_MS
INTERIM_LOCK_MS = 48 * HOUR_MS

# How the body of an object PUT is read.
FLOOR_RECHECK_BYTES = 64 * MIB  # The free-disk floor is checked again after every this many bytes.
BODY_IDLE_SECONDS = 60.0  # A read that waits this long for the next piece answers 408 too-slow.
PUTS_PER_ACCOUNT = 4  # Object PUTs in flight for one account (one worker, addendum 4.1).
# A refused body is read and dropped for at most this long or this much, so the phone hears why.
DISCARD_SECONDS = 5.0
DISCARD_BYTES = 2 * MIB

# Every route but an object PUT: buffer the whole body within these limits.
SMALL_BODY = 4 * KIB
SMALL_BODY_SECONDS = 30.0

KEY_SUPERSEDE_MS = 10 * MINUTE_MS
EVENTS_MAX = 50

BUSY_TIMEOUT_MS = 5000  # SQLite waits this long for the write lock, then the answer is 503 busy.
SHUTDOWN_DRAIN_SECONDS = 30.0  # At shutdown, how long the supervisor waits for cleanups of cancelled PUTs.

# Sign in with Apple (addendum 3.1, SV2). Apple's issuer, exactly, and where its signing keys are published.
APPLE_ISSUER = 'https://appleid.apple.com'
APPLE_JWKS_URL = 'https://appleid.apple.com/auth/keys'
APPLE_JS_URL = 'https://appleid.cdn-apple.com/appleauth/static/jsapi/appleid/1/en_US/appleid.auth.js'
APNS_ORIGIN = 'https://api.push.apple.com'
APNS_SANDBOX_ORIGIN = 'https://api.sandbox.push.apple.com'
CLAUDE_ORIGINS = ('https://claude.ai', 'https://claude.com')
# Grok Bot (Cursor) connector: the exact OAuth callbacks Cursor tells MCP servers to allow, and the web origin its
# agents use. Exact URIs, never all of cursor.com: any allowed callback is one a self-registered client can name.
CURSOR_OAUTH_REDIRECTS = ('https://www.cursor.com/agents/mcp/oauth/callback', 'cursor://anysphere.cursor-mcp/oauth/callback')
CURSOR_ORIGINS = ('https://www.cursor.com',)
# 3.1 step 4: the token's `aud` is the bundle id, which is also the `client_id`. Not a domain and not a secret.
APPLE_AUDIENCE = 'com.example.recap'
APPLE_NONCE_MS = 10 * MINUTE_MS  # 3.1: a nonce lives 10 minutes, and is dead at exactly 10.
# Live sign-in nonces at most. Bounds the disk an unauthenticated route can fill (about 15 MB of rows). Not a rate
# limit: a flood that reaches it blocks new sign-ins until its nonces expire. An addition to the addendum.
APPLE_NONCE_MAX = 100_000
APPLE_TOKEN_MAX_AGE_MS = 10 * MINUTE_MS  # 3.1 step 5: `iat` no more than 10 minutes in the past.
APPLE_CLOCK_SKEW_MS = 60 * SECOND_MS  # `iat` at most this far in the future. An addition to the addendum.
APPLE_JWKS_MAX_AGE_MS = DAY_MS  # A cached key set older than this is fetched again before use. An addition.
APPLE_JWKS_REFETCH_MS = 60 * SECOND_MS  # No fetch of any kind this soon after the last attempt. An addition.
APPLE_JWKS_MAX_BYTES = 64 * KIB  # Decoded bytes of the key set, at most.
APPLE_FETCH_SECONDS = 5.0  # The key-set fetch's total deadline.
# Worker threads that Apple verification may hold at once, so sign-ins stuck behind a slow fetch never take the threads
# that existing sessions need. An addition to the addendum.
APPLE_THREADS = 8
MIRROR_QUOTA_BYTES = 100 * MIB
MIRROR_QUOTA_ROWS = 250_000
MIRROR_SNAPSHOT_BYTES = 64 * MIB
FEED_QUOTA_BYTES = 10 * MIB
FEED_QUOTA_ROWS = 1_000
FEED_RETENTION_MS = 30 * DAY_MS


@dataclass(frozen=True)
class Config:
    data_dir: Path = field(repr=False)
    host: str = DEFAULT_HOST
    port: int = DEFAULT_PORT
    journal_cap: int = JOURNAL_CAP
    meta_cap: int = META_CAP
    snapshot_cap: int = SNAPSHOT_CAP
    account_quota: int = ACCOUNT_QUOTA
    disk_floor: int = DISK_FLOOR
    inode_floor: int = INODE_FLOOR
    block_bytes: int = BLOCK_BYTES
    object_overhead_bytes: int = OBJECT_OVERHEAD_BYTES
    max_objects: int = MAX_OBJECTS_PER_ACCOUNT
    min_object_bytes: int = MIN_OBJECT_BYTES
    anchor_lock_ms: int = ANCHOR_LOCK_MS
    interim_lock_ms: int = INTERIM_LOCK_MS
    floor_recheck_bytes: int = FLOOR_RECHECK_BYTES
    body_idle_seconds: float = BODY_IDLE_SECONDS
    puts_per_account: int = PUTS_PER_ACCOUNT
    discard_seconds: float = DISCARD_SECONDS
    discard_bytes: int = DISCARD_BYTES
    small_body: int = SMALL_BODY
    small_body_seconds: float = SMALL_BODY_SECONDS
    key_supersede_ms: int = KEY_SUPERSEDE_MS
    events_max: int = EVENTS_MAX
    busy_timeout_ms: int = BUSY_TIMEOUT_MS
    shutdown_drain_seconds: float = SHUTDOWN_DRAIN_SECONDS
    apple_issuer: str = APPLE_ISSUER
    apple_jwks_url: str = APPLE_JWKS_URL
    apple_audience: str = APPLE_AUDIENCE
    new_apple_accounts: bool = True
    hosted_enabled: bool = False
    hosted_audio_limit_ms: int = 60 * HOUR_MS
    hosted_audio_microusd_per_hour: int = 0  # Upper-bound cloud ASR cost; required before cloud audio.
    hosted_recap_limit: int = 300
    hosted_ask_limit: int = 300
    hosted_summary_limit: int = 400
    hosted_membership_days: int = 0  # 0 means no end; otherwise counted from each enrollment.
    hosted_budget_microusd: int = 0
    hosted_concurrency: int = 3
    hosted_job_body_bytes: int = 1_000_000  # Default reverse-proxy limit for /v1/*.
    hosted_endpoint: str = ''
    hosted_model: str = ''
    hosted_providers: tuple[str, ...] = ()  # Ordered OpenRouter endpoint slugs; required for OpenRouter.
    hosted_key_file: Path | None = field(default=None, repr=False)
    # Microusd per million tokens used for the spend hold. For OpenRouter, set both to the dearest
    # allowed host's rates (actual cost settles from the provider's reported usage.cost).
    hosted_input_per_million: int | None = None
    hosted_output_per_million: int | None = None
    hosted_recap_reasoning_effort: str = 'high'
    hosted_summary_reasoning_effort: str = 'low'
    hosted_ask_reasoning_effort: str = 'low'
    apple_nonce_ms: int = APPLE_NONCE_MS
    apple_nonce_max: int = APPLE_NONCE_MAX
    apple_token_max_age_ms: int = APPLE_TOKEN_MAX_AGE_MS
    apple_clock_skew_ms: int = APPLE_CLOCK_SKEW_MS
    apple_jwks_max_age_ms: int = APPLE_JWKS_MAX_AGE_MS
    apple_jwks_refetch_ms: int = APPLE_JWKS_REFETCH_MS
    apple_jwks_max_bytes: int = APPLE_JWKS_MAX_BYTES
    apple_fetch_seconds: float = APPLE_FETCH_SECONDS
    apple_threads: int = APPLE_THREADS
    # MCP2a: public origin, never inferred from a request's Host or forwarded headers.
    oauth_issuer: str = 'http://localhost:8850'
    public_url: str = ''
    apple_web_services_id: str = ''
    oauth_access_ms: int = 15 * MINUTE_MS
    oauth_refresh_ms: int = 90 * DAY_MS
    mirror_key_file: Path | None = field(default=None, repr=False)
    mirror_key_legacy_file: Path | None = field(default=None, repr=False)
    mirror_body: int = JOURNAL_CAP
    mirror_quota_bytes: int = MIRROR_QUOTA_BYTES
    mirror_quota_rows: int = MIRROR_QUOTA_ROWS
    mirror_snapshot_bytes: int = MIRROR_SNAPSHOT_BYTES
    # Optional local inference socket. An unset socket leaves keyword retrieval available by itself.
    granite_socket: Path | None = field(default=None, repr=False)
    feed_quota_bytes: int = FEED_QUOTA_BYTES
    feed_quota_rows: int = FEED_QUOTA_ROWS
    feed_retention_ms: int = FEED_RETENTION_MS
    apns_key_file: Path | None = field(default=None, repr=False)
    apns_key_id: str = ''
    apns_team_id: str = ''
    apns_topic: str = ''
    apns_origin: str = APNS_ORIGIN
    apns_sandbox_origin: str = APNS_SANDBOX_ORIGIN
    # Cloud processing (contract 5.2): the master key that wraps every account's processing data key. It lives in the
    # read-only secrets mount, never under data_dir (processing/keys.py refuses that), and the server never creates it.
    # Unset or missing: the server starts and reports processing unavailable.
    processing_master_key_file: Path | None = field(default=None, repr=False)
    # Server first recaps are on for these accounts (comma-separated IDs, or `*` for every account; unset is off).
    # Only the current writer for each account can send. After a phone switch, the new writer can send without a
    # configuration change. first_recap_pilot_session (RECAP_FIRST_RECAP_PILOT_SESSION) is read but ignored.
    first_recap_pilot_account: str | None = None
    first_recap_pilot_session: str | None = None
    first_recap_dispatch_enabled: bool = False
    # RECAP_MIRROR_ACCOUNT_KEYS (default off): new mirror values are
    # sealed with each account's processing data key and existing rows are rewrapped. Off: new mirror values keep the
    # shared mirror.key and nothing is rewrapped, so the release before stage 1 can still read every row and a rollback
    # stays possible. Reads try the account key first and the shared key second either way. Processing (its own
    # tables) uses the master key whatever this says.
    mirror_account_keys: bool = False

    @property
    def mirror_key_path(self) -> Path:
        """Where the mirror key belongs: the read-only secrets mount in production (stage 0.2), else the data dir."""
        return Path(self.mirror_key_file) if self.mirror_key_file is not None else self.mirror_key_legacy_path

    @property
    def mirror_key_legacy_path(self) -> Path:
        """The key's old place on the data volume, read only when mirror_key_path is absent (mirror.ensure_key)."""
        return (Path(self.mirror_key_legacy_file) if self.mirror_key_legacy_file is not None
                else Path(self.data_dir) / 'mirror.key')

    passkey_rp_id: str = 'localhost'
    apple_team_id: str = ''
    apple_key_id: str = ''
    apple_private_key_file: Path | None = field(default=None, repr=False)
    server_keys_file: Path | None = field(default=None, repr=False)
    apple_token_url: str = 'https://appleid.apple.com/auth/token'
    apple_revoke_url: str = 'https://appleid.apple.com/auth/revoke'
    maintenance_seconds: float = 60.0
    # How often the API sends the processing-done wakes the worker recorded (processing/wake.py).
    wake_seconds: float = 5.0

    @property
    def database_path(self) -> Path:
        return Path(self.data_dir) / DATABASE_NAME

    @property
    def processing_dir(self) -> Path:
        """processing/<account_id>/{incoming,audio,voices}/ (contract 5.1). Not in the nightly backup."""
        return Path(self.data_dir) / PROCESSING_NAME

    @property
    def objects_dir(self) -> Path:
        return Path(self.data_dir) / OBJECTS_NAME

    @property
    def quarantine_dir(self) -> Path:
        return Path(self.data_dir) / QUARANTINE_NAME

    def footprint(self, size: int) -> int:
        """What one object of `size` bytes is charged against the quota (objects.py uses the same sum in SQL)."""
        blocks = max(1, -(-size // self.block_bytes))
        return blocks * self.block_bytes + self.object_overhead_bytes

    def cap_for(self, kind: str) -> int:
        return {'journal': self.journal_cap, 'meta': self.meta_cap, 'db': self.snapshot_cap}[kind]

    @classmethod
    def from_env(cls, env=None, **overrides):
        """RECAP_DATA_DIR is required and has no default: a server must never invent where its data lives. RECAP_HOST
        (default 127.0.0.1) and RECAP_PORT (default 8850) are for serve."""
        env = os.environ if env is None else env
        missing = [name for name in ('RECAP_DATA_DIR',) if not env.get(name)]
        if missing:
            raise SystemExit('Missing settings: ' + ', '.join(missing))
        port = env.get('RECAP_PORT') or str(DEFAULT_PORT)
        if not port.isascii() or not port.isdigit() or not 0 < int(port) < 65536:
            raise SystemExit('RECAP_PORT must be a port number.')
        settings = dict(data_dir=Path(env['RECAP_DATA_DIR']), host=env.get('RECAP_HOST') or DEFAULT_HOST, port=int(port),
                        oauth_issuer=env.get('RECAP_OAUTH_ISSUER') or 'http://localhost:8850',
                        public_url=env.get('RECAP_PUBLIC_URL') or '',
                        apple_web_services_id=env.get('RECAP_APPLE_WEB_SERVICES_ID') or '')
        if env.get('RECAP_MIRROR_KEY_FILE'):
            settings['mirror_key_file'] = Path(env['RECAP_MIRROR_KEY_FILE'])
        if env.get('RECAP_MIRROR_KEY_LEGACY_FILE'):
            settings['mirror_key_legacy_file'] = Path(env['RECAP_MIRROR_KEY_LEGACY_FILE'])
        if env.get('RECAP_GRANITE_SOCKET'):
            settings['granite_socket'] = Path(env['RECAP_GRANITE_SOCKET'])
        new_apple_accounts = (env.get('RECAP_NEW_APPLE_ACCOUNTS') or 'on').strip().lower()
        if new_apple_accounts not in ('on', 'off'):
            raise SystemExit('RECAP_NEW_APPLE_ACCOUNTS must be on or off.')
        hosted = (env.get('RECAP_HOSTED') or 'off').strip().lower()
        if hosted not in ('on', 'off'):
            raise SystemExit('RECAP_HOSTED must be on or off.')
        settings.update(
            hosted_enabled=hosted == 'on',
            hosted_endpoint=env.get('RECAP_HOSTED_ENDPOINT', ''),
            hosted_model=env.get('RECAP_HOSTED_MODEL', ''),
            hosted_key_file=Path(env['RECAP_HOSTED_KEY_FILE']) if env.get('RECAP_HOSTED_KEY_FILE') else None,
            apple_audience=env.get('RECAP_APPLE_AUDIENCE') or APPLE_AUDIENCE,
            new_apple_accounts=new_apple_accounts == 'on',
            passkey_rp_id=env.get('RECAP_PASSKEY_RP_ID') or 'localhost',
            apple_team_id=env.get('RECAP_APPLE_TEAM_ID') or '',
            apple_key_id=env.get('RECAP_APPLE_KEY_ID', ''),
            apple_private_key_file=Path(env['RECAP_APPLE_PRIVATE_KEY_FILE']) if env.get('RECAP_APPLE_PRIVATE_KEY_FILE') else None,
            server_keys_file=Path(env['RECAP_SERVER_KEYS_FILE']) if env.get('RECAP_SERVER_KEYS_FILE') else None,
        )
        if 'RECAP_HOSTED_PROVIDERS' in env:
            raw = env['RECAP_HOSTED_PROVIDERS']
            entries = [part.strip() for part in raw.split(',')] if raw.strip() else []
            if (not all(entry and HOSTED_PROVIDER_SLUG.fullmatch(entry) for entry in entries)
                    or len(entries) > HOSTED_PROVIDERS_MAX or len(set(entries)) != len(entries)):
                raise SystemExit('RECAP_HOSTED_PROVIDERS must be a comma-separated ordered list of distinct '
                                 'OpenRouter endpoint slugs (for example relace/fp8/us,fireworks/us).')
            settings['hosted_providers'] = tuple(entries)
        for field_name in ('hosted_audio_limit_ms', 'hosted_audio_microusd_per_hour', 'hosted_recap_limit',
                           'hosted_ask_limit', 'hosted_summary_limit', 'hosted_membership_days',
                           'hosted_budget_microusd', 'hosted_job_body_bytes', 'hosted_input_per_million',
                           'hosted_output_per_million'):
            name = 'RECAP_' + field_name.upper()
            if name in env:
                raw = env[name].strip()
                if not (raw.isascii() and raw.isdigit() and len(raw) <= 18):
                    raise SystemExit(f'{name} must be a nonnegative integer (at most 18 digits).')
                settings[field_name] = int(raw)
        for feature, default in (('recap', 'high'), ('summary', 'low'), ('ask', 'low')):
            name = 'RECAP_HOSTED_' + feature.upper() + '_REASONING_EFFORT'
            value = (env.get(name) or default).strip().lower()
            if value not in HOSTED_REASONING_EFFORTS:
                raise SystemExit(f'{name} must be none, low, medium, high, xhigh or max.')
            settings['hosted_' + feature + '_reasoning_effort'] = value
        if not 1 <= settings.get('hosted_job_body_bytes', 1_000_000) <= 16 * 1024**2:
            raise SystemExit('RECAP_HOSTED_JOB_BODY_BYTES must be between 1 and 16777216.')
        if 'RECAP_HOSTED_CONCURRENCY' in env:
            raw = env['RECAP_HOSTED_CONCURRENCY'].strip()
            if not (raw.isascii() and raw.isdigit() and len(raw) <= 2 and 1 <= int(raw) <= 3):
                raise SystemExit('RECAP_HOSTED_CONCURRENCY must be between 1 and 3.')
            settings['hosted_concurrency'] = int(raw)
        if env.get('RECAP_PROCESSING_MASTER_KEY_FILE'):
            settings['processing_master_key_file'] = Path(env['RECAP_PROCESSING_MASTER_KEY_FILE'])
        if env.get('RECAP_FIRST_RECAP_PILOT_ACCOUNT'):
            settings['first_recap_pilot_account'] = env['RECAP_FIRST_RECAP_PILOT_ACCOUNT']
        if env.get('RECAP_FIRST_RECAP_PILOT_SESSION'):
            settings['first_recap_pilot_session'] = env['RECAP_FIRST_RECAP_PILOT_SESSION']
        accounts = [part.strip() for part in (env.get('RECAP_FIRST_RECAP_PILOT_ACCOUNT') or '').split(',') if part.strip()]
        if len(set(accounts)) != len(accounts):
            raise SystemExit('RECAP_FIRST_RECAP_PILOT_ACCOUNT must not list an account twice.')
        settings['first_recap_dispatch_enabled'] = env.get('RECAP_FIRST_RECAP_SENDS') == 'on'
        flag = (env.get('RECAP_MIRROR_ACCOUNT_KEYS') or '').strip().lower()
        if flag not in ('', '0', 'false', 'off', 'no', '1', 'true', 'on', 'yes'):
            raise SystemExit('RECAP_MIRROR_ACCOUNT_KEYS must be on or off.')
        settings['mirror_account_keys'] = flag in ('1', 'true', 'on', 'yes')
        settings.update(
            apns_key_file=Path(env['RECAP_APNS_KEY_FILE']) if env.get('RECAP_APNS_KEY_FILE') else None,
            apns_key_id=env.get('RECAP_APNS_KEY_ID', ''),
            apns_team_id=env.get('RECAP_APNS_TEAM_ID', ''),
            apns_topic=env.get('RECAP_APNS_TOPIC', ''),
        )
        settings.update(overrides)
        return cls(**settings)
