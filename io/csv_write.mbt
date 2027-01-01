// The CSV write path: `CsvWriteOptions`, the `format_csv` renderer, the
// `write_csv` entry point, the per-cell rendering (`render_csv_scalar`, which
// is where the opt-in spreadsheet-formula guard applies), and the quoting rule
// (`write_quoted`) — a write path kept apart from the read path, so each
// direction can be read on its own. Both directions reject the same
// delimiter set through `validate_csv_delimiter`.

///|
/// Options that control how a `DataFrame` is rendered as CSV text.
///
/// - `header` — when `true`, the first emitted row is the column
///   names; when `false`, only data rows are written.
/// - `delimiter` — field separator written between cells.
/// - `null_value` — the literal string written in place of a null
///   cell. The default empty string round-trips with the reader's
///   default `null_values`.
/// - `sanitize_formulas` — when `true`, a `String` cell beginning with
///   `=`, `+`, `-`, `@`, a tab, or a carriage return is prefixed with a
///   single quote so a spreadsheet reads it as text. Deliberately lossy:
///   such a cell reads back with the leading quote. Defaults to `false`.
/// - `line_terminator` — the string written after every row. The
///   default `"\n"` (LF) matches every mainstream writer; RFC 4180's
///   letter calls for `"\r\n"` (CRLF),
///   and the reader accepts LF, CRLF, and CR alike, so either choice
///   round-trips. Must not be empty — an empty terminator would fuse
///   the rows into one.
pub struct CsvWriteOptions {
  header : Bool
  delimiter : Char
  null_value : String
  sanitize_formulas : Bool
  line_terminator : String
}

///|
/// Build write options. Every field has a default: header on, comma
/// delimiter, null cells emitted as the empty string, no formula
/// sanitisation, and LF line endings. `CsvWriteOptions::CsvWriteOptions()` is the all-defaults writer; name only
/// what differs, as in `CsvWriteOptions::CsvWriteOptions(delimiter=';')`.
/// The `line_terminator` must be composed of `\n` and `\r` alone (an empty
/// one, or one holding any other character, `raise`s `InvalidOperation`):
/// the reader breaks lines on those two characters only, so any other
/// terminator would write a file whose rows fuse or whose last cell glues
/// the terminator on — every CR/LF combination (`"\n"`, `"\r\n"`, `"\r"`,
/// `"\n\n"`, …) round-trips cleanly.
pub fn CsvWriteOptions::CsvWriteOptions(
  header~ : Bool = true,
  delimiter~ : Char = ',',
  null_value~ : String = "",
  sanitize_formulas~ : Bool = false,
  line_terminator~ : String = "\n",
) -> CsvWriteOptions raise @types.DataError {
  if line_terminator.is_empty() {
    raise @types.DataError::InvalidOperation(
      "line_terminator must not be empty: it would fuse every row into one",
    )
  }
  for ch in line_terminator {
    if ch != '\n' && ch != '\r' {
      raise @types.DataError::InvalidOperation(
        "line_terminator must be composed of '\\n' and '\\r' only, got '\{ch}': the reader breaks lines on those characters alone, so any other terminator would corrupt the file",
      )
    }
  }
  { header, delimiter, null_value, sanitize_formulas, line_terminator, }
}

///|
/// The same options with the header line left off: a later batch of a
/// streaming sink, whose first batch carried the header.
fn without_header(
  options : CsvWriteOptions,
) -> CsvWriteOptions raise @types.DataError {
  CsvWriteOptions::CsvWriteOptions(
    header=false,
    delimiter=options.delimiter,
    null_value=options.null_value,
    sanitize_formulas=options.sanitize_formulas,
    line_terminator=options.line_terminator,
  )
}

