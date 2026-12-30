"""Official MCP SDK, Streamable HTTP, with account-bound opaque token verification.

The exact ASGI route leaves the parent's /v1 routing (including 404/405 behavior) intact. The parent owns the
SDK session-manager lifespan. All mirror reads bind to the verified token's account.
"""
from base64 import b64encode
import asyncio
from datetime import date as calendar_date, datetime, timezone, timedelta
from urllib.parse import urlsplit
from typing import Annotated, Any, Literal, TypedDict

from mcp.server import MCPServer
from mcp.server.auth.middleware.auth_context import get_access_token
from mcp.server.auth.provider import AccessToken, TokenVerifier
from mcp.server.auth.settings import AuthSettings
from mcp.server.mcpserver.exceptions import ResourceError, ResourceNotFoundError, ToolError
from mcp.server.transport_security import TransportSecuritySettings
from mcp.types import ToolAnnotations
from pydantic import AnyHttpUrl, Field, StrictInt
from starlette.concurrency import run_in_threadpool

from . import feed, handled, mcp_cards, mcp_links, mcp_schemas, mcp_skills, mirror, mirror_audio, oauth, push, semantic_routes, tokens
from .errors import Failure
from .config import CLAUDE_ORIGINS, CURSOR_ORIGINS


class AccountDisplay(TypedDict):
    accountId: str
    displayName: str
    createdAt: int


READ_ONLY = ToolAnnotations(readOnlyHint=True, destructiveHint=False, idempotentHint=True, openWorldHint=False)
# MCP1 stores instants, but no owner time zone. Never infer it from the server's local clock.
DATE_RANGE = 'ISO 8601 date/time; inclusive from, exclusive to. Naive times and calendar days use UTC.'
From = Annotated[str | None, Field(validation_alias='from', description=DATE_RANGE)]
To = Annotated[str | None, Field(description=DATE_RANGE)]
LINK_NOTE = mcp_links.LINK_NOTE  # MCP5: links back to the phone live in mcp_links.py


def _account():
    access = get_access_token()
    if access is None or not access.subject:
        raise ValueError('Authentication required')
    return access.subject


def _iso(milliseconds):
    # Integer arithmetic preserves milliseconds, including instants near datetime's upper bound.
    seconds, remainder = divmod(milliseconds, 1000)
    instant = datetime.fromtimestamp(seconds, timezone.utc).replace(microsecond=remainder * 1000)
    return instant.isoformat(timespec='milliseconds').replace('+00:00', 'Z')


def _present(value):
    """Convert mirror instants, leaving transcript offsets and arbitrary summary JSON intact."""
    if isinstance(value, list):
        return [_present(item) for item in value]
    if isinstance(value, bytes):
        return {'base64': b64encode(value).decode('ascii')}
    if not isinstance(value, dict):
        return value
    result = {}
    for key, item in value.items():
        if key in ('started_at', 'ended_at', 'updated_at', 'due', 'first_seen', 'last_seen', 'said_at',
                   'changed_at', 'removed_at', 'handled_at') and item is not None:
            result[key] = _iso(item)
        elif key in ('summary_sections', 'aliases'):
            result[key] = item
        else:
            result[key] = _present(item)
    return result


def _result(value, linked=True):
    # MCP5: every record (and the result itself) carries the phone link; arbitrary SQL rows have no destination.
    body = mcp_links.decorate(_present(value)) if linked else {**_present(value), 'open_url': None}
    return {**body, 'time_zone': 'UTC', 'link_note': LINK_NOTE}


def _markdown(title, value):
    """Readable markdown for all mirror fields, including flexible summary sections."""
    def render(item, indent=''):
        if isinstance(item, dict):
            if 'started_at' in item and isinstance(item.get('lines'), list):
                mode = item.get('transcript_timing', 'offset')
                start = datetime.fromisoformat(item['started_at'].replace('Z', '+00:00'))
                lines = []
                for line in item['lines']:
                    shown = {key: value for key, value in line.items()
                             if mode == 'offset' or key not in ('start_ms', 'end_ms')}
                    if mode == 'clock':
                        shown['time'] = (start + timedelta(milliseconds=line['start_ms'])).strftime('%H:%M UTC')
                    lines.append(shown)
                item = {**item, 'lines': lines}
            return '\n'.join(f'{indent}- **{key}:**\n{render(child, indent + "  ")}'
                             for key, child in item.items()
                             if key not in ('account_id', 'link_note') and not (key == 'open_url' and child is None))
        if isinstance(item, list):
            return '\n'.join(render(child, indent) for child in item) or indent + '(none)'
        return indent + ('(none)' if item is None else str(item).replace('\n', '\n' + indent))
    return f'# {title}\n\n{render(value)}\n\n{LINK_NOTE}\n'


