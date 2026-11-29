"""The deletion-vector decode vectors.

Valid vectors are built with the second reference, pyroaring: its
``BitMap.serialize()`` writes a 32-bit Roaring bitmap in the portable
format, and the 64-bit portable layout is framed around those bytes the way
the protocol defines — the bucket count, then each bucket's key and its
bitmap — behind the protocol's magic number. A vector file's record is
framed the way the reference kernel's own writer documents it: the version
byte, the size big-endian, the vector, and its CRC-32. The sets are chosen
to reach array, bitset and run containers in both widths, with and without
the offset header.

Refused vectors are built by hand, each to reach one refusal of the
decoder, with the exact variant and text written here.

A vector is a dict: ``name``, ``note``, ``offset``, ``size``, ``bytes_hex``,
and either ``codec: reads`` with ``positions`` — the rows it marks, as
inclusive ``[first, last]`` ranges — and what it is made of (``width``,
``form``, ``containers``, ``buckets``, ``cookies``, ``source``), or
``codec: refuses`` with ``variant`` and ``message``.
"""
import struct
import zlib

import deltatools as T
from pyroaring import BitMap

MAGIC = T.MAGIC


def ranges(positions):
    """Inclusive ``[first, last]`` ranges covering ``positions``."""
    out = []
    for p in positions:
        if out and out[-1][1] == p - 1:
            out[-1][1] = p
        else:
            out.append([p, p])
    return out


def describe(bitmap32):
    cookie, count, kinds = T.describe32(bitmap32)
    return {"cookie": cookie, "containers": kinds}


# ---- 32-bit bitmaps by hand, for the refusals -------------------------------------------


def description(key, card):
    return struct.pack("<HH", key, card - 1)


def array_container(values):
    return b"".join(struct.pack("<H", v) for v in values)


