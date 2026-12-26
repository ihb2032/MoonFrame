// The CSV read path for `DataFrame`. It sits on top of NyaCSV for
// tokenisation and adds what a typeless format needs to reach a typed frame:
// header / no-header switching, per-column type inference
// (Int → Float → Bool → String), a configurable null-string mapping, ragged-row
// and quote strictness, and the projection / predicate seams the lazy scan
// pushes into. Reading and writing are separate paths; what
// the two must agree on — which delimiters are legal — is decided here, by the
// validator both call.

///|
/// Options that control how a CSV input is parsed into a `DataFrame`.
///
/// - `has_header` — when `true`, the first row supplies column names.
///   When `false`, every row is treated as data and column names are
///   synthesised as `"column1"`, `"column2"`, … in declaration order; the
///   **first data row fixes the column count**, so a later wider row's
///   trailing cells are dropped under the lenient default (set
///   `strict_column_count = true` to reject a ragged row instead).
/// - `delimiter` — field separator passed through to NyaCSV.
/// - `infer_schema_rows` — number of leading rows scanned when guessing
///   each column's dtype. `0` (or any value `<= 0`) lifts the cap and
///   scans every row, trading a slower inference pass for never
///   mis-guessing a column from a prefix.
///   Cells past a finite window are still parsed under the chosen dtype;
///   one that doesn't fit is handled per `on_parse_error`.
/// - `null_values` — raw strings that should be treated as null cells
///   (both for type inference, which skips them, and for the final
///   typed column, where they become `None`). The default `[""]`
///   matches the empty string only, which is how an absent CSV cell is
///   typically represented. A cell a ragged short row never held is null
///   regardless of this list — the mapping decides what a *read* value
///   means, and no value was read. Read it back through the
///   `null_values()` accessor: the field itself is private, and both it
///   and the constructor copy, so the token list a reader uses cannot be
///   changed after the options are built.
/// - `strict_column_count` — when `true`, every data row must have
///   exactly as many cells as the header declares; a ragged row (too
///   few or too many cells) `raise ParseError` instead of being
///   silently null-padded (short row) or truncated (long row). Defaults
///   to `false`, preserving the lenient behaviour that tolerates ragged
///   rows (a permissive CSV idiom, and the reader's long-standing default).
/// - `on_parse_error` — what to do when a non-null cell past the
///   inference window fails to parse under its column's locked-in dtype.
///   `Raise` (default) fails with `ParseError(Cell(...))`; `Null`
///   downgrades the offending cell to a null cell and keeps the column's
///   inferred dtype.
/// - `dtypes` — per-column dtype overrides that pin a column's type
///   instead of inferring it, as a name → `DataType` map. Only the seven
///   dtypes a reader can parse — the four inference picks (`Int` /
///   `Float` / `Bool` / `String`) plus the three rider dtypes a pin
///   carries (`Date` / `Timestamp` / `Decimal`, read back through
///   the writers' exact text forms) — can
///   be pinned; anything else is refused with `InvalidOperation` at read
///   time, as is a name the input does not carry (a pin is an assertion
///   about the input; a misspelt one fails rather than silently does
///   nothing). Columns not named keep their inferred dtype. A pinned
///   column skips inference entirely, so it locks in even when its cells
///   would have inferred differently — and a cell that does not parse
///   under the pin is handled per `on_parse_error`, exactly as a
///   post-window mismatch is. The map is copied, so mutating it
///   afterwards cannot alter the options; read it back through the
///   `dtypes()` accessor.
/// - `allow_nonfinite_floats` — when `true` (default), the float probe
///   accepts every non-finite result: the `nan` / `inf` / `infinity` literals,
///   and a finite literal that overflows `Double` to a signed `Infinity`
///   (`1e999`), so a column of those tokens infers as `Float`. When
///   `false`, the probe rejects them, so such a column falls back to
///   `String` instead of being silently retyped to `Float` (a
///   non-finite token past the window is then a parse failure handled per
///   `on_parse_error`).
/// - `strict_quotes` — when `true`, the input is pre-scanned and an
///   unterminated quoted field, text after a closing quote, or a bare quote
///   inside an unquoted field `raise ParseError` instead of being repaired
///   by the lenient tokeniser. Defaults to `false`.
pub struct CsvReadOptions {
  has_header : Bool
  delimiter : Char
  infer_schema_rows : Int32
  priv null_values : Array[String]
  strict_column_count : Bool
  on_parse_error : OnParseError
  allow_nonfinite_floats : Bool
  strict_quotes : Bool
  priv dtypes : Map[String, @types.DataType]
}

///|
/// The raw strings treated as null cells. A fresh array is returned, so a
/// caller cannot reach into the options and change what the reader nulls out
/// — the same reason the constructor copies its input.
pub fn CsvReadOptions::null_values(self : CsvReadOptions) -> Array[String] {
  self.null_values.copy()
}

///|
/// The per-column dtype overrides. A fresh `Map` is returned, so a caller
/// cannot reach into the options and change what the reader pins — the
/// same reason the constructor copies its input.
pub fn CsvReadOptions::dtypes(
  self : CsvReadOptions,
) -> Map[String, @types.DataType] {
  copy_dtypes(self.dtypes)
}

///|
/// Build read options. Every field has a default: header on, comma
/// delimiter, scan the first 100 rows for inference, treat the empty string
/// as null, tolerate ragged rows, fail the read on a cell that doesn't fit
/// its inferred dtype, accept non-finite float literals, and tokenise
/// leniently. `CsvReadOptions::CsvReadOptions()` is the all-defaults reader; name only what
/// differs, as in `CsvReadOptions::CsvReadOptions(delimiter=';', strict_quotes=true)`.
///
/// `null_values` and `dtypes` are copied, so mutating them afterwards
/// cannot alter the options.
pub fn CsvReadOptions::CsvReadOptions(
  has_header~ : Bool = true,
  delimiter~ : Char = ',',
  infer_schema_rows~ : Int32 = DEFAULT_INFER_SCHEMA_ROWS,
  null_values~ : Array[String] = [""],
  strict_column_count~ : Bool = false,
  on_parse_error~ : OnParseError = Raise,
  allow_nonfinite_floats~ : Bool = true,
  strict_quotes~ : Bool = false,
  dtypes~ : Map[String, @types.DataType] = Map([]),
) -> CsvReadOptions {
  {
    has_header,
    delimiter,
    infer_schema_rows,
    null_values: null_values.copy(),
    strict_column_count,
    on_parse_error,
    allow_nonfinite_floats,
    strict_quotes,
    dtypes: copy_dtypes(dtypes),
  }
}

