// Whitebox tests of the calendar the format's day and datetime counts
// follow: the two days it leaves out of every four thousand years, and
// the way back from the library's Gregorian counts.

///|
/// The microseconds of `days` days.
fn day_micros(days : Int64) -> Int64 {
  days * 86400000000L
}

///|
test "a day count at or past the calendar's two skipped days reads one Gregorian day later" {
  assert_eq(calendar_day(0L), -SAS_EPOCH_DAYS)
  assert_eq(calendar_day(-1L), -SAS_EPOCH_DAYS - 1L)
  // 745153 is 28 February 4000, 745154 the day after it, 1 March; the
  // Gregorian calendar has 29 February between them.
  assert_eq(calendar_day(745153L), 741500L)
  assert_eq(calendar_day(745154L), 741502L)
  assert_eq(calendar_day(745155L), 741503L)
  // The same boundary at the year 8000, where two days are missing.
  assert_eq(calendar_day(2206122L), 2202470L)
  assert_eq(calendar_day(2206123L), 2202472L)
  assert_eq(calendar_day(2206124L), 2202473L)
}

///|
test "the calendar has no day for 29 February of the years 4000 and 8000" {
  assert_eq(sas_day(741500L), Some(745153L))
  assert_eq(sas_day(741501L), None)
  assert_eq(sas_day(741502L), Some(745154L))
  assert_eq(sas_day(741503L), Some(745155L))
  assert_eq(sas_day(2202470L), Some(2206122L))
  assert_eq(sas_day(2202471L), None)
  assert_eq(sas_day(2202472L), Some(2206123L))
  assert_eq(sas_day(-SAS_EPOCH_DAYS), Some(0L))
}

///|
test "a datetime count at or past the skipped days reads one Gregorian day later" {
  let first = day_micros(745153L)
  let second = day_micros(745154L)
  let third = day_micros(2206122L)
  let fourth = day_micros(2206123L)
  assert_eq(calendar_instant(0L), -SAS_EPOCH_MICROS)
  assert_eq(calendar_instant(first), first - SAS_EPOCH_MICROS)
  assert_eq(calendar_instant(second), second + DAY_MICROS - SAS_EPOCH_MICROS)
  assert_eq(calendar_instant(third), third + DAY_MICROS - SAS_EPOCH_MICROS)
  assert_eq(
    calendar_instant(fourth),
    fourth + 2L * DAY_MICROS - SAS_EPOCH_MICROS,
  )
}

///|
test "a datetime count in a skipped day has no count, and every other returns to itself" {
  for
    raw in [
      0L,
      day_micros(745153L),
      day_micros(745154L),
      day_micros(745155L),
      day_micros(2206122L),
      day_micros(2206123L),
      -day_micros(1L),
    ] {
    assert_eq(sas_instant(calendar_instant(raw)), Some(raw))
  }
  // The Gregorian 29 February of 4000 and of 8000: the count between the
  // day before and the day after it is one the calendar never names.
  assert_eq(sas_instant(day_micros(745154L) - SAS_EPOCH_MICROS), None)
  assert_eq(sas_instant(day_micros(2206124L) - SAS_EPOCH_MICROS), None)
}
