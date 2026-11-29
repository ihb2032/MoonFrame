"""The malformed-input sweep: every truncation of every commit file of one
small table, single-byte replacements and random byte strings — over the
commits and over one deletion-vector bitmap — each handed to a reference
(deltalake 1.7.0 for the commits, pyroaring 1.2.0 for the bitmap), with the
reference's answer written to ``sweep.json``, beside this script.

The mutated bytes are not written: the codec's test draws them again. Both
sides run the same SplitMix64 stream from the same two named seeds and apply
the same rules — ``log_cases`` and ``bitmap_cases`` here are those rules — so
the corpus holds only what the reference answered: ``r`` where it refused,
the number of a plan where it read a log, ``[width, count, digest]`` of the
positions where it decoded a bitmap, ``c`` where it crashed and ``x`` where
the bytes were no bitmap to hand it. Two facts let the test prove both sides
drew the same numbers: the seeds, and every number each stream drew folded
together (``streams``).

pyroaring is asked in a subprocess that is respawned when it dies, since
its deserializer panics on some input.
"""
import json
import os
import shutil
import subprocess
import sys
import tempfile
from urllib.parse import unquote

import deltatools as T

MASK = (1 << 64) - 1
FNV_OFFSET = 0xCBF29CE484222325
FNV_PRIME = 0x100000001B3

SEED_REPLACEMENT = 0x44454C5432303236  # the eight bytes of "DELT2026"
SEED_RANDOM = 0x44454C5432303237  # the eight bytes of "DELT2027"
REPLACEMENTS = 200
RANDOM = 200
# the two alphabets a random string's bytes may be drawn from, beside every byte
TEXT = b'{}[]":,\\0123456789abcdefijnorstuw.+- \n'
SIGNS = b'{}":,\n'
TABLE = "several_appends"
WORKER = os.path.join(os.path.dirname(os.path.abspath(__file__)), "dvsweep_worker.py")

# the codec's digest over its own answers, as its test prints it: written
# here once, and from then on the test fails when the codec's answer to any
# case of the sweep changes. The same two numbers on every target.
CODEC_LOG_DIGEST = "11234358368503093184"
CODEC_BITMAP_DIGEST = "9976486452243156462"


class SplitMix:
    """SplitMix64, the stream both sides draw from. ``mixed`` folds every
    number drawn so far, which is what a seed alone cannot prove."""

    def __init__(self, seed):
        self.state = seed & MASK
        self.mixed = 0

    def next(self):
        self.state = (self.state + 0x9E3779B97F4A7C15) & MASK
        z = self.state
        z = ((z ^ (z >> 30)) * 0xBF58476D1CE4E5B9) & MASK
        z = ((z ^ (z >> 27)) * 0x94D049BB133111EB) & MASK
        z ^= z >> 31
        self.mixed ^= z
        return z


def random_bytes(rng, length):
    """``length`` bytes. The first draw picks where they come from: every
    byte equally, when it ends in 0 or 1; the characters JSON is written
    with, when it ends in 2; its six structural signs, when it ends in 3."""
    mode = rng.next() & 3
    alphabet = TEXT if mode == 2 else SIGNS if mode == 3 else None
    out = bytearray()
    for _ in range(length):
        draw = rng.next() & 0xFF
        out.append(draw if alphabet is None else alphabet[draw % len(alphabet)])
    return bytes(out)


def replaced(data, rng):
    """``data`` with one byte replaced: its place and its value drawn, a
    value equal to the byte already there turned into its complement."""
    at = rng.next() % len(data)
    value = (rng.next() >> 8) & 0xFF
    if value == data[at]:
        value ^= 0xFF
    out = bytearray(data)
    out[at] = value
    return bytes(out)


def log_cases(files):
    """Every mutated log, in the order both sides build them: the kind, the
    file changed, and the commit files' bytes."""
    out = []
    n = len(files)
    for i, data in enumerate(files):
        for length in range(len(data) + 1):
            out.append(("truncation", i, [data[:length] if k == i else f for k, f in enumerate(files)]))
    streams = {}
    rng = SplitMix(SEED_REPLACEMENT)
    for _ in range(REPLACEMENTS):
        which = rng.next() % n
        mutated = list(files)
        mutated[which] = replaced(files[which], rng)
        out.append(("replacement", which, mutated))
    streams["replacement"] = rng.mixed
    rng = SplitMix(SEED_RANDOM)
    for _ in range(RANDOM):
        which = rng.next() % n
        length = 1 + rng.next() % len(files[which])
        mutated = list(files)
        mutated[which] = random_bytes(rng, length)
        out.append(("random", which, mutated))
    streams["random"] = rng.mixed
    return out, streams