///|
/// Parse a CSV-encoded string into a `DataFrame`. The pipeline is:
///   1. NyaCSV tokenises the text into headers + rows. NyaCSV always
///      treats the first row as a header, so the `has_header = false`
///      case re-folds that row into the data section and synthesises
///      `column1`, `column2`, … names.
///   2. Per-column type inference walks the first `infer_schema_rows`
///      rows in order `Int → Float → Bool → String` (a null cell within
///      them is skipped but still counts toward the window). The
///      first option that accepts every probed cell wins; a column
///      with no non-null probes lands on `String` (no information to
///      disambiguate). A column named in `options.dtypes` skips this
///      pass and locks in its pinned dtype instead.
///   3. Null mapping replaces any raw cell whose verbatim string sits
///      in `null_values` with `None`. The mapping runs after
///      tokenisation, so quoted empty cells (`""`) and bare empty
///      cells are both honoured.
///   4. Each column is assembled into a typed `Series` and the result
///      is wrapped through `DataFrame::from_parts` (an empty input
///      short-circuits to `DataFrame::DataFrame([])` before this point).
///
/// Caveat — integer text past `Int64`. The `Int` probe accepts a cell
/// only as a base-10 literal inside the signed `Int64` range; an integer
/// literal one past it (`9223372036854775808` = 2^63) is still a plain
/// `Double` literal, so it tips its column to `Float` — the value keeps
/// its magnitude as the nearest `Double` (exact for 2^63 itself, rounded
/// for neighbors like 2^63 + 1), and the narrowing is silent: one
/// out-of-range cell retypes the whole column through the
/// `Int → Float → Bool → String` ladder. The JSON family's large-`Int64`
/// caveat (`json_core`'s Caveat 2) is the writer-side sibling; CSV has no
/// writer side to it — an `Int` column writes exact decimal text, so this
/// is a read-side fact of the inference ladder alone. Pinning
/// `dtypes = { "col": Int }` does not rescue the value: the cell then
/// fails the pinned parse and follows `on_parse_error`.
///
/// Raises:
/// - `DuplicateColumn(name)` — two headers share a name.
/// - `InvalidOperation` — `options.dtypes` names a column the input does
///   not carry, or pins a dtype that has no read parser (anything but
///   `Int` / `Float` / `Bool` / `String` / `Date` / `Timestamp` /
///   `Decimal`).
/// - `ParseError(Message(...))` — when `strict_quotes` is `true`, the input contains
///   an unterminated quoted field, text after a closing quote, or a quote
///   inside an unquoted field; or — when `options.strict_column_count` is
///   `true` — a data row's cell count differs from the header's (reported as
///   `row N: expected C columns, got G`, 1-based over the data rows).
/// - `ParseError(Cell(...))` — a non-null cell does not parse under the
///   inferred dtype for its column (typically because a sample
///   row outside the inference window is malformed for the inferred
///   type), unless `options.on_parse_error` is `Null`, which downgrades
///   that cell to a null instead of failing the read.
/// - Whatever `DataFrame::from_parts` propagates — `DuplicateColumn` /
///   `LengthMismatch` / a negative-height `InvalidOperation`, none of which
///   can actually fire here (uniqueness is checked above; every column
///   is built off the same non-negative `rows.length()`).
///
/// By default, tokenisation keeps NyaCSV's lenient quote handling. An
/// unterminated quoted field at end-of-input is read as a complete field
/// (`1,"unclosed` → last cell `unclosed`); text after a closing quote is
/// folded into the same field (`"ab"cd` → `abcd`); and a lone quote inside
/// an unquoted field is kept literally (`ab"cd` → `ab"cd`). A strict
/// RFC-4180 reader rejects all three; `CsvReadOptions::CsvReadOptions(strict_quotes=true)`
/// runs a linear validation pass before tokenisation and rejects them as
/// `ParseError`.
///
/// `projection` narrows the read to the named columns — the same knob the
/// lazy `scan_csv` source's projection pushdown rides. `None` (the default)
/// builds every column; `Some(names)` builds only the columns whose header
/// name appears in `names`, in the file's own header order, leaving the rest
/// uninferred, unparsed, and unmaterialised. A requested name that matches
/// no header is silently ignored (lenient projection — the lazy scan driver
/// relies on it when it hands down its pruned column list), and a
/// projection matching **no** header builds no column at all and yields the
/// `N×0` frame — the file's rows are still counted, so a downstream `head` /
/// `slice` bounds-checks against the real height. Whole-input checks (strict
/// quote validation, the empty-input short-circuit, duplicate-header
/// rejection, the ragged-row guard) run before the projection filter and so
/// are unaffected by it; the one behavioural difference is the point of the
/// knob — a parse error confined to a *dropped* column is not raised, that
/// column is never parsed.
pub fn parse_csv_str(
  content : String,
  options~ : CsvReadOptions = CsvReadOptions::CsvReadOptions(),
  projection? : Array[String],
) -> @frame.DataFrame raise @types.DataError {
  parse_csv_str_projected(content, options, projection, None)
}

