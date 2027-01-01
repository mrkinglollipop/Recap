"""Strict hosted request subset, operator-selected Chat Completions, and bounded spend."""
import hashlib
import json
import math
import re
import threading
import time
from dataclasses import dataclass, field
from decimal import Decimal, InvalidOperation, ROUND_CEILING
from queue import Empty, Full, Queue
from urllib.parse import urlsplit

import httpx

from . import apple
from .config import HOSTED_PROVIDER_SLUG, HOSTED_PROVIDERS_MAX, HOSTED_REASONING_EFFORTS
from .errors import Failure, invalid

LIMITS = {
    'recap': dict(max_body_bytes=16 * 1024**2, max_part_bytes=512 * 1024,
                  max_input_tokens=131072, max_output_tokens=131072, max_parts=64),
    'summary': dict(max_body_bytes=1024**2, max_part_bytes=64 * 1024,
                    max_input_tokens=16384, max_output_tokens=16384, max_parts=1),
}
ASK_LIMITS = {
    'ask': dict(max_body_bytes=16 * 1024**2, max_part_bytes=512 * 1024,
                max_input_tokens=131072, max_output_tokens=32768, max_parts=1),
}
MAX_BODY = max(limit['max_body_bytes'] for limit in LIMITS.values())
MAX_REPLY = 1024**2
MAX_STREAM_BYTES = 8 * MAX_REPLY
MAX_QUEUED_STREAM_BYTES = 64 * 1024**2
WHITESPACE_RUN_LIMIT = 4096
SEND_SECONDS = 40 * 60
MAX_REPORTED_COST_MICROUSD = 10**15


def limits_for(config):
    return {kind: {**limit, 'max_body_bytes': min(limit['max_body_bytes'], config.hosted_job_body_bytes)}
            for kind, limit in LIMITS.items()}


def ask_limits_for(config):
    return {kind: {**limit, 'max_body_bytes': min(limit['max_body_bytes'], config.hosted_job_body_bytes)}
            for kind, limit in ASK_LIMITS.items()}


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
    providers: tuple[str, ...] = ()
    openrouter: bool = False

    def effort(self, kind='recap'):
        return {'recap': self.recap_effort, 'summary': self.summary_effort, 'ask': self.ask_effort}[kind]

    def for_kind(self, kind):
        effort = self.effort(kind)
        return Upstream(self.endpoint, self.model, self.key, self.input_rate, self.output_rate,
                        effort, effort, effort, self.providers, self.openrouter)

    @property
    def signature(self):
        # Rotating the credential does not redirect existing requests or change their price.
        fields = [self.endpoint, self.model, self.input_rate, self.output_rate]
        if self.openrouter:
            fields.append(list(self.providers))
        return hashlib.sha256(encode(fields)).hexdigest()

    def cost(self, input_tokens, output_tokens):
        return _cost(input_tokens, output_tokens, self.input_rate, self.output_rate)

    def provider_routing(self):
        if not self.openrouter:
            return {}
        hosts = list(self.providers)
        return {'provider': {'order': hosts, 'only': hosts, 'allow_fallbacks': False,
                             'zdr': True, 'data_collection': 'deny', 'require_parameters': True,
                             # max_price is USD per million tokens; configured rates are microusd per million.
                             'max_price': {'prompt': self.input_rate / 1_000_000,
                                           'completion': self.output_rate / 1_000_000}}}


def configured(config):
    """Fail closed: only a configured HTTPS route with a fixed model, key and prices may send."""
    try:
        url = urlsplit(config.hosted_endpoint)
        port = url.port
        providers = config.hosted_providers
        host = (url.hostname or '').removesuffix('.')
        openrouter = host == 'openrouter.ai' or host.endswith('.openrouter.ai')
        if (url.scheme != 'https' or not host or url.username is not None or url.password is not None
                or port not in (None, 443) or url.query or url.fragment or
                not url.path.endswith('/chat/completions') or not config.hosted_model or
                re.search(r'[\s\\]', config.hosted_endpoint) or config.hosted_key_file is None or
                config.hosted_key_file.resolve().is_relative_to(config.data_dir.resolve()) or
                any(type(rate) is not int or not 0 <= rate < 10**18
                    for rate in (config.hosted_input_per_million, config.hosted_output_per_million)) or
                any(effort not in HOSTED_REASONING_EFFORTS for effort in (
                    config.hosted_recap_reasoning_effort, config.hosted_summary_reasoning_effort,
                    config.hosted_ask_reasoning_effort)) or
                not isinstance(providers, tuple) or len(providers) > HOSTED_PROVIDERS_MAX or
                any(not isinstance(provider, str) or not HOSTED_PROVIDER_SLUG.fullmatch(provider)
                    for provider in providers) or len(set(providers)) != len(providers) or
                (openrouter and (not providers or any(not provider.endswith('/us') for provider in providers)))):
            return None
        key = config.hosted_key_file.read_text(encoding='ascii').strip()
        if not re.fullmatch(r'[!-~]{8,2048}', key):
            return None
    except (OSError, RuntimeError, UnicodeError, ValueError):
        return None
    return Upstream(config.hosted_endpoint, config.hosted_model, key, config.hosted_input_per_million,
                    config.hosted_output_per_million, config.hosted_recap_reasoning_effort,
                    config.hosted_summary_reasoning_effort, config.hosted_ask_reasoning_effort,
                    providers, openrouter)


