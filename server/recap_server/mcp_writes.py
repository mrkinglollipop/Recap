"""Claude edits queue against the mirror; only the writer phone changes the real records.

Payloads carry by='Claude' for the phone's activity/Undo presentation. Retry identity,
delivery, acknowledgement and best-effort wakeups are the MCP7 feed contract.
"""
import json
from typing import Annotated, Any, ClassVar, Literal

from mcp.server.auth.middleware.auth_context import get_access_token
from mcp.server.elicitation import AcceptedElicitation, ElicitationResult
from mcp.server.mcpserver import Context, Elicit, Resolve
from mcp.server.mcpserver.exceptions import ToolError
from mcp.types import ToolAnnotations
from mcp_types.version import is_version_at_least
from pydantic import AfterValidator, BaseModel, ConfigDict, Field, model_validator
from starlette.concurrency import run_in_threadpool

from . import mcp_links
from . import feed, mirror, oauth, push
from .errors import Failure


def nonblank(value):
    if not value.strip():
        raise ValueError('Must not be blank')
    return value


def iso_date(value):
    # Same date/time convention as the add tools; stay in the mirror's supported range.
    mirror.timestamp(value)
    return feed.Addition.iso_date(value)


Identifier = Annotated[str, Field(strict=True, min_length=1, max_length=200), AfterValidator(nonblank)]
Text = Annotated[str, Field(strict=True, min_length=1), AfterValidator(nonblank)]
Title = Annotated[Text, Field(max_length=1000)]
Name = Annotated[Text, Field(max_length=200)]
Date = Annotated[str, Field(strict=True), AfterValidator(iso_date)]
Names = Annotated[list[Name], Field(max_length=200)]
Index = Annotated[int, Field(strict=True, ge=0, lt=2**31)]


class Patch(BaseModel):
    model_config = ConfigDict(extra='forbid', strict=True)
    nullable_fields: ClassVar[frozenset[str]] = frozenset()

    @model_validator(mode='after')
    def changes_present(self):
        if not self.model_fields_set:
            raise ValueError('Supply at least one field to change')
        for name in self.model_fields_set:
            if getattr(self, name) is None and name not in self.nullable_fields:
                raise ValueError(f'{name} cannot be null; omit it to leave it unchanged')
        return self


class RecapPatch(Patch):
    title: Title | None = None
    gist: str | None = None
    summary_sections: list[Any] | dict[str, Any] | None = None


class PersonPatch(Patch):
    name: Name | None = None
    aliases: Names | None = None


class ProfileEdit(BaseModel):
    """PRF1: one typed profile correction, applied on the phone through the owner's own edit path with Undo."""
    model_config = ConfigDict(extra='forbid', strict=True)
    # op: the fields it takes; revision (from get_person) is optional on fact operations.
    SHAPES: ClassVar[dict[str, frozenset[str]]] = {
        'add': frozenset({'field', 'value'}), 'edit': frozenset({'fact_id', 'value'}),
        'remove': frozenset({'fact_id'}), 'move': frozenset({'fact_id', 'to_person'}),
        'stop_learning': frozenset({'field'}), 'set_kind': frozenset({'kind'})}
    op: Literal['add', 'edit', 'remove', 'move', 'stop_learning', 'set_kind']
    fact_id: Identifier | None = None
    field: Name | None = None
    value: Title | None = None
    to_person: Identifier | None = None
    kind: Literal['person', 'pet'] | None = None
    revision: Annotated[int, Field(strict=True, ge=0)] | None = None

    @model_validator(mode='after')
    def fits_op(self):
        given = {name for name in self.model_fields_set if name != 'op'}
        required = self.SHAPES[self.op]
        allowed = required | ({'revision'} if 'fact_id' in required else set())
        if not required <= given or not given <= allowed:
            raise ValueError(f"op {self.op} takes {', '.join(sorted(required))}"
                             + (' and optional revision' if 'revision' in allowed else '') + ', nothing else')
        for name in given:
            if getattr(self, name) is None:
                raise ValueError(f'{name} cannot be null')
        return self