///|
/// Shared core behind `parse_csv_str` and the CSV scan driver's read: the full
/// parse pipeline `parse_csv_str` runs, with one extra knob —
/// `projection`.
///
/// - `None` — build every column (the eager `read_csv` / `parse_csv_str`
///   behaviour).
/// - `Some(names)` — build only the columns whose header name appears in
///   `names`, in the file's own header order, leaving the rest uninferred,
///   unparsed, and unmaterialised. This is the projection-pushdown path the
///   lazy `scan_csv` source uses: the optimizer narrows the read to exactly
///   the columns a pipeline consumes. A requested name that matches no header
///   is silently ignored (lenient projection — see `parse_csv_str` for the
///   lazy-scan reason): the scan driver does not raise `ColumnNotFound`
///   for an unknown column, it just yields the ones that match. The lazy path only ever
///   requests real columns, and a stray `col("missing")` is still caught
///   downstream by `select`. A projection matching **no** header builds no
///   column at all and yields the `N×0` frame — the file's rows are still
///   counted, so a downstream `head` / `slice` bounds-checks against the real
///   height and the surfaced error stays the as-built plan's `ColumnNotFound`.
///
/// Every whole-input check runs *before* the projection filter and so is
/// unaffected by it — strict quote validation, the empty-input short-circuit,
/// duplicate-header rejection, and the optional ragged-row guard all see the
/// full input, so a projected read fails on malformed quoting, a malformed
/// header, or a ragged row exactly as a full read would. The single behavioural
/// difference is the
/// deliberate point of the feature: a non-null cell that fails to parse under
/// its column's inferred dtype only surfaces (`on_parse_error = Raise`) for a
/// column that is actually built, so a parse error confined to a *dropped*
/// column is not raised — that column is never parsed.
fn parse_csv_str_projected(
  content : String,
  options : CsvReadOptions,
  projection : Array[String]?,
  pruner : RowPruner?,
) -> @frame.DataFrame raise @types.DataError {
  // Refuse a delimiter that collides with the quote character or a row
  // terminator before parsing — the same configurations `format_csv` rejects,
  // so a value the writer can't emit unambiguously can't be read back either.
  validate_csv_delimiter(options.delimiter)
  // Strip a leading UTF-8 BOM (U+FEFF) before anything else, so a BOM-only file
  // still reads as empty. Shared with the JSON / NDJSON readers via
  // `strip_utf8_bom` so the formats can't drift apart.
  let content = strip_utf8_bom(content)
  // Short-circuit empty input. NyaCSV would otherwise produce a CSV
  // with no headers and no rows, which would collapse to an empty
  // 0×0 frame — handled the same way here, just without the parse.
  // A pin is still checked: an empty input carries no column at all, so
  // every pinned name is a false assertion, and a false assertion fails
  // the read rather than silently doing nothing — the same check the
  // parsed-header path runs below, over the header set an empty input
  // never produces.
  if content.is_empty() {
    check_override_columns(options.dtypes, [])
    return @frame.DataFrame::DataFrame([])
  }
  if options.strict_quotes {
    validate_csv_quotes(
      content,
      options.delimiter,
      has_header=options.has_header,
    )
  }
  if parse_csv_quotefree(content, options, projection, pruner) is Some(frame) {
    return frame
  }
  let csv_options = @nyacsv.CSVOptions::{
    delimiter: options.delimiter,
    allow_newlines_in_quotes: true,
    quote_char: '"',
    skip_empty_lines: true,
    trim_spaces: false,
  }
  let csv = @nyacsv.CSV::parse_string(content, options=csv_options)
  let (headers, rows) = split_csv_records(csv, options)
  let ncols = headers.length()
  if ncols == 0 {
    // Line-empty input (`"\n"`, `\r\n`) parses to no headers — same pin
    // check as the empty-input short-circuit above: no column exists to
    // pin. This is *not* the whitespace-only case: NyaCSV's
    // `skip_empty_lines` drops only empty lines, so `"  \n"` is a header
    // record — one String column named `"  "` over zero rows — and flows
    // on through the ordinary pipeline below.
    check_override_columns(options.dtypes, headers)
    return @frame.DataFrame::DataFrame([])
  }
  validate_csv_shape(headers, rows, options)
  // Infer one dtype per column, then build the column — skipping any the
  // projection drops. `build_column` raises `ParseError(Cell(...))` for a cell
  // that doesn't fit the inferred dtype. The surviving columns keep the file's own
  // header order (a filtered projection, never a reorder), so a projected read
  // is column-for-column a sub-frame of the full read.
  // Build the null-token test once: an O(1) `Map` membership check shared by
  // inference and the typed build, so a large `null_values` list does not turn
  // every cell scan into an O(k) linear probe.
  let null_set : Map[String, Unit] = Map([])
  for v in options.null_values {
    null_set[v] = ()
  }
  let is_null = fn(v : String) -> Bool { null_set.contains(v) }
  // A pin must name a real column, whatever the projection later drops —
  // checked once over the full header set so a misspelt name fails the read
  // (an *unpinned* unknown name is not an error anywhere in this reader;
  // a pinned one is the caller's assertion, and a false assertion should
  // not pass silently).
  check_override_columns(options.dtypes, headers)
  let dtype_of = fn(col : Int32) -> InferredDtype raise @types.DataError {
    let name = headers[col]
    // A pinned column skips inference entirely — the pin is the caller's
    // answer to the question inference would ask, so it locks in even when
    // the cells would have inferred differently, and a cell that does not
    // parse under it is handled per `on_parse_error` like any other
    // locked-in mismatch.
    match options.dtypes.get(name) {
      Some(dt) => inferred_from_override(name, dt)
      None =>
        // Inference always walks the *whole* file, even when a predicate will
        // drop rows, so a pruned read locks in the same dtypes an eager
        // `read_csv(..).filter(..)` would.
        infer_column_dtype(
          rows,
          col,
          options.infer_schema_rows,
          is_null,
          options.allow_nonfinite_floats,
        )
    }
  }
  let build = fn(
    name : String,
    dt : InferredDtype,
    from : Array[Array[String]],
    col : Int32,
    row_numbers : Array[Int32]?,
  ) -> @series.Series raise @types.DataError {
    build_column(
      name,
      dt,
      from,
      col,
      is_null,
      options.on_parse_error,
      options.allow_nonfinite_floats,
      row_numbers,
    )
  }
  // Build one column over the records `keep` selects (`None` = every row).
  // `io` sees column names and a row-selection callback, never the expression
  // language; a named column the file lacks simply isn't built, so a pruner's
  // callback raises `ColumnNotFound` exactly as the eager filter would. `keep`
  // doubles as the survivor→original-row map, so a parse error in a kept row
  // reports its true file row. Inference runs
  // over the whole file either way, so a pruned read locks in the same dtypes.
  let build_over = fn(
    name : String,
    col : Int32,
    keep : Array[Int32]?,
  ) -> @series.Series raise @types.DataError {
    let records = kept_records(keep, rows)
    build(name, dtype_of(col), records, col, keep)
  }
  assemble_pruned_frame(headers, rows.length(), projection, pruner, build_over)
}

