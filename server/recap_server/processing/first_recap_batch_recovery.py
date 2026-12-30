"""Read-only recovery of an Anthropic batch create whose reply was lost."""

import datetime
import json
import re
import time

import httpx

from . import first_recap_requests as requests

_BATCH_ID = re.compile(r'[A-Za-z0-9_-]{1,128}\Z')
_RECOVERY_ID = re.compile(r'recap-[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\Z')
_RESULT_BYTES = 64 * 1024 * 1024
_MAX_LIST_PAGES = 4


def _json_object(data):
    value = json.loads(data)
    if not isinstance(value, dict):
        raise ValueError('expected object')
    return value


def _custom_ids(body):
    rows = _json_object(body).get('requests')
    if not isinstance(rows, list) or not 0 < len(rows) <= 1000:
        return None
    ids = [row.get('custom_id') for row in rows if isinstance(row, dict)]
    # Legacy job keys can be shared by different libraries on the same provider account.
    if len(ids) != len(rows) or any(not isinstance(uid, str) or not _RECOVERY_ID.fullmatch(uid) for uid in ids):
        return None
    return set(ids) if len(set(ids)) == len(ids) else None


def _created_at(batch):
    try:
        value = datetime.datetime.fromisoformat(batch['created_at'].replace('Z', '+00:00'))
        return int(value.timestamp() * 1000) if value.tzinfo else None
    except (KeyError, AttributeError, ValueError, OverflowError):
        return None


def received_creation(reply):
    if 400 <= reply.status < 500:
        return reply.status not in (408, 409, 425, 429)
    if not 200 <= reply.status < 300:
        return False
    try:
        body = _json_object(reply.body)
    except (ValueError, UnicodeError):
        return False
    batch_id = body.get('id')
    return (isinstance(batch_id, str) and _BATCH_ID.fullmatch(batch_id) is not None
            and body.get('processing_status') in ('in_progress', 'canceling', 'ended'))


def _match(client, prepared, batch_id, wanted, timeout, deadline):
    seen, size = set(), 0
    endpoint = f'{requests.ANTHROPIC_BATCH_CREATE}/{batch_id}/results'
    with client.stream('GET', endpoint, headers=prepared.headers, timeout=timeout) as response:
        response.raise_for_status()
        for line in response.iter_lines():
            size += len(line.encode('utf-8'))
            if size > _RESULT_BYTES or time.monotonic() >= deadline:
                return False
            if not line.strip():
                continue
            uid = _json_object(line).get('custom_id')
            if not isinstance(uid, str) or uid not in wanted or uid in seen:
                return False
            seen.add(uid)
    return seen == wanted


def find(client, prepared, started_at):
    """Match the whole submitted group on the original account, without ever creating a batch."""
    if prepared.endpoint != requests.ANTHROPIC_BATCH_CREATE:
        return None
    try:
        wanted = _custom_ids(prepared.body)
        if not wanted:
            return None
        deadline = time.monotonic() + 45
        timeout = httpx.Timeout(10, connect=5)
        after, seen_pages, seen_batches = None, set(), set()
        for _ in range(_MAX_LIST_PAGES):
            if time.monotonic() >= deadline:
                return None
            params = {'limit': 100}
            if after:
                params['after_id'] = after
            response = client.get(requests.ANTHROPIC_BATCH_CREATE, headers=prepared.headers, params=params, timeout=timeout)
            response.raise_for_status()
            page = _json_object(response.content)
            batches = page.get('data')
            if not isinstance(batches, list):
                return None
            for batch in batches:
                if time.monotonic() >= deadline:
                    return None
                if not isinstance(batch, dict):
                    continue
                batch_id = batch.get('id')
                created_at = _created_at(batch)
                if (not isinstance(batch_id, str) or not _BATCH_ID.fullmatch(batch_id)
                        or created_at is None or created_at < started_at - 60_000
                        or batch.get('processing_status') != 'ended' or batch_id in seen_batches):
                    continue
                seen_batches.add(batch_id)
                if _match(client, prepared, batch_id, wanted, timeout, deadline):
                    return requests.Reply(200, {'X-Recap-Account': prepared.account, 'X-Recap-Provider': 'anthropic'},
                                          json.dumps(batch, separators=(',', ':')).encode())
            after = page.get('last_id')
            if page.get('has_more') is not True or not isinstance(after, str) or not _BATCH_ID.fullmatch(after) or after in seen_pages:
                break
            seen_pages.add(after)
    except (httpx.HTTPError, ValueError, UnicodeError):
        return None
    return None
