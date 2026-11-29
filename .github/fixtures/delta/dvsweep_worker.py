"""The worker the bitmap sweep asks pyroaring in. It reads the bitmap and
the cases the generator wrote — each a truncation's length, a replacement's
place and value, or a random string's bytes — rebuilds every case from the
first still to answer on, and answers one line a case, flushing each: ``<number>
x`` when the bytes are no bitmap to hand it, ``<number> r`` where pyroaring
refuses them, ``<number> p <width> <count> <digest>`` where it decodes them.
Since it answers in order, a case it dies on is known as the first it did
not answer.

What makes the bytes a bitmap is the decoder's own rule, so the second
reference is asked about what the decoder reads: the magic number opens the
64-bit layout, which is handed to pyroaring without it; a Roaring cookie a
32-bit bitmap alone.

    python -I -X utf8 dvsweep_worker.py cases.json <first case to answer>
"""
import json
import struct
import sys

from pyroaring import BitMap, BitMap64

MASK = (1 << 64) - 1
FNV_OFFSET = 0xCBF29CE484222325
FNV_PRIME = 0x100000001B3
MAGIC = 1681511377


def digest(data):
    h = FNV_OFFSET
    for byte in data:
        h = ((h ^ byte) * FNV_PRIME) & MASK
    return "%d" % h


def framing(data):
    """The width of the bitmap the bytes spell and the bytes the Roaring
    reader gets, or ``(None, None)`` when they spell none."""
    if len(data) < 4:
        return None, None
    first = int.from_bytes(data[:4], "little")
    if first == MAGIC:
        return 64, data[4:]
    if first == 12346 or (first & 0xFFFF) == 12347:
        return 32, data
    return None, None


with open(sys.argv[1], encoding="utf-8") as fh:
    written = json.load(fh)
base = bytearray(bytes.fromhex(written["bitmap"]))
cases = written["cases"]
for number in range(int(sys.argv[2]), len(cases)):
    spec = cases[number]
    if spec[0] == "t":
        data = bytes(base[:spec[1]])
    elif spec[0] == "r":
        data = bytearray(base)
        data[spec[1]] = spec[2]
        data = bytes(data)
    else:
        data = bytes.fromhex(spec[1])
    width, payload = framing(data)
    if width is None:
        print("%d x" % number, flush=True)
        continue
    try:
        positions = list((BitMap64 if width == 64 else BitMap).deserialize(payload))
    except BaseException:  # noqa: BLE001 - a refusal is an exception of any kind
        print("%d r" % number, flush=True)
        continue
    packed = b"".join(struct.pack("<Q" if width == 64 else "<I", p) for p in positions)
    print("%d p %d %d %s" % (number, width, len(positions), digest(packed)), flush=True)
