"""Strict hosted request subset, operator-selected Chat Completions, and bounded spend."""
import hashlib
import json
import re
import threading
import time
from dataclasses import dataclass, field
from queue import Empty, Queue
from urllib.parse import urlsplit

import httpx

from . import apple
from .config import HOSTED_REASONING_EFFORTS
from .errors import Failure, invalid

LIMITS = {
    'recap': dict(max_body_bytes=16 * 1024**2, max_part_bytes=512 * 1024,
                  max_input_tokens=131072, max_output_tokens=131072, max_parts=64),
    'summary': dict(max_body_bytes=1024**2, max_part_bytes=64 * 1024,
                    max_input_tokens=16384, max_output_tokens=16384, max_parts=1),
}
MAX_BODY = max(limit['max_body_bytes'] for limit in LIMITS.values())
MAX_REPLY = 1024**2
SEND_SECONDS = 40 * 60


def limits_for(config):
    return {kind: {**limit, 'max_body_bytes': min(limit['max_body_bytes'], config.hosted_job_body_bytes)}
            for kind, limit in LIMITS.items()}


def encode(value):
    return json.dumps(value, ensure_ascii=False, allow_nan=False, separators=(',', ':')).encode()


def _cost(input_tokens, output_tokens, input_rate, output_rate):
    return (input_tokens * input_rate + output_tokens * output_rate + 999999) // 1000000


@dataclass(frozen=True)
class Upstream:
    endpoint: str
    model: str
    key: str = field(repr=False)
    input_rate: int
    output_rate: int
    recap_effort: str = 'high'
    summary_effort: str = 'low'
    ask_effort: str = 'low'

    def effort(self, kind='recap'):
        return {'recap': self.recap_effort, 'summary': self.summary_effort, 'ask': self.ask_effort}[kind]

    def for_kind(self, kind):
        effort = self.effort(kind)
        return Upstream(self.endpoint, self.model, self.key, self.input_rate, self.output_rate,
                        effort, effort, effort)

    @property
    def signature(self):
        # Rotating the credential does not redirect existing requests or change their price.
        return hashlib.sha256(encode([self.endpoint, self.model, self.input_rate, self.output_rate])).hexdigest()

    def cost(self, input_tokens, output_tokens):
        return _cost(input_tokens, output_tokens, self.input_rate, self.output_rate)


def configured(config):
    """Fail closed: only a configured HTTPS route with a fixed model, key and prices may send."""
    try:
        url = urlsplit(config.hosted_endpoint)
        port = url.port
        if (url.scheme != 'https' or not url.hostname or url.username is not None or url.password is not None
                or port not in (None, 443) or url.query or url.fragment or
                not url.path.endswith('/chat/completions') or not config.hosted_model or
                re.search(r'[\s\\]', config.hosted_endpoint) or config.hosted_key_file is None or
                config.hosted_key_file.resolve().is_relative_to(config.data_dir.resolve()) or
                any(type(rate) is not int or not 0 <= rate < 10**18
                    for rate in (config.hosted_input_per_million, config.hosted_output_per_million)) or
                any(effort not in HOSTED_REASONING_EFFORTS for effort in (
                    config.hosted_recap_reasoning_effort, config.hosted_summary_reasoning_effort,
                    config.hosted_ask_reasoning_effort))):
            return None
        key = config.hosted_key_file.read_text(encoding='ascii').strip()
        if not re.fullmatch(r'[!-~]{8,2048}', key):
            return None
    except (OSError, RuntimeError, UnicodeError, ValueError):
        return None
    return Upstream(config.hosted_endpoint, config.hosted_model, key, config.hosted_input_per_million,
                    config.hosted_output_per_million, config.hosted_recap_reasoning_effort,
                    config.hosted_summary_reasoning_effort, config.hosted_ask_reasoning_effort)


def _response_format(value):
    if value == {'type': 'json_object'}:
        return
    if not isinstance(value, dict) or set(value) != {'type', 'json_schema'} or value['type'] != 'json_schema':
        raise invalid('response_format')
    inner = value['json_schema']
    if (not isinstance(inner, dict) or not {'name', 'schema'} <= inner.keys() or
            inner.keys() - {'name', 'schema', 'strict', 'description'} or
            not isinstance(inner['name'], str) or not re.fullmatch(r'[a-zA-Z0-9_-]{1,64}', inner['name']) or
            not isinstance(inner['schema'], dict) or
            ('strict' in inner and type(inner['strict']) is not bool) or
            ('description' in inner and not isinstance(inner['description'], str))):
        raise invalid('response_format')
    # These are local, inline schemas. Do not ask a provider to load any other document.
    items = [inner['schema']]
    while items:
        node = items.pop()
        if isinstance(node, dict):
            ref = node.get('$ref')
            if any(keyword in node for keyword in ('$dynamicRef', '$recursiveRef')) or (
                    '$ref' in node and (not isinstance(ref, str) or not ref.startswith('#'))):
                raise invalid('response_format')
            items.extend(node.values())
        elif isinstance(node, list):
            items.extend(node)


