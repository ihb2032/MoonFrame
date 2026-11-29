// The SQL source: a query run through any `@moondb` driver, answered as
// a frame. MoonFrame depends on the moondb *contract* only — the pure
// interface package behind moonsqlite / moonpostgres / moonmysql — so
// the caller brings their own driver and this reader never learns a
// wire protocol. Values cross the seam as moondb's own `Value` sum; the
// mapping into MoonFrame's dtypes is total over the scalar shapes and
// refuses the container shapes a frame column cannot carry.

///|
/// Run one query and read the answer into a frame. `driver` is any
/// moondb driver — the in-memory `MockDriver` ships with moondb itself,
/// and moonsqlite / moonpostgres / moonmysql plug in the same way; MoonFrame
/// takes no database dependency of its own. `params` are bound values
/// (`?` placeholders or the driver's own style), handed to the driver
/// out-of-band, never spliced into `sql`.
///
/// Each column's dtype follows its cells: `Bool` → `Bool`, `Int` /
/// `Int64` → `Int`, `Double` → `Float`, `Text` → `String`, `Time` →
/// `Timestamp` (its ISO-8601 text parsed by the readers' own parser),
/// `Numeric` → `Decimal` (exact-decimal text into the decimal128
/// dtype). A column mixing the integer shapes with `Double` answers
/// `Float` — the numeric lattice the CSV reader already uses — while
/// any other mix refuses naming both shapes; cast one side in the
/// query. A column of nothing but `Null` answers `String`: no cell
/// names a dtype, every dtype's null set is the same shape, and a
/// string keeps the widest round-trip. A cell a frame column cannot
/// carry — `Blob` / `Uuid` / `Json` / `Array` — refuses the read naming
/// the column (cast it to text in the query instead); so does a `Time`
/// / `Numeric` text that does not parse. An empty answer is the `0×0`
/// frame — moondb carries the column names on the rows, so a query
/// answering nothing names nothing.
///
/// Raises `IoError` carrying the driver's own `DbError` text when the
/// query itself fails.
pub fn read_sql(
  driver : &@moondb.Driver,
  sql : String,
  params~ : Array[@moondb.Value] = [],
) -> @frame.DataFrame raise @types.DataError {
  // The caller's array is copied at the boundary — the read hands the
  // values to the driver and keeps none of them, but the copy keeps
  // that a fact of this body rather than of the callee.
  let params = params.copy()
  let rows = driver.query(sql, params) catch {
    e => raise @types.DataError::IoError("sql: \{e}")
  }
  // No rows, no column names — the 0×0 answer.
  if rows.length() == 0 {
    return @frame.DataFrame::from_parts([], 0)
  }
  let ncols = rows[0].columns.length()
  for row in rows {
    if row.columns.length() != ncols {
      raise @types.DataError::ParseError(
        @types.ParseErrorDetail::Message(
          "sql: a row carries \{row.columns.length()} columns but the first carried \{ncols}",
        ),
      )
    }
  }
  let columns : Array[@series.Series] = []
  for c in 0..<ncols {
    columns.push(sql_column(rows[0].columns[c], rows, c))
  }
  @frame.DataFrame::from_parts(columns, rows.length())
}

///|
/// One query column as a series, in one scan: each cell converts as it
/// arrives (a container shape or an unparseable rider text refuses
/// right there), the dtype verdict rides the first non-null cell, and
/// the numeric lattice's one widening — an integer cell meeting a
/// `Double` — rewrites the cells already stacked rather than refusing.
/// The scan reads the local row array the query answered, so what the
/// verdict saw is exactly what converts: no second pass, no drift.
fn sql_column(
  name : String,
  rows : Array[@moondb.Row],
  c : Int32,
) -> @series.Series raise @types.DataError {
  let cells : Array[@types.Scalar] = []
  let mut verdict : @types.DataType? = None
  let mut widen = false
  for row in rows {
    let cell = sql_cell(name, row.values[c])
    if cell is @types.Scalar::Null {
      cells.push(cell)
    } else {
      let dtype = cell.dtype()
      match verdict {
        None => verdict = Some(dtype)
        Some(d) =>
          if dtype != d {
            // The numeric lattice's one widening — an `Int` cell
            // meeting a `Float` cell, either order — defers to a
            // single rewrite after the scan; every other mix refuses
            // naming both shapes.
            if (d is @types.DataType::Int && dtype is @types.DataType::Float) ||
              (d is @types.DataType::Float && dtype is @types.DataType::Int) {
              verdict = Some(@types.DataType::Float)
              widen = true
            } else {
              raise @types.DataError::InvalidOperation(
                "sql: column \"\{name}\" mixes \{d} and \{dtype} cells; cast one side in the query",
              )
            }
          }
      }
      cells.push(cell)
    }
  }
  // The deferred widening: the integer cells already stacked lift to
  // `Float` in one rewrite (the `Float` and null cells pass through).
  if widen {
    lift_column(cells)
  }
  // An all-null column answers `String`.
  let dtype = match verdict {
    Some(d) => d
    None => @types.DataType::String
  }
  @series.Series::from_scalars(name, cells, dtype~)
}