///|
/// Render a `DataFrame` as a CSV string.
///
/// - Header (when `options.header == true`): column names joined by
///   `options.delimiter`, each quoted only when it would otherwise be
///   ambiguous.
/// - Each row: cells joined by `options.delimiter`, terminated by
///   `options.line_terminator` (LF by default). Null cells are written as
///   `options.null_value`; other cells render via `Scalar::to_string`.
/// - Quoting: a cell containing the delimiter, a double quote, `\r`,
///   or `\n` is wrapped in double quotes; interior double quotes are
///   doubled (`"` → `""`). Cells that need no quoting are written
///   verbatim so the output matches the simple "no quotes" CSV idiom
///   whenever possible. Two cells are quoted anyway: in a single-column frame
///   an empty cell (or an empty column name) is written as `""` rather than a
///   bare blank, so the row is not a blank line the reader would skip; and a
///   first field opening with a byte-order mark is quoted so the mark cannot
///   be read as part of the file's own preamble.
/// - Round-trip caveat: cells render via `Scalar::to_string`, so a `Float`
///   whose value is a whole number is written without a fractional part
///   (`2.0` → `2`) and is re-inferred as `Int` on read — the same dtype
///   narrowing the JSON writer documents. The rider dtypes write their
///   value text (`Date` / `Timestamp` as ISO text, `Decimal` as its
///   positional / scientific value form), which inference still never
///   picks up — a
///   written-back rider column reads as `String` / `Float` unless a
///   `dtypes` pin names the dtype, and the riders' read parsers accept
///   exactly the text this writer emits, so the pinned round trip is
///   lossless. Negative zero is one such whole
///   value: `-0.0` writes as `0`, so its sign (observable under division)
///   does not survive the round-trip. A `String` cell with significant
///   leading / trailing whitespace is written bare (only the delimiter, a
///   quote, `\r`, or `\n` force quoting), so this reader round-trips it
///   (`trim_spaces` off), but an RFC-4180 consumer that trims surrounding
///   whitespace may drop it. A `String` cell whose text equals a reader null
///   token — the default `null_value` is the empty string `""`, so this
///   includes empty strings, plus any custom `null_values` entry — is read
///   back as null and cannot be distinguished from a true null. A `String`
///   cell whose text parses as another dtype is likewise re-inferred on read:
///   inference is content-based with no header type hints, so a column of
///   numeric-looking strings (`"01"`, `"2"`) returns as `Int` / `Float` —
///   dropping any leading zeros — and `"true"` / `"false"` as `Bool`, the
///   dtype-from-content narrowing inherent to typeless CSV. Quote /
///   escape handling is otherwise round-trip safe.
/// - When `sanitize_formulas` is `true`, a `String` cell beginning with
///   `=`, `+`, `-`, `@`, tab, or carriage return is prefixed with an
///   apostrophe before CSV quoting. This opt-in, intentionally lossy
///   transformation prevents spreadsheet applications from interpreting
///   such cells as formulas. It does not affect headers, nulls, numbers,
///   booleans, or other strings; the default `false` preserves exact output.
/// - Raises `InvalidOperation` if `options.delimiter` is a double quote, a
///   line terminator (`\n` / `\r`), a non-BMP character (`> U+FFFF`), or the
///   BOM (`U+FEFF`): those collide with CSV framing, UTF-16 code-unit
///   tokenisation, or BOM stripping.
/// - Raises `InvalidOperation` for an `N×0` frame — rows but no columns — with
///   `N > 0`. CSV frames a row by its fields, so a row with no fields is an
///   empty line, and an empty line is exactly what the reader skips: such a
///   frame would write as `N` blank lines and read back as the empty `0×0`
///   frame, losing every row without an error. The format has no spelling for
///   "a row with zero fields", so the write is refused rather than silently
///   made lossy — the delimiter refusal's refuse-don't-corrupt stance,
///   applied to the shape.
///   The column-less `0×0` frame has no rows to lose and still writes: the
///   empty string, or the lone `\n` of its (field-less) header row.
pub fn format_csv(
  df : @frame.DataFrame,
  options~ : CsvWriteOptions = CsvWriteOptions::CsvWriteOptions(),
) -> String raise @types.DataError {
  validate_csv_delimiter(options.delimiter)
  let buf = StringBuilder()
  let names = df.columns()
  if names.is_empty() && df.nrows() > 0 {
    raise @types.DataError::InvalidOperation(
      "CSV cannot represent a frame with rows but no columns (\{df.nrows()}×0): " +
      "a row with no fields is an empty line, which reads back as no rows at all",
    )
  }
  // A single-column frame is the only shape whose rows can render as a bare
  // empty line (any wider row carries a delimiter), which the reader's
  // blank-line skipping would discard — losing the row (or, for the header,
  // the column name). Force such empty cells / names to `""` so the line
  // stays non-empty; the reader's null mapping turns the quoted-empty token
  // back to a null cell, exactly as it does a bare empty cell in a wider row.
  let single_column = names.length() == 1
  if options.header {
    for i, name in names {
      if i > 0 {
        buf.write_char(options.delimiter)
      }
      write_quoted(
        buf,
        name,
        options.delimiter,
        force_empty_quote=single_column,
        file_start=i == 0,
      )
    }
    buf.write_string(options.line_terminator)
  }
  let nrows = df.nrows()
  // Read each column straight off its typed buffers: the dtypes whose text
  // this writer spells itself — `Int`, `Float`, `Bool`, `String`, `Null` —
  // never build a `Scalar` matrix, while the rider and nested dtypes take
  // their text from `Scalar::to_string`, materialised once per such column.
  let cols = df.column_series().map(column => csv_cells(column))
  for r in 0..<nrows {
    for c in 0..<names.length() {
      if c > 0 {
        buf.write_char(options.delimiter)
      }
      // With no header row the first data cell sits at byte 0 of the file.
      let file_start = !options.header && r == 0 && c == 0
      write_csv_cell(buf, cols[c], r, options, single_column, file_start~)
    }
    buf.write_string(options.line_terminator)
  }
  buf.to_string()
}

