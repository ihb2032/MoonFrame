// The test support: a fixture and its sidecar read from under
// `.github/fixtures/hdf5/reference/`, the sidecar's cell spelling parsed back into a
// scalar, and one table of a file compared with the table its sidecar
// holds. the generator beside them wrote the sidecars; a cell is spelled
// `<kind> <payload>` — `Null`, `Bool true`, `Int <decimal>`,
// `Float <16 hex digits of the IEEE bits>`, `String <JSON string>`,
// `Timestamp <microseconds since 1970-01-01>`,
// `Duration <microseconds>`.

///|
/// A test's own refusal, in the error type the codec raises.
fn problem(what : String) -> @types.DataError {
  @types.DataError::ParseError(@types.ParseErrorDetail::Message(what))
}

///|
/// A fixture file, which must be there: a missing fixture fails the test
/// it belongs to rather than skipping it.
fn fixture(path : String) -> Bytes raise @types.DataError {
  @fs.read_file_to_bytes(path) catch {
    _ => raise problem("cannot read the fixture \{path}")
  }
}

///|
/// A fixture file parsed as JSON.
fn fixture_json(path : String) -> Json raise @types.DataError {
  let text = @fs.read_file_to_string(path) catch {
    _ => raise problem("cannot read the fixture \{path}")
  }
  @json.parse(text) catch {
    _ => raise problem("the fixture \{path} is not JSON")
  }
}

///|
/// Whether a JSON object carries a field.
fn has_field(value : Json, name : String) -> Bool {
  if value is Object(fields) {
    fields.contains(name)
  } else {
    false
  }
}

///|
/// A JSON value's field, which must be there.
fn field(value : Json, name : String) -> Json raise @types.DataError {
  if value is Object(fields) {
    match fields.get(name) {
      Some(found) => found
      None => raise problem("the JSON carries no field \"\{name}\"")
    }
  } else {
    raise problem("the JSON value is not an object")
  }
}

///|
/// A JSON value that must be an array.
fn jarray(value : Json) -> Array[Json] raise @types.DataError {
  if value is Array(items) {
    items
  } else {
    raise problem("the JSON value is not an array")
  }
}

///|
/// A JSON value that must be a string.
fn jstring(value : Json) -> String raise @types.DataError {
  if value is String(text) {
    text
  } else {
    raise problem("the JSON value is not a string")
  }
}

///|
/// A JSON value that must be a whole number.
fn jint(value : Json) -> Int32 raise @types.DataError {
  if value is Number(number, ..) {
    number.to_int()
  } else {
    raise problem("the JSON value is not a number")
  }
}

// ── the cell spelling ───────────────────────────────────────────────

///|
/// The signed decimal integer a text spells, or -1 for none: the
/// sidecar's counts are far from the ends of 64 bits.
fn decimal(text : String) -> Int64 {
  let negative = text.has_prefix("-")
  let digits = if negative { text[1:].to_owned() } else { text }
  let mut value = 0L
  for unit in digits.code_units() {
    let digit = unit.to_int() - 48
    if digit < 0 || digit > 9 {
      return -1L
    }
    value = value * 10L + digit.to_int64()
  }
  if negative {
    -value
  } else {
    value
  }
}

///|
/// The cell a sidecar spells.
fn cell(text : String) -> @types.Scalar raise @types.DataError {
  if text == "Null" {
    return @types.Scalar::Null
  }
  let cut = match text.find(" ") {
    Some(found) => found
    None => raise problem("\{text} spells no cell")
  }
  let kind = text[:cut].to_owned()
  let payload = text[cut + 1:].to_owned()
  if kind == "Null" {
    @types.Scalar::Null
  } else if kind == "Bool" {
    @types.Scalar::Bool(payload == "true")
  } else if kind == "Int" {
    @types.Scalar::Int(decimal(payload))
  } else if kind == "Float" {
    let mut bits = 0UL
    for unit in payload.code_units() {
      let digit = unit.to_int()
      let value = if digit >= 48 && digit <= 57 {
        digit - 48
      } else if digit >= 97 && digit <= 102 {
        digit - 87
      } else {
        -1
      }
      if value < 0 {
        raise problem("\{text} spells no floating-point bits")
      }
      bits = (bits << 4) | value.to_uint64()
    }
    @types.Scalar::Float(bits.reinterpret_as_double())
  } else if kind == "Timestamp" {
    @types.Scalar::Timestamp(decimal(payload))
  } else if kind == "Duration" {
    @types.Scalar::Duration(decimal(payload))
  } else if kind == "String" {
    let parsed : Json = @json.parse(payload) catch {
      _ => raise problem("\{text} spells no JSON string")
    }
    match parsed {
      String(found) => @types.Scalar::String(found)
      _ => raise problem("\{text} spells no JSON string")
    }
  } else {
    raise problem("\{text} spells no cell of kind \{kind}")
  }
}

///|
/// A scalar as the sidecar spells one, for a refusal's text.
fn spelled(value : @types.Scalar) -> String {
  match value {
    Null => "Null"
    Bool(b) => "Bool \{b}"
    Int(v) => "Int \{v}"
    Float(v) => "Float \{hex64(v.reinterpret_as_uint64())}"
    String(s) => "String \{s.escape()}"
    Date(d) => "Date \{d}"
    Timestamp(t) => "Timestamp \{t}"
    Decimal(_) => value.to_string()
    Duration(d) => "Duration \{d}"
    List(_) | Struct(_) => value.to_string()
  }
}

