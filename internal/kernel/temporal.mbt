// The temporal arithmetic — the one place a rider dtype's cells combine
// with another's. The pairs the dtype docstrings promise:
// `Timestamp − Timestamp → Duration` (the microsecond difference), `Date −
// Date → Duration` (whole days, scaled to microseconds), `Timestamp ±
// Duration → Timestamp` (checked), and `Date ± Duration → Timestamp` (a
// day-granular date promoted to the microsecond instant the span names —
// `Date` has no sub-day cells to hold the result). Everything else — a
// `Duration` combined with a `Duration` or with a numeric, a temporal
// combined with a numeric — declines to `None`, the caller's numeric path
// which refuses it.
//
// The cell loops read both riders' I64 buffers and merged validity bitmap
// directly and write through `ColumnBuilder`; overflow checks are inline
// sign/range tests, so no `to_scalars()` projection or per-cell `Option`
// stands in the hot loop.

///|
const MIN_SCALED_DAYS : Int64 = -106_751_991L

///|
const MAX_SCALED_DAYS : Int64 = 106_751_991L

///|
/// Whether `a + b` leaves `Int64` under wrapping two's-complement addition.
fn add_overflows(a : Int64, b : Int64, result : Int64) -> Bool {
  ((a ^ result) & (b ^ result)) < 0L
}

///|
/// Whether `a - b` leaves `Int64` under wrapping two's-complement subtraction.
fn sub_overflows(a : Int64, b : Int64, result : Int64) -> Bool {
  ((a ^ b) & (a ^ result)) < 0L
}

///|
/// Whether a day count fits the microsecond instant after scaling by
/// `MICROS_PER_DAY`.
fn days_scale_in_range(days : Int64) -> Bool {
  days >= MIN_SCALED_DAYS && days <= MAX_SCALED_DAYS
}

///|
/// Evaluate a temporal operand pair when its dtypes name one of the
/// temporal combinations, or `None` when they do not. A null operand cell
/// nulls the output cell; the temporal cells ride the shared I64 buffer,
/// so the folds read the buffers directly and rebuild through the
/// dtype-carrying constructors, and every widening step is checked — an
/// instant or difference that leaves `Int64` fails the whole column at
/// once (`InvalidOperation`, never a wrap).
fn temporal_arith(
  left : Series,
  right : Series,
  verb : String,
) -> Series? raise @types.DataError {
  let lt = left.dtype()
  let rt = right.dtype()
  // The instant-difference pairs: both sides temporal instants of one
  // spelling, the difference a Duration.
  if verb == "subtract" &&
    (
      (lt is @types.DataType::Timestamp && rt is @types.DataType::Timestamp) ||
      (lt is @types.DataType::Date && rt is @types.DataType::Date)
    ) {
    let n = min_len(left.len(), right.len())
    let valid = combined_validity(left, right, n)
    let la = temporal_i64_cells(left)
    let ra = temporal_i64_cells(right)
    let builder = @column.ColumnBuilder::new_i64(@types.DataType::Duration, n)
    let mut overflow = false
    if lt is @types.DataType::Timestamp {
      for i in 0..<n {
        if @buffer.Bitmap::is_valid_total(valid, i) {
          let a = la.unsafe_get(i)
          let b = ra.unsafe_get(i)
          let r = a - b
          if sub_overflows(a, b, r) {
            overflow = true
            @column.ColumnBuilder::push_i64(builder, 0L, false)
          } else {
            @column.ColumnBuilder::push_i64(builder, r, true)
          }
        } else {
          @column.ColumnBuilder::push_i64(builder, 0L, false)
        }
      }
    } else {
      for i in 0..<n {
        if @buffer.Bitmap::is_valid_total(valid, i) {
          let a = la.unsafe_get(i)
          let b = ra.unsafe_get(i)
          let days = a - b
          if sub_overflows(a, b, days) || !days_scale_in_range(days) {
            overflow = true
            @column.ColumnBuilder::push_i64(builder, 0L, false)
          } else {
            @column.ColumnBuilder::push_i64(
              builder,
              days * MICROS_PER_DAY,
              true,
            )
          }
        } else {
          @column.ColumnBuilder::push_i64(builder, 0L, false)
        }
      }
    }
    if overflow {
      raise @types.DataError::InvalidOperation(
        "temporal subtract: the difference leaves the microsecond range",
      )
    }
    return Some(Series::from_builder(left.name(), builder))
  }
  // The shift pairs: an instant plus or minus a Duration lands on the
  // microsecond instant (a Date promoted — its own granularity cannot
  // hold a sub-day shift).
  if (lt is @types.DataType::Timestamp || lt is @types.DataType::Date) &&
    rt is @types.DataType::Duration &&
    (verb == "add" || verb == "subtract") {
    let add = verb == "add"
    let n = min_len(left.len(), right.len())
    let valid = combined_validity(left, right, n)
    let la = temporal_i64_cells(left)
    let ra = temporal_i64_cells(right)
    let builder = @column.ColumnBuilder::new_i64(@types.DataType::Timestamp, n)
    let mut overflow = false
    if lt is @types.DataType::Timestamp {
      for i in 0..<n {
        if @buffer.Bitmap::is_valid_total(valid, i) {
          let a = la.unsafe_get(i)
          let d = ra.unsafe_get(i)
          let r = if add { a + d } else { a - d }
          let bad = if add {
            add_overflows(a, d, r)
          } else {
            sub_overflows(a, d, r)
          }
          if bad {
            overflow = true
            @column.ColumnBuilder::push_i64(builder, 0L, false)
          } else {
            @column.ColumnBuilder::push_i64(builder, r, true)
          }
        } else {
          @column.ColumnBuilder::push_i64(builder, 0L, false)
        }
      }
    } else {
      for i in 0..<n {
        if @buffer.Bitmap::is_valid_total(valid, i) {
          let a = la.unsafe_get(i)
          let d = ra.unsafe_get(i)
          if !days_scale_in_range(a) {
            overflow = true
            @column.ColumnBuilder::push_i64(builder, 0L, false)
          } else {
            let micros = a * MICROS_PER_DAY
            let r = if add { micros + d } else { micros - d }
            let bad = if add {
              add_overflows(micros, d, r)
            } else {
              sub_overflows(micros, d, r)
            }
            if bad {
              overflow = true
              @column.ColumnBuilder::push_i64(builder, 0L, false)
            } else {
              @column.ColumnBuilder::push_i64(builder, r, true)
            }
          }
        } else {
          @column.ColumnBuilder::push_i64(builder, 0L, false)
        }
      }
    }
    if overflow {
      raise @types.DataError::InvalidOperation(
        "temporal shift: the instant leaves the microsecond range",
      )
    }
    return Some(Series::from_builder(left.name(), builder))
  }
  None
}