def bitset_container(values):
    words = [0] * 1024
    for v in values:
        words[v // 64] |= 1 << (v % 64)
    return b"".join(struct.pack("<Q", w) for w in words)


def run_container(runs):
    """``runs`` as (first, last) pairs, inclusive."""
    return struct.pack("<H", len(runs)) + b"".join(struct.pack("<HH", s, e - s) for s, e in runs)


def no_runs(containers):
    """A bitmap with the cookie 12346: ``containers`` as (key, card, payload)."""
    n = len(containers)
    out = struct.pack("<II", 12346, n)
    out += b"".join(description(k, c) for k, c, _ in containers)
    at = 8 + 4 * n + 4 * n
    for _, _, payload in containers:
        out += struct.pack("<I", at)
        at += len(payload)
    return out + b"".join(p for _, _, p in containers)


def with_runs(marks, containers, offsets=None):
    """A bitmap with the cookie 12347: ``marks`` as the indices of the run
    containers among ``containers``; an offset header from four containers on."""
    n = len(containers)
    out = struct.pack("<I", 12347 | ((n - 1) << 16))
    run_bits = bytearray((n + 7) // 8)
    for i in marks:
        run_bits[i // 8] |= 1 << (i % 8)
    out += bytes(run_bits)
    out += b"".join(description(k, c) for k, c, _ in containers)
    if n >= 4:
        at = len(out) + 4 * n
        for _, _, payload in containers:
            out += struct.pack("<I", at)
            at += len(payload)
    return out + b"".join(p for _, _, p in containers)


def data(bitmap32):
    """The vector's data over a 32-bit bitmap: the magic number, then the
    64-bit layout of one bucket."""
    return struct.pack("<I", MAGIC) + bitmap32


def one_bucket(key, bitmap32, count=1):
    return data(struct.pack("<Q", count) + struct.pack("<I", key) + bitmap32)


# ---- the valid vectors -----------------------------------------------------------------

ALL_FORMS = "6f3"  # the 64-bit vector inline, the same in a file's record, and a 32-bit bitmap alone


def sets():
    """The sets the vectors are built from: (label, what it reaches, the
    positions, the forms it is framed in). pyroaring writes a container as
    a run container whenever runs are the smaller spelling, so consecutive
    values never reach an array or a bitset container: those need values
    with gaps — two of every three here, the fewest ranges that still cost
    a run container more than the other kind. A form is kept few for the
    sets whose positions take the most text, so the corpus stays small."""
    pairs = [[x for k in range(n) for x in (3 * k, 3 * k + 1)] for n in (2048, 2049)]
    dense = [x for k in range(0, 16384, 8) for x in range(k, k + 7)]  # seven of every eight, a quarter of a container
    return [
        ("array_six", "an array container: the protocol's own example", [3, 4, 7, 11, 18, 29], ALL_FORMS),
        ("array_edges", "array containers holding a container's first and last values and one value each",
         [0, 65535, 65536, 131071, 196608 + 7, 262143], ALL_FORMS),
        ("array_sparse", "three array containers of one and two values", [1, 70000, 70001, 140000], ALL_FORMS),
        ("array_at_limit", "an array container of 4,096 values, the most an array container holds: two of every three",
         pairs[0], "6"),
        ("bitset_over_limit", "a bitset container of 4,098 values, just past what an array container holds: two of every three",
         pairs[1], "63"),
        ("bitset_dense", "a bitset container of 14,336 values: seven of every eight, over a quarter of a container",
         dense, "6"),
        ("run_one", "a run container of one run", list(range(10000)), ALL_FORMS),
        ("run_with_one", "a run container holding a run of one value, as pyroaring writes it",
         list(range(100)) + [500] + list(range(600, 610)), ALL_FORMS),
        ("run_two", "a run container of two runs", list(range(0, 500)) + list(range(600, 1100)), ALL_FORMS),
        ("runs_four", "four run containers: the cookie 12347 with an offset header",
         list(range(0, 101)) + list(range(65536, 65737)) + list(range(131072, 131373)) + list(range(196608, 197009)),
         ALL_FORMS),
        ("arrays_five", "five array containers: the cookie 12346 with an offset header",
         [65536 * k + v for k in range(5) for v in (1, 2, 3)], ALL_FORMS),
        ("mixed", "a run container, an array container, a bitset container and a run of one",
         list(range(0, 101)) + [65536 + 5, 65536 + 9, 65536 + 300, 65536 + 301]
         + [131072 + x for x in pairs[1]] + [196608 + 7], "6f"),
        ("run_full_container", "a run container holding every value of the second container",
         list(range(65536, 131072)), ALL_FORMS),
        ("top_rows", "the last positions a 32-bit row count holds", [2147483000, 2147483646, 2147483647], ALL_FORMS),
        ("all_rows", "every row of a forty-row file", list(range(40)), ALL_FORMS),
        ("empty", "no row at all", [], ALL_FORMS),
    ]


def valid():
    out = []

    def add(name, payload, offset, size, positions, width, form, note, source, made=None):
        entry = {"name": name, "codec": "reads", "offset": offset, "size": size, "bytes_hex": payload.hex(),
                 "positions": ranges(positions), "width": width, "form": form, "note": note, "source": source}
        if made:
            entry.update(made)
        out.append(entry)

    for label, note, positions, forms in sets():
        wanted = sorted(set(positions))
        buckets = {}
        for p in wanted:
            buckets.setdefault(p // 2 ** 32, []).append(p % 2 ** 32)
        made = [describe(BitMap(buckets[k]).serialize()) for k in sorted(buckets)]
        made64 = {"buckets": len(buckets), "containers": sorted({k for m in made for k in m["containers"]}),
                  "cookies": [m["cookie"] for m in made]}
        # the label's promise: the kind of container the set reaches is the kind pyroaring wrote
        first = label.split("_")[0]
        promised = {"arrays": "array", "runs": "run"}.get(first, first)
        if promised in ("array", "bitset", "run"):
            assert promised in made64["containers"], (label, made64["containers"])
            if promised == "array":
                assert "bitset" not in made64["containers"], (label, made64["containers"])
        payload = T.vector_bytes(wanted)
        if "6" in forms:
            add("64_" + label, payload, 0, len(payload), wanted, 64, "inline", note,
                "pyroaring 1.2.0 BitMap.serialize(), framed in the 64-bit layout behind the magic number", made64)
        if "f" in forms:
            add("file_" + label, T.vector_record(payload), 1, len(payload), wanted, 64, "file",
                note + " — in a file's record",
                "the same bytes in the record the reference kernel's writer describes", made64)
        if "3" in forms:
            bitmap32 = BitMap(wanted).serialize()
            made32 = describe(bitmap32)
            add("32_" + label, bitmap32, 0, len(bitmap32), wanted, 32, "32", note + " — a 32-bit bitmap alone",
                "pyroaring 1.2.0 BitMap.serialize()",
                {"buckets": 1, "containers": sorted(set(made32["containers"])), "cookies": [made32["cookie"]]})
    first = T.vector_bytes([3, 4, 7, 11, 18, 29])
    second = T.vector_bytes([0, 1, 2, 39])
    both = T.vector_record(first) + T.vector_record(second)
    made = {"buckets": 1, "cookies": [12347]}
    add("file_second_record", both, 1 + len(T.vector_record(first)), len(second), [0, 1, 2, 39], 64, "file",
        "the second vector in a file of two", "two records framed one after the other",
        dict(made, containers=["run"]))
    add("file_first_of_two", both, 1, len(first), [3, 4, 7, 11, 18, 29], 64, "file",
        "the first vector in a file of two", "two records framed one after the other",
        dict(made, containers=["array"], cookies=[12346]))
    add("file_after_junk", b"junk-junk" + T.vector_record(first) + b"tail", 10, len(first),
        [3, 4, 7, 11, 18, 29], 64, "file", "a record after bytes that are not its",
        "a record framed after eight bytes of junk", dict(made, containers=["array"], cookies=[12346]))
    add("inline_after_junk", b"junk" + first + b"tail", 4, len(first), [3, 4, 7, 11, 18, 29], 64, "inline",
        "an inline vector after bytes that are not its", "the inline bytes at offset 4",
        dict(made, containers=["array"], cookies=[12346]))
    # the reference kernel's own inline test vector, its text decoded as the log would decode it
    kernel = T.z85decode("^Bg9^0rr910000000000iXQKl0rr91000f55c8Xg0@@D72lkbi5=-{L")
    assert kernel == first, (kernel.hex(), first.hex())
    out.append({"name": "the reference kernel's inline test vector", "codec": "reads", "offset": 0,
                "size": len(kernel), "bytes_hex": kernel.hex(), "positions": ranges([3, 4, 7, 11, 18, 29]),
                "width": 64, "form": "inline", "note": "the inline vector the reference kernel's own tests read",
                "source": "the reference kernel's test text, Z85-decoded", "buckets": 1, "containers": ["array"],
                "cookies": [12346]})
    return out


# ---- the refused vectors ---------------------------------------------------------------


def need(what, count, remaining):
    unit = lambda n: "%d byte%s" % (n, "" if n == 1 else "s")  # noqa: E731
    verb = lambda n: "is" if n == 1 else "are"  # noqa: E731
    return "%s: %s %s needed and only %s %s left" % (what, unit(count), verb(count), unit(remaining), verb(remaining))


def refused():
    out = []

    def refuse(name, payload, offset, size, variant, message, note=""):
        out.append({"name": name, "codec": "refuses", "offset": offset, "size": size, "bytes_hex": payload.hex(),
                    "variant": variant, "message": message, "note": note})

    def whole_vector(name, payload, variant, message, note=""):
        refuse(name, payload, 0, len(payload), variant, message, note)

    good = T.vector_bytes([3, 4, 7, 11, 18, 29])
    whole = T.vector_record(good)
    stop = 1 + 4 + len(good)
    P, U = "ParseError", "Unsupported"
    six = [3, 4, 7, 11, 18, 29]
    array = BitMap(six).serialize()

    # the range asked for
    refuse("a negative offset", good, -1, 4, P, "delta: a deletion vector's offset -1 is negative")
    refuse("a negative size", good, 0, -1, P, "delta: a deletion vector's size -1 is negative")
    refuse("a range past the bytes", good, 4, 41, P,
           "delta: the bytes end at %d before a deletion vector at offset 4 with size 41" % len(good))
    refuse("an offset past the bytes", good, len(good) + 1, 0, P,
           "delta: the bytes end at %d before a deletion vector at offset %d with size 0" % (len(good), len(good) + 1))
    refuse("an empty range", good, 0, 0, P, "delta: byte 0: 0 bytes are too few for a deletion vector")
    refuse("three bytes", good[:3], 0, 3, P, "delta: byte 0: 3 bytes are too few for a deletion vector")
    # what lies at the offset
    whole_vector("neither a magic number nor a cookie", struct.pack("<I", 5) + good, P,
                 "delta: byte 0: 5 is neither a deletion vector's magic number nor a Roaring bitmap's cookie")
    refuse("a size spelled where the vector should be, with no magic number", b"\x00\x00\x00\x08\x00\x00\x00\x00", 0, 8, P,
           "delta: byte 4: 0 is not a deletion vector's magic number")
    whole_vector("the native magic number", struct.pack("<I", 1681511376) + good[4:], P,
                 "delta: byte 0: 1681511376 is neither a deletion vector's magic number nor a Roaring bitmap's cookie",
                 "the reference reader refuses it too, by another text")
    whole_vector("a magic number off by one", struct.pack("<I", MAGIC + 1) + good[4:], P,
                 "delta: byte 0: 1681511378 is neither a deletion vector's magic number nor a Roaring bitmap's cookie")
    # the record
    refuse("a record cut before its checksum", whole[:-1], 1, len(good), P,
           "delta: byte %d: the record's checksum lies past the bytes, which end at %d" % (stop, len(whole) - 1))
    damaged = bytearray(whole)
    damaged[-1] ^= 0xFF
    refuse("a record whose checksum is wrong", bytes(damaged), 1, len(good), P,
           "delta: byte %d: the record's checksum is %d and its bytes give %d"
           % (stop, struct.unpack(">I", bytes(damaged[-4:]))[0], zlib.crc32(good)))
    flipped = bytearray(whole)
    flipped[12] ^= 0x01
    refuse("a record whose bitmap is damaged", bytes(flipped), 1, len(good), P,
           "delta: byte %d: the record's checksum is %d and its bytes give %d"
           % (stop, zlib.crc32(good), zlib.crc32(bytes(flipped[5:-4]))),
           "one bit of the bitmap flipped: the checksum names the record before the bitmap is read")
    # the decoder reads the first four bytes at the offset as a
    # little-endian number, the way a magic number or a cookie is spelled:
    # here the record's big-endian size field read the other way round
    refuse("a record's size not matching its size field", whole, 1, len(good) - 4, P,
           "delta: byte 1: %d is neither a deletion vector's magic number nor a Roaring bitmap's cookie"
           % struct.unpack("<I", whole[1:5])[0])
    refuse("a record's size field smaller than a vector", b"\x01\x00\x00\x00\x07" + good + struct.pack(">I", 0), 1, 7, P,
           "delta: byte 1: %d is neither a deletion vector's magic number nor a Roaring bitmap's cookie"
           % struct.unpack("<I", b"\x00\x00\x00\x07")[0])
    # the 64-bit header
    whole_vector("a bucket count past the bytes", struct.pack("<I", MAGIC) + struct.pack("<Q", 100000), P,
                 "delta: byte 4: the header names 100000 buckets and 0 bytes remain")
    whole_vector("a bucket count past what is left", struct.pack("<I", MAGIC) + struct.pack("<Q", 2) + good[12:16], P,
                 "delta: byte 4: the header names 2 buckets and 4 bytes remain")
    refuse("a header cut inside the bucket count", good[:7], 0, 7, P, "delta: byte 4: " + need("the bucket count", 8, 3))
    # a key past the rows a 32-bit position holds is refused by name, at either width
    whole_vector("a bucket key past every row a file has", one_bucket(2 ** 31, array), U,
                 "delta: byte 12: bucket 0 has the key 2147483648, whose rows lie past the 2^31 positions a 32-bit row count holds",
                 "the reference reader aborts on this vector")
    whole_vector("a bucket beyond the rows a file has", one_bucket(1, array), U,
                 "delta: byte 12: bucket 0 has the key 1, whose rows lie past the 2^31 positions a 32-bit row count holds")
    whole_vector("bucket keys that repeat", data(struct.pack("<Q", 2) + struct.pack("<I", 0) + array + struct.pack("<I", 0) + array), P,
                 "delta: byte %d: bucket 1 has the key 0, which does not follow 0" % (12 + 4 + len(array)))
    # a 32-bit bitmap inside a bucket; a bucket takes at least twelve bytes
    # before anything of it is read, so the vector carries eight more
    whole_vector("a bucket whose bitmap has no cookie", one_bucket(0, struct.pack("<I", 99) + b"\x00" * 8), P,
                 "delta: byte 16: 99 is not a Roaring bitmap's cookie")
    whole_vector("a cookie naming more containers than a bitmap holds", one_bucket(0, struct.pack("<II", 12346, 70000)), P,
                 "delta: byte 16: the cookie names 70000 containers, past the 65536 a bitmap holds")
    whole_vector("a container count past the bytes", one_bucket(0, struct.pack("<II", 12346, 1000)), P,
                 "delta: byte 24: " + need("the container descriptions", 4000, 0))
    # a 32-bit bitmap on its own
    whole_vector("a container count past the bytes in a 32-bit bitmap", struct.pack("<II", 12346, 1000), P,
                 "delta: byte 8: " + need("the container descriptions", 4000, 0))
    whole_vector("run marks past the bytes", struct.pack("<I", 12347 | (65535 << 16)), P,
                 "delta: byte 4: " + need("the run containers' marks", 8192, 0))
    whole_vector("a 32-bit cookie with no count", struct.pack("<I", 12346), P,
                 "delta: byte 4: the bitmap ends before a byte it needs")
    whole_vector("a bitmap of two containers cut inside the descriptions", struct.pack("<III", 12346, 2, 0), P,
                 "delta: byte 8: " + need("the container descriptions", 8, 4))
    whole_vector("an offset header past the bytes", no_runs([(0, 1, array_container([1]))])[:-4], P,
                 "delta: byte 12: " + need("the container offsets", 4, 2))
    whole_vector("a run container's marks for one container, the mark cut", struct.pack("<I", 12347), P,
                 "delta: byte 4: " + need("the run containers' marks", 1, 0))
    whole_vector("container keys that repeat", no_runs([(5, 1, array_container([1])), (5, 1, array_container([1]))]), P,
                 "delta: byte 12: container 1 has the key 5, which does not follow 5")
    whole_vector("container keys out of order", no_runs([(7, 1, array_container([1])), (5, 1, array_container([1]))]), P,
                 "delta: byte 12: container 1 has the key 5, which does not follow 7")
    whole_vector("a bitmap claiming more rows than the reader materializes",
                 struct.pack("<II", 12346, 1025) + b"".join(description(i, 65536) for i in range(1025)), U,
                 "delta: byte 8: the deletion vector claims 67174400 rows, past the 67108864 this reader materializes at once",
                 "the descriptions alone claim the rows; no bit is read")
    # the containers
    whole_vector("an array container whose values repeat", no_runs([(0, 2, array_container([3, 3]))]), P,
                 "delta: byte 18: container 0 holds 3 after 3: an array container's values ascend")
    whole_vector("an array container whose values go back", no_runs([(0, 2, array_container([9, 3]))]), P,
                 "delta: byte 18: container 0 holds 3 after 9: an array container's values ascend")
    whole_vector("an array container cut inside its values", no_runs([(0, 5, array_container([1, 2]))]), P,
                 "delta: byte 16: " + need("the values of container 0", 10, 4))
    whole_vector("a bitset container with more bits than its cardinality", no_runs([(0, 4097, bitset_container(range(4098)))]), P,
                 "delta: byte 16: container 0 sets 4098 bits where its cardinality says 4097")
    whole_vector("a bitset container with fewer bits than its cardinality", no_runs([(0, 4098, bitset_container(range(4097)))]), P,
                 "delta: byte 16: container 0 sets 4097 bits where its cardinality says 4098")
    whole_vector("a bitset container cut short", no_runs([(0, 4097, bitset_container(range(4097))[:100])]), P,
                 "delta: byte 16: " + need("the bits of container 0", 8192, 100))
    whole_vector("a run container with no run", with_runs([0], [(0, 1, run_container([]))]), P,
                 "delta: byte 9: container 0 is a run container with no run")
    whole_vector("run containers cut inside their runs", with_runs([0], [(0, 3, struct.pack("<H", 10))]), P,
                 "delta: byte 11: " + need("the runs of container 0", 40, 0))
    whole_vector("a run past the end of its container", with_runs([0], [(0, 11, run_container([(65530, 65540)]))]), P,
                 "delta: byte 11: run 0 of container 0 ends at 65540, past 65535")
    whole_vector("a run touching the one before it", with_runs([0], [(0, 11, run_container([(0, 5), (6, 10)]))]), P,
                 "delta: byte 15: run 1 of container 0 starts at 6, at or next to the end of the run before it")
    whole_vector("a run inside the one before it", with_runs([0], [(0, 11, run_container([(0, 5), (5, 9)]))]), P,
                 "delta: byte 15: run 1 of container 0 starts at 5, at or next to the end of the run before it")
    whole_vector("a position past what a 32-bit row count holds", no_runs([(32768, 1, array_container([0]))]), U,
                 "delta: the deletion vector marks row 2147483648, past the 2^31 positions a 32-bit row count holds")
    # the bitmap against its size: it may stop short of it, never run past it
    refuse("the bitmap cut inside its size", good[:-1], 0, len(good) - 1, P,
           "delta: byte 32: " + need("the values of container 0", 12, 11))
    whole_vector("a 32-bit cookie that is no cookie", struct.pack("<I", 7), P,
                 "delta: byte 0: 7 is neither a deletion vector's magic number nor a Roaring bitmap's cookie")
    whole_vector("the magic number with no bucket count", struct.pack("<I", MAGIC), P,
                 "delta: byte 4: " + need("the bucket count", 8, 0))
    whole_vector("the magic number and half a bucket count", struct.pack("<I", MAGIC) + b"\x01\x02\x03\x04", P,
                 "delta: byte 4: " + need("the bucket count", 8, 4))
    return out


def padded():
    """Vectors with bytes after the bitmap, inside the size asked for: the
    reference reader reads such a vector by its bitmap alone, and so does
    the codec — a writer pads a vector."""
    out = []
    good = T.vector_bytes([3, 4, 7, 11, 18, 29])
    six = [3, 4, 7, 11, 18, 29]

    def add(name, payload, offset, size, positions, form, note):
        out.append({"name": name, "codec": "reads", "offset": offset, "size": size, "bytes_hex": payload.hex(),
                    "positions": ranges(positions), "width": 64, "form": form, "note": note,
                    "source": "the same vector with bytes added after it", "buckets": 1, "containers": ["array"],
                    "cookies": [12346]})

    add("inline_padded", good + b"\x00\x00\x00\x00", 0, len(good) + 4, six, "inline",
        "four bytes after an inline bitmap, inside its size")
    two = BitMap([3, 4]).serialize()
    out.append({"name": "32_padded", "codec": "reads", "offset": 0, "size": len(two) + 2, "bytes_hex": (two + b"\x00\x00").hex(),
                "positions": ranges([3, 4]), "width": 32, "form": "32", "note": "two bytes after a 32-bit bitmap, inside its size",
                "source": "pyroaring 1.2.0 BitMap.serialize(), with two bytes added", "buckets": 1, "containers": ["array"],
                "cookies": [12346]})
    empty = MAGIC.to_bytes(4, "little") + b"\x00" * 12  # no bucket, then four bytes of padding
    add("file_padded_record", T.vector_record(empty), 1, 16, [], "file",
        "a record whose data holds four bytes after its bitmap: the checksum covers them")
    return out


def vectors():
    return valid() + padded() + refused()
