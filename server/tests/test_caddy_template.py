"""Caddy site template rendering: explicit envsubst leaves Caddy's own placeholders untouched."""
import json
import os
import re
import shutil
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
TEMPLATE = ROOT / 'deploy' / 'recap.caddy.template'
SUBST_VARS = ('RECAP_PUBLIC_HOST', 'RECAP_APPLE_APP_ID')
SUBST_SPEC = ' '.join(f'${name}' for name in SUBST_VARS)


def render_caddy_template(text, values):
    """Render `deploy/recap.caddy.template` with explicit-variable envsubst semantics."""
    if shutil.which('envsubst'):
        env = {**os.environ, **values}
        return subprocess.run(
            ['envsubst', SUBST_SPEC],
            input=text, text=True, capture_output=True, check=True, env=env,
        ).stdout
    pattern = re.compile(
        r'\$(?:(' + '|'.join(SUBST_VARS) + r')\b|\{(' + '|'.join(SUBST_VARS) + r')\})'
    )
    return pattern.sub(lambda m: values.get(m.group(1) or m.group(2), ''), text)


def test_caddy_template_renders_with_neutral_values_and_keeps_caddy_placeholders():
    raw = TEMPLATE.read_text()
    host = 'recap.example.com'
    app_id = 'TEAMID1234.com.example.recap'
    rendered = render_caddy_template(raw, {
        'RECAP_PUBLIC_HOST': host,
        'RECAP_APPLE_APP_ID': app_id,
        'RECAP_UPSTREAM': 'must-not-be-substituted:9999',
    })

    assert '${' not in rendered
    assert f'\n{host} {{\n' in rendered
    assert '{$RECAP_UPSTREAM:127.0.0.1:8850}' in rendered
    assert 'must-not-be-substituted' not in rendered

    aasa_match = re.search(r'handle /\.well-known/apple-app-site-association \{[^}]*respond `([^`]+)` 200', rendered, re.S)
    assert aasa_match is not None
    assert json.loads(aasa_match.group(1)) == {'webcredentials': {'apps': [app_id]}}


def test_compose_takes_the_server_identity_only_from_recap_env():
    """No owner's identity is a compose default: each value comes from the host's recap.env, or compose stops."""
    compose = (ROOT / 'deploy' / 'compose.yaml').read_text()
    example = (ROOT / 'deploy' / 'recap.env.example').read_text()
    for name in ('RECAP_APPLE_TEAM_ID', 'RECAP_APPLE_AUDIENCE', 'RECAP_APP_URL_SCHEME', 'RECAP_PASSKEY_RP_ID',
                 'RECAP_OAUTH_ISSUER', 'RECAP_PUBLIC_URL'):
        assert re.search(rf'{name}: \$\{{{name}:\?set {name} in \S+/recap\.env\}}', compose), name
        assert f'\n{name}=' in example
    assert 'RECAP_OWNER_TIME_ZONE: ${RECAP_OWNER_TIME_ZONE:-UTC}' in compose
    worker = (ROOT / 'deploy' / 'start-worker.sh').read_text()
    code = '\n'.join(line for line in worker.splitlines() if not line.lstrip().startswith('#'))
    assert 'RECAP_PUBLIC_URL' in code and not re.search(r'https://recap\.[a-z]', code)


def test_caddy_template_forwards_the_hosted_invite_page():
    raw = TEMPLATE.read_text()
    assert 'handle /cloud/invite {' in raw
    assert raw.index('handle /cloud/invite') < raw.index('handle {' + chr(10) + chr(9) + chr(9) + 'respond 404')
