"""One failure type for every refusal; `{error: code}`, optional static `message`, and bad-input `fields`."""


class Failure(Exception):
    def __init__(self, status, code, fields=None, *, message=None):
        super().__init__(code)
        self.status = status
        self.code = code
        self.fields = list(dict.fromkeys(fields or []))
        self.message = message

    def body(self):
        body = {'error': self.code}
        if self.fields:
            body['fields'] = self.fields
        if self.message is not None:
            body['message'] = self.message
        return body


def invalid(*fields):
    return Failure(422, 'invalid', fields)


def slowed():
    return Failure(429, 'slowed')


def busy():
    return Failure(503, 'busy')


def signed_out():
    return Failure(401, 'signed-out')


def not_found():
    return Failure(404, 'not-found')


def not_writer():
    return Failure(409, 'not-writer')


def bad_key():
    return Failure(422, 'bad-key')


def apple_refused(status=401):
    """Apple verification or nonce refusal: 401 at sign-in, 403 at proof. It never says which check failed."""
    return Failure(status, 'apple-refused')


def apple_signups_closed():
    """The verified sign-in would need a new account, but this server is closed to sign-ups."""
    return Failure(401, 'apple-signups-closed')


def apple_unavailable():
    """Apple's signing keys could not be had. Answered 503, so `Retry-After` comes with it (app.py)."""
    return Failure(503, 'apple-unavailable')


def proof_needed():
    return Failure(403, 'proof-needed')

def unknown_key():
    return Failure(409, 'unknown-key')

def key_superseded():
    return Failure(409, 'key-superseded')

def conflict():
    return Failure(409, 'conflict')

def code_changed():
    return Failure(409, 'code-changed')

def apple_in_use():
    return Failure(409, 'apple-in-use')

def already_linked():
    return Failure(409, 'already-linked')
