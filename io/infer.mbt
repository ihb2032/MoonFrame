// Shared per-column dtype inference and typed-column construction for the
// CSV and JSON readers, and — where no dtype can be pinned — for the
// readers whose cells are text (the XML, HTML, and FWF readers, through
// `probed_text_column`). Both readers walk an abstract "cell source" (a CSV
// row matrix indexed by column, or a JSON record array indexed by key) and
// pick the narrowest dtype that accepts every non-null probe, in the same
// priority order Int → Float → Bool → String. Factoring the skeleton here
// keeps that order — the windowed-inference rule (with `infer_schema_rows
// <= 0` meaning "scan every row") and
// the build-time parse-failure policy (`OnParseError`: raise vs. null the
// offending cell) — defined in exactly one place; each reader supplies only
// its own cell accessor, null test, and error wording. The numeric-text
// probes (`parse_int_opt` / `parse_float_opt`) are shared here too: the CSV
// inference path and the JSON readers' `repr`-digit recovery both route
// through them (the CSV-only `bool` probe stays with the CSV reader).
// The frame-level orchestration around these cores — survivor compaction
// and the two-phase pruned assembly — belongs to the pruned-read assembly.
//
// One-file-one-test exemption: this shared inference skeleton has no
// dedicated test file of its own. (doc-guard: unresolved) It is covered
// through the CSV / JSON / NDJSON reader blackbox tests that drive it, and
// through the XML / HTML / FWF readers' tests for `probed_text_column`.

///|
const DEFAULT_INFER_SCHEMA_ROWS : Int32 = 100

///|
/// The dtypes a column build can lock in: the four inference can pick
/// (`Null` is intentionally absent — inference never produces it), plus
/// the three rider dtypes a `dtypes` pin can carry. A rider arm is never
/// inferred — it names the pin the caller asserted, and its cells parse
/// through the value-type layer's rider parsers, not the inference probes.
priv enum InferredDtype {
  InferInt
  InferFloat
  InferBool
  InferString
  RiderDate
  RiderTimestamp
  RiderDecimal
}

///|
/// A fresh copy of a caller's `dtypes` override map, so options built from
/// it cannot observe a later mutation of the caller's `Map` — the same
/// boundary the `null_values` copy draws.
fn copy_dtypes(
  source : Map[String, @types.DataType],
) -> Map[String, @types.DataType] {
  let out : Map[String, @types.DataType] = Map([])
  for name, dt in source {
    out[name] = dt
  }
  out
}

///|
/// Decode a `dtypes` override into the dtype the column build locks in.
/// The four dtypes inference can pick are exactly the four a reader can
/// parse from cell text, and the three rider dtypes a pin can additionally
/// carry parse through the value-type layer's rider parsers — the text
/// forms the writers render, read back exactly. Everything else a
/// `DataType` can name — `Null` and `Duration` — has no read parser, so
/// pinning either is refused loudly rather than silently ignored. A `Decimal` pin carries no
/// scale parameter any more; its value reader accepts the writers' text
/// forms and refuses at the first cell that is not one.
///
/// The nested dtypes do not reach here on the JSON readers, which read
/// their arrays and objects as nested columns and take the pin before
/// this decode; a CSV cell is one text field with no list or struct
/// syntax, so on the CSV reader the pin is refused by the arm below.
fn inferred_from_override(
  column : String,
  dt : @types.DataType,
) -> InferredDtype raise @types.DataError {
  match dt {
    Int => InferInt
    Float => InferFloat
    Bool => InferBool
    String => InferString
    Date => RiderDate
    Timestamp => RiderTimestamp
    Decimal => RiderDecimal
    Null | Duration | List(_) | Struct(_) =>
      raise @types.DataError::InvalidOperation(
        "dtypes override: column \"\{column}\" cannot be pinned to \{dt}; only Int / Float / Bool / String / Date / Timestamp / Decimal have a read parser (Duration writes text no reader parses, and a CSV cell carries no list or struct to pin a nested dtype to)",
      )
  }
}