///|
/// One column as the CSV renderer reads it: a typed buffer with its
/// validity bitmap for the dtypes the renderer spells itself, or the
/// column's cells for the dtypes whose text is `Scalar::to_string`'s.
priv enum CsvCells {
  Ints(ArrayView[Int64], @buffer.Bitmap)
  Floats(ArrayView[Double], @buffer.Bitmap)
  Bools(ArrayView[Bool], @buffer.Bitmap)
  Strs(@buffer.StringViewArray, @buffer.Bitmap)
  Scalars(Array[@types.Scalar])
}

///|
/// Decide how a column renders. `storage().data()` materialises a
/// `Dictionary` / `Constant` column densely (null slots carrying the
/// placeholder) and `storage().validity()` normalises every backend to one
/// bitmap, so each arm reads the same dense typed layout.
fn csv_cells(column : @series.Series) -> CsvCells {
  let valid = column.storage().validity()
  match column.dtype() {
    @types.DataType::Int => CsvCells::Ints(csv_i64_data(column), valid)
    @types.DataType::Float => CsvCells::Floats(csv_f64_data(column), valid)
    @types.DataType::Bool => CsvCells::Bools(csv_bool_data(column), valid)
    @types.DataType::String => CsvCells::Strs(csv_utf8_data(column), valid)
    @types.DataType::Date
    | @types.DataType::Timestamp
    | @types.DataType::Decimal
    | @types.DataType::Duration
    | @types.DataType::Null
    | @types.DataType::List(_)
    | @types.DataType::Struct(_) => CsvCells::Scalars(column.to_scalars())
  }
}

///|
#coverage.skip
/// The `I64` buffer of an `Int` column; the dtype gate makes the empty
/// fallback unreachable.
fn csv_i64_data(column : @series.Series) -> ArrayView[Int64] {
  match column.storage().data() {
    @column.ColumnData::I64(raw) => raw
    @column.ColumnData::F64(_)
    | @column.ColumnData::Bool(_)
    | @column.ColumnData::Utf8(_)
    | @column.ColumnData::Dec(_)
    | @column.ColumnData::List(_)
    | @column.ColumnData::Struct(_) => {
      let empty : Array[Int64] = []
      empty.exact_view()
    }
  }
}

