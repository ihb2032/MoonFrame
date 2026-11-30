///|
test "a clock moment is not a date value" {
  let clock = @moondate.Moment::Clock(time=@moondate.Time::{
    hour: 1,
    minute: 2,
    second: 3,
    nano: 0,
  })
  let got = Ok(ods_value_of(clock, bad("probe"))) catch { e => Err(e) }
  assert_true(got is Err(_))
}

///|
test "a refused or non-clock moment is not a clock reading" {
  let wrong = "probe"
  let day = @moondate.Moment::Day(date=@moondate.Date::{
    year: 2020,
    month: 1,
    day: 2,
  })
  let non_clock = Ok(clock_micros_of(Ok(day), wrong)) catch { e => Err(e) }
  assert_true(non_clock is Err(_))
  let refused = Ok(
    clock_micros_of(Err(@moondate.Refused::Malformed("x")), wrong),
  ) catch {
    e => Err(e)
  }
  assert_true(refused is Err(_))
}
