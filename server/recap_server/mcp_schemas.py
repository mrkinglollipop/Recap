"""Output schemas for the main read tools, so clients can validate results and the model can read their shape.

Every type allows extra fields and none requires one, so a result the mirror grows new fields in (or a null where a
record is missing) still validates, and absent keys stay absent: nothing a client already reads changes.
"""
from typing import Annotated, Any, TypedDict

from pydantic import ConfigDict, Field


CONFIG = ConfigDict(extra='allow')


class Envelope(TypedDict, total=False):
    __pydantic_config__ = CONFIG
    open_url: Annotated[str | None, Field(description='Link that opens this result in Recap on the phone, or null.')]
    time_zone: Annotated[str | None, Field(description='Zone of every instant in the result (always UTC).')]
    link_note: Annotated[str | None, Field(description='How to show the open_url links to the owner.')]


class Conversation(TypedDict, total=False):
    __pydantic_config__ = CONFIG
    id: str | None
    title: str | None
    gist: str | None
    started_at: Annotated[str | None, Field(description='ISO 8601 UTC.')]
    ended_at: Annotated[str | None, Field(description='ISO 8601 UTC.')]
    updated_at: Annotated[str | None, Field(description='ISO 8601 UTC.')]
    summary_sections: Annotated[list[Any] | dict[str, Any] | None, Field(description="Recap sections: usually a list of {heading, body} objects, but an edited recap may hold an object keyed by heading.")]
    follow_ups: Annotated[list[Any] | None, Field(description='Commitments made in the conversation.')]
    people: list[Any] | None
    topics: list[Any] | None
    lines: Annotated[list[Any] | None, Field(description='Spoken lines; only with include_transcript=true.')]
    open_url: str | None


class FollowUp(TypedDict, total=False):
    __pydantic_config__ = CONFIG
    id: str | None
    conversation_id: str | None
    text: str | None
    owner: str | None
    due: Annotated[str | None, Field(description='ISO 8601 UTC, or null when undated.')]
    quote: str | None
    start_ms: int | None
    direction: Annotated[str | None, Field(description="'i_owe', 'owed_to_me', 'none' or null.")]
    handled: Any
    open_url: str | None


class Day(TypedDict, total=False):
    __pydantic_config__ = CONFIG
    date: str | None
    conversations: list[Conversation] | None
    follow_ups: list[FollowUp] | None
    open_url: str | None


class ConversationList(Envelope, total=False):
    __pydantic_config__ = CONFIG
    conversations: list[Conversation] | None


class ConversationResult(Envelope, total=False):
    __pydantic_config__ = CONFIG
    conversation: Annotated[Conversation | None, Field(description='null when the ID is unknown.')]


class DayResult(Envelope, Day, total=False):
    __pydantic_config__ = CONFIG


class WeekResult(Envelope, total=False):
    __pydantic_config__ = CONFIG
    days: list[Day] | None


class FollowUpList(Envelope, total=False):
    __pydantic_config__ = CONFIG
    follow_ups: list[FollowUp] | None


class Changes(Envelope, total=False):
    __pydantic_config__ = CONFIG
    since: str | None
    next_since: Annotated[str | None, Field(description='Pass as since next time; call again at once if truncated.')]
    truncated: bool | None
    conversations: Annotated[list[Conversation] | None, Field(description='New or changed since `since`.')]
    follow_ups: Annotated[list[Any] | None, Field(description='With commitments_only=true: one flat list.')]
    removed: list[Any] | None
