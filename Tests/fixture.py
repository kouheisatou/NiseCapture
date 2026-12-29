#!/usr/bin/env python3
"""Synthetic USB pipe input with jitter, one audio dropout and a clean EOF."""

import struct
import sys
import time


def run():
    if sys.stdin.buffer.readline() != b"test-stream\n":
        raise SystemExit("Expected the offline test stream")
    out = sys.stdout.buffer
    left = bytes((0, 0, 255, 255)) * (400 * 240)
    right = bytes((0, 255, 0, 255)) * (400 * 240)
    lower = bytes((255, 0, 0, 255)) * (320 * 240)
    for index in range(314):
        time.sleep(0.090 if index in (2, 100) else 0.004)
        audio = bytes(0 if index == 54 else 547 * 4)
        header = struct.pack("<8I", 0x3344534E, 1, 7, len(audio), 32728, index, 0, 0)
        out.write(header[:3])
        out.flush()
        out.write(header[3:] + left + right + lower + audio)
        out.flush()


if __name__ == "__main__":
    run()
