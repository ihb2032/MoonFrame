// Whitebox coverage pins for the temporal kernels' direct buffer reads:
// the day-cache hit and fallback branches, the clock cache hit, and the
// null / overflow arms of temporal arithmetic.

///|
test "dt timestamp day cache hits same-day cells and falls back at extremes" {
  let micros : Array[Int64?] = [
    Some(0L),
    Some(3_600_000_000L),
    Some(86_400_000_000L),
    Some(86_400_000_000L + 3_600_000_000L),
    Some(9_223_372_036_854_775_807L),
    Some(-9_223_372_036_854_775_808L),
    None,
  ]
  let ts = @series.Series::from_timestamp_options("t", micros)
  let expected_year : Array[@types.Scalar] = []
  let expected_hour : Array[@types.Scalar] = []
  for cell in micros {
    match cell {
      Some(m) => {
        let (day, rem) = @types.timestamp_micros_to_day(m)
        let (year, _, _) = @types.date_days_to_civil(day)
        expected_year.push(@types.Scalar::Int(year))
        expected_hour.push(@types.Scalar::Int(rem / 3_600_000_000L))
      }
      None => {
        expected_year.push(@types.Scalar::Null)
        expected_hour.push(@types.Scalar::Null)
      }
    }
  }
  assert_eq(eval_dt_year(ts).to_scalars(), expected_year)
  assert_eq(eval_dt_hour(ts).to_scalars(), expected_hour)
}

///|
test "temporal date pairs propagate nulls and check date-minus-span overflow" {
  let a = @series.Series::from_date_options("a", [Some(0L), None, Some(1L)])
  let b = @series.Series::from_date_options("b", [Some(1L), Some(2L), Some(0L)])
  let diff = eval_sub(a, b)
  assert_eq(diff.dtype(), @types.DataType::Duration)
  assert_eq(diff.to_scalars(), [
    @types.Scalar::Duration(-86_400_000_000L),
    @types.Scalar::Null,
    @types.Scalar::Duration(86_400_000_000L),
  ])
  let spans = @series.Series::from_duration_options("s", [
    Some(1L),
    None,
    Some(1L),
  ])
  let shifted = eval_add(a, spans)
  assert_eq(shifted.dtype(), @types.DataType::Timestamp)
  assert_eq(shifted.to_scalars(), [
    @types.Scalar::Timestamp(1L),
    @types.Scalar::Null,
    @types.Scalar::Timestamp(86_400_000_001L),
  ])
  let d1 = @series.Series::from_date_options("d", [Some(1L)])
  let dmin = @series.Series::from_duration_options("m", [
    Some(-9_223_372_036_854_775_808L),
  ])
  assert_true(
    (Ok(ignore(eval_sub(d1, dmin))) catch { e => Err(e) })
    is Err(@types.DataError::InvalidOperation(_)),
  )
}