///|
/// Refuse a `dtypes` override naming a column the input does not carry —
/// a pinned name is the caller's assertion about the input, so a misspelt
/// one fails the read instead of being silently ignored (the opposite of
/// a projection's lenient unknown-name rule, which the optimizer's own
/// column list rides). Runs once per read, over the full header set, so
/// it holds for a projected read too.
fn check_override_columns(
  dtypes : Map[String, @types.DataType],
  headers : Array[String],
) -> Unit raise @types.DataError {
  for name, _ in dtypes {
    if !headers.contains(name) {
      raise @types.DataError::InvalidOperation(
        "dtypes override names column \"\{name}\", which the input does not carry",
      )
    }
  }
}

///|
/// What a reader does when a non-null cell fails to parse under the dtype
/// that inference locked in for its column — in practice a value past the
/// inference window that doesn't fit (e.g. a `String` in a column inferred
/// `Int` from its first rows).
///
/// - `Raise` (every reader's default) — surface `ParseError(Cell(...))`,
///   failing the whole read. The strict, lossless behaviour: a malformed
///   cell is never silently dropped.
/// - `Null` — downgrade the offending cell to a null cell and keep going,
///   the resilient behaviour. The column keeps its inferred dtype; only
///   the unparseable cells become null.
///
/// Shared by `CsvReadOptions` and `JsonReadOptions` and
/// consumed by the typed column builders' parse-failure arms, so the three
/// readers agree on the policy.
#derive(Eq, Debug)
pub(all) enum OnParseError {
  Raise
  Null
}

///|
pub extend OnParseError with Eq::{equal, not_equal}

///|
pub extend OnParseError with Debug::{to_repr}

///|
/// The ladder's per-cell step: an Int cell keeps Float alive and can still
/// clear Bool, a cell that is not Int must pass the Float probe, and every
/// flag only narrows. The probes themselves are the caller's (a closed CSV
/// cell, a text spelling), so the transition rule lives here once.
fn advance_ladder(
  all_int : Bool,
  all_float : Bool,
  all_bool : Bool,
  int_ok : Bool,
  float_ok : Bool,
  bool_ok : Bool,
) -> (Bool, Bool, Bool) {
  let int_cell = all_int && int_ok
  (int_cell, all_float && (int_cell || float_ok), all_bool && bool_ok)
}

///|
/// The dtype the surviving probes name: no probe is String, Int wins over
/// Float over Bool, and a column none of them holds is String.
fn ladder_dtype(
  all_int : Bool,
  all_float : Bool,
  all_bool : Bool,
  saw_any : Bool,
) -> InferredDtype {
  if !saw_any {
    InferString
  } else if all_int {
    InferInt
  } else if all_float {
    InferFloat
  } else if all_bool {
    InferBool
  } else {
    InferString
  }
}