def _inline_schema(node, field):
    if isinstance(node, dict):
        ref = node.get('$ref')
        if any(keyword in node for keyword in ('$dynamicRef', '$recursiveRef')) or (
                '$ref' in node and (not isinstance(ref, str) or not ref.startswith('#'))):
            raise invalid(field)
        for child in node.values():
            _inline_schema(child, field)
    elif isinstance(node, list):
        for child in node:
            _inline_schema(child, field)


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
    _inline_schema(inner['schema'], 'response_format')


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


def _ask_messages(messages):
    if not isinstance(messages, list) or not messages:
        raise invalid('messages')
    for message in messages:
        if not isinstance(message, dict) or not isinstance(message.get('role'), str):
            raise invalid('messages')
        role = message['role']
        if role in ('system', 'user'):
            if set(message) != {'role', 'content'} or not isinstance(message['content'], str):
                raise invalid('messages')
        elif role == 'assistant':
            if message.keys() - {'role', 'content', 'tool_calls', 'reasoning_content'}:
                raise invalid('messages')
            if 'content' in message and message['content'] is not None and not isinstance(message['content'], str):
                raise invalid('messages')
            if 'reasoning_content' in message and message['reasoning_content'] is not None and not isinstance(message['reasoning_content'], str):
                raise invalid('messages')
            calls = message.get('tool_calls')
            if calls is None:
                if not isinstance(message.get('content'), str):
                    raise invalid('messages')
            else:
                if not isinstance(calls, list) or not calls:
                    raise invalid('messages')
                for call in calls:
                    if (not isinstance(call, dict) or set(call) != {'id', 'type', 'function'}
                            or not isinstance(call['id'], str) or not call['id'] or call['type'] != 'function'
                            or not isinstance(call['function'], dict) or set(call['function']) != {'name', 'arguments'}
                            or not isinstance(call['function']['name'], str) or not call['function']['name']
                            or not isinstance(call['function']['arguments'], str)):
                        raise invalid('messages')
        elif role == 'tool':
            if (set(message) != {'role', 'content', 'tool_call_id'} or not isinstance(message['content'], str)
                    or not isinstance(message['tool_call_id'], str) or not message['tool_call_id']):
                raise invalid('messages')
        else:
            raise invalid('messages')


def _ask_tools(tools):
    if not isinstance(tools, list):
        raise invalid('tools')
    for tool in tools:
        if not isinstance(tool, dict) or set(tool) != {'type', 'function'} or tool['type'] != 'function':
            raise invalid('tools')
        function = tool['function']
        if (not isinstance(function, dict) or set(function) != {'name', 'description', 'parameters'}
                or not isinstance(function['name'], str) or not re.fullmatch(r'[a-zA-Z0-9_-]{1,64}', function['name'])
                or not isinstance(function['description'], str) or not isinstance(function['parameters'], dict)):
            raise invalid('tools')
        _inline_schema(function['parameters'], 'tools')


