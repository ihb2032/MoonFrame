// NDJSON (Newline-Delimited JSON, a.k.a. JSON Lines / `.ndjson` /
// `.jsonl`) serialisation for `DataFrame`. The wire shape is one flat
// JSON object per line (`{...}\n{...}\n...`) — the streaming-friendly
// sibling of the single-array "records" layout.
//
// Everything *after* the framing is shared with the JSON-records reader:
// per-line objects are collected into the same `Array[Json]` and handed
// to `frame_from_json_records`, so header collection (first-seen order
// across all rows, sparse rows contribute their own columns), per-column
// type inference (`Int → Float → Bool → String`, nulls passing through),
// and typed-column construction behave identically. The writer reuses
// `scalar_to_json`, so the same cell conventions hold — notably a
// non-finite `Float` (`NaN` / `±Infinity`) is emitted as `null` to keep
// each line valid JSON, and an `Int` keeps its dtype and round-trips exactly
// across the full `Int64` range — it is written as verbatim decimal text and
// recovered from the number's preserved `repr` (the shared core's
// large-`Int64` caveat), even though the `@json` number model is `Double`.
//
// Reading is lenient about line endings: `\r\n` and lone `\r` are normalised
// to `\n` before splitting on `\n`, and blank / whitespace-only lines are
// skipped — so CRLF / CR input, the writer's trailing newline, and any
// incidental blank lines round-trip without producing phantom rows.

///|
/// Parse an NDJSON string (one JSON object per line) into a `DataFrame`.
///
/// Pipeline:
///   1. Normalise `\r\n` and `\r` to `\n`, then split `content` on `\n`. Each non-blank line is parsed with
///      `@json.parse`; a malformed line surfaces as
///      `ParseError(Message("line N: ..."))` (1-based). Blank / whitespace-only
///      lines are skipped, so the writer's trailing newline — and any
///      incidental blank lines — never produce phantom records.
///   2. The parsed values are handed to `frame_from_json_records`,
///      which validates each is an object, collects headers in
///      first-seen order across all records (sparse records → null
///      cells), infers one dtype per column, and materialises the
///      frame under per-column rules shared with `parse_json_str` —
///      a field of arrays or objects included, which is a nested
///      column by the rule `parse_json_str` states.
///
/// Empty input — or input that is entirely blank lines — yields a 0×0
/// frame, matching `parse_json_str`'s empty-array behaviour.
///
/// Raises:
/// - `ParseError(Message(...))` — a malformed line, a line whose value is
///   not a JSON object, or a record nesting deeper than 512 brackets
///   (refused by a pre-scan before the parse, naming the physical line
///   and column — the reader's own bound, in place of the parser's
///   position-less default-depth refusal).
/// - `ParseError(Cell(...))` — a non-null cell does not fit its inferred
///   dtype, unless `options.on_parse_error` is `Null`, which downgrades that
///   cell to a null instead.
/// - `InvalidOperation` — `options.dtypes` names a column absent from the
///   input or pins an unparseable dtype (`Null` / `Duration`).
/// - Whatever `DataFrame::from_parts` propagates.
///
/// `projection` narrows the read to the named columns — the same knob the
/// lazy `scan_ndjson` source's projection pushdown rides. `None` (the
/// default) builds every column; `Some(names)` builds only the columns whose
/// header name appears in `names`, in first-seen header order. Every line is
/// still parsed and record validation runs before the column filter, so a
/// projected read fails on a malformed or non-object line exactly as a full
/// read does; the one behavioural difference is the point of the knob — a
/// parse error confined to a *dropped* column is not raised, that column is
/// never built.
pub fn parse_ndjson_str(
  content : String,
  options~ : JsonReadOptions = JsonReadOptions::JsonReadOptions(),
  projection? : Array[String],
) -> @frame.DataFrame raise @types.DataError {
  parse_ndjson_str_projected(content, options, projection, None)
}

///|
/// Parse one NDJSON physical line (a borrowed view), skipping blank /
/// whitespace-only lines after the nesting pre-scan and strict-key option;
/// a parsed record and its 1-based line number append to the output arrays.
fn parse_ndjson_line(
  line : StringView,
  line_no : Int32,
  options : JsonReadOptions,
  records : Array[Json],
  record_lines : Array[Int32],
) -> Unit raise @types.DataError {
  // Skip blank / whitespace-only lines: the trailing newline the writer
  // emits leaves an empty final segment, and hand-written NDJSON may carry
  // stray blank lines. `@json.parse` ignores surrounding spaces as JSON
  // whitespace, so a real record needs no trimming before parsing.
  if line.is_blank() {
    return
  }
  // Deep-nesting pre-scan, per record: the whole-file reader's bound,
  // pinned here too — the string-aware scan (`json_core`'s, shared with the
  // whole-file reader) refuses past `JSON_MAX_NESTING_DEPTH` before parsing.
  // A record is a single line, so the scan's own line is always 1 and only
  // the column survives, beside the physical-line locator.
  match json_nesting_violation(line, JSON_MAX_NESTING_DEPTH) {
    Some((_line, column)) =>
      raise @types.DataError::ParseError(
        @types.ParseErrorDetail::Message(
          "\{locator_text(@types.CellParseLocation::Line, line_no)}: invalid JSON: nesting deeper than \{JSON_MAX_NESTING_DEPTH} brackets at column \{column}",
        ),
      )
    None => ()
  }
  // The strict duplicate-key reading rides the parser itself; off by
  // default it costs nothing (see `parse_json_str`).
  let json = @json.parse(
    line,
    reject_duplicate_keys=options.reject_duplicate_keys,
  ) catch {
    // Each record parses alone, so the parser's line is always 1 — the
    // locator's physical line is the only line worth naming.
    err =>
      raise @types.DataError::ParseError(
        @types.ParseErrorDetail::Message(
          "\{locator_text(@types.CellParseLocation::Line, line_no)}: \{json_parse_error_detail(err, single_line=true)}",
        ),
      )
  }
  records.push(json)
  record_lines.push(line_no)
}

