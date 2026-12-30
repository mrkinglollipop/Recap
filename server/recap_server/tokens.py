"""Random bearer and link tokens: 32 random bytes, shown once, stored only as SHA-256."""
import hashlib
import re
import secrets

SHAPE = re.compile(r'[A-Za-z0-9_-]{43}\Z')


def new_token():
    return secrets.token_urlsafe(32)


def hash_token(token):
    return hashlib.sha256(token.encode('utf-8')).hexdigest()


def well_formed(token):
    return isinstance(token, str) and SHAPE.match(token) is not None
