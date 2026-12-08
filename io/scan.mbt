// The lazy file sources: `scan_csv` / `scan_ndjson` / `scan_json` /
// `scan_parquet` (with `scan_ipc`, `scan_orc`, and `scan_sql` beside their
// own readers) build a `LazyFrame` whose leaf is a deferred read of the
// path, absorbing projection, first-predicate, and (where supported) window
// push-downs. They live
// here — beside the reader cores, the options types, and the drivers they
// defer — while the plan leaf itself belongs to the lazy engine, reached
// through the `LazyFrame::file_scan` engine seam. The engine keeps the
// push-down contract; the sources stay beside the readers they defer.

///|
/// The lazy CSV source: `scan_csv(path)` builds a `LazyFrame` whose leaf is a
/// **deferred read** of `path` — the push-down-aware counterpart of eager
/// `read_csv`. Nothing is read or parsed until `collect`: the builder is
/// total, like every other `LazyFrame` constructor, so a missing file or a
/// malformed CSV only surfaces then (as the eager reader's `IoError` /
/// `ParseError` / `DuplicateColumn`). It is not a *streaming* read — the reader
/// still tokenises the whole file, and streaming it is tracked as future
/// work.
///
/// The payoff over `@frame.LazyFrame::LazyFrame(read_csv(path))` is that this leaf
/// absorbs both push-downs, so the work it skips is work the eager pipeline
/// does:
/// - **projection** — the optimizer narrows the leaf to the columns the
///   pipeline provably consumes, and only those are parsed, so
///   `scan_csv("sales.csv").select([col("region"), col("revenue")]).collect()`
///   never builds the columns it drops;
/// - **predicate** — a filter sitting on the leaf moves into the read: the
///   reader builds the predicate's columns, asks which rows survive, then parses
///   the remaining columns for the survivors alone. Only the first such filter
///   is absorbed; a second stays a node above the scan.
///
/// Both prune cells an eager read-then-filter would have parsed, which is the
/// one way a narrowed scan diverges from a full eager read: a `ParseError`
/// confined to a dropped column, or to a row the predicate drops in a column the
/// predicate does not read, does not surface. Dtype inference still walks the
/// whole file, so dtypes and the surviving cells match the eager read exactly.
/// The pin that fences this back is the temporal family (`Date` /
/// `Timestamp`): temporal `+` / `-` refuse on instants leaving the
/// microsecond range, so above a scan whose pin carries one, the
/// value-fence holds any predicate or stage expression with such an
/// operation in place — a sunk one would prune away the very rows the
/// refusal lives on, and a plan that fails to collect must still fail
/// optimized. A `Decimal` pin needs no fence: the decimal operations carry
/// NaN and ±∞ as values and never raise, so a sunk predicate cannot change
/// which rows collect.
///
/// `options` (delimiter, header, null strings, inference window, parse-error
/// policy, strict quotes, dtype pins, …) defaults to `CsvReadOptions::CsvReadOptions()`, mirroring eager
/// `read_csv`. It is captured into the plan and applied by the reader at
/// collect time; projection push-down narrows which columns those options
/// parse, never which options apply. The projection starts `None` (read every
/// column) — only the optimizer fills it.
pub fn scan_csv(
  path : String,
  options~ : CsvReadOptions = CsvReadOptions::CsvReadOptions(),
) -> @frame.LazyFrame {
  // Both mutable containers in the options — `null_values` and `dtypes` — are
  // already copied by `CsvReadOptions::CsvReadOptions(...)`, the only way to
  // build one, so the captured plan cannot observe a later mutation of the
  // caller's array or map.
  // The driver record is plain data: building it reads nothing, so the
  // builder stays total like every other LazyFrame constructor.
  @frame.LazyFrame::file_scan(
    csv_scan_driver(path, options),
    may_carry_temporal=pins_temporal(options.dtypes()),
  )
}

///|
/// The lazy NDJSON source: `scan_ndjson(path)` builds a `LazyFrame` whose leaf
/// is a **deferred read** of `path` — the push-down-aware counterpart of eager
/// `read_ndjson`, and the line-oriented sibling of `scan_csv`. Like every
/// `LazyFrame` constructor it is total: nothing is read or parsed until
/// `collect`, so a missing file or a malformed line only surfaces then (as the
/// eager reader's `IoError` / `ParseError`). It is not a *streaming* read —
/// the reader still parses every line — and it absorbs the same two push-downs
/// `scan_csv` documents: projection (only the consumed columns are built) and
/// the first predicate sitting on the leaf (the surviving rows' cells are the
/// only ones built past the predicate's own columns). So a parse error confined
/// to a dropped column, or to a dropped row, does not surface; the surviving
/// cells and the inferred dtypes match an eager read exactly. (The
/// single-array shape has its own source, `scan_json`.)
///
/// `options` (inference window, parse-error policy, dtype pins, …) defaults to
/// `JsonReadOptions::JsonReadOptions()`, mirroring eager `read_ndjson`. It is captured into the
/// plan and applied by the reader at collect time; projection push-down narrows
/// which columns those options parse, never which options apply. The projection
/// starts `None` (read every column) — only the optimizer fills it. A
/// `Date` / `Timestamp` pin fences the temporal value half of the
/// push-downs exactly as it does for `scan_csv`, read off the same options
/// field; a `Decimal` pin carries no value fence (its operations are
/// total).
pub fn scan_ndjson(
  path : String,
  options~ : JsonReadOptions = JsonReadOptions::JsonReadOptions(),
) -> @frame.LazyFrame {
  @frame.LazyFrame::file_scan(
    ndjson_scan_driver(path, options),
    may_carry_temporal=pins_temporal(options.dtypes()),
  )
}