def prepare_ask(value, limits):
    if not isinstance(value, dict) or 'messages' not in value or value.keys() - {'messages', 'max_tokens', 'tools'}:
        raise invalid('body')
    messages = value['messages']
    _ask_messages(messages)
    if 'tools' in value:
        _ask_tools(value['tools'])
    cap = value.get('max_tokens', limits['max_output_tokens'])
    if type(cap) is not int or not 1 <= cap <= limits['max_output_tokens']:
        raise invalid('max_tokens')
    try:
        cap = limits['max_output_tokens']
        prepared = {**value, 'max_tokens': cap}
        canonical = encode(prepared)
        messages_encoded = encode(messages)
        tools_encoded = encode(prepared['tools']) if 'tools' in prepared else b''
        input_bound = 256 + 16 * len(messages) + (len(messages_encoded) + len(tools_encoded) + 2) // 3
        reserve_tokens = 256 + 32 * len(messages) + len(messages_encoded) + len(tools_encoded)
    except (UnicodeError, TypeError, ValueError, RecursionError):
        raise invalid('body') from None
    if len(canonical) > limits['max_part_bytes'] or input_bound > limits['max_input_tokens']:
        raise Failure(413, 'too-large')
    return canonical, cap, reserve_tokens


@dataclass(frozen=True)
class Reply:
    content: str | None = field(default=None, repr=False)
    error: str | None = None
    cost: int | None = None


def _reported_cost(value):
    """OpenRouter usage.cost is USD credits; settle ceil to microusd, never an estimate."""
    if type(value) not in (int, float) or not math.isfinite(value) or value < 0:
        return None
    try:
        micro = int((Decimal(str(value)) * 1_000_000).to_integral_value(rounding=ROUND_CEILING))
    except (InvalidOperation, ValueError):
        return None
    return micro if micro <= MAX_REPORTED_COST_MICROUSD else None


def _usage_cost(upstream, usage):
    if not isinstance(usage, dict):
        return None
    if upstream.openrouter:
        return _reported_cost(usage.get('cost'))
    prompt, completion = usage.get('prompt_tokens'), usage.get('completion_tokens')
    if all(type(count) is int and 0 <= count <= MAX_REPLY for count in (prompt, completion)):
        return upstream.cost(prompt, completion)
    return None


def _reply(upstream, status, raw):
    try:
        body = apple.strict_json(raw)
    except (UnicodeError, ValueError, RecursionError):
        body = None
    cost = _usage_cost(upstream, body.get('usage') if isinstance(body, dict) else None)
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
    client = response = stream = None
    try:
        client = httpx.Client(transport=transport, trust_env=False, follow_redirects=False,
                              timeout=http_timeout())
        request = client.build_request('POST', upstream.endpoint, headers=headers, content=data)
        response = client.send(request, stream=True)
        if response.headers.get('Content-Encoding', 'identity').lower() != 'identity':
            return Reply(error='send-unconfirmed')
        status = response.status_code
        if not 200 <= status < 300:
            raw = bytearray()
            chunks = _read_chunks(response, deadline)
            try:
                for chunk in chunks:
                    if len(raw) + len(chunk) > MAX_REPLY:
                        break
                    raw.extend(chunk)
            finally:
                chunks.close()
            return _reply(upstream, status, bytes(raw))
        if response.headers.get('Content-Type', '').lower().startswith('text/event-stream'):
            stream = ProviderStream(upstream, client, response, deadline, max_bytes=MAX_QUEUED_STREAM_BYTES)
            return _queued_stream_reply(stream)
        raw = bytearray()
        chunks = _read_chunks(response, deadline)
        try:
            for chunk in chunks:
                if len(raw) + len(chunk) > MAX_REPLY:
                    return Reply(error='send-unconfirmed')
                raw.extend(chunk)
        finally:
            chunks.close()
        return _reply(upstream, status, bytes(raw))
    except StreamError as problem:
        return Reply(error=problem.code, cost=problem.cost)
    except (httpx.ConnectError, httpx.ConnectTimeout, httpx.PoolTimeout):
        # No application request left this process. Still don't retry the same part.
        return Reply(error='provider-refused', cost=0)
    except httpx.HTTPError:
        return Reply(error='send-unconfirmed')
    finally:
        if stream is not None:
            stream.close()
        else:
            if response is not None:
                try:
                    response.close()
                except Exception:
                    pass
            if client is not None:
                try:
                    client.close()
                except Exception:
                    pass


class StreamError(Exception):
    def __init__(self, code, *, cost=None):
        super().__init__(code)
        self.code = code
        self.cost = cost