///|
/// Settle the headers / rows split of a parsed CSV based on `has_header`.
/// NyaCSV always lifts the first record into `header()`, so the
/// `has_header = false` branch puts it back at the head of the data section
/// and synthesises `column1..columnN` names.
///
/// Both arms build fresh vectors rather than handing NyaCSV's own containers
/// on, so the caller owns what it gets.
fn split_csv_records(
  csv : @nyacsv.CSV,
  options : CsvReadOptions,
) -> (Array[String], Array[Array[String]]) {
  if options.has_header {
    return ([..csv.header()], [..csv.data()])
  }
  // An empty `header()` means the file held no records at all: there is no
  // first row to give back, and so no width to name columns from.
  let first = csv.header()
  let rows : Array[Array[String]] = [
    ..if !first.is_empty() {
      [first]
    },
    ..csv.data(),
  ]
  let ncols = if rows.is_empty() { 0 } else { rows[0].length() }
  ([ for i in 0..<ncols => "column\{i + 1}" ], rows)
}

///|
/// Whole-shape validation ahead of any per-cell work: reject a duplicate
/// header up front (`DataFrame::DataFrame` would catch it via `Schema::Schema`, but
/// surfacing it here spares a wasted inference pass), and — when
/// `strict_column_count` is on — `raise ParseError` for a data row whose
/// cell count differs from the header's, rather than silently null-padding
/// (short row) or truncating (long row) in the lenient `cell_value` path.
/// Checked after the header settles, so a malformed header surfaces first;
/// the 1-based index is over the data rows (the header is not counted).
fn validate_duplicate_headers(
  headers : Array[String],
) -> Unit raise @types.DataError {
  let seen : Map[String, Unit] = Map([])
  for name in headers {
    if seen.contains(name) {
      raise @types.DataError::DuplicateColumn(name)
    }
    seen[name] = ()
  }
}

///|
/// Enforce `strict_column_count` over `nrows` records whose field count is
/// `row_len(i)`: the first ragged row `raise ParseError` naming the 1-based
/// data row, exactly as the lenient path would null-pad / truncate without
/// this guard. Shared by the NyaCSV matrix and the quote-free field table.
fn validate_row_counts(
  headers : Array[String],
  nrows : Int32,
  row_len : (Int32) -> Int32,
) -> Unit raise @types.DataError {
  let ncols = headers.length()
  for i in 0..<nrows {
    let got = row_len(i)
    if got != ncols {
      raise @types.DataError::ParseError(
        @types.ParseErrorDetail::Message(
          "\{locator_text(@types.CellParseLocation::Row, i + 1)}: expected \{ncols} columns, got \{got}",
        ),
      )
    }
  }
}

///|
fn validate_csv_shape(
  headers : Array[String],
  rows : Array[Array[String]],
  options : CsvReadOptions,
) -> Unit raise @types.DataError {
  validate_duplicate_headers(headers)
  if options.strict_column_count {
    validate_row_counts(headers, rows.length(), i => rows[i].length())
  }
}

///|
/// Read a CSV file. `options` defaults to `CsvReadOptions::CsvReadOptions()`, so
/// `read_csv(path)` is the default-options read. `IOError` from the file
/// system surfaces as `raise IoError(message)`.
/// `CsvReadOptions::CsvReadOptions(strict_quotes=true)` rejects malformed quoting before
/// NyaCSV tokenisation, exactly as `parse_csv_str` does.
pub fn read_csv(
  path : String,
  options~ : CsvReadOptions = CsvReadOptions::CsvReadOptions(),
) -> @frame.DataFrame raise @types.DataError {
  let content = read_text(path)
  parse_csv_str(content, options~)
}

///|
/// State of the strict CSV quote validator. The validator mirrors the
/// quote shapes of RFC-4180's field grammar — which characters may open,
/// close, and appear inside a quoted field, the doubled-quote escape —
/// without tokenising or allocating cells; NyaCSV remains the parser
/// after this pass succeeds. (The grammar's printable-ASCII-only
/// `TEXTDATA` restriction on unquoted fields is deliberately not
/// enforced: real CSV files carry UTF-8 there.)
priv enum CsvQuoteState {
  CsvFieldStart
  CsvUnquoted
  CsvQuoted
  CsvAfterQuote
}

///|
/// Reject the three malformed quote shapes NyaCSV otherwise accepts:
/// an opening quote without a close, non-separator text after a close, and a
/// quote inside an unquoted field. A doubled quote while quoted is an escape;
/// CR / LF are record separators outside quotes and ordinary content inside.
///
/// The row in a diagnostic is the 1-based **data row** — the header and
/// blank lines are not counted, the same basis this reader's ragged-row and
/// cell-parse errors use (`validate_csv_shape` counts `i + 1` over the
/// records NyaCSV kept, whose `skip_empty_lines` has already dropped the
/// blanks; `build_column` reports `file_row` on that basis too). A malformed
/// quote in the header record itself reports row 1: no data row exists to
/// name, and the header is the first record the reader would have tokenised.
fn validate_csv_quotes(
  content : String,
  delimiter : Char,
  has_header~ : Bool,
) -> Unit raise @types.DataError {
  let mut state = CsvFieldStart
  // Record tracking for the diagnostics, on the data-row basis: the count
  // of completed non-blank data records, whether the header record has
  // been crossed yet, and whether the record under way holds anything at
  // all (a blank record — no cell, not even a lone delimiter — is dropped
  // by NyaCSV's `skip_empty_lines`, so it must not consume a row number
  // here either).
  let mut data_row = 0
  let mut header_pending = has_header
  let mut record_started = false
  let mut prev_cr = false
  // The row an error names: the data row in progress (`data_row` counts
  // only completed records), or row 1 while the record under way is the
  // header.
  fn err_row() -> Int32 {
    if header_pending {
      1
    } else {
      data_row + 1
    }
  }
  for ch in content {
    let quoted = state is CsvQuoted
    state = match state {
      CsvFieldStart =>
        if ch == '"' {
          CsvQuoted
        } else if ch == delimiter || ch == '\r' || ch == '\n' {
          CsvFieldStart
        } else {
          CsvUnquoted
        }
      CsvUnquoted =>
        if ch == '"' {
          raise @types.DataError::ParseError(
            @types.ParseErrorDetail::Message(
              "\{locator_text(@types.CellParseLocation::Row, err_row())}: quote inside an unquoted field",
            ),
          )
        } else if ch == delimiter || ch == '\r' || ch == '\n' {
          CsvFieldStart
        } else {
          CsvUnquoted
        }
      CsvQuoted => if ch == '"' { CsvAfterQuote } else { CsvQuoted }
      CsvAfterQuote =>
        if ch == '"' {
          CsvQuoted
        } else if ch == delimiter || ch == '\r' || ch == '\n' {
          CsvFieldStart
        } else {
          raise @types.DataError::ParseError(
            @types.ParseErrorDetail::Message(
              "\{locator_text(@types.CellParseLocation::Row, err_row())}: unexpected character after a closing quote",
            ),
          )
        }
    }
    if !quoted {
      // The LF half of a CRLF is not a second separator; everything else
      // outside quotes either ends the record under way (CR / LF) or is
      // content of it (a delimiter included — `,,` is a three-cell record,
      // not a blank).
      let ends_record = if ch == '\r' {
        true
      } else if ch == '\n' {
        !prev_cr
      } else {
        false
      }
      if ends_record {
        if record_started {
          if header_pending {
            header_pending = false
          } else {
            data_row = data_row + 1
          }
        }
        record_started = false
      } else if !(ch == '\n' && prev_cr) {
        record_started = true
      }
      prev_cr = ch == '\r'
    }
  }
  if state is CsvQuoted {
    raise @types.DataError::ParseError(
      @types.ParseErrorDetail::Message(
        "\{locator_text(@types.CellParseLocation::Row, err_row())}: unterminated quoted field",
      ),
    )
  }
}