///|
/// The lazy JSON source: `scan_json(path)` builds a `LazyFrame` whose leaf is
/// a **deferred read** of `path` — the push-down-aware counterpart of eager
/// `read_json`, for the single top-level array of records
/// (`[{...}, {...}]`). Like every `LazyFrame` constructor it is total:
/// nothing is read or parsed until `collect`, so a missing file, malformed
/// JSON, or a non-object record only surfaces then (as the eager reader's
/// `IoError` / `ParseError`).
///
/// The one-way shape of the format sets what the push-downs can prune: the
/// top-level array must be parsed whole to find its records, so the pruning
/// both push-downs bring is at the *assembly* — projection leaves the
/// dropped columns uninferred and unbuilt, and the first predicate sitting
/// on the leaf builds only the surviving rows' cells past the predicate's
/// own columns. The parse itself is never skipped, which is also why this
/// is not a *streaming* read. A `ParseError` confined to a dropped column
/// or to a dropped row therefore does not surface, and the surviving cells
/// and dtypes match an eager read exactly — the contract the other text
/// scan sources (`scan_csv` / `scan_ndjson`) honour, at the granularity this
/// format allows.
///
/// `options` defaults to `JsonReadOptions::JsonReadOptions()`, mirroring eager
/// `read_json`, and is captured into the plan and applied at collect time;
/// projection push-down narrows which columns those options parse, never
/// which options apply. A `Date` / `Timestamp` pin fences the temporal
/// value half of the push-downs exactly as it does for `scan_csv`, read off
/// the same options field; a `Decimal` pin carries no value fence.
pub fn scan_json(
  path : String,
  options~ : JsonReadOptions = JsonReadOptions::JsonReadOptions(),
) -> @frame.LazyFrame {
  @frame.LazyFrame::file_scan(
    json_scan_driver(path, options),
    may_carry_temporal=pins_temporal(options.dtypes()),
  )
}

///|
/// The lazy parquet source: `scan_parquet(path)` builds a `LazyFrame`
/// whose leaf is a deferred read of `path` — the push-down-aware
/// counterpart of eager `read_parquet`, and the columnar twin of the
/// text scans. Nothing is read until `collect` (the builder is total).
/// The **projection** push-down is where a columnar source pays: the
/// optimizer narrows the leaf to the columns the pipeline consumes, and
/// only those chunks decode — a `select` of two columns of a wide file
/// never decodes the other chunks' pages, though the file's bytes are
/// still read whole. The **predicate**
/// push-down moves the filter into the read as a post-decode filter
/// over the projected frame (the row pruning a columnar file without
/// row-group statistics can offer); a `ParseError` in an unprojected
/// column does not surface, exactly like the text scans' dropped
/// columns. The **window** push-down sinks a `head` / `tail` / `slice`
/// into the read itself: the window resolves against the footer's row
/// count and the row groups outside it are skipped outright — never
/// decoded — while a group the window only partly covers decodes and
/// cuts to the overlap. A page-level parse refusal confined to a
/// skipped group therefore does not surface, the same skipping trade
/// the projection push-down makes for columns; the surviving rows are
/// exactly the eager read's. The dtypes come from the footer's schema, so a narrowed
/// scan matches the eager read exactly — and the footer can name temporal
/// columns no plan-time fact can rule out (reading it at build would break
/// the builder's totality), so this source takes the temporal value-fence's
/// conservative arm: a predicate or stage expression carrying a
/// temporal-checked operation stays above the scan, trading that push-down
/// for a failing plan still failing. A decimal column needs no fence — its
/// operations are total over values.
pub fn scan_parquet(path : String) -> @frame.LazyFrame {
  @frame.LazyFrame::file_scan(
    parquet_scan_driver(path),
    may_carry_temporal=true,
  )
}

///|
/// Whether a read-options dtypes map pins some column to a temporal rider —
/// the only way a text read produces a `Date` / `Timestamp` column (the
/// temporal dtypes are pin-only, never an inference verdict; `Duration` has
/// no text parser at all, so a pin refuses it). `Decimal` is pin-only too
/// but has no value fence, so it needs no scan flag. The scan builders read
/// this off the options they already capture.
fn pins_temporal(dtypes : Map[String, @types.DataType]) -> Bool {
  for _, dt in dtypes {
    if dt is @types.DataType::Date || dt is @types.DataType::Timestamp {
      return true
    }
  }
  false
}
