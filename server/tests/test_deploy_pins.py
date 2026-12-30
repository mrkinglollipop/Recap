"""The image pins live in deploy/pins.env; the Dockerfile and compose defaults must equal them.

The defaults exist so a host whose installed recap-deploy predates pins.env (it passes no build
args and no pins env file) still builds the same pinned image.
"""
import re
from pathlib import Path

DEPLOY = Path(__file__).resolve().parents[2] / 'deploy'
KEYS = ('PYTHON_IMAGE', 'UV_SHA256_AMD64', 'UV_SHA256_ARM64')


def _pins():
    lines = (DEPLOY / 'pins.env').read_text().splitlines()
    return dict(line.split('=', 1) for line in lines if line and not line.startswith('#'))


def test_dockerfile_arg_defaults_equal_the_pins():
    text = (DEPLOY / 'server.Dockerfile').read_text()
    pins = _pins()
    for key in KEYS:
        assert re.search(rf'^ARG {key}=(\S+)$', text, re.M).group(1) == pins[key], key


def test_compose_build_arg_defaults_equal_the_pins():
    text = (DEPLOY / 'compose.yaml').read_text()
    pins = _pins()
    for key in KEYS:
        assert re.search(rf'\${{{key}:-([^}}]+)}}', text).group(1) == pins[key], key