def _read_chunks(response, deadline, *, max_bytes=None):
    """Bounded-chunk reads with an overall deadline even when the transport blocks between chunks."""
    pieces = Queue(maxsize=8)
    stop = threading.Event()

    def read():
        total = 0
        try:
            for piece in response.iter_bytes():
                total += len(piece)
                if max_bytes is not None and total > max_bytes:
                    kind, value = 'error', StreamError('provider-invalid-reply')
                else:
                    kind, value = 'data', piece
                while not stop.is_set():
                    try:
                        pieces.put((kind, value), timeout=0.05)
                        break
                    except Full:
                        continue
                if kind == 'error' or stop.is_set():
                    return
            while not stop.is_set():
                try:
                    pieces.put(('end', None), timeout=0.05)
                    return
                except Full:
                    continue
        except BaseException as error:  # noqa: BLE001 - handed to the consuming thread
            while not stop.is_set():
                try:
                    pieces.put(('error', error), timeout=0.05)
                    return
                except Full:
                    continue

    threading.Thread(target=read, name='hosted-stream-read', daemon=True).start()
    try:
        while True:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise StreamError('send-unconfirmed')
            try:
                kind, value = pieces.get(timeout=remaining)
            except Empty:
                raise StreamError('send-unconfirmed') from None
            if kind == 'data':
                yield value
            elif kind == 'error':
                if isinstance(value, StreamError):
                    raise value
                if isinstance(value, httpx.HTTPError):
                    raise StreamError('send-unconfirmed') from None
                raise StreamError('provider-invalid-reply') from None
            else:
                return
    finally:
        stop.set()