///|
/// The microsecond count a SQL `Time` text names: moondb's contract calls
/// the value normalized ISO-8601 text, which covers a DATE, a TIME, a
/// TIMESTAMP and a TIMESTAMPTZ. A full timestamp may separate date and
/// clock with `T` or a space; a date alone is midnight on that day; a
/// clock alone is its time of day on the epoch day (the library has no
/// time-of-day type); a numeric zone offset is normalized to UTC.
fn parse_sql_time_micros(text : String) -> Int64? {
  let mut t = text.trim().to_owned()
  if t.length() > 10 && t[10] == ' ' {
    t = "\{t[0:10].to_owned()}T\{t[11:t.length()].to_owned()}"
  }
  // A clock alone starts at index 2 with ':'; its offset, if any, is then
  // before the index a full date's clock begins at.
  let from = if t.length() > 2 && t[2] == ':' { 0 } else { 11 }
  let mut cut = -1
  let mut i = from
  while i < t.length() {
    let c = t[i]
    if c == '+' || c == '-' {
      cut = i
      break
    }
    i = i + 1
  }
  if cut >= 0 {
    let base = t[0:cut].to_owned()
    let zone = t[cut:t.length()].to_owned()
    let wall = match sql_datetime_micros(base) {
      Some(v) => v
      None => return None
    }
    let offset = match sql_zone_micros(zone) {
      Some(v) => v
      None => return None
    }
    return Some(wall - offset)
  }
  sql_datetime_micros(t)
}

///|
/// The microsecond count a zone-free SQL date-time text names: a full
/// timestamp, a date at midnight, or a clock on the epoch day.
fn sql_datetime_micros(t : String) -> Int64? {
  match @types.parse_timestamp_micros_opt(t) {
    Some(v) => return Some(v)
    None => ()
  }
  match @types.parse_timestamp_micros_opt("\{t}T00:00:00") {
    Some(v) => return Some(v)
    None => ()
  }
  @types.parse_timestamp_micros_opt("1970-01-01T\{t}")
}

///|
/// The microseconds a numeric zone offset names: `+HH`, `+HHMM` or
/// `+HH:MM`, negated for `-`.
fn sql_zone_micros(zone : String) -> Int64? {
  if zone.length() < 2 {
    return None
  }
  // The caller split the text at a sign, so the first byte is one.
  let sign : Int64 = if zone[0] == '-' { -1L } else { 1L }
  let body = zone[1:zone.length()].to_owned()
  let flat = body.replace_all(old=":", new="")
  let value = match @text.parse_decimal_int_opt(flat) {
    Some(v) => v
    None => return None
  }
  let digits = flat.length()
  let (hours, minutes) = if digits <= 2 {
    (value, 0L)
  } else if digits == 4 {
    (value / 100L, value % 100L)
  } else {
    return None
  }
  if hours > 23L || minutes > 59L {
    return None
  }
  Some(sign * (hours * 3_600L + minutes * 60L) * 1_000_000L)
}

///|
/// One cell as a scalar: the six shapes a frame column carries convert,
/// the rider texts parse by the readers' own parsers, and the container
/// shapes refuse naming the shape.
fn sql_cell(
  name : String,
  v : @moondb.Value,
) -> @types.Scalar raise @types.DataError {
  match v {
    Null => @types.Scalar::Null
    Bool(b) => @types.Scalar::Bool(b)
    Int(i) => @types.Scalar::Int(i.to_int64())
    Int64(i) => @types.Scalar::Int(i)
    Double(d) => @types.Scalar::Float(d)
    Text(s) => @types.Scalar::String(s)
    Time(text) =>
      match parse_sql_time_micros(text) {
        Some(micros) => @types.Scalar::Timestamp(micros)
        None =>
          raise @types.DataError::ParseError(
            @types.ParseErrorDetail::Message(
              "sql: column \"\{name}\" carries a Time cell whose text does not parse as a date, time or timestamp: \"\{text}\"",
            ),
          )
      }
    Numeric(text) =>
      match @types.Dec128::parse_opt(text) {
        Some(d) => @types.Scalar::Decimal(d)
        None =>
          raise @types.DataError::ParseError(
            @types.ParseErrorDetail::Message(
              "sql: column \"\{name}\" carries a Numeric cell whose text does not parse as a decimal: \"\{text}\"",
            ),
          )
      }
    Blob(_) | Uuid(_) | Json(_) | Array(_) =>
      raise @types.DataError::Unsupported(
        "sql: column \"\{name}\" carries a \{shape_name(v)} cell MoonFrame does not read; cast it to text in the query",
      )
  }
}

///|
/// The numeric lattice's lifts: a whole column of `Int` cells rewritten
/// to `Float` (the one widening), and an integer cell lifted on the
/// spot.
fn lift_column(cells : Array[@types.Scalar]) -> Unit {
  for i in 0..<cells.length() {
    let cell = cells[i]
    if cell is @types.Scalar::Int(v) {
      cells[i] = @types.Scalar::Float(v.to_double())
    }
  }
}

///|
/// The shape name a refusal message names a cell by.
fn shape_name(v : @moondb.Value) -> String {
  // Only the four container shapes reach here (the caller refused the
  // cell already), so the catch-all answers Array — the fourth one.
  match v {
    Blob(_) => "Blob"
    Uuid(_) => "Uuid"
    Json(_) => "Json"
    _ => "Array"
  }
}
