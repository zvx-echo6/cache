#!/usr/bin/env python3
"""Generate/verify Cache-owned synthetic transfer data; no private source image.

The PNG is the source fixture, not the resized JPEG produced by phone import.
SHAKE-256 row streams are deterministic across Python versions. PNG compression
bytes may vary with zlib versions; compare the recorded SHA for the exact asset.
"""

import argparse
import hashlib
import json
from pathlib import Path
import struct
import zlib


WIDTH = HEIGHT = 2048
SEED = b"cache-owned-transfer-2048/v1/nonprivate-synthetic"
SIGNATURE = b"\x89PNG\r\n\x1a\n"


def chunk(kind, payload):
    return (struct.pack(">I", len(payload)) + kind + payload
            + struct.pack(">I", zlib.crc32(kind + payload) & 0xffffffff))


def row(y):
    pixels = bytearray(hashlib.shake_256(SEED + struct.pack(">I", y)).digest(WIDTH * 3))
    # A bounded geometric header: unique digest barcode, cyan cross, orange end.
    if y < 64:
        bits = hashlib.sha256(SEED).digest()
        for x in range(WIDTH):
            bit = (bits[(x // 8) // 8] >> (7 - (x // 8) % 8)) & 1
            color = (235, 235, 235) if bit else (24, 32, 48)
            if (x < 64 and (28 <= x < 36 or 28 <= y < 36)):
                color = (0, 220, 240)
            elif x >= WIDTH - 64:
                color = (255, 128, 0) if (x + y) % 32 < 16 else (32, 32, 32)
            pixels[x * 3:x * 3 + 3] = bytes(color)
    # Eight-pixel alternating border, independent of noisy interior.
    for x in range(WIDTH):
        if x < 8 or x >= WIDTH - 8 or y < 8 or y >= HEIGHT - 8:
            color = (255, 32, 160) if ((x // 32) + (y // 32)) % 2 else (0, 220, 240)
            pixels[x * 3:x * 3 + 3] = bytes(color)
    return b"\0" + pixels  # PNG filter None, one RGB scanline.


def generate(path):
    compressor = zlib.compressobj(6)
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("wb") as stream:
        stream.write(SIGNATURE)
        stream.write(chunk(b"IHDR", struct.pack(">IIBBBBB", WIDTH, HEIGHT, 8, 2, 0, 0, 0)))
        stream.write(chunk(b"tEXt", b"Description\0Cache-owned nonprivate synthetic transfer fixture v1"))
        pending = bytearray()
        for y in range(HEIGHT):
            pending.extend(compressor.compress(row(y)))
            if len(pending) >= 65536:
                stream.write(chunk(b"IDAT", pending))
                pending.clear()
        pending.extend(compressor.flush())
        if pending:
            stream.write(chunk(b"IDAT", pending))
        stream.write(chunk(b"IEND", b""))


def verify(path):
    data = path.read_bytes()
    assert data.startswith(SIGNATURE), "PNG signature"
    pos = len(SIGNATURE)
    kinds = []
    compressed = bytearray()
    while pos < len(data):
        assert pos + 12 <= len(data), "truncated chunk"
        size = struct.unpack_from(">I", data, pos)[0]
        end = pos + 12 + size
        assert end <= len(data), "chunk beyond file"
        kind = data[pos + 4:pos + 8]
        payload = data[pos + 8:pos + 8 + size]
        crc = struct.unpack_from(">I", data, pos + 8 + size)[0]
        assert crc == zlib.crc32(kind + payload) & 0xffffffff, "chunk CRC"
        kinds.append(kind)
        if kind == b"IHDR":
            assert len(kinds) == 1 and payload == struct.pack(">IIBBBBB", WIDTH, HEIGHT, 8, 2, 0, 0, 0)
        elif kind == b"IDAT":
            compressed.extend(payload)
        elif kind == b"IEND":
            assert size == 0 and end == len(data), "IEND/trailing bytes"
        else:
            assert kind == b"tEXt", "unexpected chunk"
        pos = end
    assert kinds[0] == b"IHDR" and kinds[-1] == b"IEND" and b"IDAT" in kinds
    decoder = zlib.decompressobj()
    expected_size = HEIGHT * (1 + WIDTH * 3)
    raw = decoder.decompress(compressed, expected_size + 1)
    assert len(raw) == expected_size and decoder.eof and not decoder.unused_data and not decoder.unconsumed_tail
    stride = 1 + WIDTH * 3
    for y in range(HEIGHT):
        assert raw[y * stride:(y + 1) * stride] == row(y), "pixel/filter mismatch"
    assert 11 * 1024 * 1024 < len(data) < 13 * 1024 * 1024, "source fixture size"
    return {"width": WIDTH, "height": HEIGHT, "color": "RGB8", "bytes": len(data),
            "sha256": hashlib.sha256(data).hexdigest(), "chunks": len(kinds),
            "zlib_version": zlib.ZLIB_VERSION, "zlib_runtime_version": zlib.ZLIB_RUNTIME_VERSION,
            "validated": "signature/chunks/CRC/IHDR/zlib/full deterministic pixels"}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    parser.add_argument("--verify-only", action="store_true")
    args = parser.parse_args()
    if not args.verify_only:
        generate(args.output)
    print(json.dumps(verify(args.output), sort_keys=True))


if __name__ == "__main__":
    main()