def bitmap_cases(data):
    """Every mutated vector, in the order both sides build it: the kind, the
    bytes, and the offset and size the codec is asked with. A truncated
    vector is asked for with the size its bytes have, so the decoder reads
    as far as there is to read; the rest keep the vector's own."""
    out = [("truncation", data[:length], 0, length) for length in range(len(data) + 1)]
    streams = {}
    rng = SplitMix(SEED_REPLACEMENT)
    for _ in range(REPLACEMENTS):
        out.append(("replacement", replaced(data, rng), 0, len(data)))
    streams["replacement"] = rng.mixed
    rng = SplitMix(SEED_RANDOM)
    for _ in range(RANDOM):
        length = 1 + rng.next() % len(data)
        out.append(("random", random_bytes(rng, length), 0, length))
    streams["random"] = rng.mixed
    return out, streams


def sweep_bitmap():
    """The one bitmap of the sweep: four containers — a run container, an
    array container, a bitset container and an array of one value — built by
    the second reference, so the sweep reaches every kind a container takes."""
    from pyroaring import BitMap

    import dvvectors

    pairs = [x for k in range(2049) for x in (3 * k, 3 * k + 1)]
    positions = sorted(set(list(range(0, 101)) + [65536 + 5, 65536 + 9, 65536 + 300, 65536 + 301]
                           + [131072 + x for x in pairs] + [196608 + 7]))
    made = dvvectors.describe(BitMap([p % 2 ** 32 for p in positions]).serialize())
    kinds = sorted(set(made["containers"]))
    assert kinds == ["array", "bitset", "run"], made
    return T.vector_bytes(positions), kinds


def kinds(cases):
    """How many cases of each kind, in their order."""
    out = []
    for case in cases:
        if not out or out[-1][0] != case[0]:
            out.append([case[0], 0])
        out[-1][1] += 1
    return out


def replay_logs(cases, count):
    """The reference reader's answer to every mutated log, in order: ``r``
    where it refuses the table, else the number of the plan it read —
    ``[version, [[path, size, modification time], …]]`` with the paths
    decoded and sorted — among the plans read."""
    import pyarrow as pa
    from deltalake import DeltaTable

    root = tempfile.mkdtemp(prefix="mf_delta_sweep_")
    log_dir = os.path.join(root, "_delta_log")
    os.makedirs(log_dir)
    written = [None] * count
    plans, answers = [], []
    try:
        for _, _, mutated in cases:
            for i, data in enumerate(mutated):
                if written[i] != data:
                    with open(os.path.join(log_dir, T.log_name(i)), "wb") as fh:
                        fh.write(data)
                    written[i] = data
            try:
                dt = DeltaTable(root)
                adds = pa.table(dt.get_add_actions(flatten=True)).to_pylist()
                plan = [dt.version(), sorted([unquote(a["path"]), a["size_bytes"], a["modification_time"]]
                                              for a in adds)]
            except BaseException:  # noqa: BLE001 - the reference refuses, or panics
                answers.append("r")
                continue
            if plan not in plans:
                plans.append(plan)
            answers.append(plans.index(plan))
    finally:
        shutil.rmtree(root, ignore_errors=True)
    return plans, answers


def specs(data, cases):
    """How the worker rebuilds each case's bytes from the bitmap, without
    the corpus of payloads: a truncation by its length, a replacement by the
    place and value it changed, a random string by its own bytes."""
    out = []
    for kind, mutated, _, _ in cases:
        if kind == "truncation":
            out.append(["t", len(mutated)])
        elif kind == "replacement":
            at = next(i for i in range(len(data)) if data[i] != mutated[i])
            out.append(["r", at, mutated[at]])
        else:
            out.append(["b", mutated.hex()])
    return out


