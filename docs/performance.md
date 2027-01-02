# Performance notes

MoonFrame is built on an Apache Arrow-style **columnar** layout. This page
records the complexity of each operation and the storage design behind it.
These are analytical notes on complexity and layout; for measured throughput a
`moon bench` suite lives alongside the tests (see [Benchmarks](#benchmarks)).

## Data model

- **Column-oriented.** A `DataFrame` is an array of typed `Series` columns.
  Row-oriented work reads each column in bulk rather than cell-by-cell: the
  JSON / NDJSON record emitters take one whole-frame
  `to_scalar_matrix()` read, the CSV / XML / Excel / SQL / Avro / Arrow IPC
  writers read each column's typed buffers and validity bitmap directly
  (building `Scalar` cells only for the dtypes whose text
  `Scalar::to_string` spells or that write as their text form), while table
  rendering (`to_markdown` /
  `to_html`) scalarises only the visible row window, per column.
- **Validity bitmap.** Nulls live in a bit-packed bitmap (1 bit per row,
  `1 = valid`) kept separate from the data buffer — Arrow's representation.
  The backing words are 64-bit on `wasm` / `wasm-gc` / `native` and 32-bit on
  `js` (no `BigInt` in bit arithmetic); an all-valid mask carries a flag and
  no word array, so its `null_count` and slot reads are `O(1)` and it
  allocates nothing.
- **`O(1)` column lookup.** A `name → index` map backs every name resolution —
  the schema's map, read by `get_column` and by `index_of` / `field` /
  `select` / `rename` — so a wide frame never scans a name array, whether
  the question reaches it through the columns or through the schema.

## The `Numeric` fast path

An `Int` / `Float` column carrying no nulls *can* be stored as a
`NumericColumn`, which has **no validity bitmap**:

- construction allocates no bitmap `Bytes`;
- reductions (`sum` / `mean` / `min` / `max`) skip the per-slot validity
  check — the `null_count == 0` fast path;
- `count` needs no scan at all: with no bitmap there is nothing to count.

Content decides which columns land there, never the caller. Which *paths* ask
the question is the classification below — the one place it is enumerated, so a
comment beside an operation says why it is in its class rather than restating
the membership.

| Class | Paths | Backend of the result |
|---|---|---|
| Canonicalise | `from_ints` / `from_floats`; every row rebuild (`gather`, and the `filter` / `sort` / `unique` / `join` / `drop_nulls` that route through one); the expression engine's computed columns, `map_batches` results included | `Numeric` when the produced cells carry no null *and* the column's dtype is numeric (the registry's `numeric` flag — a `Date` column is also 64-bit-typed and null-free after pruning, yet stays `Builtin`: the fast path is dtype-less and cannot carry the date identity), `Builtin` otherwise — a function of the content and the dtype, never of the source |
| Identity short-circuit | a verb above with no work to do, which returns `self` rather than rebuilding an equal frame: a `filter` keeping every row, a keyless `sort`, a `unique` dropping nothing, a `drop_nulls` over null-free gating columns, `with_columns([])` | the source's, verbatim — so an all-valid `Builtin` column stays `Builtin` |
| Broadcast | a length-1 literal / aggregation stretched onto a column slot (`broadcast_series`, `broadcast_pair`, frame projection, sort / join / over keys) | `Constant` for every flat dtype; nested dtypes and a string repeat past the payload bound fall back to a dense gather |
| Preserve | `slice` / `head` / `tail` (which share the parent's validity bitmap); `fill_null` (built on `Builtin`, then re-converged to its source's backend) | the source's — except an all-null column filled with a flat scalar, which collapses to `Constant` |
| Always `Builtin` | the nullable constructors (`from_*_options`, even when every cell is `Some`); `cast` | `Builtin`, whatever the source held |

So an all-valid numeric column is not necessarily a `Numeric` one, and reaching
the fast path is not a latch a column can never leave. The two middle classes
are why: a verb that canonicalises when it rebuilds rows does not rebuild them
when it has no work, and returning `self` is worth more than the convergence.

None of that is observable through the supported API: the fast path is a
representation optimization, never a correctness fork — values, dtypes and
equality are identical either way. The moment a null enters, the column
materializes back onto the general `Builtin` backend.

## Constant columns

A `Constant` column stores one cell and a length instead of a dense buffer and
a validity bitmap: a broadcast literal or whole-frame aggregation, or an
all-null fill that collapses to one scalar, costs `O(1)` storage whatever the
row count.

- **Metadata transforms.** `slice` / `head` / `tail` keep the constant
  backend and change only the length; `take` validates its indices and returns
  the same constant at the gathered length. A gather with a negative sentinel
  or out-of-range index hardens to null cells and rebuilds through the dense
  path.
- **Binary kernels.** Numeric arithmetic and comparison read the constant
  scalar once and run one tight loop over the other operand's buffer and
  validity bitmap, skipping the dense constant operand entirely. A whole-frame
  reduction reads one presence bit instead of a bitmap; `fill_null` over an
  all-null column stays a constant; `mask_true_indices` on a constant `Bool`
  answers all rows or none without materialising a mask.
- **Generic fallback.** Every unspecialised consumer reads `data()` /
  `validity()`, which materialise a dense buffer and bitmap on demand, so the
  representation is always equivalent to its `Builtin` twin. `cast` materialises
  first, a `Decimal` constant comparison falls back to the dense compare, and
  only flat dtypes (Int / Float / Bool / String / the I64 riders / Decimal) have
  a constant form.

## Dictionary columns

A `Dictionary` column stores `Int32` codes into one shared all-valid value set
plus a validity bitmap, so a low-cardinality string or categorical column keeps
its repeated values unexpanded: `n` slots cost `4n` code bytes and one small
dictionary instead of `n` copied values.

- **Construction.** `DictionaryBuilder` fixes the value set and accepts
  `(code, valid)` pairs; valid codes are range-checked at push, and a string
  dictionary whose dense expansion would pass the string payload bound is
  refused at finish so materialisation stays total.
- **Zero-copy views.** `slice` shares the code and validity windows and the
  dictionary; `take` gathers codes and validity only, never copying value bytes.
- **Zero-hash grouping and dictionary-domain sort.** A single `Dictionary`
  key in `group_by` / `unique` / duplicate masks groups directly by `code` —
  no per-row hash or probe, with null rows sharing one group; the row table's
  hash pass hashes the small value set once and looks each row's hash up by
  code, and canonical row equality reads dictionary entries at codes. Sorting
  sorts the small value set once into a dense ascending rank per code, then
  radix-sorts row ranks (stable ties, descending and null placement match the
  dense key). Hash joins still use the dictionary-aware SwissTable.
- **Kernel dictionary-domain pushdown.** Comparisons against a broadcast
  constant (`col == lit`, all comparison verbs), `is_in` membership, `str.*`
  operations and `cast` evaluate the small value set once and map each row's
  verdict or transformed value by its code: string transforms and successful
  casts stay `Dictionary` columns over the new value set, predicate/int outputs
  fold codes into dense results, and a cast that an unused dictionary entry
  would refuse falls back to the dense column so error behaviour is unchanged.
- **Generic fallback.** Every unspecialised consumer reads `data()` (a dense
  canonical buffer with placeholders at null slots) and `validity()`; an
  unsupported cast falls back to dense materialisation, while
  `Series::to_scalars` / reductions / row gathers agree with the dense twin,
  and `Series::dtype()` plus equality are representation-blind.
- **Parquet direct load.** A single-row-group dictionary-encoded column chunk
  decodes the dictionary page once and reads every RLE_DICTIONARY index page
  straight into codes + validity, returning a `Dictionary`-backed series with
  no per-row value expansion; a PLAIN page or a second dictionary page
  materialises the accumulated prefix and falls back to dense cells, and the
  multi-group read concatenates dense cells as before.

## Hash join dynamic probe filter

A `RowTable` built on the general SwissTable path records two dynamic
probe filters while hashing its rows: the `[min, max]` range of a single
dense `I64` key column's valid cells (`Int`, `Date`, `Timestamp`,
`Duration`) and a cache-line blocked Bloom filter over every build row's
combined hash — 16 bits per key in power-of-two 512-bit blocks (64 bytes,
one cache line), with three bit probes inside the chosen block. The block
uses 64-bit words on `wasm` / `wasm-gc` / `native` and 32-bit `UInt32`
words on `js`, keeping its arithmetic off `UInt64` BigInt calls. A join's
probe side builds the filter once in a columnar pass: `row_hashes`
computes every probe row's combined hash, `filter_probe_rows` admits a
row only when it has no null key cell and passes the range and Bloom
filters, and an admitted row is looked up through `probe_filtered_rows`
with that same hash and allowed mask; a rejected row never touches the
table's control bytes or representative rows. A stored key always passes
both filters (the Bloom is built from the same row hashes the probe
computes, and the range covers the table's valid key cells). Direct
perfect-hash tables and dictionary grouping tables carry no filter.

## Radix-partitioned row tables

A general (`SwissTable`) `RowTable` whose row count reaches `262144` and
whose combined row hashes sample as almost all distinct (`63/64` of a
4096-row sample, with mixed sample positions so periodic row keys cannot
alias) is built in cache-sized radix partitions: rows and their hashes are
stably scattered by high hash bits into a power-of-two bucket count
targeting about 1024 rows per bucket, each bucket builds its own small
control-byte and slot segment, and the local group ids are renumbered into
first-appearance order by scanning rows at their representative rows and
rewriting every segment slot and per-row group id. Grouping, grouping
order, representatives, and per-row probes are identical to the
unpartitioned table; only memory locality changes. Large low-cardinality
tables stay on the single-table path.

The batch filtered probe (`probe_filtered_rows`) used by joins looks up an
unpartitioned table's allowed rows directly; on a partitioned table it
stably scatters the allowed probe rows into the same bucket count and
probes each bucket's segment in turn, writing each row's group id back by
its original row index. The segment working set stays in cache while the
probe turns into sequential per-bucket passes over the build table.

## Streaming grouping

`StreamGroups` keeps the cross-batch grouping of a flow-fed aggregation.
Each batch’s row hashes come from the columnar `row_hashes` pass, and a
hash-slot hit is confirmed by comparing the incoming row against the
stored group representative directly through the key columns’ typed buffers
(floats through canonical key bits, decimals through canonical key parts,
dictionary columns at the row’s code, nested columns through the recursive
scalar key); scalar representative cells are materialised only when a new
group appears, not for every row. Group ids keep first-appearance order
across batches, and the final key output reads the stored representative
cells once per group. A leading zero-row batch still initializes the runner
from its schema-carrying columns, so a flow whose first micro-batches filter
to nothing stays on the streaming path.

A grouped aggregation that follows the flow run folds incrementally too. Each
leaf reduction streams its operand's cells into per-group accumulator state
across batches — a bare column straight from the batch, or a row-stable
derived operand (`col("v") * 2 + 1`) evaluated over the batch's whole row
scope, whose cells cannot observe which rows exist — and a compound expression
over the leaves (`col("v").max() - col("v").min()`, `col("f").mean() * 2`) is
evaluated once at the drain over the finished per-group leaf cells instead of
once per group. A leaf whose operand is not row-stable or carries the
value-checked temporal `+`/`-` shape, a residual with the same temporal
exposure, an op or physical dtype without an incremental accumulator, or a
non-reduction shape all fall back to the buffered whole-frame reduction with
the same values and first error. The incremental accumulators cover `count`,
`sum`, `mean`, `variance` / `std`, `min` / `max`, `first` / `last`,
`n_unique` (a null row is one distinct value, and values collapse under the
same canonical key normalization grouping uses), `arg_min` / `arg_max` (the
group-local position of the first extremum, nulls and `NaN` skipped) and
`mode` (the most frequent first-appearing value, nulls skipped),
`median` / `quantile` (each group collects its present values across batches
and reads the order statistic once at the drain, with a seen `NaN`
propagating and the same interpolation rules as the reducers), and the
`AggregateAll` row-count convenience (each group's row counter) as a
trailing `len` column. The numeric accumulators (`sum`, `mean`, `variance` /
`std`, `median` / `quantile`) fold straight off the column's typed buffer
and validity bitmap — `Int` widening to `Double` where the op asks —
without reading a `Scalar` cell per row, and the `min` / `max` / `arg_min` /
`arg_max` extrema compare the flat typed buffers directly (lifting only a
new best to its `Scalar`), while `String` and nested columns keep the
scalar comparison.

## Slicing

`slice` / `head` / `tail` (and `DataFrame::slice`) are zero-copy views for
fixed-width columns: the `Int` / `Float` / `Bool` / `Decimal` data buffer and
the validity bitmap both become `O(1)` views of the parent, advancing the
bitmap `offset` instead of repacking it or copying values (an all-valid
`Numeric` sub-range stays `Numeric` with no bitmap at all). A String column
shares its immutable UTF-8 value bytes while rebuilding only the offsets
window; nested columns keep their own slice contract. Equality is logical: a
slice compares equal to a freshly built column with the same cells, regardless
of the shared buffers' offsets.

## Operation complexity

For a frame of `n` rows and `c` columns. Two costs are easy to conflate, so
they are separated below: **deciding** which rows come out (evaluating a
predicate, ordering keys, hashing) and **materialising** them. Any verb that
rebuilds rows pays the second across every column it carries — `k` output rows
cost `O(k · c)`, whatever the first column cost. A verb driven by expressions
scales with the *whole* of what it is given, so `E` below is the total node
count across that verb's expressions: evaluating one expression walks its tree
node by node, one vectorized pass each, and a verb handed several walks all of
them. (A `map` / `map_batches` node then calls a caller's closure — once per row
or once per column — and that cost is the closure's own, not counted in `E`.)
Each row reuses the symbols in its own line — `k` is the surviving rows of a
`filter`, `q` the key count of a `sort` / `join`.

| Operation | Decide | Materialise | Notes |
|---|---|---|---|
| `get_column` / name lookup | `O(1)` | — | `name → index` map |
| `filter` | `O(n · E)` predicate eval | `O(k · c)` | `k` = surviving rows; the gather rebuilds every column |
| `select` / `with_columns` | `O(n · E)` over the expressions given | `O(n)` per output column | vectorized, whole-column: one pass per node, never per cell |
| `sort` | `O(n · E)` to evaluate the `q` keys into columns, then — when every key is fixed-width (`Int` / `Float` / `Bool` / `Dictionary`) — one stable insertion/radix pass per key, last key first, `O(n · q · 8)`; a key list naming a String / Decimal / nested key falls back to `O(n log n · q)` comparisons where a tie on one key falls through to the next | `O(n · c)` | stable, multi-key |
| `group_by(keys).agg(aggs)` | `O(n · E)` for the key and aggregate expressions, `O(n · q)` to build the composite key cells, and `O(n · a)` for the folds | `O(g · (q + a))` | `g` = groups, `a` = aggregates; each reduction folds a group over its own indices, and the groups partition the `n` rows, so all `a` of them together walk each row once |
| `join` | evaluating the key expressions over both frames — `O(n · E)` and `O(m · E)` — then `O((n + m) · q)` to build and probe the composite keys | `O(r · c)` | `r` = **output** rows: matched pairs, plus the unmatched rows `Left` / `Right` / `Outer` keep. A many-to-many match makes it exceed both inputs, and the probe builds a row plan of length `r` before any column is touched |
| `unique` | `O(n · c)` to build a row key from every column (`O(n · s)` for a `subset` of `s`) | `O(k · c)` | hash on the composite row key |
| `pivot` | `O(n · (q + v))` to build the index and on-key cells, then `O(n · v)` to bucket the value cells | `O(g · k · v)` | `g` = distinct index combinations, `k` = distinct on-values — the buckets are keyed sparsely (a group × card pair no row hits owns no array), but the *output* is still the dense `g × k` grid, so materialisation costs every slot's cell |
| `rolling_*` | `min` / `max` are `O(n)` — a monotonic deque, each cell entering and leaving once. The others are `O(n · w)` per column — each output cell rescans its whole window (`w` = the window width, `n · w` even when the window slides one row at a time); `median` adds an `O(w log w)` sort per cell | `O(n)` | the sum family's rescan is deliberate: a running total changes the per-window summation order the kernel's floats depend on, so exactness is bought with the rescan |
| `unpivot` | `O(n · k)` over the `k` on-columns (`O(n · (k + i))` with `i` index columns) | `O(n · k · (i + 2))` | the output holds `n · k` rows before any column is touched |
| `sum` / `mean` / `min` / `max` | `O(n)` per column | `O(c)` | single pass; `Numeric` skips validity |
| `count` | `O(1)` on `Numeric`, `O(n)` bits on `Builtin` | `O(c)` | non-null count: a `Numeric` column has none, a `Builtin` one scans its packed bitmap (`n / 8` bytes) |
| `format_csv` | — | `O(n · c)` | one typed pass per column (`Int` / `Float` / `Bool` / `String` read straight off the buffers); a rider or nested column materialises its `Scalar` cells once |
| `format_json` / `format_ndjson` | — | `O(n · c)` | one whole-frame `to_scalar_matrix` read |
| `to_markdown` / `to_html` | — | `O(shown · c)` | scalarises only the rows shown — a row cap touches `shown`, not `n` |
| `to_latex` | — | `O(n · c)` | every row rendered — an export, not a preview |

## Lazy execution

`collect()` runs the optimizer's rewrite pipeline before executing — unless
the plan is a DAG (one
`LazyFrame` value shared across both sides of a `join`), which skips it and
executes as built; `LazyFrame::collect`'s docstring states that carve-out,
and `frame/optimize.mbt`'s pass tables are the pipeline's inventory. A
plan that succeeds
produces what the eager pipeline produces — same schema, same
cells, which is what `DataFrame`'s `Eq` compares and what the differential
suite asserts. Not a claim about physical layout: the backend a column lands
on is an internal representation, and two equal frames may hold their cells
differently.

Execution is **batch-wise**: a tree-shaped plan becomes a source of batches
(a scan's cursor — one batch per parquet row group, one per IPC record
batch, one per ORC stripe, one per textual source, 4096 rows of a SQL answer —
an in-memory frame, or a join's merged output, every source capped at a
morsel row bound so that a coarse source answers in bounded windows) plus
a spine of spans. A
flow span rides its row-local verbs on each batch as it passes (a filter,
a row-stable selection, renames and drops); a stateful flow rides its
positional verbs the same way, each carrying its place across the batch
boundaries and flushing its tail at the drain (a forward `head` / `slice`,
a trailing window that never holds more than its own `n` rows, a stride,
a row numbering) — so a plan whose verbs all ride flows answers
without holding the whole result; a block span materialises what reaches
it, runs its row-global verbs once (a sort, an aggregation, a join), and
re-emits the frame as a single batch. A
DAG-shaped plan keeps the node-by-node interpreter instead — its memo runs
each shared subplan exactly once, where a pipeline would re-execute it per
occurrence. `LazyFrame::collect_batches` is the streaming face of the same
plan: each batch answers as it is ready, and a consumer that stops asking
stops the read; `sink_parquet` / `sink_csv` / `sink_ipc` / `sink_json` /
`sink_ndjson` are the same
stream with an
encoder for a consumer, the encoded bytes landing in one write — or, under
a `PartitionBy`, one encoder a file: a file of `max_rows_per_file` rows
is written as soon as it is full and another row comes, and a
directory's one file when the plan has answered, so the open files'
encoded bytes are what the sink holds, a row's directory found in one
pass over the batch's key cells. The batch
boundaries carry no size promise beyond the cap; the memory promise is
bounded — a blocking verb holds its whole
input (there is no spilling), and everything below the first blocking verb
flows.

A plan that fails still fails, and a plan with a single broken stage reports
the eager error. Two things can change *which* error you see, or whether a
particular one happens at all: a plan with several independently broken stages
may surface a different one of its own errors once a filter sinks past a broken
stage (which one surfaced was an artifact of stage order to begin with), and a
file source's push-down can prune the data an error was hiding in — see below.

- **Slice pushdown** sinks each row-window node (`head` / `tail` / `slice` /
  `first` / `last`) toward the scan, fusing neighbouring windows into their
  composite — the fused window keeps exactly the eager chain's rows, and
  pairs whose composite is not provably that (a negative bound, offsets
  whose sum leaves `Int32`) are left un-fused.
- **Predicate pushdown** sinks each `filter` toward the scan, so rows drop
  as early as the operator provably commutes with the predicate.
- **Projection pushdown** narrows each scan to the columns its consumers
  actually read. For a file source (`scan_csv` / `scan_ndjson` /
  `scan_json` / `scan_parquet` / `scan_ipc` / `scan_orc`) the
  column set is pushed into the reader, so a column no stage reads is **never
  parsed** —
  `scan_csv("sales.csv").select([col("region"), col("revenue")]).collect()`
  parses only those two columns. For `scan_sql` the set names the columns
  each batch builds, with the pushed predicate's own beside them.
- **The SQL source** is the one source that stops a read without knowing
  the row count: a sunk `head`, and a `slice` by forward bounds, pulls no
  row past the window's end, while a `tail`, and a window counted from the
  answer's end, reads the answer whole first to learn its row count. Each
  column's dtype is settled by its first batch and every later batch is
  held to it — a cell that would widen the column refuses — where the
  eager `read_sql` reads the whole answer before typing a column.
- **The rewrite rules** fold column-free expression subtrees to their
  literal values and merge adjacent `with_columns` stages that commute —
  plan shape only, never a cell's value.

Because a pruned column is never parsed, a parse error confined to it — or to a
row a pushed-down predicate drops, in a column the predicate does not read — is
what an optimized plan will not surface that a full eager read would. That is
the deliberate one, and it applies to every file source (`scan_csv` /
`scan_ndjson` / `scan_json` / `scan_parquet` / `scan_ipc` / `scan_orc`);
`LazyFrame::collect`'s
docstring states both cases as the plan-level contract.

See the operator docstrings (collected in the generated reference) for the
per-operation semantics and
[`comparison.md`](comparison.md) for how the semantics line up with Polars.

## CSV text reading

`parse_csv_str` / `read_csv` / `scan_csv` route a pure-ASCII block with no
quote byte, no `\r`, and an ASCII delimiter through the quote-free fast path:
one `@memscan.SearchValues` scan locates delimiters and line breaks, every
field stays a `BytesView` slice of the UTF-8 bytes, and inference / typed
columns parse integer, plain-float and bool bytes directly into a
`ColumnBuilder` — no per-cell `String` and no NyaCSV `Array[Array[String]]`
token matrix for numeric columns; string and rider cells decode from their
slices. Any quote, CR, non-ASCII code unit or delimiter declines to the full
NyaCSV quote-aware parser, and strict quoting, dtypes pins, inference windows,
projection and pushed-down pruning keep the same semantics on both paths.
The general typed-column construction shared by quoted CSV cells and the
JSON / NDJSON readers writes `Int` / `Float` / `Bool` / `Date` / `Timestamp`
columns straight into a preallocated `ColumnBuilder` from the cell parser —
the intermediate option array is not built — while the `String` fallback
still renders through the string option constructor.

## Parquet row-group statistics

The parquet writer emits per-column-chunk statistics in the footer for
`Int`, `Date`, `Timestamp`, `Duration`, `Float` and `Bool` columns: the
null count, and the minimum / maximum non-null value in the PLAIN
little-endian bytes the format specifies (omitted for float columns carrying
NaN or a signed zero, where bound ordering needs special handling, and for
string / decimal / nested columns). The reader parses those fields back
into typed bounds; `scan_parquet` asks the pushed-down predicate whether a
row group may match and skips decoding the group outright when the bounds,
null count and Boolean structure prove it cannot. Comparisons prune when the
bound and the literal share one scalar kind; unsupported expressions, dtypes
and absent statistics keep the group.

The writer's PLAIN page encoder, adaptive decimal-window checks and
statistics walk read each column's typed buffer and validity bitmap
directly: present cells are encoded without projecting a scalar array,
string cells are copied from their encoded byte views (the three-byte
WTF-8 unpaired-surrogate spelling is refused before any bytes are emitted),
and numeric bounds read the raw buffers. A dictionary or constant backend
is materialised once through the data view, the same projection the scalar
path performed.

## JSON / CSV quote scanning

The JSON nesting pre-scan (`json_nesting_violation`, `json_depth_within`) and
the strict CSV quote validator (`csv_quote_check`) share the block word
helpers in `internal/text`: a block is 64 UTF-16 code units on `wasm` /
`wasm-gc` / `native` and 32 on `js`, keeping bit arithmetic off `UInt64`
BigInt. The JSON scan builds quote and backslash masks in one pass, derives
the escaped mask from odd-length backslash runs, and turns the unescaped
quotes into every position's in-string state with one prefix XOR per word;
brackets and line breaks are visited only outside strings. A backslash
outside a string (malformed JSON) falls back to the scalar reference scan so
diagnostics stay exact. The CSV scan builds quote, delimiter, CR and LF
masks and skips ordinary character runs between special positions in O(1),
walking the record state machine only at those positions.

## Fixed-width files

`read_fwf` holds the text in memory and cuts each line by the layout
once: a file of `r` rows and `c` fields costs `O(r × c)` cell cuts
beyond the layout, each a walk over the line's code units up to the
field's end — so a line is walked once per field it holds, and a
file with no named layout first reads its first `infer_nrows` lines
a second time to infer one. Each column is then typed in one pass,
as the CSV reader types its columns.

## Excel workbooks

`read_excel` parses the whole workbook into memory — the workbook
library's reader has no streaming face — and then lays the chosen
sheet's values out by row and by column, from the sheet's first row
carrying a value to its last and through its last column: a sheet whose
values span `r` rows and `c` columns costs `O(r × c)` beyond the parse,
empty cells included, so one value far down a sheet is a million rows of
layout. Each column is then read in one pass for its dtype and one for
its cells. `write_excel` writes its cells one by one into a workbook the
library holds in memory and serialises whole at the end: `O(r × c)`
cells, in memory until the file's one write; the dtypes a sheet holds
natively (`Int` / `Float` / `Bool` / `String` / `Date` / `Timestamp`)
are read straight off their typed buffers and validity bitmap, and only
a text-form dtype (a `Decimal`, a `Duration`, a nested value) materialises
its `Scalar` cells.

The other two layouts `read_excel` opens are taken into memory whole as
well. An OpenDocument spreadsheet's `content.xml` is inflated and walked
once as events — `O(n)` in the document's bytes — holding the cells that
carry a value, of every table, until the walk ends; a cell a count
repeats costs the cells it stands for, under a workbook-wide budget of
`65 536 + 8 ×` the package's bytes and never more than 2^25 cells across the
workbook, so a count spelling millions of empty cells is refused instead of
laid out. An
Excel 97–2003 workbook's stream is gathered from the compound file's
sectors and read once — `O(n)` in its bytes — holding the shared strings
and the chosen sheet's cells. Both are then laid out into the frame by
the `O(r × c)` above.

## Avro files

`read_avro` takes the whole file into memory — the format has no footer
a reader could start from — and then decodes it block by block: a block
under deflate, snappy, or zstandard inflates into memory under a bound
(the most a block may inflate to), and is held only as long as its
records are decoded. Each record's kept fields are decoded cell by cell,
and a field the projection leaves out is stepped over by its own framing,
never built into a cell. A file of `r` rows and `c` kept columns costs
`O(r × c)` cell decodings, plus one walk of every byte the file holds.
The items of every collection in a file count against one budget, so a
file cannot ask for a walk out of proportion to its size. `write_avro`
encodes every cell into one buffer and writes it once: `O(r × c)`
encodings, in memory until the file's one write, in blocks of ten
thousand rows; the flat dtypes (`Int` / `Float` / `Bool` / `String` /
`Date` / `Timestamp`) are encoded straight off their typed buffers and
validity bitmap, and only a `Decimal` or nested column walks `Scalar`
cells.

## Stata datasets

`read_stata` takes the whole file into memory and walks its header once;
each kept variable's cells are then read in one pass from the data block,
which the format lays out row by row — so a file of `r` rows and `c` kept
columns costs `O(r × c)` cell reads, and a variable the projection leaves
out is never read into a cell. A long-string column resolves each of its
cells through the table the file carries. `write_stata` plans every
column in one pass — its cells encoded, a long-string column's records
collected — and then lays the file out into one buffer and writes it
once: `O(r × c)` cells, in memory until the file's one write.

## XML documents

`read_xml` holds the whole document in memory — the event reader keeps a
second copy of it as characters — and pulls one event at a time, keeping
only the elements still open: a document of `r` rows and `c` columns costs
`O(r × c)` cells beyond the parse, and a row's cells are typed in one more
pass each. The reader bounds what a document can make it do — entity
references are counted against one budget — but checks an element's
attributes against each other pairwise, so one element with tens of
thousands of attributes costs time quadratic in their number.
`format_xml` writes every cell into one buffer, once: `O(r × c)`, in memory
until the file's one write; `Int` / `Float` / `Bool` / `String` columns are
read straight off their typed buffers and validity bitmap, and only a rider
or nested column materialises its `Scalar` cells.

## HTML tables

`read_html` holds the page in memory and its tokenizer walks it once,
code unit by code unit, over a stack of the tables still open: the walk
costs `O(n)` in the page's length, and nothing an element says makes it
revisit what it passed. A run of text is copied once, into the cells it
sits in; a table of `r` rows and `c` columns then lays its cells out over
a grid in `O(r × c)`, and each column is typed in one pass. A cell's spans
say how far it reaches, and the grid they lay out is bounded — a table
whose spans would carry its grid past some thirty-three million positions
refuses — so a document cannot ask for memory out of proportion to what
it holds.

## SAS files

A transport file is taken whole into memory by `read_sas`, which walks its header records
once, and then reads each variable's cells in one pass straight out of
the row-major observations: a file of `r` rows and `c` columns costs
`O(r × c)` cell readings, each an IBM-to-IEEE conversion in constant
time. The format has no index, so a read touches every observation once
per column. `write_sas` plans every column in one pass — a character
column's cells encoded, each numeric cell converted — and lays the file
out into one buffer, once: `O(r × c)`, in memory until the file's one
write. A data set is walked twice: once over its pages for the metadata —
every subheader, the names, the formats and the text blocks — and once
for the cells, each page's rows decompressed into a buffer no longer than
a page and read column by column, `O(r × c)` beyond the walk, with the
file and the frame both in memory.

## SPSS system files

`read_spss` takes the whole file into memory and reads its dictionary
once — every record, with the variables' names, formats and declared
missing values — and then the data record once: a zlib-compressed file
inflates each block into memory under a bound (what the block declares,
and about a thousand times its compressed size), and the cases then read
from the file's bytes or from the inflated ones, each column's cells in
one pass. A file of `r` rows and `c` columns costs `O(r × c)` cell reads
beyond that, with the file, the inflated data and the frame all in
memory. Nothing is written.

## ORC files

`read_orc` takes the whole file into memory and reads its tail first — the
PostScript, the Footer and the type tree — then opens each stripe in turn:
its footer located, every stream's range checked against the stripe, and
only the streams of the kept columns inflated, block by block, each
block's inflated length bounded by the file's compression block size. Each
kept column's cells are then decoded in one pass over its stripe, so a
file of `r` rows and `c` kept columns costs `O(r × c)` cell decodings
beyond that, with the file and the frame in memory, and a column the
projection leaves out costs nothing beyond locating its streams. A stripe
that declares more rows than its streams can spell — denser than the
format's densest encoding, 520 values to a byte — is refused before a cell
is built for them, so a small file cannot ask for a large allocation.
`scan_orc` walks a file without holding more than a stripe: one batch a
stripe, the stripes outside a sunk window never decoded, each kept
column's cells cut to the window's overlap. Nothing is written.

## Iceberg tables

`read_iceberg` reads the table's metadata file, the snapshot's manifest
list and each manifest whole — a table's own files, kilobytes each — and
then every live data file, each a Parquet file read as `read_parquet`
reads one: taken into memory, decoded whole. A snapshot of `f` data files
costs the sum of the Parquet reads plus `O(r)` a row to join the files'
rows into one frame, `r` the snapshot's rows, with every file in turn and
then the frame in memory. No file is skipped: the column metrics and
partition bounds a manifest entry carries are not consulted, so a table
read for a few rows still reads every file. A position-delete file is
read when it is met, and the positions it strikes cost one more pass
over its data files' rows.

## Delta Lake tables

`read_delta` reads the commit files whole — a table's own text, kilobytes
each — and replays them once; then every live data file, a Parquet file
read as `read_parquet` reads one, with the same cost per file as the
Iceberg reading above and `O(r)` to join the files' rows, `r` the
snapshot's rows. No file is skipped: the statistics an `add` action
carries are not consulted. A deletion vector is decoded when its file is
read, and the rows it marks cost one more pass over that file's rows.

## HDF5 files

`read_hdf` takes the whole file into memory — the superblock, the object
headers and the group B-trees are read in place — then opens the table
dataset it was asked for: every chunk of that dataset is inflated (deflate
undone, the shuffle unshuffled, the checksum verified where present) and
each block's cells are decoded from it in one pass. A file of `f` bytes
holding a table of `r` rows and `c` columns costs `O(f)` to take in and
`O(r × c)` cell decodings, with the file, the inflated chunks and the
frame all in memory. `hdf_keys` reads the headers of every object a walk
meets and no dataset's data, so it costs `O(f)` over the file's metadata
alone. A chunk index, a filter pipeline or a link and attribute storage
outside what the reader carries is refused by name before a cell is
built, and there is no chunked or iterated read: a file reads whole, as
the format's own readers open one. Nothing is written.

## Lance datasets

`read_lance` takes the whole dataset directory into memory — every file
under it, `_versions/`, `data/`, `_deletions/` and the rest, the bytes the
manifest and the data files are found in — so a directory of `f` bytes
costs `O(f)` to take in before a cell is built. The manifests are read
once; then every live data file the snapshot names is decoded page by
page, each page's buffers inflated (FSST expanded, run lengths un-packed,
a general LZ4 or zstandard block decompressed) and its cells assembled,
`O(r × c)` for `r` rows and `c` columns, with the directory's bytes, the
inflated buffers and the frame all in memory. A deletion file is decoded
when its fragment is read, and the rows it marks cost one more pass over
that fragment. A projection keeps only the top-level fields it names and
a field it leaves out is never decoded, but every data file is still
opened — which columns it holds is in its footer — and no file is skipped
by statistics. A format
2.0 or 2.3 file, an encoding or a deletion-file kind outside what the
reader carries, and a feature flag that changes what the manifest means
refuse by name before a cell is built. There is no chunked or iterated
read; a dataset reads whole. Nothing is written.

## Database writes

`write_sql` sends a frame in `INSERT` statements of at most 999 bound
values each — the narrowest per-statement bound among the dialects — so a
frame of `r` rows and `c` columns is `⌈r / ⌊999 / c⌋⌉` statements, each one
round trip, inside one transaction where the dialect has one. A frame of
no row is the `CREATE TABLE` alone. The table's text and types are spelled
once, before the first statement, so a dtype no SQL type holds refuses
before anything is sent. Each bound value is read straight off its
column's typed buffer and validity bitmap — `Int` / `Duration` as `Int64`,
`Float` as `Double`, `Bool`, `String`, `Decimal` as its digit text — while
a `Date` / `Timestamp` cell takes its ISO text from the `Scalar` text form.

## Benchmarks

Beyond the complexity notes above, a `moon bench` micro-benchmark suite measures
real throughput. Run it from the repo root with `moon bench`.

The five packages that own a `bench_test.mbt` file are `series`, `frame`, <!-- doc-guard: unresolved -->
`io`, `internal/buffer`, and `internal/kernel`; the packages that only define
values or build trees (`types`, `expr`, `internal/ir`) have nothing to time.
`internal/column` (the storage backends: `Builtin`, `Numeric`, `Constant`,
`Dictionary`) is measured through the `frame`
and `series` caller benchmarks, `internal/order` (the stable index sort)
through `frame`'s `sort`, and `internal/text` / `internal/numeric` (per-cell
parsing, ordering, and exact mixed-numeric comparison) through the `io` reader
benchmarks and the `series` reductions; `chart` and the native format codecs
in `internal/` do not yet have dedicated benchmarks. A regression isolated to
one of them would want its own micro-benchmark added here. Because the benches
are ordinary test blocks, `moon check` compiles them and `moon bench` executes
them — and CI runs both, so a benchmark that stops compiling or running fails
the build. There is deliberately **no** performance threshold, since timings
are machine-dependent and a pass/fail bar would be flaky. The suite covers, at
1K / 100K / 1M rows where scaling is informative:

- **`series`** — construction, and reductions (`sum` / `mean` / `min` / `max` /
  `count`) contrasting the `Numeric` fast path against the general `Builtin`
  backend, plus `gather` / `slice` — including a nullable `Builtin` slice whose
  validity view starts off byte alignment, the input `count`'s byte-at-a-time
  scan has to handle.
- **`frame`** — `filter`, `with_columns`, `unique`, inner `join`, `sort`, and
  `group_by(...).agg(...)`; plus `select` + `filter`, the `filter` + `group_by`
  + `sum` pipeline run eagerly and through the lazy optimizer, and star-shared
  versus independent CSV scans at 100K rows.
- **`io`** — `parse_csv_str`, `parse_ndjson_str`, `parse_json_str`, and the
  `format_csv` / `format_json` / `format_ndjson` serialisers.
- **`internal/buffer`** — the validity `Bitmap` constructors, `null_count`,
  `to_bools`, per-bit reads, and gather views, plus the 16-byte `StringViewArray`
  slot layout: inline versus payload encoding, prefix-first equality and
  ordering, byte views, slice views, and gathers.
- **`internal/kernel`** — representative vectorized passes over each kernel
  family: arithmetic, comparison, Kleene logic, nullable numeric, Decimal
  arithmetic, unary numeric and calendar/clock extraction, string operators,
  positional window transforms, `is_in` / `is_between`, `ternary`, and `clip`.

To compare backends, run `sh .github/scripts/bench_matrix.sh`: it runs
`moon bench --release` for `native`, `wasm`, `wasm-gc`, and `js` and prints one
bench-by-backend matrix of mean times in microseconds, sorted slowest-first on
the first backend (pass target names to restrict the set). Quote the
same-machine numbers in the PR body when changing an operator; the script is a
local comparison aid, not a CI gate.

The headline result confirms the design intent: on all-valid numeric columns the
`Numeric` backend reduces several times faster than `Builtin`, the widest gap
being `sum` at 1M rows, while `count` on `Numeric` is `O(1)` — it has no
validity bitmap to scan, where a `Builtin` column reads about `n / 8` bytes of
packed bitmap, as the table above says.
No ratio is quoted here on
purpose — the repo pins no reference hardware and stores no baseline output, so
any number printed in prose would drift with the implementation and the
toolchain. Run `moon bench` for figures on your own machine.