class Confirm(BaseModel):
    """The one-field form a confirming client shows; accept with confirm=true goes ahead."""
    confirm: bool = Field(default=True, title='Go ahead', description='Leave on to go ahead.')


def can_confirm(context):
    """True when this request can ask the user: form elicitation over 2026-07-28 input-required rounds.

    The endpoint is stateless JSON, so older revisions' mid-call elicitation/create request has no stream to ride.
    A bare `elicitation: {}` counts as form support, as in the SDK.
    """
    capabilities = context.client_capabilities
    elicitation = capabilities.elicitation if capabilities is not None else None
    version = context.protocol_version
    return (elicitation is not None and (elicitation.form is not None or elicitation.url is None)
            and version is not None and is_version_at_least(version, '2026-07-28'))


def confirmed(outcome):
    return isinstance(outcome, AcceptedElicitation) and getattr(outcome.data, 'confirm', False)


CHAT_FIRST = (' If your app cannot show a confirmation, ask the owner in chat first; after a clear yes, call again with '
              'owner_confirmed_in_chat=true.')


def declined(kind, payload, hint=None):
    """Nothing is queued; say so plainly so Claude does not retry or report a change."""
    return {'state': 'not_sent', 'confirmed': False, 'kind': kind,
            'message': 'The user did not confirm, so nothing was changed.' + (hint or ''),
            'open_url': open_url(kind, payload)}


def require(conn, account_id, table, ident):
    # Table names only come from this module's fixed call sites.
    row = oauth.one(conn, f'SELECT * FROM mirror_{table} WHERE account_id = ? AND id = ?', (account_id, ident))
    if row is None:
        raise Failure(404, 'not-found', message=f'{table} id not found in your mirror')
    return row


def validate_references(conn, account_id, kind, payload):
    if 'conversation_id' in payload:
        require(conn, account_id, 'conversations', payload['conversation_id'])
    if kind in ('file_conversation', 'unfile_conversation'):
        require(conn, account_id, 'collections', payload['folder_id'])
    if kind == 'update_person':
        require_person(conn, account_id, payload['id'])
    if kind == 'set_topics':
        if len(payload['topic_ids']) != len(set(payload['topic_ids'])):
            raise Failure(422, 'invalid', message='topic_ids must not contain duplicates')
        for ident in payload['topic_ids']:
            require(conn, account_id, 'topics', ident)
    if kind == 'fix_transcript':
        if conn.execute('SELECT 1 FROM mirror_transcript_lines WHERE account_id = ? AND conversation_id = ? '
                        'AND idx = ?', (account_id, payload['conversation_id'], payload['idx'])).fetchone() is None:
            raise Failure(404, 'not-found', message='Transcript line idx not found in this conversation')
    if kind == 'create_reminder' and payload['follow_up_id'] is not None:
        row = require(conn, account_id, 'follow_ups', payload['follow_up_id'])
        if row['conversation_id'] != payload['conversation_id']:
            raise Failure(422, 'invalid', message='Follow-up does not belong to this conversation')


def require_person(conn, account_id, ident):
    """A person or pet in a mirrored conversation, or one with a mirrored profile document."""
    for table in ('people', 'profiles'):
        if oauth.one(conn, f'SELECT 1 FROM mirror_{table} WHERE account_id = ? AND id = ?', (account_id, ident)):
            return
    raise Failure(404, 'not-found', message='person id not found in your mirror')


