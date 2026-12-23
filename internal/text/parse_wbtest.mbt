// Whitebox tests for the integer-literal acceptance shared by the CSV /
// JSON readers and the column-level String→Int cast.

///|
test "parse_decimal_int_opt accepts plain and signed decimals" {
  assert_eq(parse_decimal_int_opt("42"), Some(42L))
  assert_eq(parse_decimal_int_opt("-7"), Some(-7L))
  assert_eq(parse_decimal_int_opt("+7"), Some(7L))
  assert_eq(parse_decimal_int_opt("0"), Some(0L))
}

///|
test "parse_decimal_int_opt rejects base prefixes and underscores" {
  // Base prefixes and digit grouping are not plain decimals.
  assert_eq(parse_decimal_int_opt("0xFF"), None)
  assert_eq(parse_decimal_int_opt("0o17"), None)
  assert_eq(parse_decimal_int_opt("0b101"), None)
  assert_eq(parse_decimal_int_opt("1_000"), None)
}

///|
test "parse_decimal_int_opt rejects empty, sign-only, and non-numeric" {
  assert_eq(parse_decimal_int_opt(""), None)
  assert_eq(parse_decimal_int_opt("-"), None)
  assert_eq(parse_decimal_int_opt("12a"), None)
  assert_eq(parse_decimal_int_opt(" 42"), None)
}

///|
test "parse_plain_double_opt: an out-of-range finite literal overflows to signed Infinity" {
  // IEEE 754 overflow — the documented String→Float contract, matching the
  // explicit `inf` literal rather than rejecting the cell.
  assert_eq(parse_plain_double_opt("1e999"), Some(@double.infinity))
  assert_eq(parse_plain_double_opt("1.8e308"), Some(@double.infinity))
  assert_eq(parse_plain_double_opt("-1e999"), Some(@double.neg_infinity))
  // In-range values are untouched; genuine non-numbers and underscore grouping
  // stay None.
  assert_eq(parse_plain_double_opt("1.5"), Some(1.5))
  assert_eq(parse_plain_double_opt("nope"), None)
  assert_eq(parse_plain_double_opt("1_000"), None)
}

///|
test "parse_decimal_int_opt pins the Int64 ceiling: max parses, past it is None" {
  // The int overflow boundary is asymmetric to the float one (which saturates to
  // Infinity): an Int64-overflowing literal drops to None so the int probe
  // fails — CSV inference then falls through to the double probe and the
  // column infers Float (rounded past `Int64`'s exact range). Pinned at the
  // exact ceiling, mirroring the double test above.
  assert_eq(
    parse_decimal_int_opt("9223372036854775807"),
    Some(9223372036854775807L),
  )
  assert_true(parse_decimal_int_opt("-9223372036854775808") is Some(_))
  assert_eq(parse_decimal_int_opt("9223372036854775808"), None)
  assert_eq(parse_decimal_int_opt("-9223372036854775809"), None)
}

///|
test "parse_plain_double_opt classifies overflow vs invalid without matching stdlib error text" {
  // A finite decimal literal whose magnitude exceeds `Double::MAX` still rounds
  // to a signed `Infinity` — recognised by its valid syntax, not by the stdlib's
  // "value out of range" wording, which we no longer match.
  assert_eq(parse_plain_double_opt("1e+400"), Some(@double.infinity))
  assert_eq(parse_plain_double_opt("-1e999"), Some(@double.neg_infinity))
  // Strings that merely *look* numeric but are invalid syntax must stay `None`,
  // never be mistaken for overflow: a doubled dot, a bare exponent, a lone dot,
  // and trailing garbage are all non-numbers.
  assert_eq(parse_plain_double_opt("1.2.3"), None)
  assert_eq(parse_plain_double_opt("1e"), None)
  assert_eq(parse_plain_double_opt("."), None)
  assert_eq(parse_plain_double_opt("1abc"), None)
}

///|
test "parse_plain_double_opt: underflow is a signed zero, not the overflow arm" {
  // A magnitude below the smallest subnormal comes back as `0.0` through
  // the core's success path — the premise the structural overflow split
  // sits on. If the core ever flipped underflow to an ERANGE-style
  // failure, the catch arm below would answer `+Infinity` for a value
  // that underflows; this pin turns that silent flip into a red test.
  assert_eq(parse_plain_double_opt("1e-999"), Some(0.0))
  // A leading `+` is a valid finite-decimal spelling, so a `+`-signed
  // overflowing magnitude rides the catch arm's positive side — the same
  // branch as `1e999`, never the `-Infinity` a leading `-` takes.
  assert_eq(parse_plain_double_opt("+1e999"), Some(@double.infinity))
}

///|
test "is_finite_decimal_literal: digits on one side of the point are enough" {
  // The grammar accepts a bare fraction and a trailing point — each has at
  // least one mantissa digit — while a lone point has none.
  assert_eq(is_finite_decimal_literal(".5"), true)
  assert_eq(is_finite_decimal_literal("1."), true)
  assert_eq(is_finite_decimal_literal("."), false)
}
