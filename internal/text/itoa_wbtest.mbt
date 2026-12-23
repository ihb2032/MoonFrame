// Whitebox pins for the two-digit LUT integer writer and the Clinger
// decimal fast path's exact/fallback boundary.

///|
test "two-digit integer writer covers signs and the Int64 extremes" {
  assert_eq(i64_string(0L), "0")
  assert_eq(i64_string(9L), "9")
  assert_eq(i64_string(10L), "10")
  assert_eq(i64_string(99L), "99")
  assert_eq(i64_string(100L), "100")
  assert_eq(i64_string(-1234567890L), "-1234567890")
  assert_eq(i64_string(9_223_372_036_854_775_807L), "9223372036854775807")
  assert_eq(i64_string(-9_223_372_036_854_775_808L), "-9223372036854775808")
  let buf = StringBuilder()
  write_i64(buf, 42L)
  buf.write_char(':')
  write_i64(buf, -7L)
  assert_eq(buf.to_string(), "42:-7")
}

///|
test "decimal integer scan reads signs and the exact ceiling" {
  assert_eq(parse_decimal_int_opt("+0"), Some(0L))
  assert_eq(parse_decimal_int_opt("-0"), Some(0L))
  assert_eq(parse_decimal_int_opt("000123"), Some(123L))
  assert_eq(
    parse_decimal_int_opt("+9223372036854775807"),
    Some(9223372036854775807L),
  )
  assert_eq(parse_decimal_int_opt("+9223372036854775808"), None)
  assert_eq(parse_decimal_int_opt("-"), None)
  assert_eq(parse_decimal_int_opt("+"), None)
}

///|
test "Clinger double fast path covers zeros, signs and its exact limits" {
  assert_eq(parse_plain_double_opt("1.5"), Some(1.5))
  assert_eq(parse_plain_double_opt("+1.5e2"), Some(150.0))
  assert_eq(parse_plain_double_opt(".5"), Some(0.5))
  assert_eq(parse_plain_double_opt("1."), Some(1.0))
  assert_eq(parse_plain_double_opt("1e22"), Some(pow10_double[22]))
  assert_eq(parse_plain_double_opt("1e-22"), Some(1.0 / pow10_double[22]))
  assert_eq(
    parse_plain_double_opt("9007199254740991"),
    Some(9007199254740991.0),
  )
  // Beyond the exact significand range the slow path still rounds.
  assert_eq(
    parse_plain_double_opt("9007199254740993"),
    Some(9007199254740992.0),
  )
  assert_eq(parse_plain_double_opt("1e23"), Some(1.0e23))
  assert_eq(parse_plain_double_opt("1e"), None)
  assert_eq(parse_plain_double_opt("+"), None)
}

///|
test "Clinger fast path preserves the sign of negative zero" {
  let zero = parse_plain_double_opt("-0")
  assert_true(zero is Some(v) && v.reinterpret_as_int64() != 0L)
}