def profile_base(conn, config, account_id, payload):
    """PRF1: check a profile operation against the mirror and pin the fact revision it was read at.

    The fact must belong to this person and be visible in the mirror (an owner fact, or a learned one with a source in a
    mirrored conversation); a supplied revision must
    match the mirror's. The phone applies only while its fact still has `base_revision`, so a later edit on the phone
    is reported as a conflict instead of being overwritten.
    """
    edit = payload['profile']
    if edit['op'] == 'move':
        if edit['to_person'] == payload['id']:
            raise Failure(422, 'invalid', message='to_person must be a different person')
        require_person(conn, account_id, edit['to_person'])
    if 'fact_id' not in edit:
        return None
    cipher = mirror.account_cipher(conn, config, account_id)
    row = conn.execute('SELECT revision, author, sources FROM mirror_profile_facts '
                       'WHERE account_id = ? AND id = ? AND person_id = ?',
                       (account_id, edit['fact_id'], payload['id'])).fetchone()
    mirrored = {r[0] for r in conn.execute('SELECT id FROM mirror_conversations WHERE account_id = ?', (account_id,))}
    revision, author, sources = (json.loads(cipher.decrypt(value)) for value in row) if row else (None, None, [])
    if author != 'owner' and not any(source['conversation_id'] in mirrored for source in sources):
        raise Failure(404, 'not-found', message='fact_id not found for this person in your mirror')
    if edit.get('revision') is not None and edit['revision'] != revision:
        raise Failure(409, 'conflict', message=f'This fact changed since it was read (revision is now {revision}). '
                                               'Read the person again with get_person.')
    return {'base_revision': revision}


def transcript_anchor(conn, config, account_id, payload):
    """FXC: the line Claude addressed, as mirrored now. idx alone is not stable once the phone resegments.

    The phone finds the line by its start time and applies only while its text still matches.
    """
    row = conn.execute('SELECT start_ms, text FROM mirror_transcript_lines '
                       'WHERE account_id = ? AND conversation_id = ? AND idx = ?',
                       (account_id, payload['conversation_id'], payload['idx'])).fetchone()
    cipher = mirror.account_cipher(conn, config, account_id)
    start_ms, text = (json.loads(cipher.decrypt(value)) for value in row)
    return {'anchor': {'start_ms': start_ms, 'text': text}}


def edit_base(conn, config, account_id, kind, payload):
    """What the mirror held for the fields Claude is replacing, queued with the write.

    The phone applies a replacing edit (recap title/gist, a person's name/aliases, a conversation's topics) only
    while its own value still equals this, so an edit the owner made on the phone before the feed applied is
    reported as a conflict instead of being overwritten. None when nothing is replaced or the mirror has no row.
    """
    cipher = mirror.account_cipher(conn, config, account_id)

    def read(value):
        return json.loads(cipher.decrypt(value))
    if kind == 'update_recap':
        fields = [field for field in ('title', 'gist') if field in payload['changes']]
        row = conn.execute('SELECT title, gist FROM mirror_conversations WHERE account_id = ? AND id = ?',
                           (account_id, payload['conversation_id'])).fetchone() if fields else None
        return {'base': {field: read(row[('title', 'gist').index(field)]) for field in fields}} if row else None
    if kind == 'update_person' and 'changes' in payload:
        fields = [field for field in ('name', 'aliases') if field in payload['changes']]
        row = conn.execute('SELECT name, aliases FROM mirror_people WHERE account_id = ? AND id = ?',
                           (account_id, payload['id'])).fetchone() if fields else None
        return {'base': {field: read(row[('name', 'aliases').index(field)]) for field in fields}} if row else None
    if kind == 'set_topics':
        rows = conn.execute('SELECT topic_id FROM mirror_conversation_topics WHERE account_id = ? AND conversation_id = ?',
                            (account_id, payload['conversation_id'])).fetchall()
        return {'base': {'topic_ids': sorted(row[0] for row in rows)}}
    return None


def open_url(kind, payload):
    """The phone link for what a write touched; None once the item is deleted."""
    if kind == 'delete_conversation':
        return None
    if kind == 'update_person':
        return mcp_links.person(payload['id'])
    if payload.get('conversation_id'):
        return mcp_links.conversation(payload['conversation_id'])
    return None


