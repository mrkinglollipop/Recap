"""MCP5: links back to the phone for every read result.

The iOS app registers the app's URL scheme (Config/Info.plist, CFBundleURLTypes; configured via
RECAP_APP_URL_SCHEME, falling back to RECAP_APPLE_AUDIENCE). The only route its `onOpenURL` handles today is the
follow-up link `<scheme>://follow-up?item=<uid>` (Core/Handoff/RemindersHandoff.swift `link(itemUID:)`, opened by
App/Recaps/ReminderRecapLink.swift). Every route here follows that same form, `<scheme>://<host>?<query>`, so the
phone can add handlers without changing the contract:

    conversation  <scheme>://conversation?id=<conversation id>
    day           <scheme>://day?date=YYYY-MM-DD
    week          <scheme>://week?date=YYYY-MM-DD       (the Monday that starts the week)
    person        <scheme>://person?id=<person id>
    topic         <scheme>://topic?id=<topic id>
    follow-up     <scheme>://follow-up?item=<follow-up id>   (handled by the app today)

Mirror ids are the phone's own ids (MCP1: the path id is authoritative), so they are passed through unchanged.
"""
import os
from urllib.parse import quote

DEFAULT_SCHEME = 'com.example.recap'


def _scheme():
    return (os.environ.get('RECAP_APP_URL_SCHEME')
            or os.environ.get('RECAP_APPLE_AUDIENCE')
            or DEFAULT_SCHEME)


SCHEME = _scheme()

LINK_NOTE = ("open_url opens this item in the Recap app on the owner's iPhone using the app's URL scheme. "
             'It works only on that phone, not in a browser.')


def _link(host, name, value):
    scheme = os.environ.get('RECAP_APP_URL_SCHEME') or os.environ.get('RECAP_APPLE_AUDIENCE') or SCHEME
    return f'{scheme}://{host}?{name}={quote(str(value), safe="")}'


def conversation(id):
    return _link('conversation', 'id', id)


def day(date):
    return _link('day', 'date', date)


def week(date):
    return _link('week', 'date', date)


def person(id):
    return _link('person', 'id', id)


def topic(id):
    return _link('topic', 'id', id)


def follow_up(id):
    return _link('follow-up', 'item', id)


# What a dict means by the key it sits under. summary_sections/aliases hold arbitrary phone JSON: never walked.
_BY_KEY = {'conversations': conversation, 'conversation': conversation, 'follow_ups': follow_up,
           'people': person, 'person': person, 'topics': topic, 'topic': topic}
_OPAQUE = ('summary_sections', 'aliases', 'lines')


def _walk(node, key=None):
    if isinstance(node, list):
        return [_walk(item, key) for item in node]
    if not isinstance(node, dict):
        return node
    result = {k: _walk(v, k) for k, v in node.items() if k not in _OPAQUE}
    result.update({k: v for k, v in node.items() if k in _OPAQUE})
    if key == 'days' and 'date' in node:
        result['open_url'] = day(node['date'])
    elif key in _BY_KEY and node.get('id') is not None:
        result['open_url'] = _BY_KEY[key](node['id'])
    elif key in ('sources', 'earlier_sources') and node.get('conversation_id') is not None:
        # PRF1: a profile fact's source line opens its conversation.
        result['open_url'] = conversation(node['conversation_id'])
    return result


def envelope(value):
    """The link for the whole result: a day, a week, or the one record asked for; None for lists and SQL."""
    if not isinstance(value, dict):
        return None
    if 'date' in value and 'conversations' in value:
        return day(value['date'])
    if 'from' in value and 'days' in value:
        return week(value['from'])
    for key in ('conversation', 'person', 'topic'):
        record = value.get(key)
        if isinstance(record, dict) and record.get('id') is not None:
            return _BY_KEY[key](record['id'])
    return None


def decorate(value):
    """Return a copy of a mirror read with `open_url` on the result and on every record in it."""
    return {**_walk(value), 'open_url': envelope(value)}