///|
/// Pick the narrowest dtype that accepts every non-null cell in the first
/// `limit` rows, in priority order `Int → Float → Bool → String`. A
/// `limit <= 0` lifts the cap and scans every row, so a dtype that only
/// becomes clear deep in the data is inferred rather than guessed from a
/// prefix.
///
/// `cell(i)` reads the raw cell at row `i`; `is_null(c)` reports whether it
/// is a null cell (skipped by inference); `is_int` / `is_float` / `is_bool`
/// report whether a non-null cell parses as that dtype. A probe window
/// that is entirely null falls back to `String` (no signal to
/// disambiguate). A column that eliminates Int, Float, and Bool is
/// `String` whether it is pure-string or mixed, so once all three are out
/// we stop probing early — the remaining cells cannot change the outcome.
fn[Cell] infer_dtype(
  n : Int32,
  limit~ : Int32,
  cell~ : (Int32) -> Cell,
  is_null~ : (Cell) -> Bool,
  is_int~ : (Cell) -> Bool,
  is_float~ : (Cell) -> Bool,
  is_bool~ : (Cell) -> Bool,
) -> InferredDtype {
  let scan = if limit <= 0 || limit > n { n } else { limit }
  let mut all_int = true
  let mut all_float = true
  let mut all_bool = true
  let mut saw_any = false
  for i in 0..<scan {
    let c = cell(i)
    if is_null(c) {
      continue
    }
    saw_any = true
    // An int cell is always also a float cell — every integer literal
    // parses as a plain double, and a JSON integer is a JSON number — so
    // while the int probe is alive and this cell passes it, the float
    // probe skips the cell: a homogeneous Int column (the common
    // wide-table case) pays one full parse per cell instead of two. The
    // premise sits on the probes' contract: an `is_int` that accepts a
    // cell `is_float` refuses breaks this equivalence.
    let int_cell = all_int && is_int(c)
    let bool_ok = all_bool && is_bool(c)
    let float_ok = all_float && !int_cell && is_float(c)
    let (next_int, next_float, next_bool) = advance_ladder(
      all_int, all_float, all_bool, int_cell, float_ok, bool_ok,
    )
    all_int = next_int
    all_float = next_float
    all_bool = next_bool
    if !all_int && !all_float && !all_bool {
      break
    }
  }
  ladder_dtype(all_int, all_float, all_bool, saw_any)
}

///|
/// `Some(value)` when `s` is a plain base-10 integer literal that fits in
/// a 64-bit `Int64`; `None` otherwise.
///
/// `parse_decimal_int_opt` pre-screens for a plain decimal literal
/// because `@string.parse_int64` defaults to `base=0`, which would otherwise
/// accept `0x` / `0o` / `0b` prefixes (`0xFF` → 255) and underscore grouping
/// (`1_000` → 1000). Accepting those forms during inference would silently
/// retype columns of hex codes, IDs, or formatted numbers; restricting to
/// decimal keeps inference predictable. The same routine backs the column
/// layer's String→`Int` cast, so inference and an explicit cast agree.
fn parse_int_opt(s : String) -> Int64? {
  @text.parse_decimal_int_opt(s)
}

///|
/// `Some(value)` when `s` reads as a `Double` through
/// `parse_plain_double_opt`; `None` when it does not.
///
/// Strings containing `_` are rejected up front: `@string.parse_double`
/// accepts underscore grouping (`1_000` → `1000.0`), but — like the
/// `0x` / `0o` / `0b` forms screened out of `parse_int_opt` — that is not
/// how the text formats write numbers.
///
/// `allow_nonfinite` gates every non-finite result: the `nan` / `inf` /
/// `infinity` literals, and equally a finite literal whose magnitude overflows
/// `Double` (`1e999`), which IEEE 754 rounds to a signed `Infinity` rather than
/// failing. When `true` they are accepted and become
/// `Double` NaN / ±Infinity (the historical default); when `false` they
/// are rejected (`None`), so a column of such tokens stays `String` rather
/// than being silently retyped to `Float`. The same predicate gates both
/// the inference probe and the typed-column build, so the two agree on
/// whether a non-finite literal counts as a `Float`.
fn parse_float_opt(s : String, allow_nonfinite : Bool) -> Double? {
  match @text.parse_plain_double_opt(s) {
    Some(x) =>
      if !allow_nonfinite && (x.is_nan() || x.is_inf()) {
        None
      } else {
        Some(x)
      }
    None => None
  }
}