///|
/// Reject a delimiter that can't unambiguously frame fields. The quote
/// character is hard-coded as `'"'` and rows end at `'\n'` / `'\r'`, so a
/// delimiter equal to any of those collapses the field / record / quote
/// structure into one byte — a write emits unparseable output and a read splits
/// on the wrong boundary. A supplementary-plane (non-BMP) delimiter is rejected
/// too: the tokenizer matches one UTF-16 code unit at a time, so a delimiter
/// stored as a surrogate pair is never recognised and every cell would merge
/// into one column on a round-trip. `U+FEFF` (the UTF-8 BOM) is rejected too
/// because a leading BOM is stripped before parsing. Shared by `format_csv`
/// and the reader so both refuse the same configurations up front, rejecting
/// them rather than corrupt a round-trip silently.
fn validate_csv_delimiter(delimiter : Char) -> Unit raise @types.DataError {
  if delimiter == '"' || delimiter == '\n' || delimiter == '\r' {
    raise @types.DataError::InvalidOperation(
      "CSV delimiter must not be a double quote or a line terminator (\\n / \\r)",
    )
  }
  // `Char::to_int` is the Unicode code point; > 0xFFFF is the supplementary
  // plane, which UTF-16 stores as a surrogate pair the per-code-unit tokenizer
  // can never match.
  if delimiter.to_int() > 0xFFFF {
    raise @types.DataError::InvalidOperation(
      "CSV delimiter must be a single UTF-16 code unit (a Basic-Multilingual-Plane character)",
    )
  }
  // U+FEFF can never frame the first field unambiguously: every read strips
  // a leading U+FEFF as a byte-order mark before tokenizing, so a file whose
  // first field is empty loses its leading delimiter on read-back and every
  // cell of that record shifts left — the silent-corruption class this
  // validation exists to reject.
  if delimiter == '\u{FEFF}' {
    raise @types.DataError::InvalidOperation(
      "CSV delimiter must not be U+FEFF (stripped as a byte-order mark on read)",
    )
  }
}

///|
/// Read the cell at `(row_idx, col)` from a NyaCSV-produced data matrix,
/// as an option. `None` is a missing cell — the row is short and never
/// held it — and a missing cell is a null cell regardless of
/// `null_values`: the mapping decides what a *read* value means, and no
/// value was read. `Some(v)` is a present cell, whose value then goes
/// through the null mapping.
fn cell_value(
  rows : Array[Array[String]],
  row_idx : Int32,
  col : Int32,
) -> String? {
  let row = rows[row_idx]
  if col < row.length() {
    Some(row[col])
  } else {
    None
  }
}

///|
/// The option-cell adapters this reader's cell source (`String?`, `None` =
/// a short row's missing cell) hands the inference / build cores. The
/// cores' own contracts guarantee a present, non-null cell to the probes
/// and parsers — `is_null` filters first — so each adapter's `None` arm is
/// the missing cell's verdict on a question the cores never ask of it;
/// the whitebox battery pins those arms directly.
fn cell_is_null(is_null : (String) -> Bool, c : String?) -> Bool {
  match c {
    None => true
    Some(v) => is_null(v)
  }
}

///|
fn cell_probe(probe : (String) -> Bool, c : String?) -> Bool {
  match c {
    None => false
    Some(v) => probe(v)
  }
}

///|
fn[T] cell_parse(parse : (String) -> T?, c : String?) -> T? {
  match c {
    None => None
    Some(v) => parse(v)
  }
}

///|
fn cell_text(c : String?) -> String {
  match c {
    None => ""
    Some(v) => v
  }
}

///|
/// Probe the first `limit` rows of `col` to pick a dtype (a null cell is
/// skipped but still counts toward the window). `Int → Float → Bool →
/// String` in order; whichever option accepts every probed cell wins. A
/// column whose probe window is entirely null defaults to `String`. Adapts
/// the CSV cell source (`String` cells from the row matrix) onto the shared
/// `infer_dtype` core.
fn infer_column_dtype(
  rows : Array[Array[String]],
  col : Int32,
  limit : Int32,
  is_null : (String) -> Bool,
  allow_nonfinite_floats : Bool,
) -> InferredDtype {
  infer_dtype(
    rows.length(),
    limit~,
    cell=i => cell_value(rows, i, col),
    is_null=c => cell_is_null(is_null, c),
    is_int=c => cell_probe(v => parse_int_opt(v) is Some(_), c),
    is_float=c => {
      cell_probe(v => parse_float_opt(v, allow_nonfinite_floats) is Some(_), c)
    },
    is_bool=c => cell_probe(v => parse_bool_opt(v) is Some(_), c),
  )
}

///|
/// `Some(true)` / `Some(false)` for the literal strings `true` /
/// `false` in any ASCII casing; `None` otherwise. Numeric `0` / `1`
/// are intentionally **not** accepted — those round-trip as `Int`,
/// which the inference order picks up first.
fn parse_bool_opt(s : String) -> Bool? {
  if s.equal_ignore_ascii_case("true") {
    Some(true)
  } else if s.equal_ignore_ascii_case("false") {
    Some(false)
  } else {
    None
  }
}

