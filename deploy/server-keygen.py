#!/usr/bin/env python3
"""Create the server sealing keyring; never print key material.

Writes the keyring read by server/recap_server/server_keys.py (mode 0400): it seals
stored Apple refresh tokens. Keep an off-server copy. The mirror key and processing
master key are separate files.
"""
import argparse
import base64
import json
import os
from pathlib import Path
import secrets


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('path', type=Path)
    args = parser.parse_args()
    content = {'active': 'v1', 'keys': {'v1': base64.b64encode(secrets.token_bytes(32)).decode('ascii')}}
    fd = os.open(args.path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o400)
    with os.fdopen(fd, 'w') as stream:
        json.dump(content, stream)
        stream.write('\n')
        stream.flush()
        os.fsync(stream.fileno())
    print('Server keyring created (0400); keep an off-server recovery copy.')


if __name__ == '__main__':
    main()