///|
/// Materialise an `I64`-backed column (`Int`, `Date`, `Timestamp`) from an
/// abstract cell source straight into a preallocated column builder:
/// `cell(i)` reads the raw cell, `is_null(c)` maps a null cell to a null
/// slot, `parse(c)` converts a non-null cell to `Some(value)` (or `None`
/// when it doesn't fit the locked-in dtype), and `err(i, c)` builds the
/// located error. A non-null cell `parse` rejects follows
/// `on_parse_error`: `Raise` surfaces `err(i, c)`, `Null` downgrades the
/// cell to a null slot.
fn[Cell] build_i64_column(
  name : String,
  dtype : @types.DataType,
  n : Int32,
  cell~ : (Int32) -> Cell,
  is_null~ : (Cell) -> Bool,
  parse~ : (Cell) -> Int64?,
  err~ : (Int32, Cell) -> @types.DataError,
  on_parse_error~ : OnParseError,
) -> @series.Series raise @types.DataError {
  let builder = @column.ColumnBuilder::new_i64(dtype, n)
  for i in 0..<n {
    let c = cell(i)
    if is_null(c) {
      @column.ColumnBuilder::push_i64(builder, 0L, false)
    } else {
      match parse(c) {
        Some(x) => @column.ColumnBuilder::push_i64(builder, x, true)
        None =>
          match on_parse_error {
            Raise => raise err(i, c)
            Null => @column.ColumnBuilder::push_i64(builder, 0L, false)
          }
      }
    }
  }
  @series.Series::from_builder(name, builder)
}

///|
/// Materialise a `Float` column from an abstract cell source straight into
/// a preallocated column builder, under the same cell / null / parse /
/// error contract as `build_i64_column`.
fn[Cell] build_f64_column(
  name : String,
  n : Int32,
  cell~ : (Int32) -> Cell,
  is_null~ : (Cell) -> Bool,
  parse~ : (Cell) -> Double?,
  err~ : (Int32, Cell) -> @types.DataError,
  on_parse_error~ : OnParseError,
) -> @series.Series raise @types.DataError {
  let builder = @column.ColumnBuilder::new_f64(n)
  for i in 0..<n {
    let c = cell(i)
    if is_null(c) {
      @column.ColumnBuilder::push_f64(builder, 0.0, false)
    } else {
      match parse(c) {
        Some(x) => @column.ColumnBuilder::push_f64(builder, x, true)
        None =>
          match on_parse_error {
            Raise => raise err(i, c)
            Null => @column.ColumnBuilder::push_f64(builder, 0.0, false)
          }
      }
    }
  }
  @series.Series::from_builder(name, builder)
}

///|
/// Materialise a `Bool` column from an abstract cell source straight into a
/// preallocated column builder, under the same contract as
/// `build_i64_column`.
fn[Cell] build_bool_column(
  name : String,
  n : Int32,
  cell~ : (Int32) -> Cell,
  is_null~ : (Cell) -> Bool,
  parse~ : (Cell) -> Bool?,
  err~ : (Int32, Cell) -> @types.DataError,
  on_parse_error~ : OnParseError,
) -> @series.Series raise @types.DataError {
  let builder = @column.ColumnBuilder::new_bool(n)
  for i in 0..<n {
    let c = cell(i)
    if is_null(c) {
      @column.ColumnBuilder::push_bool(builder, false, false)
    } else {
      match parse(c) {
        Some(x) => @column.ColumnBuilder::push_bool(builder, x, true)
        None =>
          match on_parse_error {
            Raise => raise err(i, c)
            Null => @column.ColumnBuilder::push_bool(builder, false, false)
          }
      }
    }
  }
  @series.Series::from_builder(name, builder)
}

///|
/// Materialise a `String` column from an abstract cell source — the
/// near-total counterpart of `build_typed_column` for the `String` fallback
/// dtype. `cell(i)` reads the raw cell, `is_null(c)` maps a null cell to
/// `None`, and `render(c)` stringifies a non-null cell (it never fails, so
/// there is no `parse` / `err` / `on_parse_error`). The CSV reader renders
/// with the identity; the JSON reader with its value-to-string fallback.
/// The one raise is the string layout's payload bound
/// (`Series::from_string_options`'s `2^31 - 1` bytes) — a read whose text
/// passes it refuses with `InvalidOperation` rather than wrapping.
fn[Cell] build_string_column(
  name : String,
  n : Int32,
  cell : (Int32) -> Cell,
  is_null : (Cell) -> Bool,
  render : (Cell) -> String,
) -> @series.Series raise @types.DataError {
  @series.Series::from_string_options(
    name,
    Array::makei(n, i => {
      let c = cell(i)
      if is_null(c) {
        None
      } else {
        Some(render(c))
      }
    }),
  )
}

