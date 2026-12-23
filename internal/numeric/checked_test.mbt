///|
test "checked multiply catches the MIN edge" {
  assert_eq(@numeric.mul_checked(3L, 4L), Some(12L))
  assert_eq(@numeric.mul_checked(-3L, 4L), Some(-12L))
  assert_true(
    @numeric.mul_checked(4_000_000_000_000_000_000L, 4_000_000_000_000_000_000L)
    is None,
  )
  // MIN * -1 wraps to MIN on plain Int64; the divide-back check catches it.
  assert_true(@numeric.mul_checked(-9_223_372_036_854_775_808L, -1L) is None)
  // The swapped operand order reaches the same wrapped MIN, where the
  // verification division would be MIN / -1 — the one quotient Int64
  // division traps on — so the pair is refused before it divides.
  assert_true(@numeric.mul_checked(-1L, -9_223_372_036_854_775_808L) is None)
  assert_eq(
    @numeric.mul_checked(-9_223_372_036_854_775_808L, 1L),
    Some(-9_223_372_036_854_775_808L),
  )
}

///|
test "checked add catches both overflow signs" {
  assert_eq(@numeric.add_checked(2L, 3L), Some(5L))
  assert_eq(@numeric.add_checked(-2L, -3L), Some(-5L))
  assert_true(@numeric.add_checked(9_223_372_036_854_775_807L, 1L) is None)
  assert_true(@numeric.add_checked(-9_223_372_036_854_775_808L, -1L) is None)
}
