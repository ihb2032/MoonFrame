// The file-format scan drivers behind the lazy scan sources: a driver is the
// `ScanDriver` face one readable format puts on its read, and these three
// are the whole of what the lazy engine learns about CSV, NDJSON, and JSON.
// A new scannable format adds a driver here (beside its options type) plus
// its `scan_*` builder beside it — execution, projection / predicate
// push-down and plan rendering come from the driver interface, not from
// per-format branches in the engine.
//
// Taking the predicate as an `Expr` looks like a layering exception, but
// only its column names and a row-selection callback reach the reader core:
// the format never learns the expression language, only *which* columns to
// resolve and which rows survived. All three drivers extract `ScanBatch`
// through `DataFrame`'s public accessors — the eager cores they wrap still assemble
// a frame (assembly is the `io → frame` edge's remaining job), and the batch
// is the driver face on the same result.
//
// The push-down contract all three drivers honour — a pushed-down read differs
// from an eager read only in the work it skips, never in the frame it
// yields:
//
//   - Whole-input checks run first and see the full input: strict quote
//     validation, BOM stripping, the empty-input short-circuit, malformed
//     or non-object records, duplicate headers, the ragged-row guard. A
//     pushed-down read fails on malformed input exactly as a full one.
//   - Dtype inference always walks the whole file, so a pruned read locks
//     in the dtypes an eager `read_csv(..).filter(..)` would — the typed
//     build, not the inference, is what the push-down skips.
//   - One observable trade is that same skipping: a `ParseError`
//     confined to a dropped column (projection) or to a row the predicate
//     drops in a column it does not read (pruning) never surfaces,
//     because those cells are never parsed.
//   - A second, narrower one: the pruned read builds its predicate key
//     columns ahead of the header's order, so a file where several columns
//     each hold a parse error can fail naming a different column than an
//     eager read would — both errors are real, which one wins was an
//     artifact of column order to begin with.
//   - Row identity survives pruning: each kept record's original file
//     row / line threads through to the error locator, so a parse error
//     in a kept row still reports its true position.
//   - The pruned read reuses its already-built key columns rather than
//     parsing them a second time (the core's phase 2).
//
// The string-level cores themselves (`parse_csv_str_projected` /
// `parse_ndjson_str_projected` / `parse_json_str_projected`) live with their
// format files, package-private to `io`.

///|
/// The one driver skeleton the three text formats ride: a cursor whose
/// first — and only — step reads the file through the format's
/// projected / pruned core, one batch over the whole read. The read
/// happens at first `next`, not at open, so opening stays cheap and the
/// read's failures surface exactly where an eager read's would. An
/// absorbed window is applied after the read (`apply_scan_window` below
/// — the one place a textual source can apply one, its read having no
/// row granularity to skip). A format driver is then its label and its
/// projected / pruned core, nothing else.
fn file_scan_driver(
  path : String,
  label : String,
  read : (String, Array[String]?, RowPruner?) -> @frame.DataFrame raise @types.DataError,
) -> @scan.ScanDriver {
  @scan.ScanDriver::driver(() => label, (projection, predicate, window) => {
    // The cursor's spent flag — an array cell, so the step closure sees
    // its own earlier answer on every later call.
    let spent : Array[Bool] = [false]
    @scan.BatchCursor::cursor(() => {
      if spent[0] {
        return None
      }
      spent[0] = true
      let pruner : RowPruner? = predicate.map(pred => {
        // The column names an absorbed predicate reads — all the reader
        // core needs to build its key columns and prune. Order is
        // irrelevant: the reader filters its own header order by
        // membership.
        let names : Array[String] = []
        for name in pred.referenced_columns() {
          names.push(name)
        }
        (names, df => df.filter_row_indices(pred))
      })
      let frame = apply_scan_window(
        read(read_text(path), projection, pruner),
        window,
      )
      // The batch wraps the frame's columns plus its height — the height
      // rides separately so a projection matching no column keeps the
      // file's rows (the `N×0` shape) rather than collapsing to zero.
      Some(@scan.ScanBatch::batch(frame.column_series(), frame.nrows()))
    })
  })
}

///|
/// Apply an absorbed window to an already-read frame — the textual
/// sources' one way to honour one, by cutting the frame the read built.
/// The eager window verbs themselves do the arithmetic, so the cut and
/// the node the optimizer would have left in place spell one window.
fn apply_scan_window(
  frame : @frame.DataFrame,
  window : @scan.ScanWindow?,
) -> @frame.DataFrame {
  match window {
    None => frame
    Some(w) =>
      match w {
        @scan.ScanWindow::Head(n) => frame.head(n)
        @scan.ScanWindow::Tail(n) => frame.tail(n)
        @scan.ScanWindow::Slice(offset, length) =>
          match length {
            Some(len) => frame.slice(offset, length=len)
            None => frame.slice(offset)
          }
      }
  }
}

///|
/// The CSV scan driver: a path plus the options to parse it under, read at
/// `scan` time through the same projected / pruned core the eager reader
/// uses. Served to the `scan_csv` source, which hands the engine the
/// driver record.
fn csv_scan_driver(path : String, options : CsvReadOptions) -> @scan.ScanDriver {
  file_scan_driver(path, "CSV \"\{@text.escape_debug(path)}\"", (
    content,
    projection,
    pruner,
  ) => parse_csv_str_projected(content, options, projection, pruner))
}

///|
/// The NDJSON scan driver — the line-oriented twin of `csv_scan_driver`,
/// reading through the NDJSON projected / pruned core.
fn ndjson_scan_driver(
  path : String,
  options : JsonReadOptions,
) -> @scan.ScanDriver {
  file_scan_driver(path, "NDJSON \"\{@text.escape_debug(path)}\"", (
    content,
    projection,
    pruner,
  ) => parse_ndjson_str_projected(content, options, projection, pruner))
}

///|
/// The JSON scan driver — the single-array twin of `csv_scan_driver`,
/// reading through the JSON projected / pruned core. The top-level array is
/// parsed whole to find its records, so what the absorbed push-downs prune
/// is the assembly (only the consumed columns are built, only the surviving
/// rows' cells are parsed past the predicate's own columns), never the
/// parse itself — the same assembly-level pruning the NDJSON driver's
/// line-by-line read ends up doing once its records are collected.
fn json_scan_driver(
  path : String,
  options : JsonReadOptions,
) -> @scan.ScanDriver {
  file_scan_driver(path, "JSON \"\{@text.escape_debug(path)}\"", (
    content,
    projection,
    pruner,
  ) => parse_json_str_projected(content, options, projection, pruner))
}