class ProviderStream:
    """One bounded upstream SSE response, normalized to assistant frames and usage cost."""

    def __init__(self, upstream, client, response, deadline, *, max_bytes=None):
        self.upstream = upstream
        self.client = client
        self.response = response
        self.deadline = deadline
        self.max_bytes = MAX_STREAM_BYTES if max_bytes is None else max_bytes
        self.cost = None
        self.finish_reason = None
        self.refusal = False
        self._leak_tail = ''

    def _visible(self, text):
        probe = self._leak_tail + text
        if self.upstream.key in probe:
            raise StreamError('provider-invalid-reply', cost=self.cost)
        self._leak_tail = probe[-max(0, len(self.upstream.key) - 1):]
        return text

    def _record_usage(self, body):
        usage = body.get('usage') if isinstance(body, dict) else None
        cost = _usage_cost(self.upstream, usage)
        if cost is not None:
            self.cost = cost

    def _lines(self):
        """Bounded byte chunks split into lines, so an unterminated line cannot grow past the stream bound."""
        pending = bytearray()
        seen = 0
        chunks = _read_chunks(self.response, self.deadline, max_bytes=self.max_bytes)
        try:
            for chunk in chunks:
                if time.monotonic() > self.deadline:
                    raise StreamError('send-unconfirmed', cost=self.cost)
                seen += len(chunk)
                if seen > self.max_bytes:
                    raise StreamError('provider-invalid-reply', cost=self.cost)
                pending.extend(chunk)
                while True:
                    cut = pending.find(b'\n')
                    if cut < 0:
                        break
                    raw = bytes(pending[:cut])
                    del pending[:cut + 1]
                    if raw.endswith(b'\r'):
                        raw = raw[:-1]
                    try:
                        yield raw.decode('utf-8')
                    except UnicodeDecodeError:
                        raise StreamError('provider-invalid-reply', cost=self.cost) from None
            if time.monotonic() > self.deadline:
                raise StreamError('send-unconfirmed', cost=self.cost)
            if pending:
                raw = bytes(pending)
                if raw.endswith(b'\r'):
                    raw = raw[:-1]
                try:
                    yield raw.decode('utf-8')
                except UnicodeDecodeError:
                    raise StreamError('provider-invalid-reply', cost=self.cost) from None
        finally:
            chunks.close()

    def events(self, *, defer_refusal=False):
        saw_done = False
        lines = self._lines()
        try:
            for line in lines:
                if time.monotonic() > self.deadline:
                    raise StreamError('send-unconfirmed', cost=self.cost)
                if not line or line.startswith(':') or not line.startswith('data:'):
                    continue
                payload = line[5:].strip()
                if not payload:
                    continue
                if payload == '[DONE]':
                    saw_done = True
                    break
                try:
                    body = apple.strict_json(payload)
                except (UnicodeError, ValueError, RecursionError):
                    raise StreamError('provider-invalid-reply', cost=self.cost) from None
                if not isinstance(body, dict):
                    raise StreamError('provider-invalid-reply', cost=self.cost)
                self._record_usage(body)
                if 'error' in body:
                    if defer_refusal:
                        self.refusal = True
                        continue
                    raise StreamError('provider-refused', cost=self.cost)
                choices = body.get('choices')
                if not isinstance(choices, list):
                    raise StreamError('provider-invalid-reply', cost=self.cost)
                if not choices:
                    continue
                if len(choices) != 1 or not isinstance(choices[0], dict):
                    raise StreamError('provider-invalid-reply', cost=self.cost)
                choice = choices[0]
                fr = choice.get('finish_reason')
                previous_finish = self.finish_reason
                if fr == 'error':
                    if defer_refusal:
                        self.refusal = True
                        fr = None
                    else:
                        raise StreamError('provider-refused', cost=self.cost)
                if fr is not None:
                    if fr == 'content_filter':
                        if defer_refusal:
                            self.refusal = True
                        else:
                            raise StreamError('provider-refused', cost=self.cost)
                    else:
                        if fr not in ('stop', 'tool_calls', 'length'):
                            raise StreamError('provider-invalid-reply', cost=self.cost)
                        if self.finish_reason is not None and self.finish_reason != fr:
                            raise StreamError('provider-invalid-reply', cost=self.cost)
                        self.finish_reason = fr
                repeated_finish = fr is not None and fr == previous_finish and fr != 'content_filter'
                delta = choice.get('delta')
                out = {}
                if delta is not None:
                    if not isinstance(delta, dict):
                        raise StreamError('provider-invalid-reply', cost=self.cost)
                    if delta.get('refusal'):
                        if defer_refusal:
                            self.refusal = True
                        else:
                            raise StreamError('provider-refused', cost=self.cost)
                    for key in ('content', 'reasoning_content'):
                        value = delta.get(key)
                        if value is not None:
                            if not isinstance(value, str):
                                raise StreamError('provider-invalid-reply', cost=self.cost)
                            if value:
                                out[key] = self._visible(value)
                    calls = delta.get('tool_calls')
                    if calls is not None:
                        if not isinstance(calls, list):
                            raise StreamError('provider-invalid-reply', cost=self.cost)
                        forwarded = []
                        for call in calls:
                            if not isinstance(call, dict) or type(call.get('index')) is not int or call['index'] < 0:
                                raise StreamError('provider-invalid-reply', cost=self.cost)
                            item = {'index': call['index']}
                            if call.get('id') is not None:
                                if not isinstance(call['id'], str):
                                    raise StreamError('provider-invalid-reply', cost=self.cost)
                                if call['id']:
                                    item['id'] = self._visible(call['id'])
                            if call.get('type') is not None:
                                if call['type'] != 'function':
                                    raise StreamError('provider-invalid-reply', cost=self.cost)
                                item['type'] = 'function'
                            function = call.get('function')
                            if function is not None:
                                if not isinstance(function, dict):
                                    raise StreamError('provider-invalid-reply', cost=self.cost)
                                fn = {}
                                for name in ('name', 'arguments'):
                                    if function.get(name) is not None:
                                        if not isinstance(function[name], str):
                                            raise StreamError('provider-invalid-reply', cost=self.cost)
                                        fn[name] = self._visible(function[name])
                                if fn:
                                    item['function'] = fn
                            forwarded.append(item)
                        if forwarded:
                            out['tool_calls'] = forwarded
                if out or (fr is not None and not repeated_finish):
                    yield {'delta': out, 'finish_reason': None if repeated_finish else fr}
            if defer_refusal and self.refusal:
                raise StreamError('provider-refused', cost=self.cost)
            if not saw_done or self.finish_reason is None:
                raise StreamError('send-unconfirmed', cost=self.cost)
        except StreamError as error:
            if error.cost is None:
                error.cost = self.cost
            raise
        except httpx.HTTPError:
            raise StreamError('send-unconfirmed', cost=self.cost) from None
        finally:
            lines.close()

    def close(self):
        try:
            self.response.close()
        except Exception:
            pass
        try:
            self.client.close()
        except Exception:
            pass


