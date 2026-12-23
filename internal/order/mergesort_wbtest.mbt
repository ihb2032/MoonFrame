// Whitebox pin for the stable merge-sort scheduler's overflow boundary.
// Real arrays large enough to reach width 2^30 are unsuitable for a unit test,
// so the total arithmetic helper is tested directly without allocation.

///|
test "next_merge_width doubles only while the result stays below n" {
  assert_eq(next_merge_width(1, 3), 2)
  assert_eq(next_merge_width(2, 5), 4)
  assert_eq(next_merge_width(1, 2), 0)
  assert_eq(next_merge_width(4, 5), 0)
}

///|
test "next_merge_width stops at the 2^30 Int overflow boundary" {
  let max_int = 0x7fffffff
  assert_eq(next_merge_width(0x20000000, max_int), 0x40000000)
  assert_eq(next_merge_width(0x40000000, max_int), 0)
}

///|
test "next_merge_width is total outside scheduler invariants" {
  let max_int = 0x7fffffff
  assert_eq(next_merge_width(0, max_int), 0)
  assert_eq(next_merge_width(-1, max_int), 0)
  assert_eq(next_merge_width(1, -0x7fffffff - 1), 0)
  assert_eq(next_merge_width(max_int, max_int), 0)
}

///|
test "a negative length answers the empty ordering" {
  // The guard precedes its allocation: a negative `n` is a caller's
  // bug, and the answer is the same empty ordering a zero-length one
  // gives, never a spin or a wrapped allocation.
  assert_eq(stable_mergesort_indices(-1, (a, b) => a - b), [])
}

///|
test "the prescan handles ascending, strictly descending and mixed orders" {
  assert_eq(stable_mergesort_indices(5, (a, b) => a - b), [0, 1, 2, 3, 4])
  assert_eq(stable_mergesort_indices(5, (a, b) => b - a), [4, 3, 2, 1, 0])
  // Ties break the strictly-descending shortcut and keep input order.
  let keys : ReadOnlyArray[Int32] = [2, 2, 1, 1]
  assert_eq(stable_mergesort_indices(4, (a, b) => keys[a] - keys[b]), [
    2, 3, 0, 1,
  ])
  let mixed : ReadOnlyArray[Int32] = [3, 1, 2, 0]
  assert_eq(stable_mergesort_indices(4, (a, b) => mixed[a] - mixed[b]), [
    3, 1, 2, 0,
  ])
}