///|
#coverage.skip
/// The `Double` buffer of a `Float` column; the dtype gate makes the empty
/// fallback unreachable.
fn csv_f64_data(column : @series.Series) -> ArrayView[Double] {
  match column.storage().data() {
    @column.ColumnData::F64(raw) => raw
    @column.ColumnData::I64(_)
    | @column.ColumnData::Bool(_)
    | @column.ColumnData::Utf8(_)
    | @column.ColumnData::Dec(_)
    | @column.ColumnData::List(_)
    | @column.ColumnData::Struct(_) => {
      let empty : Array[Double] = []
      empty.exact_view()
    }
  }
}

///|
#coverage.skip
/// The `Bool` buffer of a `Bool` column; the dtype gate makes the empty
/// fallback unreachable.
fn csv_bool_data(column : @series.Series) -> ArrayView[Bool] {
  match column.storage().data() {
    @column.ColumnData::Bool(raw) => raw
    @column.ColumnData::I64(_)
    | @column.ColumnData::F64(_)
    | @column.ColumnData::Utf8(_)
    | @column.ColumnData::Dec(_)
    | @column.ColumnData::List(_)
    | @column.ColumnData::Struct(_) => {
      let empty : Array[Bool] = []
      empty.exact_view()
    }
  }
}

///|
#coverage.skip
/// The encoded string views of a `String` column; the dtype gate makes the
/// empty fallback unreachable.
fn csv_utf8_data(column : @series.Series) -> @buffer.StringViewArray {
  match column.storage().data() {
    @column.ColumnData::Utf8(raw) => raw
    @column.ColumnData::I64(_)
    | @column.ColumnData::F64(_)
    | @column.ColumnData::Bool(_)
    | @column.ColumnData::Dec(_)
    | @column.ColumnData::List(_)
    | @column.ColumnData::Struct(_) => @buffer.StringViewArray::empty()
  }
}

///|
/// Render row `r` of one column into `buf`. A null cell renders
/// `options.null_value`; a present `Int` writes straight into the shared
/// builder through the two-digit LUT (no per-cell String, and no
/// delimiter/quote/line break can occur in a decimal integer); a present
/// `Float` / `Bool` renders its `to_string()` spelling, a `String` passes
/// the formula guard, and a rider or nested cell renders through
/// `Scalar::to_string` — each then quoted by `write_quoted`'s rule.
fn write_csv_cell(
  buf : StringBuilder,
  cells : CsvCells,
  r : Int32,
  options : CsvWriteOptions,
  single_column : Bool,
  file_start~ : Bool,
) -> Unit {
  match cells {
    Ints(data, valid) =>
      if @buffer.Bitmap::is_valid_total(valid, r) {
        @text.write_i64(buf, data[r])
      } else {
        write_quoted(
          buf,
          options.null_value,
          options.delimiter,
          force_empty_quote=single_column,
          file_start~,
        )
      }
    Floats(data, valid) =>
      write_quoted(
        buf,
        if @buffer.Bitmap::is_valid_total(valid, r) {
          data[r].to_string()
        } else {
          options.null_value
        },
        options.delimiter,
        force_empty_quote=single_column,
        file_start~,
      )
    Bools(data, valid) =>
      write_quoted(
        buf,
        if @buffer.Bitmap::is_valid_total(valid, r) {
          data[r].to_string()
        } else {
          options.null_value
        },
        options.delimiter,
        force_empty_quote=single_column,
        file_start~,
      )
    Strs(views, valid) =>
      write_quoted(
        buf,
        if @buffer.Bitmap::is_valid_total(valid, r) {
          render_csv_string(views.get(r), options.sanitize_formulas)
        } else {
          options.null_value
        },
        options.delimiter,
        force_empty_quote=single_column,
        file_start~,
      )
    Scalars(cells) =>
      write_quoted(
        buf,
        render_csv_scalar(
          cells[r],
          options.null_value,
          options.sanitize_formulas,
        ),
        options.delimiter,
        force_empty_quote=single_column,
        file_start~,
      )
  }
}

