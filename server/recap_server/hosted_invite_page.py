"""The public invitation page for a hosted test link (no session, no account data).

The code stays in the URL fragment, so it never reaches the server or its logs. The page is a
single static document with one inline script, one button and no outside resources.
"""
import base64
import hashlib
import re
from html import escape

from fastapi.responses import HTMLResponse

from .errors import not_found
from .mcp_links import DEFAULT_SCHEME

SCRIPT = """(() => {
  const code = document.getElementById('code');
  const label = document.getElementById('code-label');
  const open = document.getElementById('open');
  const where = document.getElementById('where');
  const invalid = document.getElementById('invalid');
  let raw = '';
  try {
    raw = new URLSearchParams(location.hash.slice(1)).get('code') || '';
  } catch (error) {
    raw = '';
  }
  if (!/^[A-Za-z0-9_-]{1,128}$/.test(raw)) {
    invalid.hidden = false;
    return;
  }
  const scheme = document.body.dataset.scheme || '';
  code.textContent = raw;
  open.setAttribute('href', scheme + '://cloud/invite?code=' + encodeURIComponent(raw));
  open.hidden = false;
  label.hidden = false;
  code.hidden = false;
  where.hidden = false;
})();"""

_SCRIPT_HASH = base64.b64encode(hashlib.sha256(SCRIPT.encode('utf-8')).digest()).decode('ascii')

CSP = (
    "default-src 'none'; "
    f"script-src 'sha256-{_SCRIPT_HASH}'; "
    "style-src 'unsafe-inline'; "
    "img-src 'none'; font-src 'none'; connect-src 'none'; object-src 'none'; "
    "base-uri 'none'; form-action 'none'; frame-ancestors 'none'"
)

SCHEME = re.compile(r'[A-Za-z][A-Za-z0-9.-]{0,127}')

PAGE = """<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Recap Cloud Invitation</title>
<style>
:root { color-scheme: light dark; }
[hidden] { display: none !important; }
body { font: 17px/1.5 -apple-system, BlinkMacSystemFont, "Helvetica Neue", sans-serif; max-width: 520px;
       margin: 0 auto; padding: 32px 20px; }
h1 { font-size: 28px; margin: 0 0 12px; }
p { margin: 0 0 16px; }
.quiet { opacity: .7; }
code { display: block; font: 600 20px/1.4 ui-monospace, SFMono-Regular, Menlo, monospace;
       padding: 12px 14px; border: 1px solid rgba(127, 127, 127, .45); border-radius: 10px;
       overflow-wrap: anywhere; margin: 8px 0 16px; }
.button { display: block; text-align: center; text-decoration: none; font-weight: 600;
          padding: 14px 18px; min-height: 48px; box-sizing: border-box; border-radius: 999px;
          color: #fff; background: #005cb8; margin: 20px 0 16px; }
.button:focus-visible { outline: 3px solid Highlight; outline-offset: 2px; }
</style>
</head>
<body data-scheme="__SCHEME__">
<main>
<h1>Recap Cloud invitation</h1>
<p>See the terms in Recap before you join.</p>
<a id="open" class="button" role="button" hidden>Open in Recap</a>
<p id="code-label" class="quiet" hidden>Invitation code</p>
<code id="code" hidden></code>
<p id="where" class="quiet" hidden>If the button does nothing, open Recap, tap “Have an invitation?”, and type this code.</p>
<p id="invalid" hidden>This link is missing an invitation code. Ask for a new invitation.</p>
</main>
<script>__SCRIPT__</script>
</body>
</html>
"""


def page(scheme):
    safe = scheme if isinstance(scheme, str) and SCHEME.fullmatch(scheme) else DEFAULT_SCHEME
    return PAGE.replace('__SCHEME__', escape(safe, quote=True)).replace('__SCRIPT__', SCRIPT)


def register(app, ctx):
    @app.get('/cloud/invite')
    async def cloud_invite():
        if not ctx.config.hosted_enabled:
            raise not_found()
        return HTMLResponse(page(ctx.config.apple_audience), headers={
            'Cache-Control': 'no-store',
            'Referrer-Policy': 'no-referrer',
            'Content-Security-Policy': CSP,
            'X-Content-Type-Options': 'nosniff',
        })