///|
/// The `InferredDtype` dispatch shared by the CSV and JSON readers: route
/// the three parseable dtypes through the typed column builders (each with
/// its own parser and a `locate`d error), the `String` fallback through the
/// total `build_string_column`, and the rider pins through the typed column
/// builders over the value-type layer's rider parsers — the riders' cell text comes
/// from `rider_text`, the one reader difference between them: the CSV
/// reader's cell *is* text, while a JSON pin reads a `String` value and
/// nothing else (the riders have no JSON-native type, so text is the only
/// carrier; a JSON number pinning `Decimal` refuses with the located
/// `ParseError` rather than coercing). Each reader supplies only its cell
/// accessor, null test, per-dtype parsers, string render, and error
/// locator — `locate(dt, i, c)` builds the `ParseError` for the cell at
/// index `i` that failed to fit dtype `dt`, letting each format place the
/// coordinate (a CSV data row, an NDJSON line, a JSON record) and
/// stringify the offending value its own way. The match, and the
/// `Int → Float → Bool → String` order it mirrors from `infer_dtype`,
/// live here once.
fn[Cell] build_inferred_column(
  name : String,
  dtype : InferredDtype,
  n : Int32,
  cell~ : (Int32) -> Cell,
  is_null~ : (Cell) -> Bool,
  parse_int~ : (Cell) -> Int64?,
  parse_float~ : (Cell) -> Double?,
  parse_bool~ : (Cell) -> Bool?,
  render~ : (Cell) -> String,
  rider_text~ : (Cell) -> String?,
  locate~ : (@types.DataType, Int32, Cell) -> @types.DataError,
  on_parse_error~ : OnParseError,
) -> @series.Series raise @types.DataError {
  match dtype {
    InferInt =>
      build_i64_column(
        name,
        @types.DataType::Int,
        n,
        cell~,
        is_null~,
        parse=parse_int,
        err=(i, c) => locate(@types.DataType::Int, i, c),
        on_parse_error~,
      )
    InferFloat =>
      build_f64_column(
        name,
        n,
        cell~,
        is_null~,
        parse=parse_float,
        err=(i, c) => locate(@types.DataType::Float, i, c),
        on_parse_error~,
      )
    InferBool =>
      build_bool_column(
        name,
        n,
        cell~,
        is_null~,
        parse=parse_bool,
        err=(i, c) => locate(@types.DataType::Bool, i, c),
        on_parse_error~,
      )
    InferString => build_string_column(name, n, cell, is_null, render)
    RiderDate =>
      build_i64_column(
        name,
        @types.DataType::Date,
        n,
        cell~,
        is_null~,
        parse=c => {
          match rider_text(c) {
            Some(text) => @types.parse_date_days_opt(text)
            None => None
          }
        },
        err=(i, c) => locate(@types.DataType::Date, i, c),
        on_parse_error~,
      )
    RiderTimestamp =>
      build_i64_column(
        name,
        @types.DataType::Timestamp,
        n,
        cell~,
        is_null~,
        parse=c => {
          match rider_text(c) {
            Some(text) => @types.parse_timestamp_micros_opt(text)
            None => None
          }
        },
        err=(i, c) => locate(@types.DataType::Timestamp, i, c),
        on_parse_error~,
      )
    RiderDecimal =>
      build_decimal_pin_column(
        name,
        n,
        cell~,
        is_null~,
        rider_text~,
        locate~,
        on_parse_error~,
      )
  }
}

