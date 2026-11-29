# Lance datasets

The Lance datasets the codec is checked against: every dataset's whole
directory as the reference wrote it — `_versions/`, `data/`, `_deletions/`
where it has one — a JSON sidecar beside it holding what the reference
reader answered for it, and `index.json` listing both. The reference is
[pylance](https://lancedb.github.io/lance/) (pylance 14.0.3, with pyarrow 26.0.1);
the version is recorded in the generator and in each sidecar's `origin`.

The corpus holds 48 datasets over 228 files (1,120,478 bytes): 34 the
codec reads — every carried type, nested lists and structs, a
fixed-size list and a map, dictionaries, a multi-fragment append, an
overwrite, a deleted row by an Arrow file and by a Roaring bitmap, a schema
evolution between versions, 70,000-row shapes, the two file formats 2.1 and
2.2 — and 14 it refuses by name (a format 2.0 or 2.3 file, a time of day,
a `UInt64` past `Int64`, a decimal past 34 digits, non-UTF-8 binary, a
nanosecond remainder, a timestamp past the microsecond range, a blob, a
packed struct, and directory variants that are not a dataset or name a
file the directory does not hold).

A sidecar holds the dataset's columns with the Arrow type and the
MoonFrame dtype each maps to, the row count, and every cell (a number as
the bits of its double, a NaN as `NaN`, a missing cell as null); a refused
dataset's sidecar holds the refusal's variant and exact text instead.

[`gen_fixtures.py`](gen_fixtures.py) writes the corpus (`make`) and its
`verify` step regenerates it into a temporary directory, compares every
file byte for byte, and re-reads each dataset with the reference. The
writer stamps a transaction uuid, a random data file name and a deletion
id; the generator renames every data file by the SHA-1 of its bytes, every
deletion id by a hash of its file, zeroes the manifest's creation timestamp
and drops its inline transaction section and `_transactions/`, so the
corpus is the same bytes from one `make` to the next.

To regenerate it, from the repository root, in this order:

```sh
uv run --no-project --with pylance==14.0.3 --with pandas --with pyarrow python -I -X utf8 .github/fixtures/lance/gen_fixtures.py make
moon fmt
moon test -p ihb2032/MoonFrame/internal/lance
uv run --no-project --with pylance==14.0.3 --with pandas --with pyarrow python -I -X utf8 .github/fixtures/lance/gen_fixtures.py verify
uv run --no-project python -I -X utf8 .github/fixtures/lance/check_refusal_tests.py
```

`make` clears the directory first, so it is always exactly what the last
`make` wrote. The corpus stays under the repository's two limits: no path
of 200 characters or more from the repository root, and a total size that
one checkout carries without trouble.

[`check_refusal_tests.py`](check_refusal_tests.py) proves that every raise
site in `internal/lance` has a test asserting its message — a sidecar's
refusal text or a test literal — and exits non-zero otherwise.