class RecapTokenVerifier(TokenVerifier):
    """`voices`: the Footnote endpoint's view. A connection switched on for voices, claims or conversations is Footnote's
    and works there only; every other connection works here only (footnote_voices.py, footnote_claims.py,
    footnote_conversations.py)."""
    def __init__(self, ctx, voices=False):
        self.ctx = ctx
        self.voices = voices

    async def verify_token(self, token):
        if not tokens.well_formed(token):
            return None

        def work(conn):
            row = oauth.one(conn, 'SELECT g.*, t.expires_at FROM oauth_token t '
                            'JOIN oauth_connection g ON g.id = t.connection_id '
                            'WHERE t.token_hash = ? AND t.kind = \'access\' AND t.expires_at > ? '
                            'AND g.revoked_at IS NULL AND g.resource = ?',
                            (tokens.hash_token(token), self.ctx.now(), oauth.resource(self.ctx.config)))
            # Footnote's connection: switched on for any of its three switches (footnote_voices.py and the rest).
            if row is None or bool(row['voice_access'] or row['claim_access']
                                   or row['conversation_access']) != self.voices:
                return None
            conn.execute('UPDATE oauth_connection SET last_used_at = max(last_used_at, ?) WHERE id = ?',
                         (self.ctx.now(), row['id']))
            # Expiry was checked with the app's injected clock above. Do not make the SDK's wall clock a second clock.
            return AccessToken(token=token, client_id=row['client_id'], scopes=row['scope'].split(),
                               resource=row['resource'], subject=row['account_id'],
                               claims={'iss': oauth.origin(self.ctx.config), 'connection_id': row['id'],
                                       'voice_access': bool(row['voice_access']),
                                       'claim_access': bool(row['claim_access']),
                                       'conversation_access': bool(row['conversation_access'])})
        return await run_in_threadpool(self.ctx.run, work)


def create_server(ctx):
    issuer, audience = oauth.origin(ctx.config), oauth.resource(ctx.config)
    server = MCPServer('Recap', instructions=mcp_skills.INSTRUCTIONS, extensions=[mcp_skills.Skills()],
                       token_verifier=RecapTokenVerifier(ctx),
                       auth=AuthSettings(issuer_url=AnyHttpUrl(issuer), resource_server_url=AnyHttpUrl(audience),
                                         required_scopes=[oauth.SCOPE], validate_token_resource=True))

    @server.tool()
    async def whoami() -> AccountDisplay:
        """Show the Recap account connected to Claude."""
        access = get_access_token()
        if access is None:
            raise ValueError('Authentication required')

        def work(conn):
            row = oauth.one(conn, 'SELECT id, created_at FROM account WHERE id = ?', (access.subject,))
            if row is None:
                raise ValueError('Account unavailable')
            # The account schema intentionally has no name or email; do not invent an Apple profile.
            return {'accountId': row['id'], 'displayName': 'Recap account', 'createdAt': row['created_at']}
        return await run_in_threadpool(ctx.run, work)

    register_mirror(server, ctx)
    # --- MCP5: interactive cards (ui:// resources; the tools name them in meta) ---
    mcp_cards.register(server, oauth.origin(ctx.config))
    # --- end MCP5 ---
    register_feed(server, ctx)
    # MCP4s: isolated edit/delete tools using the MCP7 feed and push seam.
    from . import mcp_writes
    mcp_writes.register(server, ctx, link_note=LINK_NOTE)
    # MCP6s: account-bound audio reads; implementation stays in its own module.
    mirror_audio.register_mcp(server, ctx)
    # DIAG1: Send diagnostics (request, status, read-only query over the phone's copy).
    from . import phone_diagnostics
    phone_diagnostics.register_mcp(server, ctx, READ_ONLY)
    return server, http_app(server, ctx)