///|
/// Materialise one column from the raw row matrix using the dtype
/// chosen by inference. The same null-mapping rules used by inference
/// run here; a non-null cell that fails to parse (the type was already
/// locked in by the inference pass) is handled per `on_parse_error` —
/// `Raise` surfaces `ParseError(Cell(...))`; `Null` makes it a null cell.
/// `allow_nonfinite_floats` matches the inference probe so a `Float`
/// column accepts (or rejects) `nan` / `inf` consistently on both passes.
fn build_column(
  name : String,
  dtype : InferredDtype,
  rows : Array[Array[String]],
  col : Int32,
  isnull : (String) -> Bool,
  on_parse_error : OnParseError,
  allow_nonfinite_floats : Bool,
  row_numbers : Array[Int32]?,
) -> @series.Series raise @types.DataError {
  let n = rows.length()
  let cell = fn(i : Int32) -> String? { cell_value(rows, i, col) }
  // A parse error must name the cell's original file row. `rows` may be the
  // compacted survivor list of a predicate-pruned read, so map the build index
  // back through `row_numbers` (identity when `None`, i.e. a full read); the
  // `+ 1` makes it the 1-based data row the eager reader reports. The NDJSON
  // reader threads the same original-position mapping (`kept_lines`).
  let file_row = fn(i : Int32) -> Int32 {
    match row_numbers {
      None => i + 1
      Some(m) => m[i] + 1
    }
  }
  build_inferred_column(
    name,
    dtype,
    n,
    cell~,
    is_null=c => cell_is_null(isnull, c),
    parse_int=c => cell_parse(parse_int_opt, c),
    parse_float=c => {
      cell_parse(v => parse_float_opt(v, allow_nonfinite_floats), c)
    },
    parse_bool=c => cell_parse(parse_bool_opt, c),
    render=cell_text,
    // The CSV cell already *is* the riders' text form.
    rider_text=c => c,
    locate=(dt, i, c) => {
      @types.DataError::ParseError(
        @types.ParseErrorDetail::Cell(
          @types.CellParseLocation::Row,
          name,
          file_row(i),
          dt,
          cell_text(c),
        ),
      )
    },
    on_parse_error~,
  )
}

// ── Quote-free ASCII fast path ────────────────────────────────────────
//
// A CSV block whose content is pure ASCII, contains no `"`, and uses a
// single-byte ASCII delimiter (and no bare `\r`) needs no quote state
// machine: @memscan.SearchValues finds the delimiters and line breaks, and
// each field stays a `BytesView` slice of the UTF-8 bytes. Inference probes
// and typed columns parse those slices directly (SWAR byte scanners in
// `internal/text`), writing integers / floats / bools / riders into a
// `ColumnBuilder` without constructing a per-cell `String` or the
// `Array[Array[String]]` matrix. Any quote, CR, non-ASCII byte / char or
// non-ASCII delimiter declines the fast path (`None`) and the full NyaCSV
// pipeline runs unchanged, so quoting, repair and strictness semantics
// stay NyaCSV's.

///|
/// The quote-free records of one ASCII block: every field is the
/// `[starts[i], ends[i])` byte range inside `bytes`, and record `r` holds
/// fields `row_offsets[r] ..< row_offsets[r + 1]`.
priv struct CsvFields {
  bytes : Bytes
  starts : Array[Int32]
  ends : Array[Int32]
  row_offsets : Array[Int32]
}

///|
fn CsvFields::row_count(self : CsvFields) -> Int32 {
  self.row_offsets.length() - 1
}

///|
fn CsvFields::row_len(self : CsvFields, row : Int32) -> Int32 {
  self.row_offsets.unsafe_get(row + 1) - self.row_offsets.unsafe_get(row)
}

///|
fn CsvFields::field(self : CsvFields, row : Int32, col : Int32) -> BytesView? {
  let width = self.row_len(row)
  if col < 0 || col >= width {
    None
  } else {
    let idx = self.row_offsets.unsafe_get(row) + col
    Some(
      self.bytes.exact_view(
        start=self.starts.unsafe_get(idx),
        end=self.ends.unsafe_get(idx),
      ),
    )
  }
}

///|
/// ASCII code units encode to identical UTF-8 bytes with no surrogate to
/// abort on; any non-ASCII code unit declines the byte fast path.
fn ascii_utf8_bytes(s : String) -> Bytes? {
  for ch in s {
    if ch.to_int() >= 0x80 {
      return None
    }
  }
  Some(@utf8.encode(s))
}

///|
/// Scan one quote-free ASCII CSV block into field ranges. `None` on a
/// quote, a bare `\r`, a non-ASCII delimiter, non-ASCII content, or an
/// all-blank input — the caller runs the full NyaCSV path for every case.
fn parse_quotefree_fields(content : String, delimiter : Char) -> CsvFields? {
  if delimiter.to_int() >= 0x80 {
    return None
  }
  let bytes = match ascii_utf8_bytes(content) {
    Some(b) => b
    None => return None
  }
  let delim = delimiter.to_int()
  let needles = Bytes::from_array([delim.to_byte(), b'"', b'\r', b'\n'])
  let sv = @memscan.SearchValues(needles.exact_view())
  let n = bytes.length()
  let starts : Array[Int32] = []
  let ends : Array[Int32] = []
  let row_offsets : Array[Int32] = [0]
  let mut pos = 0
  let mut field_start = 0
  let mut row_start = 0
  while pos < n {
    let at = match sv.find_any(bytes.exact_view(start=pos, end=n)) {
      Some(rel) => pos + rel
      None => n
    }
    if at == n {
      break
    }
    let b = bytes.unsafe_get(at).to_int()
    if b == 34 || b == 13 {
      // A quote or CR anywhere declines the fast path; NyaCSV handles both.
      return None
    }
    if b == delim {
      starts.push(field_start)
      ends.push(at)
      field_start = at + 1
      pos = at + 1
    } else if at == row_start && field_start == row_start {
      // An empty line (`skip_empty_lines` drops it).
      pos = at + 1
      field_start = pos
      row_start = pos
    } else {
      starts.push(field_start)
      ends.push(at)
      row_offsets.push(starts.length())
      pos = at + 1
      field_start = pos
      row_start = pos
    }
  }
  if n > row_start {
    starts.push(field_start)
    ends.push(n)
    row_offsets.push(starts.length())
  }
  if row_offsets.length() <= 1 {
    return None
  }
  Some({ bytes, starts, ends, row_offsets, })
}

