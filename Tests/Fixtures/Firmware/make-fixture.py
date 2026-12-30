#!/usr/bin/env python3
"""Builds 3.0.21.zip: a synthetic MCUmgr update package shaped like Omi's public 3.0.21 release.

The images are not firmware. Each is a 512-byte MCUboot header (magic, header size, image size,
version 0.0.0+0), a body of deterministic filler bytes, and a TLV area holding the SHA-256 of
header and body, so the parser and Recap's checks see a well-formed package. No signature, no
third-party code. Run it from anywhere; it rewrites 3.0.21.zip and the zip's size and digest in
release-3.0.21.json, and is byte-for-byte reproducible.
"""
import hashlib, io, json, pathlib, struct, zipfile

HERE = pathlib.Path(__file__).resolve().parent
HEADER_SIZE = 512


def filler(seed: str, size: int) -> bytes:
    out, block = bytearray(), hashlib.sha256(seed.encode()).digest()
    while len(out) < size:
        out += block
        block = hashlib.sha256(block).digest()
    return bytes(out[:size])


def image(seed: str, body_size: int, load_address: int) -> bytes:
    # struct image_header: magic, load_addr, hdr_size, protect_tlv_size, img_size, flags, version (u8,u8,u16,u32), pad
    header = struct.pack('<IIHHII', 0x96F3B83D, load_address, HEADER_SIZE, 0, body_size, 0)
    header += struct.pack('<BBHI', 0, 0, 0, 0)
    header += bytes(HEADER_SIZE - len(header))
    signed = header + filler(seed, body_size)
    tlv = struct.pack('<HH', 0x10, 32) + hashlib.sha256(signed).digest()  # IMAGE_TLV_SHA256
    return signed + struct.pack('<HH', 0x6907, 4 + len(tlv)) + tlv  # IMAGE_TLV_INFO_MAGIC


def main() -> None:
    app = image('recap synthetic app core', 4096, 0x10200)
    net = image('recap synthetic net core', 2048, 0x1008000)
    manifest = {
        'format-version': 1, 'time': 1785956840, 'name': 'omi',
        'files': [
            {'type': 'application', 'board': 'omi', 'soc': 'nrf5340', 'load_address': 0x10200, 'image_index': '0',
             'slot_index_primary': '1', 'slot_index_secondary': '2', 'version_MCUBOOT': '0.0.0+0',
             'size': len(app), 'file': 'omi.signed.bin', 'modtime': 1785956822},
            {'type': 'application', 'board': 'omi/nrf5340/cpunet', 'soc': 'nrf5340', 'image_index': '1',
             'slot_index_primary': '3', 'slot_index_secondary': '4', 'load_address': 0x1008000, 'version': '1',
             'size': len(net), 'file': 'ipc_radio.bin', 'modtime': 1785956840},
        ],
    }
    buffer = io.BytesIO()
    with zipfile.ZipFile(buffer, 'w') as archive:
        for name, data in [('manifest.json', json.dumps(manifest, indent=4).encode()), ('omi.signed.bin', app), ('ipc_radio.bin', net)]:
            info = zipfile.ZipInfo(name, date_time=(2026, 11, 12, 0, 0, 0))
            info.compress_type = zipfile.ZIP_DEFLATED
            info.external_attr = 0o644 << 16
            archive.writestr(info, data)
    data = buffer.getvalue()
    (HERE / '3.0.21.zip').write_bytes(data)
    release_path = HERE / 'release-3.0.21.json'
    release = json.loads(release_path.read_text())
    asset = next(a for a in release['assets'] if a['name'].endswith('.zip'))
    asset['size'] = len(data)
    asset['digest'] = 'sha256:' + hashlib.sha256(data).hexdigest()
    release_path.write_text(json.dumps(release, indent=2) + '\n')
    print(len(data), asset['digest'])


if __name__ == '__main__':
    main()
