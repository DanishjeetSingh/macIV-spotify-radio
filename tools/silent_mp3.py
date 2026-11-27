#!/usr/bin/env python3
"""Writes a silent MP3 of a given length (MPEG-2 Layer III, 22.05 kHz mono,
8 kbit/s): the placeholder tracks the game lists in User Music. Their audio is
never decoded (the mod recognizes them by name); they only need to be real
MP3s of a real length.

    silent_mp3.py OUT.mp3 SECONDS
"""
import sys

RATE, BITRATE, SAMPLES_PER_FRAME = 22050, 8000, 576
HEADER = bytes([0xFF, 0xF3, 0x10, 0xC0])  # MPEG-2, Layer III, no CRC, 8 kbit/s, 22.05 kHz, mono


def main():
    out, seconds = sys.argv[1], float(sys.argv[2])
    frames = int(seconds * RATE / SAMPLES_PER_FRAME) + 1
    with open(out, "wb") as f:
        # 72 * bitrate / rate = 26.12 bytes a frame: pad one byte where the
        # running total falls behind, like an encoder does.
        exact = 72 * BITRATE / RATE
        total = 0.0
        written = 0
        for _ in range(frames):
            total += exact
            size = 26
            pad = int(total) - written - size >= 1
            header = bytearray(HEADER)
            if pad:
                header[2] |= 0x02
                size += 1
            # Side info (9 bytes for MPEG-2 mono) all zero: no main data, silence.
            f.write(bytes(header) + bytes(size - 4))
            written += size


if __name__ == "__main__":
    main()
