// The `dt_*` expression verbs — a `Date` or `Timestamp` column's calendar
// components, read through the value-type layer's one calendar math
// (`date_days_to_civil` and `timestamp_micros_to_day`, which the ISO
// renderings also compose, so the string a cell shows and the components
// the verbs extract cannot disagree). The calendar verbs (`dt_year` ..
// `dt_day_of_week`) read a `Date` cell's day count directly and a
// `Timestamp` cell's date half through the day floor; the clock verbs
// (`dt_hour` .. `dt_microsecond`) are `Timestamp`-only (a `Date` names no
// time of day). Any other dtype is `TypeMismatch`; every verb keeps null
// cells null and emits an `Int` column. The calendar math is total and
// correct over every `Int64` (its era arithmetic takes the remainder first
// and never forms `days + 719468`), so the verbs answer for any count a
// cell can carry — no domain gate stands between a cell and the components
// its own rendering shows.
//
// The cell loops read the rider's I64 buffer and validity bitmap directly
// and write through `ColumnBuilder`; no `to_scalars()` projection or
// per-cell closure stands between the cell and its component. A one-slot
// day cache keeps the floor split of consecutive timestamps on the same
// day to a range comparison and a subtraction.

///|
const MICROS_PER_DAY : Int64 = 86_400_000_000L

///|
const MAX_DAY_START : Int64 = 9_223_372_036_854_775_807L - MICROS_PER_DAY