///|
/// Write a `DataFrame` to a CSV file. `options` defaults to
/// `CsvWriteOptions::CsvWriteOptions()`, so `write_csv(path, df)` is the default-options
/// write. `IOError` from the file system surfaces as
/// `raise IoError(message)`. A string cell (or column name) holding an
/// unpaired UTF-16 surrogate is refused with `raise InvalidOperation` — the
/// UTF-8 file encoding would swallow the following delimiter and silently
/// shift every later cell boundary.
/// `CsvWriteOptions::CsvWriteOptions(sanitize_formulas=true)` applies the same
/// spreadsheet-safety transformation as `format_csv` before writing.
/// Rendering runs through `format_csv` first, so its refusals come first too —
/// an unrepresentable delimiter and the `N×0` shape (rows but no columns) both
/// `raise InvalidOperation` before the file is opened, leaving nothing written.
pub fn write_csv(
  path : String,
  df : @frame.DataFrame,
  options~ : CsvWriteOptions = CsvWriteOptions::CsvWriteOptions(),
) -> Unit raise @types.DataError {
  let content = format_csv(df, options~)
  write_text(path, content)
}

// ── internals ──────────────────────────────────────────────────────────

///|
fn render_csv_scalar(
  scalar : @types.Scalar,
  null_value : String,
  sanitize_formulas : Bool,
) -> String {
  match scalar {
    @types.Scalar::Null => null_value
    @types.Scalar::String(value) => render_csv_string(value, sanitize_formulas)
    @types.Scalar::Int(_)
    | @types.Scalar::Float(_)
    | @types.Scalar::Bool(_)
    | @types.Scalar::Date(_)
    | @types.Scalar::Timestamp(_)
    | @types.Scalar::Duration(_)
    | @types.Scalar::Decimal(_) => scalar.to_string()
    // A nested cell carries no CSV spelling of its own, so it leaves as
    // its JSON-shaped text (a list in brackets, a struct in braces) — one
    // field, quoted by the writer's rule when it holds a delimiter or a
    // line break. CSV names no dtype for it, so a written-back nested
    // column reads as `String`.
    @types.Scalar::List(_) | @types.Scalar::Struct(_) => scalar.to_string()
  }
}

///|
/// The rendered text of one present `String` cell: the opt-in formula
/// guard prefixes a spreadsheet-trigger spelling with an apostrophe, so a
/// spreadsheet reads it as text; the default leaves it verbatim.
fn render_csv_string(value : String, sanitize_formulas : Bool) -> String {
  if sanitize_formulas && starts_spreadsheet_formula(value) {
    "'" + value
  } else {
    value
  }
}

///|
fn starts_spreadsheet_formula(value : String) -> Bool {
  match value.get_char(0) {
    Some(ch) =>
      ch == '=' ||
      ch == '+' ||
      ch == '-' ||
      ch == '@' ||
      ch == '\t' ||
      ch == '\r'
    None => false
  }
}

///|
/// Append `cell` to `buf`, quoting only when needed. A cell needs
/// quoting iff it contains the delimiter, a double quote, `\r`, or
/// `\n` — or, for the file's very first field (`file_start`), when it
/// begins with U+FEFF: bare at byte 0 that character would be stripped as
/// a byte-order mark on read-back, silently renaming the column (or
/// deleting the cell's first character); a leading `"` shields it.
/// Interior double quotes are doubled per RFC 4180.
fn write_quoted(
  buf : StringBuilder,
  cell : String,
  delimiter : Char,
  force_empty_quote~ : Bool,
  file_start~ : Bool,
) -> Unit {
  // An empty cell that would otherwise leave its line bare (a single-column
  // row) is written as `""` so the reader cannot mistake it for a skippable
  // blank line. The quoted-empty token maps back to null via `null_values`.
  if force_empty_quote && cell.is_empty() {
    buf.write_string("\"\"")
    return
  }
  let needs_quote = cell
    .iter()
    .any(ch => ch == delimiter || ch == '"' || ch == '\n' || ch == '\r') ||
    (file_start && cell.get_char(0) == Some('\u{FEFF}'))
  if !needs_quote {
    buf.write_string(cell)
    return
  }
  buf.write_char('"')
  for ch in cell.iter() {
    if ch == '"' {
      buf.write_char('"')
      buf.write_char('"')
    } else {
      buf.write_char(ch)
    }
  }
  buf.write_char('"')
}