def prepare(value, limits):
    if (not isinstance(value, dict) or value.keys() - {'messages', 'max_tokens', 'response_format'} or
            not isinstance(value.get('messages'), list) or not value['messages']):
        raise invalid('requests')
    messages = value['messages']
    for message in messages:
        if (not isinstance(message, dict) or set(message) != {'role', 'content'} or
                message['role'] not in ('system', 'user', 'assistant') or not isinstance(message['content'], str)):
            raise invalid('messages')
    cap = value.get('max_tokens', limits['max_output_tokens'])
    if type(cap) is not int or not 1 <= cap <= limits['max_output_tokens']:
        raise invalid('max_tokens')
    if 'response_format' in value:
        _response_format(value['response_format'])
    try:
        # The phone splits at 120,000 estimated tokens using ceil(UTF-8 bytes / 3). Keep that
        # admission bound, but reserve spending on bytes because a token is never smaller than a byte.
        content_bytes = sum(len(m['content'].encode()) for m in messages)
        if 'response_format' in value:
            content_bytes += len(encode(value['response_format']))
        input_bound = 256 + 16 * len(messages) + (content_bytes + 2) // 3
        reserve_tokens = 256 + sum(len(m['content'].encode()) + 32 for m in messages)
        if 'response_format' in value:
            reserve_tokens += len(encode(value['response_format']))
        # Thinking shares the provider output cap: a phone's smaller answer budget must not cut it off.
        cap = limits['max_output_tokens']
        canonical = encode({**value, 'max_tokens': cap})
    except (UnicodeError, TypeError, ValueError, RecursionError):
        raise invalid('requests') from None
    if len(canonical) > limits['max_part_bytes'] or input_bound > limits['max_input_tokens']:
        raise Failure(413, 'too-large')
    return canonical, cap, reserve_tokens


@dataclass(frozen=True)
class Reply:
    content: str | None = field(default=None, repr=False)
    error: str | None = None
    cost: int | None = None


def _reply(upstream, status, raw):
    try:
        body = apple.strict_json(raw)
    except (UnicodeError, ValueError, RecursionError):
        body = None
    cost = None
    usage = body.get('usage') if isinstance(body, dict) else None
    if isinstance(usage, dict):
        prompt, completion = usage.get('prompt_tokens'), usage.get('completion_tokens')
        if all(type(count) is int and 0 <= count <= MAX_REPLY for count in (prompt, completion)):
            cost = upstream.cost(prompt, completion)
    if not 200 <= status < 300:
        return Reply(error='provider-refused', cost=cost)
    choices = body.get('choices') if isinstance(body, dict) else None
    if not isinstance(choices, list) or len(choices) != 1 or not isinstance(choices[0], dict):
        return Reply(error='provider-invalid-reply', cost=cost)
    choice = choices[0]
    message = choice.get('message')
    if not isinstance(message, dict):
        return Reply(error='provider-invalid-reply', cost=cost)
    if message.get('refusal') or choice.get('finish_reason') == 'content_filter':
        return Reply(error='provider-refused', cost=cost)
    if choice.get('finish_reason') == 'length':
        return Reply(error='output-truncated', cost=cost)
    text = message.get('content')
    try:
        encoded = text.encode('utf-8') if isinstance(text, str) else b''
    except UnicodeError:
        encoded = b''
    if (choice.get('finish_reason') != 'stop' or not encoded or not text.strip() or
            message.get('tool_calls') or upstream.key in text):
        return Reply(error='provider-invalid-reply', cost=cost)
    return Reply(content=text, cost=cost)


def http_timeout():
    return httpx.Timeout(SEND_SECONDS, connect=10)


def _send_once(upstream, data, headers, *, transport):
    deadline = time.monotonic() + SEND_SECONDS
    try:
        with httpx.Client(transport=transport, trust_env=False, follow_redirects=False,
                          timeout=http_timeout()) as client:
            with client.stream('POST', upstream.endpoint, headers=headers, content=data) as response:
                if response.headers.get('Content-Encoding', 'identity').lower() != 'identity':
                    return Reply(error='send-unconfirmed')
                raw = bytearray()
                for chunk in response.iter_bytes():
                    if time.monotonic() > deadline or len(raw) + len(chunk) > MAX_REPLY:
                        return Reply(error='send-unconfirmed')
                    raw.extend(chunk)
                return _reply(upstream, response.status_code, raw)
    except (httpx.ConnectError, httpx.ConnectTimeout, httpx.PoolTimeout):
        # No application request left this process. Still don't retry the same part.
        return Reply(error='provider-refused', cost=0)
    except httpx.HTTPError:
        return Reply(error='send-unconfirmed')


def send(upstream, body, *, kind='recap', transport=None):
    """One bounded POST; an overall deadline is enforced even while a blocking read is stalled."""
    data = encode({'model': upstream.model, 'reasoning_effort': upstream.effort(kind), **json.loads(body)})
    headers = {'Authorization': f'Bearer {upstream.key}', 'Content-Type': 'application/json',
               'Accept': 'application/json', 'Accept-Encoding': 'identity'}
    result = Queue(maxsize=1)

    def run():
        try:
            result.put((True, _send_once(upstream, data, headers, transport=transport)))
        except BaseException as error:  # noqa: BLE001 - handed back to the caller's thread
            result.put((False, error))

    threading.Thread(target=run, name='hosted-relay-send', daemon=True).start()
    try:
        ok, value = result.get(timeout=SEND_SECONDS)
    except Empty:
        return Reply(error='send-unconfirmed')
    if ok:
        return value
    raise value