///|
#coverage.skip
/// The I64 buffer of a temporal rider — Date, Timestamp and Duration all
/// ride the shared I64 cells. The caller gates the dtype; the fallback is
/// unreachable for a well-formed series and only completes the match.
fn temporal_i64_cells(s : Series) -> ArrayView[Int64] {
  match s.storage().data() {
    @column.ColumnData::I64(a) => a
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
/// Which calendar component a date loop reads.
priv enum DatePart {
  Year
  Month
  Day
  Weekday
}

///|
/// Which clock component a timestamp loop reads.
priv enum ClockPart {
  Hour
  Minute
  Second
  Microsecond
}

///|
/// One calendar component of a day count — the same formulas the ISO
/// rendering composes, so the value and the rendered date agree.
fn date_part(part : DatePart, days : Int64) -> Int64 {
  match part {
    DatePart::Year => {
      let (year, _, _) = @types.date_days_to_civil(days)
      year
    }
    DatePart::Month => {
      let (_, month, _) = @types.date_days_to_civil(days)
      month
    }
    DatePart::Day => {
      let (_, _, day) = @types.date_days_to_civil(days)
      day
    }
    DatePart::Weekday => (days % 7L + 10L) % 7L + 1L
  }
}

///|
/// One clock component of a within-day microsecond count in
/// `[0, MICROS_PER_DAY)` — the field's own division rather than the
/// four-field decomposition the rendering builds.
fn clock_part(part : ClockPart, within_day : Int64) -> Int64 {
  match part {
    ClockPart::Hour => within_day / 3_600_000_000L
    ClockPart::Minute => within_day % 3_600_000_000L / 60_000_000L
    ClockPart::Second => within_day % 60_000_000L / 1_000_000L
    ClockPart::Microsecond => within_day % 1_000_000L
  }
}

///|
/// The calendar fold: read each cell of a `Date` or `Timestamp` column as a
/// day count (a timestamp's date half is its day floor, cached across
/// consecutive same-day cells) through `date_part`, keeping nulls and
/// rejecting every dtype outside the temporal pair up front.
fn eval_dt_date_component(
  operand : Series,
  part : DatePart,
) -> Series raise @types.DataError {
  let dtype = operand.dtype()
  if dtype != @types.DataType::Date && dtype != @types.DataType::Timestamp {
    raise @types.DataError::TypeMismatch(
      @types.TypeMismatchDetail::Message(
        "dt component requires a Date or Timestamp operand, got \{dtype}",
      ),
    )
  }
  let n = operand.len()
  let a = temporal_i64_cells(operand)
  let valid = operand.storage().validity()
  let builder = @column.ColumnBuilder::new_i64(@types.DataType::Int, n)
  if dtype == @types.DataType::Date {
    for i in 0..<n {
      if @buffer.Bitmap::is_valid_total(valid, i) {
        @column.ColumnBuilder::push_i64(
          builder,
          date_part(part, a.unsafe_get(i)),
          true,
        )
      } else {
        @column.ColumnBuilder::push_i64(builder, 0L, false)
      }
    }
  } else {
    let mut has_prev = false
    let mut prev_start = 0L
    let mut prev_end = 0L
    let mut prev_day = 0L
    for i in 0..<n {
      if @buffer.Bitmap::is_valid_total(valid, i) {
        let micros = a.unsafe_get(i)
        let day = if has_prev && micros >= prev_start && micros < prev_end {
          prev_day
        } else {
          let (d, rem) = @types.timestamp_micros_to_day(micros)
          let start = micros - rem
          let start_underflow = ((micros ^ rem) & (micros ^ start)) < 0L
          if !start_underflow && start <= MAX_DAY_START {
            has_prev = true
            prev_start = start
            prev_end = start + MICROS_PER_DAY
            prev_day = d
          } else {
            has_prev = false
          }
          d
        }
        @column.ColumnBuilder::push_i64(builder, date_part(part, day), true)
      } else {
        @column.ColumnBuilder::push_i64(builder, 0L, false)
      }
    }
  }
  Series::from_builder(operand.name(), builder)
}

///|
/// The clock fold: read each `Timestamp` cell's within-day microsecond
/// count (its day floor's remainder, cached across consecutive same-day
/// cells) through `clock_part`, keeping nulls and rejecting every
/// non-`Timestamp` dtype up front — a `Date` names no time of day.
fn eval_dt_clock_component(
  operand : Series,
  part : ClockPart,
) -> Series raise @types.DataError {
  if operand.dtype() != @types.DataType::Timestamp {
    raise @types.DataError::TypeMismatch(
      @types.TypeMismatchDetail::Message(
        "dt clock component requires a Timestamp operand, got \{operand.dtype()}",
      ),
    )
  }
  let n = operand.len()
  let a = temporal_i64_cells(operand)
  let valid = operand.storage().validity()
  let builder = @column.ColumnBuilder::new_i64(@types.DataType::Int, n)
  let mut has_prev = false
  let mut prev_start = 0L
  let mut prev_end = 0L
  for i in 0..<n {
    if @buffer.Bitmap::is_valid_total(valid, i) {
      let micros = a.unsafe_get(i)
      let rem = if has_prev && micros >= prev_start && micros < prev_end {
        micros - prev_start
      } else {
        let (_, r) = @types.timestamp_micros_to_day(micros)
        let start = micros - r
        let start_underflow = ((micros ^ r) & (micros ^ start)) < 0L
        if !start_underflow && start <= MAX_DAY_START {
          has_prev = true
          prev_start = start
          prev_end = start + MICROS_PER_DAY
        } else {
          has_prev = false
        }
        r
      }
      @column.ColumnBuilder::push_i64(builder, clock_part(part, rem), true)
    } else {
      @column.ColumnBuilder::push_i64(builder, 0L, false)
    }
  }
  Series::from_builder(operand.name(), builder)
}

///|
/// The calendar year of each `Date` or `Timestamp` cell.
fn eval_dt_year(operand : Series) -> Series raise @types.DataError {
  eval_dt_date_component(operand, DatePart::Year)
}

///|
/// The calendar month, `1`–`12`.
fn eval_dt_month(operand : Series) -> Series raise @types.DataError {
  eval_dt_date_component(operand, DatePart::Month)
}

///|
/// The day of the month, `1`–`31`.
fn eval_dt_day(operand : Series) -> Series raise @types.DataError {
  eval_dt_date_component(operand, DatePart::Day)
}

///|
/// The ISO weekday — Monday `1` through Sunday `7`.
/// The epoch itself is a Thursday (`4`), and the modular arithmetic floors,
/// so dates before 1970 land on the right day too; a `Timestamp` reads its
/// date half's day count.
fn eval_dt_weekday(operand : Series) -> Series raise @types.DataError {
  eval_dt_date_component(operand, DatePart::Weekday)
}

///|
/// The hour of the day, `0`–`23` — `Timestamp` only.
fn eval_dt_hour(operand : Series) -> Series raise @types.DataError {
  eval_dt_clock_component(operand, ClockPart::Hour)
}

///|
/// The minute of the hour, `0`–`59` — `Timestamp` only.
fn eval_dt_minute(operand : Series) -> Series raise @types.DataError {
  eval_dt_clock_component(operand, ClockPart::Minute)
}

///|
/// The second of the minute, `0`–`59` — `Timestamp` only.
fn eval_dt_second(operand : Series) -> Series raise @types.DataError {
  eval_dt_clock_component(operand, ClockPart::Second)
}

///|
/// The microsecond of the second, `0`–`999999` — `Timestamp` only. Together
/// with `dt_second` / `dt_minute` / `dt_hour` it reads back exactly the six
/// fraction digits a `Timestamp` cell's own rendering shows.
fn eval_dt_microsecond(operand : Series) -> Series raise @types.DataError {
  eval_dt_clock_component(operand, ClockPart::Microsecond)
}