def register(server, ctx, *, link_note):
    editing = ToolAnnotations(readOnlyHint=False, destructiveHint=True, idempotentHint=True, openWorldHint=False)
    adding = ToolAnnotations(readOnlyHint=False, destructiveHint=False, idempotentHint=True, openWorldHint=False)
    external = ToolAnnotations(readOnlyHint=False, destructiveHint=False, idempotentHint=True, openWorldHint=True)

    async def send(kind, operation_id, **values):
        access = get_access_token()
        if access is None or not access.subject or oauth.SCOPE not in access.scopes:
            raise ToolError('Full recap scope required')
        account_id = access.subject
        try:
            operation_id = feed.operation(operation_id)
            payload = {'by': 'Claude', **values}
            encoded = json.dumps(payload, ensure_ascii=False, allow_nan=False).encode('utf-8')
            if len(encoded) > feed.TEXT_BYTES:
                raise ValueError('Content exceeds 1 MiB')

            def work(conn):
                # A retry still works after the phone applied a delete or removed the mirror.
                existing = feed.prior(conn, account_id, operation_id, kind, payload)
                if existing is not None:
                    return existing, False
                validate_references(conn, account_id, kind, payload)
                extra = transcript_anchor(conn, ctx.config, account_id, payload) if kind == 'fix_transcript' else None
                if kind == 'update_person' and 'profile' in payload:
                    extra = profile_base(conn, ctx.config, account_id, payload)
                elif kind in ('update_recap', 'update_person', 'set_topics'):
                    extra = edit_base(conn, ctx.config, account_id, kind, payload)
                return feed.enqueue(conn, account_id, operation_id, kind, payload, now_ms=ctx.now(),
                                    extra=extra)

            row, inserted = await run_in_threadpool(ctx.run, work)
        except (ValueError, UnicodeError) as error:
            raise ToolError(str(error)) from None
        except Failure as error:
            raise ToolError(error.message or error.code) from None
        if inserted:
            ctx.supervisor.adopt(push.notify(ctx, account_id))
        return {**feed.receipt(row), 'open_url': open_url(kind, payload), 'link_note': link_note}

    async def mirrored(context, table, ident, field):
        """A short label for the confirm question, or None; the tool's own validation reports a missing id."""
        access = get_access_token()
        if not can_confirm(context) or access is None or not access.subject:
            return None

        def work(conn):
            row = conn.execute(f'SELECT {field} FROM mirror_{table} WHERE account_id = ? AND id = ?',
                               (access.subject, ident)).fetchone()
            if row is None:
                return None
            value = json.loads(mirror.account_cipher(conn, ctx.config, access.subject).decrypt(row[0]))
            return value if isinstance(value, str) and value.strip() else None
        try:
            return await run_in_threadpool(ctx.run, work)
        except Exception:  # noqa: BLE001 - a label is optional; never fail the question on it
            return None

    async def queued(operation_id):
        """True when this operation_id already has a feed row: a retry of a confirmed change is not asked again.

        send() then returns that row (or reports a conflict for different content), so a retry never says
        "nothing changed" while the first call's change is still pending.
        """
        access = get_access_token()
        if access is None or not access.subject or not isinstance(operation_id, str):
            return False

        def work(conn):
            return conn.execute('SELECT 1 FROM change_feed WHERE account_id = ? AND operation_id = ?',
                                (access.subject, operation_id)).fetchone() is not None
        return await run_in_threadpool(ctx.run, work)

    async def ask(context, operation_id, question):
        # Clients that cannot show a confirm go ahead as before; the phone keeps Undo, and the skill tells
        # Claude to confirm in chat first.
        if not can_confirm(context) or await queued(operation_id):
            return Confirm(confirm=True)
        return Elicit(question, Confirm)

    async def confirm_delete_conversation(context: Context, conversation_id: str, operation_id: str,
                                          owner_confirmed_in_chat: bool = False) -> Elicit[Confirm] | Confirm:
        # A delete can be permanent (Undo is gone when the audio cannot be restored), so a client that cannot show a
        # confirm does not go ahead on its own: Claude asks the owner in chat and then says so with the flag.
        if not can_confirm(context) and not owner_confirmed_in_chat and not await queued(operation_id):
            return Confirm(confirm=False)
        title = await mirrored(context, 'conversations', conversation_id, 'title')
        named = f' \u201c{title}\u201d' if title else ''
        return await ask(context, operation_id, f'Delete the conversation{named} from Recap? You can undo it on your phone.')

    async def confirm_update_recap(context: Context, conversation_id: str, operation_id: str) -> Elicit[Confirm] | Confirm:
        title = await mirrored(context, 'conversations', conversation_id, 'title')
        named = f' of \u201c{title}\u201d' if title else ''
        return await ask(context, operation_id, f'Let Claude change the recap{named}? You can undo it on your phone.')

    DeleteConversation = Annotated[ElicitationResult[Confirm], Resolve(confirm_delete_conversation)]
    UpdateRecap = Annotated[ElicitationResult[Confirm], Resolve(confirm_update_recap)]

    @server.tool(annotations=adding)
    async def file_conversation(conversation_id: Identifier, folder_id: Identifier, operation_id: str) -> dict[str, Any]:
        """File a mirrored conversation in an existing folder on the writer phone, with Undo."""
        return await send('file_conversation', operation_id, conversation_id=conversation_id, folder_id=folder_id)

    @server.tool(annotations=editing)
    async def unfile_conversation(conversation_id: Identifier, folder_id: Identifier, operation_id: str) -> dict[str, Any]:
        """Remove one existing folder link on the writer phone, with Undo; the conversation is not deleted."""
        return await send('unfile_conversation', operation_id, conversation_id=conversation_id, folder_id=folder_id)

    @server.tool(annotations=editing)
    async def update_recap(conversation_id: Identifier, changes: RecapPatch, operation_id: str,
                           confirmation: UpdateRecap) -> dict[str, Any]:
        """Edit a mirrored recap's title, gist or summary_sections (list/object); omitted fields stay unchanged.

        Only when the user asks. Recap asks the user to confirm first where the client supports it; otherwise
        confirm in chat before calling. A declined confirm returns state not_sent and queues nothing. A title or gist
        you change is applied only while the phone still holds the text you read; if the owner changed it meanwhile,
        feed_status reports a rejection, so read the recap again.

        The change applies on the phone shortly, when Recap opens or wakes, marked by Claude with Undo.
        Choose a unique operation_id and reuse identical arguments on retries. Total payload limit is 1 MiB.
        Returns the feed id/state; feed_status(id) reports application or rejection.
        """
        if not confirmed(confirmation):
            return declined('update_recap', {'conversation_id': conversation_id})
        return await send('update_recap', operation_id, conversation_id=conversation_id,
                          changes=changes.model_dump(exclude_unset=True))

    @server.tool(annotations=adding)
    async def add_note(conversation_id: Identifier, text: Text, operation_id: str) -> dict[str, Any]:
        """Append a note to an existing mirrored conversation, marked by Claude with Undo.

        The change applies on the phone shortly, when Recap opens or wakes. Reuse operation_id and identical arguments
        on retries (1 MiB total limit). Returns feed id/state; feed_status checks it.
        """
        return await send('add_note', operation_id, conversation_id=conversation_id, text=text)

    @server.tool(annotations=editing)
    async def fix_transcript(conversation_id: Identifier, idx: Index, text: Text,
                             operation_id: str) -> dict[str, Any]:
        """Replace the text of one existing transcript line, addressed by its conversation and integer idx.

        Times and speaker stay unchanged. The change applies on the phone shortly, when Recap opens or wakes,
        marked by Claude with Undo. The line's mirrored start time and text are queued with it; if the phone's
        transcript changed that line meanwhile, feed_status reports a rejection and no other line is edited.
        Reuse operation_id with identical arguments on retries; total limit is 1 MiB. Returns feed id/state;
        feed_status checks it.
        """
        return await send('fix_transcript', operation_id, conversation_id=conversation_id, idx=idx, text=text)

    @server.tool(annotations=editing)
    async def update_person(id: Identifier, operation_id: str, changes: PersonPatch | None = None,
                            profile: ProfileEdit | None = None) -> dict[str, Any]:
        """Edit a mirrored person or pet: changes (name, aliases) or one profile operation, not both.

        changes: omit unchanged fields; [] clears aliases (at most 200 nonblank names of 200 characters).
        profile is one operation, fact ids and revisions from get_person: {op: 'add', field, value};
        {op: 'edit', fact_id, value}; {op: 'remove', fact_id}; {op: 'move', fact_id, to_person} when the fact is
        about someone else; {op: 'stop_learning', field} only when the owner says never to learn that field again;
        {op: 'set_kind', kind: 'person'|'pet'}. Fact operations take an optional revision; if the fact changed since,
        the call or feed_status reports a conflict. The change applies on the phone shortly, when Recap opens or wakes,
        marked by Claude with Undo. Reuse operation_id with identical arguments on retries; total limit is 1 MiB.
        Returns feed id/state; feed_status checks it.
        """
        if (changes is None) == (profile is None):
            raise ToolError('Supply either changes (name/aliases) or one profile operation')
        if profile is not None:
            return await send('update_person', operation_id, id=id, profile=profile.model_dump(exclude_unset=True))
        return await send('update_person', operation_id, id=id, changes=changes.model_dump(exclude_unset=True))

    @server.tool(annotations=editing)
    async def set_topics(conversation_id: Identifier, topic_ids: Annotated[list[Identifier], Field(max_length=200)],
                          operation_id: str) -> dict[str, Any]:
        """Replace a conversation's topics with at most 200 unique existing mirror topic ids; [] clears topics.

        The change applies on the phone shortly, when Recap opens or wakes, marked by Claude with Undo.
        Reuse operation_id with identical arguments on retries. Returns feed id/state; feed_status checks it.
       
        """
        return await send('set_topics', operation_id, conversation_id=conversation_id, topic_ids=topic_ids)

    @server.tool(annotations=external)
    async def create_reminder(conversation_id: Identifier, title: Title, operation_id: str,
                               due: Date | None = None, notes: str | None = None,
                               follow_up_id: Identifier | None = None) -> dict[str, Any]:
        """Queue an Apple Reminder linked to an existing conversation and optional follow-up from that conversation.

        due is optional ISO 8601 date/time (UTC when no offset). The change applies on the phone shortly, when Recap
        opens or wakes, marked by Claude; Reminders permission/application failures are reported by feed_status(id).
        Reuse operation_id with identical arguments on retries; total limit is 1 MiB. Returns feed id/state;
        The server never writes to Apple directly.
        """
        return await send('create_reminder', operation_id, conversation_id=conversation_id, title=title,
                          due=due, notes=notes, follow_up_id=follow_up_id)

    @server.tool(annotations=external)
    async def create_event(conversation_id: Identifier, title: Title, start: Date, end: Date, operation_id: str,
                            notes: str | None = None, location: str | None = None) -> dict[str, Any]:
        """Queue an Apple Calendar event linked to an existing conversation, marked by Claude.

        start/end are ISO 8601 date/times (UTC when no offset), with end after start. The change applies on the phone
        shortly, when Recap opens or wakes; Calendar permission/application failures are reported by feed_status(id).
        Reuse operation_id with identical arguments on retries; total limit is 1 MiB. Returns feed id/state;
        The server never writes to Apple directly.
        """
        if mirror.timestamp(end) <= mirror.timestamp(start):
            raise ToolError('end must be after start')
        return await send('create_event', operation_id, conversation_id=conversation_id, title=title,
                          start=start, end=end, notes=notes, location=location)

    @server.tool(annotations=editing)
    async def delete_conversation(conversation_id: Identifier, operation_id: str, confirmation: DeleteConversation,
                                  owner_confirmed_in_chat: bool = False) -> dict[str, Any]:
        """Delete an existing conversation on the phone, marked by Claude with Undo. Delete just deletes.

        Recap asks the user to confirm first where the client supports it. A client that cannot show that confirm
        is refused (state not_sent, nothing queued): ask the owner in chat, name the conversation, and only after a
        clear yes call again with owner_confirmed_in_chat=true. Never set it without that yes. A declined confirm
        also returns state not_sent and queues nothing.

        The change applies on the phone shortly, when Recap opens or wakes. The server mirror stays unchanged until
        the phone deletes its mirror copy. Reuse operation_id with identical arguments on retries. Returns feed id/state;
        feed_status checks it.
        """
        if not confirmed(confirmation):
            return declined('delete_conversation', {'conversation_id': conversation_id},
                            None if owner_confirmed_in_chat else CHAT_FIRST)
        return await send('delete_conversation', operation_id, conversation_id=conversation_id)
