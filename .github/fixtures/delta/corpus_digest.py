"""The corpus as one number: how many files, how many bytes, and a SHA-256
over every file's path and bytes — so two runs of the generator can be told
apart, or told not to be. The Parquet data files of the column-mapped tables
are summed apart: the reference writer names their columns at random inside
the file, so their bytes differ from one run to the next while every other
file is the same.

    uv run --no-project python -I -X utf8 .github/fixtures/delta/corpus_digest.py
"""
import hashlib
import os
import sys

FIXTURES = os.path.dirname(os.path.abspath(__file__))


def digest(paths):
    h = hashlib.sha256()
    size = 0
    for path in paths:
        with open(path, "rb") as fh:
            data = fh.read()
        h.update(os.path.relpath(path, FIXTURES).replace(os.sep, "/").encode("utf-8"))
        h.update(b"\0")
        h.update(data)
        h.update(b"\0")
        size += len(data)
    return h.hexdigest(), size


def main():
    every = []
    for folder, _, names in os.walk(FIXTURES):
        for name in names:
            every.append(os.path.join(folder, name))
    mapped = [p for p in every if os.sep + "mapping_" in p and p.endswith(".parquet")]
    rest = sorted(p for p in every if p not in mapped)
    whole, size = digest(rest)
    print("files: %d (%d of them the data files of the column-mapped tables, summed apart); bytes: %d" % (
        len(every), len(mapped), sum(os.path.getsize(p) for p in every)))
    print("digest of every file but those: %s over %d files, %d bytes" % (whole, len(rest), size))
    if mapped:
        own, own_size = digest(sorted(mapped))
        print("digest of those alone (they change from run to run): %s over %d bytes" % (own, own_size))
    return 0


if __name__ == "__main__":
    sys.exit(main())