///|
/// The `Decimal` pin's own column builder: parses each non-null cell's text
/// via `Dec128::parse_opt` and builds the column with `Series::from_decimals`.
/// A non-null cell whose text is not a valid decimal — or a JSON value that is
/// not a string — follows `on_parse_error` like every other locked-in
/// mismatch.
fn[Cell] build_decimal_pin_column(
  name : String,
  n : Int32,
  cell~ : (Int32) -> Cell,
  is_null~ : (Cell) -> Bool,
  rider_text~ : (Cell) -> String?,
  locate~ : (@types.DataType, Int32, Cell) -> @types.DataError,
  on_parse_error~ : OnParseError,
) -> @series.Series raise @types.DataError {
  let expected = @types.DataType::Decimal
  let values : Array[@types.Dec128?] = Array::makei(n, i => {
    let c = cell(i)
    if is_null(c) {
      None
    } else {
      match rider_text(c) {
        Some(text) =>
          match @types.Dec128::parse_opt(text) {
            Some(v) => Some(v)
            None =>
              match on_parse_error {
                Raise => raise locate(expected, i, c)
                Null => None
              }
          }
        None =>
          match on_parse_error {
            Raise => raise locate(expected, i, c)
            Null => None
          }
      }
    }
  })
  @series.Series::from_decimals(name, values)
}

///|
/// One column of text cells with no dtype pinned, typed by the narrowest
/// of `Int`, `Float`, `Bool` and `String` that holds every present cell —
/// the order `infer_dtype` probes in (with `allow_nonfinite` gating whether
/// `nan` / `inf` spellings are accepted as `Float`), run over every cell at
/// once with
/// each probe's answer kept, so a cell is parsed once per dtype still in
/// the running, and none is parsed again once the dtype is settled. An
/// `Int` cell is held widened for `Float` too, so the column can fall
/// back to `Float` without a second pass. A column whose cells are all
/// null is a `String` column, as a probe window of nothing but null cells
/// leaves `infer_dtype`.
fn probed_text_column(
  name : String,
  cells : Array[String?],
  allow_nonfinite~ : Bool,
) -> @series.Series raise @types.DataError {
  let n = cells.length()
  let ints : Array[Int64?] = Array::make(n, None)
  let floats : Array[Double?] = Array::make(n, None)
  let bools : Array[Bool?] = Array::make(n, None)
  let mut all_int = true
  let mut all_float = true
  let mut all_bool = true
  let mut saw_any = false
  for i in 0..<n {
    let text = match cells[i] {
      None => continue
      Some(text) => text
    }
    saw_any = true
    let as_int = if all_int { parse_int_opt(text) } else { None }
    ints[i] = as_int
    let int_cell = as_int is Some(_)
    let mut bool_ok = false
    if all_bool {
      match parse_bool_opt(text) {
        Some(value) => {
          bools[i] = Some(value)
          bool_ok = true
        }
        None => ()
      }
    }
    let mut float_ok = false
    if all_float {
      if int_cell {
        // Every integer text is a float text too.
        floats[i] = as_int.map(value => value.to_double())
        float_ok = true
      } else {
        match parse_float_opt(text, allow_nonfinite) {
          Some(value) => {
            floats[i] = Some(value)
            float_ok = true
          }
          None => ()
        }
      }
    }
    let (next_int, next_float, next_bool) = advance_ladder(
      all_int, all_float, all_bool, int_cell, float_ok, bool_ok,
    )
    all_int = next_int
    all_float = next_float
    all_bool = next_bool
    if !all_int && !all_float && !all_bool {
      break
    }
  }
  match ladder_dtype(all_int, all_float, all_bool, saw_any) {
    InferInt => @series.Series::from_int_options(name, ints)
    InferFloat => @series.Series::from_float_options(name, floats)
    InferBool => @series.Series::from_bool_options(name, bools)
    InferString | RiderDate | RiderTimestamp | RiderDecimal =>
      @series.Series::from_string_options(name, cells)
  }
}