///|
/// Shared core behind `parse_ndjson_str` and the NDJSON scan driver's read: the full
/// line-split / per-line parse pipeline `parse_ndjson_str` runs, with
/// one extra knob — `projection`. `None` builds every column; `Some(names)`
/// builds only the named columns (in first-seen header order), the
/// projection-pushdown path the lazy `scan_ndjson` source uses. Every line is
/// still parsed (streaming is deferred), and record validation runs before the
/// column filter — so a projected read fails on a malformed or non-object line
/// exactly as a full read does; only a parse error confined to a dropped column
/// goes unraised — that column is never built.
fn parse_ndjson_str_projected(
  content : String,
  options : JsonReadOptions,
  projection : Array[String]?,
  pruner : RowPruner?,
) -> @frame.DataFrame raise @types.DataError {
  // Strip a leading UTF-8 BOM (shared with the CSV / JSON readers) before the
  // line split, so a BOM on the first record line doesn't make `@json.parse`
  // reject it at column 0 while later lines parse — an asymmetric failure on
  // Excel-saved files.
  let content = strip_utf8_bom(content)
  let records : Array[Json] = []
  // Parallel to `records`: the 1-based physical file line each kept record came
  // from, so a build-stage type error reports the true line despite the blank
  // lines skipped between records (which shift the record index off the line).
  let record_lines : Array[Int32] = []
  // Walk the original text once, splitting on CRLF / CR / LF without the two
  // whole-file `replace_all` copies and the split array: every segment is a
  // borrowed view over `content`, the line counter advances at each terminator
  // (a CRLF pair counts once), and blank segments are skipped. Delimiter
  // code units are ASCII, so a view boundary never splits a surrogate pair in
  // a well-formed string.
  let units = content.code_units()
  let len = units.length()
  let mut line_start = 0
  let mut line_no = 1
  let mut i = 0
  while i < len {
    let code = units.unsafe_get(i)
    if code == '\r' || code == '\n' {
      parse_ndjson_line(
        content.clamped_view(start=line_start, end=i),
        line_no,
        options,
        records,
        record_lines,
      )
      if code == '\r' && i + 1 < len && units.unsafe_get(i + 1) == '\n' {
        i = i + 2
      } else {
        i = i + 1
      }
      line_start = i
      line_no = line_no + 1
    } else {
      i = i + 1
    }
  }
  parse_ndjson_line(
    content.clamped_view(start=line_start, end=len),
    line_no,
    options,
    records,
    record_lines,
  )
  frame_from_json_records(
    records,
    options.infer_schema_rows,
    options.on_parse_error,
    projection,
    Some(record_lines),
    pruner?,
    allow_nonfinite=options.allow_nonfinite_floats,
    dtypes=options.dtypes,
  )
}

///|
/// Read an NDJSON file. `options` defaults to `JsonReadOptions::JsonReadOptions()`, so
/// `read_ndjson(path)` is the default-options read. Filesystem errors surface
/// as `raise IoError(message)`.
pub fn read_ndjson(
  path : String,
  options~ : JsonReadOptions = JsonReadOptions::JsonReadOptions(),
) -> @frame.DataFrame raise @types.DataError {
  let content = read_text(path)
  parse_ndjson_str(content, options~)
}

///|
/// Render a `DataFrame` as an NDJSON string: one JSON object per
/// row, each terminated by `\n` (including the last, matching the CSV
/// writer's per-row LF). A 0-row frame
/// renders the empty string.
///
/// Per-cell conventions are shared with `format_json` via
/// `scalar_to_json`: `Null → null`; `Int` → JSON number (no fractional part;
/// exact across the full `Int64` range via the preserved `repr`); finite
/// `Float` → JSON number, non-finite (`NaN` /
/// `±Infinity`) → `null` so each line stays valid JSON; `Bool` →
/// `true` / `false`; `String` → escaped JSON string; `Date` /
/// `Timestamp` / `Duration` / `Decimal` → JSON string holding the value-form
/// rendering (which a `dtypes` pin reads back for `Date` / `Timestamp` /
/// `Decimal`; inference never picks these up on its own); `List` → JSON array;
/// `Struct` → JSON object.
/// Keys appear in
/// `df.columns()` order, preserved by the linked-hash-map `Map` backing
/// each record object.
pub fn format_ndjson(df : @frame.DataFrame) -> String {
  // Direct one-object-per-line emission through the shared JSON cell
  // writers (same record shape and cell conventions as `format_json`).
  let names = df.columns()
  let nrows = df.nrows()
  let cols = df.to_scalar_matrix()
  let buf = StringBuilder()
  for r in 0..<nrows {
    buf.write_char('{')
    for c, name in names {
      if c > 0 {
        buf.write_char(',')
      }
      write_json_string(buf, name)
      buf.write_char(':')
      write_json_scalar(buf, cols[c][r])
    }
    buf.write_char('}')
    buf.write_char('\n')
  }
  buf.to_string()
}

///|
/// Write a `DataFrame` to an NDJSON file. Filesystem errors surface as
/// `raise IoError(message)`. A string cell (or column name) holding an
/// unpaired UTF-16 surrogate is refused with `raise InvalidOperation` —
/// the UTF-8 file encoding would swallow the following code unit and
/// corrupt the line framing.
pub fn write_ndjson(
  path : String,
  df : @frame.DataFrame,
) -> Unit raise @types.DataError {
  let content = format_ndjson(df)
  write_text(path, content)
}