///|
/// The ASCII null-token byte views. A non-ASCII null string can never equal
/// an ASCII field, so it is skipped (the String comparison agrees: no
/// equality is possible).
fn null_field_tokens(options : CsvReadOptions) -> Array[Bytes] {
  let tokens : Array[Bytes] = []
  for value in options.null_values {
    let mut ascii = true
    for ch in value {
      if ch.to_int() >= 0x80 {
        ascii = false
        break
      }
    }
    if ascii {
      tokens.push(@utf8.encode(value))
    }
  }
  tokens
}

///|
fn field_is_null(view : BytesView, tokens : Array[Bytes]) -> Bool {
  let len = view.length()
  for token in tokens {
    if token.length() == len {
      let mut same = true
      for i in 0..<len {
        if view.unsafe_get(i) != token.unsafe_get(i) {
          same = false
          break
        }
      }
      if same {
        return true
      }
    }
  }
  false
}

///|
/// Raise the CSV cell parse failure for a present non-null field under the
/// selected policy: `Raise` reports the located `ParseError(Cell(...))`
/// with the decoded field text, `Null` lets the caller write a null cell.
fn fast_parse_error(
  name : String,
  file_row : Int32,
  dtype : @types.DataType,
  field : BytesView,
  on_parse_error : OnParseError,
) -> Unit raise @types.DataError {
  match on_parse_error {
    OnParseError::Raise =>
      raise @types.DataError::ParseError(
        @types.ParseErrorDetail::Cell(
          @types.CellParseLocation::Row,
          name,
          file_row,
          dtype,
          @utf8.decode_lossy(field),
        ),
      )
    OnParseError::Null => ()
  }
}

///|
#coverage.skip
/// The view of an optional field for an inference probe — a missing cell
/// never reaches a probe (null is checked first), so the empty view only
/// completes the helper.
fn csv_probe_view(cell : BytesView?) -> BytesView {
  match cell {
    Some(view) => view
    None => b""
  }
}

///|
/// The `InferredDtype` probe over quote-free byte fields: the same
/// `Int → Float → Bool → String` ladder and the same null / non-finite
/// gates as the NyaCSV string matrix, reading `BytesView` fields.
fn fast_infer_column(
  fields : CsvFields,
  base : Int32,
  col : Int32,
  nrows : Int32,
  options : CsvReadOptions,
  null_tokens : Array[Bytes],
) -> InferredDtype {
  let limit = options.infer_schema_rows
  infer_dtype(
    nrows,
    limit~,
    cell=i => fields.field(base + i, col),
    is_null=c => {
      match c {
        None => true
        Some(view) => field_is_null(view, null_tokens)
      }
    },
    is_int=c => @text.parse_decimal_int_bytes_opt(csv_probe_view(c)) is Some(_),
    is_float=c => {
      match @text.parse_plain_double_bytes_opt(csv_probe_view(c)) {
        Some(x) =>
          if options.allow_nonfinite_floats {
            true
          } else {
            !x.is_nan() && !x.is_inf()
          }
        None => false
      }
    },
    is_bool=c => @text.parse_bool_bytes_opt(csv_probe_view(c)) is Some(_),
  )
}

