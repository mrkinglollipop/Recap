"""The tappable hosted invitation page and the operator link beside an invitation code."""
import base64
import hashlib
import json
import re

from conftest import Harness
from recap_server import clock
from recap_server.__main__ import main
from recap_server.hosted_invites import invitation_link


def test_invite_page_is_only_served_when_hosted_is_on(tmp_path):
    off = Harness(tmp_path / 'off')
    with off.client() as client:
        response = client.get('/cloud/invite')
        assert response.status_code == 404
        assert response.json() == {'error': 'not-found'}

    on = Harness(tmp_path / 'on', hosted_enabled=True, apple_audience='com.example.test')
    with on.client() as client:
        response = client.get('/cloud/invite')
        assert response.status_code == 200
        assert response.headers['content-type'].startswith('text/html')
        assert response.headers['cache-control'] == 'no-store'
        assert response.headers['referrer-policy'] == 'no-referrer'
        csp = response.headers['content-security-policy']
        assert "default-src 'none'" in csp
        assert "style-src 'unsafe-inline'" in csp
        assert "frame-ancestors 'none'" in csp
        assert 'unsafe-eval' not in csp
        html = response.text
        script = re.search(r'<script>(.*?)</script>', html, re.S).group(1)
        digest = base64.b64encode(hashlib.sha256(script.encode('utf-8')).digest()).decode('ascii')
        assert f"script-src 'sha256-{digest}'" in csp
        assert 'data-scheme="com.example.test"' in html
        assert 'Open in Recap' in html
        assert 'Have an invitation?' in html
        assert 'location.hash' in html
        assert 'textContent' in html
        assert 'innerHTML' not in html
        assert '<script src' not in html and '<link' not in html and 'url(' not in html
        assert 'https://' not in html and 'http://' not in html


def test_invite_page_escapes_the_configured_scheme(tmp_path):
    harness = Harness(tmp_path, hosted_enabled=True, apple_audience='com.example.test')
    with harness.client() as client:
        html = client.get('/cloud/invite').text
        assert html.count('data-scheme=') == 1
        assert 'data-scheme="com.example.test"' in html
        assert '__SCHEME__' not in html and '__SCRIPT__' not in html


def test_operator_invite_prints_the_page_link_only_when_the_public_address_is_set(tmp_path, monkeypatch, capsys):
    harness = Harness(tmp_path, hosted_enabled=True)
    monkeypatch.setenv('RECAP_DATA_DIR', str(harness.data_dir))
    monkeypatch.setattr(clock.SYSTEM, 'now_ms', harness.clock.now_ms)
    monkeypatch.delenv('RECAP_PUBLIC_URL', raising=False)
    main(['hosted-invite-create', '--expires-in-hours', '1'])
    without = json.loads(capsys.readouterr().out)
    assert 'link' not in without

    monkeypatch.setenv('RECAP_PUBLIC_URL', 'https://recap.example.com/')
    main(['hosted-invite-create', '--expires-in-hours', '1'])
    with_link = json.loads(capsys.readouterr().out)
    assert with_link['link'] == 'https://recap.example.com/cloud/invite#code=' + with_link['code']
    assert with_link['code'] != without['code']


def test_invitation_link_needs_a_plain_https_public_address():
    assert invitation_link('', 'abc') is None
    assert invitation_link('http://recap.example.com', 'abc') is None
    assert invitation_link('https://recap.example.com/path', 'abc') is None
    assert invitation_link('https://user@recap.example.com', 'abc') is None
    assert invitation_link('https://recap.example.com', 'a_b-c') == 'https://recap.example.com/cloud/invite#code=a_b-c'
