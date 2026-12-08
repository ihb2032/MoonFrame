# Delta Lake tables

The Delta Lake tables the log codec is checked against: every table's
whole directory as the reference wrote it (or derived from one it wrote),
a JSON sidecar beside it holding what the reference itself answers for it,
and `index.json` listing both. The reference is
[deltalake](https://delta-io.github.io/delta-rs/); the version the corpus
was written by is the one each sidecar names under `origin`. Three more
files stand beside the tables: `logs.json`, 357 commit texts with the plan
each must answer or the refusal; `vectors.json`, 99 deletion-vector byte
strings with the positions each decodes to or the refusal; and
`sweep.json`, the reference's answer on every case of the malformed-input
sweeps, which the tests draw again from the same seeds.

The corpus is in two parts. Twenty-nine tables the reference wrote or
that were derived from one it wrote: appends, an overwrite, a delete
rewritten in place, string, date and mixed partitions, a schema evolution
between versions, every carried type, nested lists and structs, names and
strings at their limits, tables under the protocol's features, tables
carrying a deletion vector — in a file, inline, at an offset the log
names, across two files, in a partitioned table — and nineteen the codec
refuses by name (a reader feature it does not implement, a reader version
past 3, a column type it does not carry, a mapping by id, a path outside
the table, a log that starts after version 0). The vector tables are
derived: the reference's writer on this platform produces no deletion
vector, so the generator appends a commit carrying one whose bytes come
from a second reference, [pyroaring](https://github.com/PyRoaringBitmap/PyRoaringBitmap),
which the reference's own reader then confirms by returning exactly the
surviving rows.

A sidecar holds the table's columns with their dtypes and nullable flags,
the partition columns, the physical names under the name mapping, the
snapshot's files — path, size, modification time, partition values,
deletion-vector descriptor — and `rows`: the rows the reference answered.

[`gen_fixtures.py`](gen_fixtures.py) writes the corpus (`make`), and its
`verify` step re-opens every table with the reference and compares what it
answers with the sidecar's record of it, then rebuilds the sweep from the
beginning and compares both references' answers with the file. A table's
random identifiers and clock stamps are re-spelled by the generator, so
the corpus is the same bytes from one `make` to the next, but for the four
data files of the column-mapped tables, whose column names the writer
chooses at random (excluded from `corpus_digest.py`; `io/delta_test.mbt` still
reads the readable `mapping_name` table and checks its rows against the
sidecar).

To regenerate them, from the repository root, in this order:

```sh
uv run --no-project --with deltalake --with pyarrow --with tzdata --with pyroaring python -I -X utf8 .github/fixtures/delta/gen_fixtures.py make
moon fmt
moon test -p ihb2032/MoonFrame/internal/delta
uv run --no-project --with deltalake --with pyarrow --with tzdata --with pyroaring python -I -X utf8 .github/fixtures/delta/gen_fixtures.py verify
uv run --no-project python -I -X utf8 .github/fixtures/delta/check_refusal_tests.py
```

`make` clears the directory first, so it is always exactly what the last
`make` wrote; it writes its logs under `_build/delta_fixture_logs/`, which
nothing tracks, and refuses a corpus over its size limit.
[`corpus_digest.py`](corpus_digest.py) prints the digest of every file but
the four that change, for two runs to be compared by.
[`check_refusal_tests.py`](check_refusal_tests.py) checks that a test
asserts every refusal the reader raises. None is edited by hand.

Nothing of it runs in CI. `internal/delta/*_test.mbt` reads the corpus
through its index and states what each file must answer;
`io/delta_test.mbt` reads every table through `read_delta` and compares
its rows with the sidecar's.