///|
/// Sixteen lowercase hexadecimal digits.
fn hex64(bits : UInt64) -> String {
  let digits = "0123456789abcdef"
  let out = StringBuilder()
  for shift in [60, 56, 52, 48, 44, 40, 36, 32, 28, 24, 20, 16, 12, 8, 4, 0] {
    let digit = ((bits >> shift.to_int()) & 0xFUL).to_int()
    out.write_char(digits[digit].to_int().unsafe_to_char())
  }
  out.to_string()
}

///|
/// The library dtype a sidecar names.
fn dtype_of(name : String) -> @types.DataType raise @types.DataError {
  match name {
    "Int" => @types.DataType::Int
    "Float" => @types.DataType::Float
    "Bool" => @types.DataType::Bool
    "String" => @types.DataType::String
    "Timestamp" => @types.DataType::Timestamp
    "Duration" => @types.DataType::Duration
    _ => raise problem("\{name} names no dtype the sidecars spell")
  }
}

// ── a file against its sidecar ──────────────────────────────────────

///|
/// The keys a file answers, or `None` when the codec refuses them — the
/// refusal's text is then `keys_refusal`'s.
fn keys_answer(bytes : Bytes) -> Array[String]? {
  let answered : Result[Array[String], @types.DataError] = Ok(hdf_keys(bytes)) catch {
    e => Err(e)
  }
  match answered {
    Ok(keys) => Some(keys)
    Err(_) => None
  }
}

///|
/// The text of the refusal with which the codec refuses a file's keys;
/// `None` when it answers them.
fn keys_refusal(bytes : Bytes) -> String? {
  let answered : Result[Array[String], @types.DataError] = Ok(hdf_keys(bytes)) catch {
    e => Err(e)
  }
  match answered {
    Ok(_) => None
    Err(error) => Some(error.message())
  }
}

///|
/// The columns and the row count a read of `bytes` under `key` answers —
/// the default read when `key` is `None`. A refusal propagates.
fn read_frame(
  bytes : Bytes,
  key : String?,
) -> (Array[(String, @series.Series)], Int32) raise @types.DataError {
  match key {
    Some(wanted) => hdf_read_frame(bytes, key=wanted)
    None => hdf_read_frame(bytes)
  }
}

///|
/// The text of the refusal with which the read of `bytes` under `key` —
/// the default read when `None` — refuses; `None` when it answers a frame.
fn refusal(bytes : Bytes, key : String?) -> String? {
  let answered : Result[
    (Array[(String, @series.Series)], Int32),
    @types.DataError,
  ] = Ok(read_frame(bytes, key)) catch { e => Err(e) }
  match answered {
    Ok(_) => None
    Err(error) => Some(error.message())
  }
}

///|
/// One table of one file read through the codec and checked against its
/// sidecar: the row count, the column names in frame order, every
/// column's dtype and every cell. Answers how many cells it compared,
/// and raises for the first difference.
fn check_table(
  file : String,
  table : Json,
  columns : Array[(String, @series.Series)],
  rows : Int32,
) -> Int32 raise @types.DataError {
  let wanted_rows = jint(field(table, "rows"))
  if rows != wanted_rows {
    raise problem(
      "\{file} \{jstring(field(table, "key"))}: the codec reports \{rows} rows, the sidecar \{wanted_rows}",
    )
  }
  let expected = jarray(field(table, "columns"))
  let names = columns.map(pair => pair.0)
  let wanted = expected.map(spec => jstring(field(spec, "name")))
  if names != wanted {
    raise problem(
      "\{file} \{jstring(field(table, "key"))}: the codec reads the columns \{names.join(", ")}, the sidecar \{wanted.join(", ")}",
    )
  }
  let mut compared = 0
  for i, (name, series) in columns {
    let spec = expected[i]
    let dtype = dtype_of(jstring(field(spec, "dtype")))
    if series.dtype() != dtype {
      raise problem(
        "\{file}, column \"\{name}\": the codec reads \{series.dtype()}, the sidecar \{dtype}",
      )
    }
    let cells = series.to_scalars()
    let lines = jarray(field(spec, "cells")).map(jstring)
    if cells.length() != lines.length() {
      raise problem(
        "\{file}, column \"\{name}\": \{cells.length()} cells against the sidecar's \{lines.length()}",
      )
    }
    for row in 0..<cells.length() {
      if cells[row] != cell(lines[row]) {
        raise problem(
          "\{file}, column \"\{name}\", row \{row + 1}: the codec read \{spelled(cells[row])}, the sidecar \{lines[row]}",
        )
      }
    }
    compared += cells.length()
  }
  compared
}

///|
/// Whether two reads answered the same columns, cell for cell.
fn same_frame(
  first : (Array[(String, @series.Series)], Int32),
  second : (Array[(String, @series.Series)], Int32),
) -> Bool {
  let (mine, mine_rows) = first
  let (theirs, theirs_rows) = second
  if mine_rows != theirs_rows || mine.length() != theirs.length() {
    return false
  }
  let mut same = true
  for i in 0..<mine.length() {
    let (name, series) = mine[i]
    let (other_name, other) = theirs[i]
    if name != other_name ||
      series.dtype() != other.dtype() ||
      series.to_scalars() != other.to_scalars() {
      same = false
    }
  }
  same
}
