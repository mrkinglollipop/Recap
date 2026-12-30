"""MCP5: interactive cards (MCP Apps, the io.modelcontextprotocol/ui extension, spec 2026-01-26).

A card is a predeclared `ui://` resource (mime type text/html;profile=mcp-app) that a tool names in
`_meta.ui.resourceUri`. A host that supports MCP Apps renders the tool's result in a sandboxed iframe by reading
that resource once; the page draws itself from the tool's `structuredContent` (delivered by the host in a
`ui/notifications/tool-result` message). A host that does not support it ignores the metadata and shows the normal
text/structured result, so the tools keep working everywhere.

Each page is one self-contained HTML document: inline CSS and script, no external requests, no network access
(the resource declares no CSP domains, so the host applies its default-deny policy). The one exception is the
moment card (PLAY1): its audio element plays the clip from this server's own origin, declared as its only resource
domain (MCP Apps maps resourceDomains to media-src, among others; the page's own CSP narrows it to media-src). Page text is always set with
textContent, never as HTML. The static pages hold no account data; data arrives only through the tool result.
"""
from pathlib import Path

CARD_MIME = 'text/html;profile=mcp-app'
DAY_URI = 'ui://recap/day'
CONVERSATION_URI = 'ui://recap/conversation'
MOMENT_URI = 'ui://recap/moment'

_ASSETS = Path(__file__).with_name('card_assets')

# Belt and braces with the host's own policy: the document itself refuses anything but inline code and data: images.
_CSP = "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src data:; connect-src 'none'"

_PAGE = """<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta http-equiv="Content-Security-Policy" content="{csp}">
<title>{title}</title>
<style>
{css}
</style>
</head>
<body>
<div id="app"></div>
<script>
{runtime}
</script>
<script>
{view}
</script>
</body>
</html>
"""


def _page(title, view_file, csp=_CSP):
    read = lambda name: (_ASSETS / name).read_text(encoding='utf-8')
    return _PAGE.format(csp=csp, title=title, css=read('card.css'), runtime=read('card.js'), view=read(view_file))


def day_html():
    return _page('Recap day', 'day.js')


def conversation_html():
    return _page('Recap conversation', 'conversation.js')


def moment_html(origin):
    """PLAY1: the one card that loads anything: the clip's audio, from this server's own origin and nothing else."""
    return _page('Recap moment', 'moment.js', csp=_CSP + f'; media-src {origin}')


def tool_meta(uri):
    """Tool `_meta` naming its card. The flat ui/resourceUri key is the spec's deprecated spelling, kept for older hosts."""
    return {'ui': {'resourceUri': uri, 'visibility': ['model', 'app']}, 'ui/resourceUri': uri}


def register(server, origin):
    """Register the card resources. The tools name them through tool_meta(). `origin` is this server's own."""
    resource_meta = {'ui': {'prefersBorder': True}}

    @server.resource(DAY_URI, name='recap_day_card', title='Recap day card', mime_type=CARD_MIME, meta=resource_meta,
                     description='Interactive card for get_day: the day\'s conversations and due follow-ups.')
    def day_card() -> str:
        return day_html()

    @server.resource(CONVERSATION_URI, name='recap_conversation_card', title='Recap conversation card',
                     mime_type=CARD_MIME, meta=resource_meta,
                     description='Interactive card for get_conversation: recap, follow-ups and transcript.')
    def conversation_card() -> str:
        return conversation_html()

    @server.resource(MOMENT_URI, name='recap_moment_card', title='Recap moment player', mime_type=CARD_MIME,
                     meta={'ui': {'prefersBorder': True, 'csp': {'resourceDomains': [origin]}}},
                     description='Interactive card for play_moment: plays the moment and shows its transcript lines.')
    def moment_card() -> str:
        return moment_html(origin)