///|
/// Materialise one typed column over the quote-free byte fields, writing
/// the result through `ColumnBuilder` / the Series option constructors so
/// every backend, dtype, null placeholder and parse-error policy matches
/// the NyaCSV matrix build.
fn fast_build_column(
  name : String,
  dtype : InferredDtype,
  fields : CsvFields,
  base : Int32,
  col : Int32,
  nrows : Int32,
  keep : Array[Int32]?,
  null_tokens : Array[Bytes],
  on_parse_error : OnParseError,
  allow_nonfinite_floats : Bool,
) -> @series.Series raise @types.DataError {
  let n = match keep {
    None => nrows
    Some(rows) => rows.length()
  }
  match dtype {
    InferInt => {
      let builder = @column.ColumnBuilder::new_i64(@types.DataType::Int, n)
      for pos in 0..<n {
        let data_idx = match keep {
          None => pos
          Some(rows) => rows.unsafe_get(pos)
        }
        match fields.field(base + data_idx, col) {
          None => @column.ColumnBuilder::push_i64(builder, 0L, false)
          Some(view) =>
            if field_is_null(view, null_tokens) {
              @column.ColumnBuilder::push_i64(builder, 0L, false)
            } else {
              match @text.parse_decimal_int_bytes_opt(view) {
                Some(v) => @column.ColumnBuilder::push_i64(builder, v, true)
                None => {
                  fast_parse_error(
                    name,
                    data_idx + 1,
                    @types.DataType::Int,
                    view,
                    on_parse_error,
                  )
                  @column.ColumnBuilder::push_i64(builder, 0L, false)
                }
              }
            }
        }
      }
      @series.Series::from_builder(name, builder)
    }
    InferFloat => {
      let builder = @column.ColumnBuilder::new_f64(n)
      for pos in 0..<n {
        let data_idx = match keep {
          None => pos
          Some(rows) => rows.unsafe_get(pos)
        }
        match fields.field(base + data_idx, col) {
          None => @column.ColumnBuilder::push_f64(builder, 0.0, false)
          Some(view) =>
            if field_is_null(view, null_tokens) {
              @column.ColumnBuilder::push_f64(builder, 0.0, false)
            } else {
              let parsed = match @text.parse_plain_double_bytes_opt(view) {
                Some(x) =>
                  if !allow_nonfinite_floats && (x.is_nan() || x.is_inf()) {
                    None
                  } else {
                    Some(x)
                  }
                None => None
              }
              match parsed {
                Some(v) => @column.ColumnBuilder::push_f64(builder, v, true)
                None => {
                  fast_parse_error(
                    name,
                    data_idx + 1,
                    @types.DataType::Float,
                    view,
                    on_parse_error,
                  )
                  @column.ColumnBuilder::push_f64(builder, 0.0, false)
                }
              }
            }
        }
      }
      @series.Series::from_builder(name, builder)
    }
    InferBool => {
      let builder = @column.ColumnBuilder::new_bool(n)
      for pos in 0..<n {
        let data_idx = match keep {
          None => pos
          Some(rows) => rows.unsafe_get(pos)
        }
        match fields.field(base + data_idx, col) {
          None => @column.ColumnBuilder::push_bool(builder, false, false)
          Some(view) =>
            if field_is_null(view, null_tokens) {
              @column.ColumnBuilder::push_bool(builder, false, false)
            } else {
              match @text.parse_bool_bytes_opt(view) {
                Some(v) => @column.ColumnBuilder::push_bool(builder, v, true)
                None => {
                  fast_parse_error(
                    name,
                    data_idx + 1,
                    @types.DataType::Bool,
                    view,
                    on_parse_error,
                  )
                  @column.ColumnBuilder::push_bool(builder, false, false)
                }
              }
            }
        }
      }
      @series.Series::from_builder(name, builder)
    }
    InferString => {
      let cells : Array[String?] = Array::make(n, None)
      for pos in 0..<n {
        let data_idx = match keep {
          None => pos
          Some(rows) => rows.unsafe_get(pos)
        }
        match fields.field(base + data_idx, col) {
          None => ()
          Some(view) =>
            if !field_is_null(view, null_tokens) {
              cells.unsafe_set(pos, Some(@utf8.decode_lossy(view)))
            }
        }
      }
      @series.Series::from_string_options(name, cells)
    }
    RiderDate => {
      let builder = @column.ColumnBuilder::new_i64(@types.DataType::Date, n)
      for pos in 0..<n {
        let data_idx = match keep {
          None => pos
          Some(rows) => rows.unsafe_get(pos)
        }
        match fields.field(base + data_idx, col) {
          None => @column.ColumnBuilder::push_i64(builder, 0L, false)
          Some(view) =>
            if field_is_null(view, null_tokens) {
              @column.ColumnBuilder::push_i64(builder, 0L, false)
            } else {
              let parsed = @types.parse_date_days_opt(@utf8.decode_lossy(view))
              match parsed {
                Some(v) => @column.ColumnBuilder::push_i64(builder, v, true)
                None => {
                  fast_parse_error(
                    name,
                    data_idx + 1,
                    @types.DataType::Date,
                    view,
                    on_parse_error,
                  )
                  @column.ColumnBuilder::push_i64(builder, 0L, false)
                }
              }
            }
        }
      }
      @series.Series::from_builder(name, builder)
    }
    RiderTimestamp => {
      let builder = @column.ColumnBuilder::new_i64(
        @types.DataType::Timestamp,
        n,
      )
      for pos in 0..<n {
        let data_idx = match keep {
          None => pos
          Some(rows) => rows.unsafe_get(pos)
        }
        match fields.field(base + data_idx, col) {
          None => @column.ColumnBuilder::push_i64(builder, 0L, false)
          Some(view) =>
            if field_is_null(view, null_tokens) {
              @column.ColumnBuilder::push_i64(builder, 0L, false)
            } else {
              let parsed = @types.parse_timestamp_micros_opt(
                @utf8.decode_lossy(view),
              )
              match parsed {
                Some(v) => @column.ColumnBuilder::push_i64(builder, v, true)
                None => {
                  fast_parse_error(
                    name,
                    data_idx + 1,
                    @types.DataType::Timestamp,
                    view,
                    on_parse_error,
                  )
                  @column.ColumnBuilder::push_i64(builder, 0L, false)
                }
              }
            }
        }
      }
      @series.Series::from_builder(name, builder)
    }
    RiderDecimal => {
      let builder = @column.ColumnBuilder::new_decimal(n)
      for pos in 0..<n {
        let data_idx = match keep {
          None => pos
          Some(rows) => rows.unsafe_get(pos)
        }
        match fields.field(base + data_idx, col) {
          None =>
            @column.ColumnBuilder::push_decimal(
              builder,
              @types.Dec128::nan(),
              false,
            )
          Some(view) =>
            if field_is_null(view, null_tokens) {
              @column.ColumnBuilder::push_decimal(
                builder,
                @types.Dec128::nan(),
                false,
              )
            } else {
              let parsed = @types.Dec128::parse_opt(@utf8.decode_lossy(view))
              match parsed {
                Some(v) => @column.ColumnBuilder::push_decimal(builder, v, true)
                None => {
                  fast_parse_error(
                    name,
                    data_idx + 1,
                    @types.DataType::Decimal,
                    view,
                    on_parse_error,
                  )
                  @column.ColumnBuilder::push_decimal(
                    builder,
                    @types.Dec128::nan(),
                    false,
                  )
                }
              }
            }
        }
      }
      @series.Series::from_builder(name, builder)
    }
  }
}

///|
/// Parse a quote-free ASCII block into a frame without the NyaCSV
/// `Array[Array[String]]` matrix; `None` declines to the full NyaCSV path.
/// Dtype inference, null mapping, projections, pruners, strict column
/// counts, pins and parse-error policies match `parse_csv_str_projected`
/// through the same shared helpers (`infer_dtype`, `assemble_pruned_frame`,
/// `validate_row_counts`, `check_override_columns`).
fn parse_csv_quotefree(
  content : String,
  options : CsvReadOptions,
  projection : Array[String]?,
  pruner : RowPruner?,
) -> @frame.DataFrame? raise @types.DataError {
  let fields = match parse_quotefree_fields(content, options.delimiter) {
    Some(f) => f
    None => return None
  }
  let record_count = fields.row_count()
  let first_width = fields.row_len(0)
  let base = if options.has_header { 1 } else { 0 }
  let nrows = record_count - base
  let headers : Array[String] = if options.has_header {
    Array::makei(first_width, j => {
      let idx = fields.row_offsets.unsafe_get(0) + j
      @utf8.decode_lossy(
        fields.bytes.exact_view(
          start=fields.starts.unsafe_get(idx),
          end=fields.ends.unsafe_get(idx),
        ),
      )
    })
  } else {
    Array::makei(first_width, j => "column\{j + 1}")
  }
  validate_duplicate_headers(headers)
  if options.strict_column_count {
    validate_row_counts(headers, nrows, i => fields.row_len(base + i))
  }
  check_override_columns(options.dtypes, headers)
  let null_tokens = null_field_tokens(options)
  let dtype_of = fn(col : Int32) -> InferredDtype raise @types.DataError {
    let name = headers[col]
    match options.dtypes.get(name) {
      Some(dt) => inferred_from_override(name, dt)
      None => fast_infer_column(fields, base, col, nrows, options, null_tokens)
    }
  }
  let build_over = fn(
    name : String,
    col : Int32,
    keep : Array[Int32]?,
  ) -> @series.Series raise @types.DataError {
    fast_build_column(
      name,
      dtype_of(col),
      fields,
      base,
      col,
      nrows,
      keep,
      null_tokens,
      options.on_parse_error,
      options.allow_nonfinite_floats,
    )
  }
  Some(assemble_pruned_frame(headers, nrows, projection, pruner, build_over))
}