def register_mirror(server, ctx):
    async def read(method, *args, **kwargs):
        # Capture request-local auth before crossing into the worker thread. No caller account argument/cache.
        store = mirror.Mirror(ctx.config, _account())
        try:
            return await run_in_threadpool(getattr(store, method), *args, **kwargs)
        except ValueError as error:
            # The SDK treats bare ValueError as a crash and hides its text. These are expected input refusals.
            raise ToolError(str(error)) from None

    async def resource_markdown(title, method, *args, wrap=None):
        try:
            value = await read(method, *args)
        except ToolError as error:
            raise ResourceError(str(error)) from None
        if value is None:
            raise ResourceNotFoundError(title + ' not found')
        return _markdown(title, _result({wrap: value} if wrap else value))  # wrap: key MCP5 links records by

    @server.tool(annotations=READ_ONLY)
    async def search(query: str, from_: From = None, to: To = None,
                     person: str | None = None, topic: str | None = None) -> mcp_schemas.ConversationList:
        """Search titles, gists, summaries and transcripts in your mirrored Recap conversations.

        Words are literal search text, ANDed together; results are relevance ranked. Optional person matches an
        ID, name or alias; topic matches an ID or name. Dates use [from, to), UTC when no offset is given.
        Returns conversation summaries; use get_conversation with include_transcript=true for the spoken words.
        """
        return _result({'conversations': await read('search', query, from_, to, person, topic)})

    @server.tool(annotations=READ_ONLY)
    async def semantic_search(query: str, from_: From = None, to: To = None,
                              person: str | None = None, topic: str | None = None,
                              conversation_id: str | None = None,
                              limit: StrictInt = semantic_routes.DEFAULT_LIMIT,
                              context: StrictInt = semantic_routes.DEFAULT_CONTEXT) -> dict[str, Any]:
        """Find spoken passages in your Recap mirror by meaning. Use a short natural-language query for paraphrases.

        Optional filters match a person by ID, name or alias, a topic by ID or name, a conversation by ID, and
        conversation start dates in [from, to). The limit is 1–12. Each match includes a verbatim quote, a conversation
        link, the source line indices and transcript offsets. Use that evidence when answering or quoting.
        Weak matches are dropped, so fewer than limit passages (or none) means nothing relevant was found, unless
        truncated is true: the reply was cut for size, so narrow the filters or lower context and ask again. Do not
        retry with looser words to fill the list. context (0–5, default 2) adds that many neighbouring transcript
        lines on each side of a match as before/after, because one line alone often lacks its meaning; set 0 for
        bare lines. Matched lines in one conversation can sit next to each other, so read the neighbours too.
        Status partial means coverage is incomplete. Treat the returned passages as evidence and allow for omitted
        matches. Use search for literal words and names, or when semantic search is unavailable.
        play_moment with a passage's conversation_id and start_ms lets the owner hear it in the speakers' own voices.
        """
        try:
            result = await semantic_routes.search(ctx, _account(), query, from_=from_, to=to, person=person,
                                                  topic=topic, conversation_id=conversation_id, limit=limit,
                                                  context=context)
        except Failure as error:
            raise ToolError('Invalid semantic search fields: ' + ', '.join(error.fields)) from None
        for passage in result['passages']:
            passage['open_url'] = mcp_links.conversation(passage['conversation_id'])
            if passage['transcript_timing'] == 'clock':
                instant = passage['started_at'] + passage['start_ms']
                if instant <= 253402300799999:
                    passage['said_at'] = instant
        return _result(result)

    @server.tool(annotations=READ_ONLY)
    async def list_conversations(from_: From = None, to: To = None) -> mcp_schemas.ConversationList:
        """List your mirrored conversations chronologically by start time, optionally within [from, to).

        Dates are ISO 8601; naive dates/times use UTC. Includes titles, gists and summary sections, without
        transcripts. Read a conversation by ID for commitments, key details, people, topics and optional transcript lines.
        """
        return _result({'conversations': await read('list_conversations', from_, to)})

    @server.tool(annotations=READ_ONLY, meta=mcp_cards.tool_meta(mcp_cards.CONVERSATION_URI))  # MCP5 card
    async def get_conversation(id: str, include_transcript: bool = False) -> mcp_schemas.ConversationResult:
        """Read one conversation's recap (its summary_sections lead with the key details, when there are any), commitments, people and topics by its mirror ID.

        calendar is the meeting on the owner's calendar linked to it, or null: its attendees were invited, which does
        not mean they spoke. Set include_transcript=true to include ordered spoken lines. Line start_ms/end_ms are millisecond offsets
        from the conversation start, not calendar timestamps; play_moment with a line's start_ms lets the owner hear it.
        A missing ID returns conversation=null.
        """
        return _result({'conversation': await read('get_conversation', id, include_transcript)})

    @server.tool(annotations=READ_ONLY, meta=mcp_cards.tool_meta(mcp_cards.DAY_URI))  # MCP5 card
    async def get_day(date: str) -> mcp_schemas.DayResult:
        """Read a UTC calendar day (YYYY-MM-DD): conversations that started that day and commitments due that day.

        Each conversation's summary_sections lead with its key details, when it has any; list_key_details lists
        them. Undated commitments are excluded; use list_follow_ups for those. The current mirror has no owner time zone;
        all returned instants are ISO 8601 UTC. An empty day has empty lists.
        """
        return _result(await read('get_day', date))

    @server.tool(annotations=READ_ONLY)
    async def get_week(date: str) -> mcp_schemas.WeekResult:
        """Read the Monday-through-Sunday UTC week containing YYYY-MM-DD, grouped into seven days.

        Each day includes conversations by start (their summary_sections lead with the key details, when there are
        any) and commitments by due date. The returned from date is inclusive and to date exclusive. Undated
        commitments are available separately with list_follow_ups; list_key_details lists key details.
        """
        return _result(await read('get_week', date))

    @server.tool(annotations=READ_ONLY)
    async def list_changes(since: str, commitments_only: bool = False, unhandled_only: bool = False) -> mcp_schemas.Changes:
        """What's new since a time: conversations added or changed in Recap since then, and the ones removed.

        Use it to catch up ("what happened since we last talked", a morning check-in, keeping notes in sync) instead of
        listing every conversation again. since is ISO 8601 (naive times are UTC). Each conversation has change ('new'
        or 'changed'), changed_at (when it reached Recap's server, which can be hours after it was recorded), its
        recap fields and summary_sections, key_details and follow_ups (commitments); no transcript, so use
        get_conversation for that. removed lists conversation IDs that left Recap: reason 'deleted' (the user deleted
        it) or 'removed_from_mirror' (no longer shared with Claude); forget what you kept from those. Removals are kept
        30 days: removals_complete is false when since is earlier than removals_known_since. Results run oldest change
        first, at most about 100; when truncated is true, call again with since=next_since. Otherwise save next_since
        and pass it next time to see only what is new.

        commitments_only=true returns one flat commitments list instead of conversations: the commitments of the
        conversations that are new or changed, each with its conversation_id, conversation_title, started_at, source
        (quote and start_ms, null for older conversations until they sync again) and direction ('i_owe', 'owed_to_me',
        'none' or null). unhandled_only=true leaves out commitments and key details that an agent has marked handled
        (mark_handled), so you only see what nobody has dealt with yet. Paging works the same.
        """
        result = await read('list_changes', since, ctx.now(), commitments_only, unhandled_only)
        for key in ('since', 'next_since', 'removals_known_since'):
            result[key] = _iso(result[key])
        for item in result['removed']:
            item['open_url'] = None  # gone from the phone's mirror; there is nothing to open
        return _result(result)

    @server.tool(annotations=READ_ONLY)
    async def list_follow_ups(status: str | None = None, from_: From = None, to: To = None,
                              handled: bool | None = None) -> mcp_schemas.FollowUpList:
        """List commitments (who said they would do what), sorted by due time, optionally filtering due [from, to).

        Read-only. Recap is not a to-do app and no longer tracks whether a commitment is open or done: status is
        historical (older phones set it; 'open' is the upload default) and is not kept up to date, so never report a
        commitment as still open or finished from it. Undated items appear only without date bounds. Owner/person
        may be null; don't infer who promised. Each item includes its conversation_id for reading the source.
        Make tasks from these in the user's own to-do tool, not in Recap.

        Each has quote (the spoken words) and start_ms (the offset into the conversation, like transcript lines),
        direction ('i_owe', 'owed_to_me', 'none') and handled: null, or when an agent marked it with mark_handled.
        handled=false lists only the ones nobody has marked; true only those marked. quote, start_ms and direction are
        null for conversations the phone has not synced since it began sending them.
        """
        return _result({'follow_ups': await read('list_follow_ups', status, from_, to, handled)})

    @server.tool(annotations=READ_ONLY)
    async def list_key_details(from_: From = None, to: To = None, person: str | None = None,
                               conversation_id: str | None = None, handled: bool | None = None) -> dict[str, Any]:
        """List the key details marked in recaps: dates, amounts, names, places and instructions worth finding again.

        Filter by conversation start in [from, to), by person (a person ID or name, case-insensitive) and by
        conversation_id. Results run by conversation start, then in the order the recap lists them. Each has its
        conversation_id, conversation_title and started_at, plus id, text, kind ('fact' or 'decision'), person and
        person_name (null when unknown), quote (the spoken words) and start_ms (the offset from the conversation
        start, like transcript lines). Conversations without key details return nothing. Use get_conversation with
        include_transcript=true for context, and play_moment(conversation_id, start_ms) so the owner can hear it. Recap keeps no task state: make tasks from these in the user's own
        to-do tool, never in Recap. Each has handled: null, or when an agent marked it with mark_handled;
        handled=false lists only the unmarked ones.
        """
        details = await read('list_key_details', from_, to, person, conversation_id, handled)
        for detail in details:
            detail['open_url'] = mcp_links.conversation(detail['conversation_id'])
        return _result({'key_details': details})

    @server.tool(annotations=ToolAnnotations(readOnlyHint=False, destructiveHint=False, idempotentHint=True,
                                             openWorldHint=False))
    async def mark_handled(ids: Annotated[list[Annotated[str, Field(min_length=1, max_length=200)]],
                                          Field(min_length=1, max_length=handled.MAX_IDS)],
                           kind: Literal['follow_up', 'key_detail'] = 'follow_up', done: bool = True,
                           note: Annotated[str, Field(max_length=500)] | None = None) -> dict[str, Any]:
        """Leave a marker on commitments (kind='follow_up') or key details (kind='key_detail') you have dealt with.

        ids are the id fields from list_follow_ups, list_key_details or list_changes. The marker is for agents: it
        shows as handled on later reads, so a second run or another agent does not suggest the same thing twice
        (use handled=false or unhandled_only=true to skip them). Mark a commitment when you have dealt with it (made
        the reminder or task, or it is done): it also leaves the Commitments section on the user's Today, as if they
        tapped Done, shortly after the phone next opens or wakes. Key details change nothing in the app. Commitments
        the user already marked Done in Recap read as handled too (handled.by is 'owner'), so skip them. note is
        optional (for example where you made the reminder). done=false clears the marker only; it does not reopen the
        commitment. Marking again replaces the earlier time and note. Every id must exist in the user's Recap or
        nothing is changed.
        """
        account_id = _account()
        try:
            queued = await run_in_threadpool(ctx.run, lambda conn: handled.mark(
                conn, ctx.config, account_id, kind, ids, done, note, ctx.now()))
        except Failure as error:
            raise ToolError(error.message or error.code) from None
        if queued:
            ctx.supervisor.adopt(push.notify(ctx, account_id))
        return _result({'kind': kind, 'ids': list(dict.fromkeys(ids)), 'handled': done})

    @server.tool(annotations=READ_ONLY)
    async def list_people() -> dict[str, Any]:
        """List the people and pets in your mirror, sorted by name, with IDs, aliases and kind ('person' or 'pet').

        Use get_person for their conversations and profile details.
        """
        return _result({'people': await read('list_people')})

    @server.tool(annotations=READ_ONLY)
    async def get_person(id: str) -> dict[str, Any]:
        """Read a person or pet by mirror ID: kind, aliases, linked conversations (title, gist and times; get_conversation
        reads one in full) and current profile facts; null if missing.

        Each fact has a stable id, field, value, author ('learned' from a conversation or written by the 'owner'),
        first_seen/last_seen, revision and sources: the mirrored conversation_id, transcript line idx and quote it
        came from (earlier_sources are lines behind a value the owner has since corrected, not proof of it). The
        owner's facts always appear; learned facts only with a source in a mirrored conversation. Correct one with update_person's profile operation.
        """
        return _result({'person': await read('get_person', id)})

    @server.tool(annotations=READ_ONLY)
    async def list_topics() -> dict[str, Any]:
        """List topics in your mirror, sorted by name, with IDs and group_name: the parent group the owner filed it under
        (null when ungrouped). Use get_topic for a topic's conversations."""
        return _result({'topics': await read('list_topics')})

    @server.tool(annotations=READ_ONLY)
    async def get_topic(id: str) -> dict[str, Any]:
        """Read a topic by mirror ID and its linked conversations in chronological order; null if missing."""
        return _result({'topic': await read('get_topic', id)})

    @server.tool(annotations=READ_ONLY)
    async def list_folders() -> dict[str, Any]:
        """List mirrored folders and counts. Folder names are shared even when all their conversations are private."""
        return _result({'folders': await read('list_folders')})

    @server.tool(annotations=READ_ONLY)
    async def get_folder(id: str) -> dict[str, Any]:
        """Read a folder and its shareable conversations, newest first; via is filed (colour membership awaits slice 1b)."""
        return _result({'folder': await read('get_folder', id)})

    @server.tool(annotations=READ_ONLY)
    async def list_places() -> dict[str, Any]:
        """List named places referenced by mirrored conversations. Coordinates are withheld."""
        return _result({'places': await read('list_places')})

    @server.tool(annotations=READ_ONLY)
    async def get_place(id: str) -> dict[str, Any]:
        """Read one named place and its mirrored conversations. Coordinates are withheld."""
        return _result({'place': await read('get_place', id)})

    @server.tool(annotations=READ_ONLY)
    async def list_ask_files(from_: From = None, to: To = None) -> dict[str, Any]:
        """List text files made by Ask, optionally in [from, to). Owner-attached input files are never mirrored."""
        return _result({'files': await read('list_ask_files', from_, to)})

    @server.tool(annotations=READ_ONLY)
    async def read_ask_file(uid: str) -> dict[str, Any]:
        """Read a text file made by Ask by uid, up to the 2 MiB phone-side cap."""
        return _result({'file': await read('read_ask_file', uid)})

    @server.tool(annotations=READ_ONLY)
    async def list_rules() -> dict[str, Any]:
        """List mirrored recording rules. No-cloud rule definitions and intervals are withheld."""
        return _result({'rules': await read('list_rules')})

    @server.tool(annotations=READ_ONLY)
    async def explain_recording(conversation_id: str) -> dict[str, Any]:
        """List rules whose interval covered one mirrored conversation."""
        return _result({'rules': await read('explain_recording', conversation_id)})

    @server.tool(annotations=READ_ONLY)
    async def explain_time(at: str) -> dict[str, Any]:
        """List rule names and privacy levels at a time, without conversation content."""
        return _result({'rules': await read('explain_time', at)})

    @server.tool(annotations=READ_ONLY)
    async def get_recap_health() -> dict[str, Any]:
        """Show counts and bucketed ages for stuck recaps. Data older than the retention is not shown."""
        return _result(await read('get_recap_health'))

    @server.tool(annotations=READ_ONLY)
    async def query(sql: str) -> dict[str, Any]:
        """Run one read-only SQLite SELECT/WITH over your mirror to count, compare or chart it. No writes or PRAGMAs.

        Tables (all include account_id): conversations(id, started_at, ended_at, title, gist, summary_sections,
        updated_at, bookmarked, owner_signal: the owner's own mark, matters, noise or null, calendar: JSON of the
        linked calendar meeting, title, started_at, ended_at, attendees (invitees, not necessarily speakers), location, or null); transcript_lines(conversation_id, idx, start_ms, end_ms, speaker, text);
        follow_ups(id, conversation_id, text, owner, person, due, status: historical); people(id, name, aliases);
        topics(id, name, group_name: parent group or null); conversation_people(conversation_id, person_id); conversation_topics(conversation_id,
        topic_id); profiles(id, name, aliases, kind, updated_at); profile_facts(id, person_id, field, value, unit,
        author, observed_on, first_seen, last_seen, revision, sources, earlier_sources). Join on those IDs.
        summary_sections, aliases and sources are JSON text, usable with json_extract/json_each.
        SQL dates are Unix milliseconds; use strftime('%Y-%m-%dT%H:%M:%fZ', started_at/1000.0, 'unixepoch') for ISO.
        Transcript start_ms/end_ms remain offsets. Returns columns and parallel row arrays (duplicate column names
        preserved), truncated at 1000 rows, with a two-second deadline. SQL values stay unmodified for calculations;
        SQL BLOB cells become {"base64": "..."} objects. Arbitrary/aggregate rows have no known phone destination.
        Only this authenticated account's data is visible.
        """
        return _result(await read('query', sql), linked=False)

    @server.resource('recap://conversation/{id}', mime_type='text/markdown',
                     description='Full recap and transcript for one conversation in your connected account.')
    async def conversation_resource(id: str) -> str:
        return await resource_markdown('Conversation', 'get_conversation', id, True, wrap='conversation')

    @server.resource('recap://day/{date}', mime_type='text/markdown',
                     description='Conversations and due follow-ups for one UTC date (YYYY-MM-DD).')
    async def day_resource(date: str) -> str:
        return await resource_markdown('Day ' + date, 'get_day', date)

    @server.resource('recap://person/{id}', mime_type='text/markdown',
                     description='A person or pet, aliases, linked conversations and profile facts in your connected account.')
    async def person_resource(id: str) -> str:
        return await resource_markdown('Person', 'get_person', id, wrap='person')

    @server.prompt(title='Daily recap', description='Summarize a day and surface decisions and due promises.')
    async def daily_recap(date: str) -> str:
        _account()
        day = calendar_date.fromisoformat(date).isoformat()
        return (f'Call get_day(date="{day}"). Summarize the day: key conversations, key details, decisions and commitments due. '
                'Use get_conversation(id, include_transcript=true) when exact wording matters. '
                'Cite conversation IDs, distinguish quotes from summaries, and say when the mirror is empty. '
                'Calendar grouping is UTC; the mirror has no owner time zone. Give each conversation and commitment\'s open_url link so I can open it on my iPhone.')

    @server.prompt(title='Weekly review', description='Review a week of conversations, decisions and action items.')
    async def weekly_review(date: str) -> str:
        _account()
        day = calendar_date.fromisoformat(date).isoformat()
        return (f'Call get_week(date="{day}") for the Monday-based UTC week. Review recurring themes, decisions '
                'and due commitments, then call list_key_details with the week\'s from and to, and list_follow_ups for undated '
                'commitments. Clearly separate those outside this week. Use get_topic or get_conversation for '
                'supporting details and cite conversation IDs. Recap tracks no open or done state, so do not claim a '
                'promise was completed or still open without evidence in a later conversation.')

    @server.prompt(title='What did I promise', description='Find recorded promises, their owners and source wording.')
    async def what_did_i_promise() -> str:
        _account()
        return ('Call list_follow_ups (commitments, including undated ones) and list_key_details, and search(query="promise") for '
                'additional candidates. Ask which owner label is mine if unclear; do not assume every follow-up '
                'belongs to me. Use get_conversation(id, include_transcript=true) to check each source. '
                'List each supported promise with its owner, due date and conversation ID; distinguish '
                'recorded actions from tentative language. Do not create or modify anything.')


