///|
test "a clock moment carries no SQL micros" {
  let clock = @moondate.Moment::Clock(time=@moondate.Time::{
    hour: 1,
    minute: 2,
    second: 3,
    nano: 0,
  })
  assert_eq(sql_micros_of(clock), None)
}