def replay_bitmaps(data, cases):
    """The second reference's answer to every case, in order: ``x`` where the
    bytes are no bitmap to hand it, ``r`` where pyroaring refuses, ``c``
    where it dies, else ``[width, count, digest]`` of the positions it
    decodes — the digest FNV-1a over each position as a little-endian
    number of its width. The worker is respawned from the case after the one
    it died on."""
    answers = [None] * len(cases)
    with tempfile.TemporaryDirectory(prefix="mf_delta_dvsweep_") as folder:
        path = os.path.join(folder, "cases.json")
        with open(path, "w", encoding="utf-8") as fh:
            json.dump({"bitmap": data.hex(), "cases": specs(data, cases)}, fh)
        errors = os.path.join(folder, "stderr.log")
        spawns = 0
        while True:
            open_cases = [k for k, answer in enumerate(answers) if answer is None]
            if not open_cases:
                break
            spawns += 1
            if spawns > len(cases):
                raise SystemExit("the bitmap replay worker dies on every start")
            with open(errors, "ab") as err:
                worker = subprocess.Popen(
                    [sys.executable, "-I", "-X", "utf8", WORKER, path, str(open_cases[0])],
                    stdout=subprocess.PIPE, stderr=err, text=True, encoding="utf-8", bufsize=1)
                answered = 0
                for line in worker.stdout:
                    number, verdict, *rest = line.split()
                    answers[int(number)] = verdict if verdict in ("r", "x") else [int(rest[0]), int(rest[1]), rest[2]]
                    answered += 1
                worker.wait()
            if answered == 0 and spawns == 1:
                with open(errors, encoding="utf-8", errors="replace") as err:
                    raise SystemExit("the bitmap replay worker did not start:\n" + err.read())
            # it answers one case a line, in order, and flushes each: a case
            # it died on is the first still open, and is marked as its crash
            still = [k for k in open_cases if answers[k] is None]
            if still:
                answers[still[0]] = "c"
    return answers


def build(table_dir):
    """The whole sweep over the commits of the table in ``table_dir`` and
    over one bitmap, with both references' answers."""
    log_dir = os.path.join(table_dir, "_delta_log")
    names = sorted(f for f in os.listdir(log_dir) if f.endswith(".json"))
    files = []
    for f in names:
        with open(os.path.join(log_dir, f), "rb") as fh:
            files.append(fh.read())
    cases, streams = log_cases(files)
    plans, answers = replay_logs(cases, len(files))
    bitmap, containers = sweep_bitmap()
    vector_cases, vector_streams = bitmap_cases(bitmap)
    vector_answers = replay_bitmaps(bitmap, vector_cases)

    def spelled(values):
        """Each number as the digits of its decimal spelling — what a reader
        of the corpus can compare without a second spelling of a 64-bit
        number — beside its hexadecimal spelling for a person."""
        return [[str(v), "0x%016x" % v] for v in values]

    return {
        "table": os.path.basename(table_dir),
        "commits": [{"file": f, "length": len(d)} for f, d in zip(names, files)],
        "seeds": spelled([SEED_REPLACEMENT, SEED_RANDOM]),
        "log": {"kinds": kinds(cases), "streams": spelled([streams["replacement"], streams["random"]]),
                "plans": plans, "answers": answers},
        "bitmap": {"hex": bitmap.hex(), "length": len(bitmap), "containers": containers,
                   "kinds": kinds(vector_cases), "streams": spelled([vector_streams["replacement"], vector_streams["random"]]),
                   "answers": vector_answers},
        "codec": {"log": CODEC_LOG_DIGEST, "bitmap": CODEC_BITMAP_DIGEST},
    }


def counted(answers):
    """How many answers fall in each class: a log read (the number of its
    plan) or refused; a bitmap decoded, refused, crashed on, or no bitmap."""
    out = {"read": 0, "refused": 0, "decoded": 0, "crashed": 0, "no_bitmap": 0}
    for a in answers:
        if a == "r":
            out["refused"] += 1
        elif a == "c":
            out["crashed"] += 1
        elif a == "x":
            out["no_bitmap"] += 1
        elif isinstance(a, list):
            out["decoded"] += 1
        else:
            out["read"] += 1
    return out