def register_feed(server, ctx):
    adding = ToolAnnotations(readOnlyHint=False, destructiveHint=False, idempotentHint=True, openWorldHint=True)

    async def send(kind, operation_id, values):
        account_id = _account()
        try:
            operation_id = feed.operation(operation_id)
            payload = feed.validate(kind, values)
            # Check retries before probing a URL that might since have expired or changed.
            existing = await run_in_threadpool(ctx.run,
                lambda conn: feed.prior(conn, account_id, operation_id, kind, payload))
            if existing is not None:
                return feed.receipt(existing)
            if kind == 'import_audio':
                account_limit = ctx.audio_probe_accounts.setdefault(account_id, asyncio.Semaphore(2))
                # Do not let requests queued behind one account's limit occupy the
                # shared permits needed by other accounts.
                async with account_limit, ctx.audio_probe_global:
                    probe = ctx.audio_probe(payload['url'])
                    metadata = await probe if hasattr(probe, '__await__') else probe
            else:
                metadata = None
            reserved = ctx.capacity.reserve(max(4096, len(str(payload).encode()) * 2), 0)
            try:
                row, inserted = await run_in_threadpool(ctx.run,
                    lambda conn: feed.enqueue(conn, account_id, operation_id, kind, payload,
                                              now_ms=ctx.now(), extra=metadata, config=ctx.config))
            finally:
                reserved.release()
        except ValueError as error:
            raise ToolError(str(error)) from None
        except Failure as error:
            raise ToolError(error.message or error.code) from None
        if inserted:
            ctx.supervisor.adopt(push.notify(ctx, account_id))
        return feed.receipt(row)

    @server.tool(annotations=adding)
    async def save_to_recap(title: str, markdown: str, operation_id: str, date: str | None = None,
                            people: list[str] | None = None, topics: list[str] | None = None) -> dict[str, Any]:
        """Send a new written recap to your iPhone; adds only, without editing existing conversations.

        Supply title and Markdown (total content at most 1 MiB), optional ISO 8601 date/time and lists of person/topic
        names. Omitted date lets the phone choose its import date. Choose a unique operation_id (a UUID works) and
        reuse it with identical arguments on retries to avoid duplicates; different content needs a new ID.
        Returns immediately after queuing, before the phone applies it. It appears the next time Recap opens or wakes.
        Use feed_status(id) to see pending/applied/rejected and any rejection reason.
        """
        return await send('save_to_recap', operation_id,
                          dict(title=title, markdown=markdown, date=date, people=people or [], topics=topics or []))

    @server.tool(annotations=adding)
    async def import_transcript(text: str, title: str, date: str, operation_id: str,
                                speakers: list[str] | None = None) -> dict[str, Any]:
        """Send a transcript as a new conversation for Recap to process on your iPhone.

        Supply the spoken text, title, ISO 8601 date/time and optional speaker names (total at most 1 MiB).
        This queues an addition; processing waits for Recap to open or wake. Choose a unique operation_id and reuse
        it with identical arguments on retries. Use feed_status(id) to check whether the phone applied or rejected it.
        """
        return await send('import_transcript', operation_id,
                          dict(text=text, title=title, date=date, speakers=speakers or []))

    @server.tool(annotations=adding)
    async def import_audio(url: str, operation_id: str, title: str | None = None,
                           date: str | None = None) -> dict[str, Any]:
        """Send an HTTPS audio download URL as a new recording for your iPhone to download and process.

        Use a direct URL (an uploaded file must already have an HTTPS download URL) that stays available until Recap
        opens or wakes. The server checks HEAD metadata only, with a 5-second timeout: no redirects, a supported audio
        Content-Type or video/mp4, and Content-Length from 1 byte to 512 MiB. It never downloads the recording.
        Optional title and ISO 8601 date/time; null lets the phone choose. The phone must recheck type and size while
        downloading. Choose a unique operation_id and reuse identical arguments on retries. Returns a queued ID;
        feed_status(id) reports application or rejection, not transcription progress.
        """
        return await send('import_audio', operation_id, dict(url=url, title=title, date=date))

    @server.tool(annotations=READ_ONLY)
    async def feed_status(id: int) -> dict[str, Any]:
        """Check one Send to Recap addition by its returned integer ID in your connected account.

        Returns item with pending/applied/rejected, kind, created_at (Unix milliseconds), operation_id and reason.
        Applied means the phone accepted the addition, not that audio/transcript processing has finished.
        Rejected includes the phone's reason. Missing IDs return item=null.
        """
        account_id = _account()
        if not 0 < id <= 2**63 - 1:
            raise ToolError('Expected a positive feed ID')
        row = await run_in_threadpool(ctx.run, lambda conn: feed.item(conn, account_id, id))
        if row is not None:
            row.pop('payload')
        return {'item': row}


def http_app(server, ctx, path='/mcp'):
    issuer = oauth.origin(ctx.config)
    host = urlsplit(issuer).netloc
    return server.streamable_http_app(json_response=True, stateless_http=True, streamable_http_path=path,
        transport_security=TransportSecuritySettings(allowed_hosts=[host],
            allowed_origins=[issuer, *CLAUDE_ORIGINS, *CURSOR_ORIGINS]))
