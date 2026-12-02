#!/usr/bin/env python3
import argparse
import sys
from pathlib import Path


SRGB_PROFILE = Path("/System/Library/ColorSync/Profiles/sRGB Profile.icc")
JFIF = b"JFIF\x00\x01\x01\x00\x00\x01\x00\x01\x00\x00"
SEGMENTS = {
    0xC0: ("SOF0", 9),
    0xC4: ("DHT", 18),
    0xDB: ("DQT", 65),
    0xDD: ("DRI", 2),
    0xDA: ("SOS", 6),
}


def scan_end(data, offset):
    has_entropy = False
    while (prefix := data.find(b"\xff", offset)) != -1:
        has_entropy |= prefix > offset
        offset = prefix + 1
        while offset < len(data) and data[offset] == 0xFF:
            offset += 1
        if offset == len(data):
            break
        marker = data[offset]
        if marker == 0xD9:
            if not has_entropy:
                raise ValueError("empty scan")
            if offset != len(data) - 1:
                raise ValueError("bytes after EOI")
            return
        if marker == 0x00:
            has_entropy = True
        elif not 0xD0 <= marker <= 0xD7:
            raise ValueError(f"unexpected marker FF{marker:02X} in scan")
        offset += 1
    raise ValueError("missing EOI")


def list_segments(data):
    if not data.startswith(b"\xff\xd8"):
        raise ValueError("missing SOI")
    print("SOI")
    offset = 2
    profile = SRGB_PROFILE.read_bytes()
    seen = set()
    while offset + 4 <= len(data) and data[offset] == 0xFF:
        marker = data[offset + 1]
        length = int.from_bytes(data[offset + 2:offset + 4], "big")
        end = offset + 2 + length
        if length < 2 or end > len(data):
            raise ValueError(f"invalid length for marker FF{marker:02X}")
        payload = data[offset + 4:end]
        if marker == 0xE0 and offset == 2 and payload == JFIF:
            label = "APP0 JFIF"
        elif marker == 0xE2 and marker not in seen and payload == b"ICC_PROFILE\x00\x01\x01" + profile:
            label = "APP2 ICC_PROFILE sRGB"
        elif marker in SEGMENTS:
            label, minimum = SEGMENTS[marker]
            if len(payload) < minimum:
                raise ValueError(f"short {label} payload")
        else:
            raise ValueError(f"forbidden marker or payload FF{marker:02X}")
        print(f"{label} ({len(payload)} bytes)")
        seen.add(marker)
        if marker == 0xDA:
            if not {0xC0, 0xC4, 0xDB, 0xE0, 0xE2}.issubset(seen):
                raise ValueError("missing baseline headers, JFIF, or the sRGB profile")
            scan_end(data, end)
            print("EOI")
            return
        offset = end
    raise ValueError("missing SOS")


def main():
    parser = argparse.ArgumentParser(description="List the structural segments and sRGB profile in an Argent preview.")
    parser.add_argument("jpeg", type=Path)
    args = parser.parse_args()
    try:
        list_segments(args.jpeg.read_bytes())
    except (OSError, ValueError) as error:
        print(f"jpeg-segments: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