def _queued_stream_reply(stream):
    """Read a queued job's streamed answer, stopping a runaway whitespace tail early."""
    pieces = []
    whitespace = 0
    saw_tools = False
    stopped = False
    oversize = False
    content_bytes = 0
    frames = stream.events(defer_refusal=True)
    try:
        for frame in frames:
            delta = frame.get('delta') or {}
            if delta.get('tool_calls'):
                saw_tools = True
            piece = delta.get('content')
            if piece and not oversize:
                content_bytes += len(piece.encode('utf-8', 'ignore'))
                if content_bytes > MAX_REPLY:
                    oversize = True
                    pieces.clear()
                else:
                    pieces.append(piece)
                    for char in piece:
                        if char.isspace():
                            whitespace += 1
                        else:
                            whitespace = 0
                    if whitespace >= WHITESPACE_RUN_LIMIT:
                        stopped = True
            if stopped and not stream.refusal and stream.finish_reason != 'length' and not oversize:
                break
    finally:
        frames.close()
    text = ''.join(pieces)
    if stream.upstream.key in text:
        return Reply(error='provider-invalid-reply', cost=stream.cost)
    if oversize:
        return Reply(error='provider-invalid-reply', cost=stream.cost)
    if saw_tools:
        return Reply(error='provider-invalid-reply', cost=stream.cost)
    if stopped and stream.finish_reason == 'length':
        return Reply(error='output-truncated', cost=stream.cost)
    if stopped:
        trimmed = text.rstrip()
        try:
            trimmed.encode('utf-8')
            apple.strict_json(trimmed)
        except (UnicodeError, ValueError, RecursionError):
            return Reply(error='output-runaway', cost=stream.cost)
        return Reply(content=trimmed, cost=stream.cost)
    if stream.finish_reason == 'length':
        return Reply(error='output-truncated', cost=stream.cost)
    if stream.finish_reason != 'stop' or not text.strip():
        return Reply(error='provider-invalid-reply', cost=stream.cost)
    try:
        text.encode('utf-8')
    except UnicodeError:
        return Reply(error='provider-invalid-reply', cost=stream.cost)
    return Reply(content=text, cost=stream.cost)


def _upstream_body(upstream, body, *, kind):
    if upstream.openrouter:
        # These endpoints advertise OpenRouter's reasoning parameter, and OpenRouter includes usage
        # automatically. Do not ask require_parameters to match the legacy/direct request fields.
        options = {'reasoning': {'effort': upstream.effort(kind)}}
    else:
        options = {'reasoning_effort': upstream.effort(kind), 'stream_options': {'include_usage': True}}
    payload = {'model': upstream.model, 'stream': True, **options, **json.loads(body)}
    payload.update(upstream.provider_routing())
    return encode(payload)


def open_stream(upstream, body, *, transport=None):
    data = _upstream_body(upstream, body, kind='ask')
    headers = {'Authorization': f'Bearer {upstream.key}', 'Content-Type': 'application/json',
               'Accept': 'text/event-stream', 'Accept-Encoding': 'identity'}
    deadline = time.monotonic() + SEND_SECONDS
    client = httpx.Client(transport=transport, trust_env=False, follow_redirects=False, timeout=http_timeout())
    response = None
    try:
        request = client.build_request('POST', upstream.endpoint, headers=headers, content=data)
        response = client.send(request, stream=True)
        if not 200 <= response.status_code < 300:
            raw = bytearray()
            chunks = _read_chunks(response, deadline)
            try:
                for chunk in chunks:
                    if len(raw) + len(chunk) > MAX_REPLY:
                        break
                    raw.extend(chunk)
            finally:
                chunks.close()
            reply = _reply(upstream, response.status_code, bytes(raw))
            raise StreamError(reply.error or 'provider-refused', cost=reply.cost)
        if response.headers.get('Content-Encoding', 'identity').lower() != 'identity':
            raise StreamError('provider-invalid-reply')
        if not response.headers.get('Content-Type', '').lower().startswith('text/event-stream'):
            raise StreamError('provider-invalid-reply')
        return ProviderStream(upstream, client, response, deadline)
    except StreamError:
        try:
            if response is not None:
                response.close()
        except Exception:
            pass
        client.close()
        raise
    except (httpx.ConnectError, httpx.ConnectTimeout, httpx.PoolTimeout):
        client.close()
        raise StreamError('provider-refused', cost=0) from None
    except httpx.HTTPError:
        if response is not None:
            try:
                response.close()
            except Exception:
                pass
        client.close()
        raise StreamError('send-unconfirmed') from None


def send(upstream, body, *, kind='recap', transport=None):
    """One bounded POST; an overall deadline is enforced even while a blocking read is stalled."""
    data = _upstream_body(upstream, body, kind=kind)
    headers = {'Authorization': f'Bearer {upstream.key}', 'Content-Type': 'application/json',
               'Accept': 'text/event-stream', 'Accept-Encoding': 'identity'}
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
