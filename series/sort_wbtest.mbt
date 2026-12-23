// Whitebox pin for the Bool SortKey comparator arm (single-key Bool sorts
// now take the typed permutation path, so only multi-key comparisons reach
// this arm).

///|
test "bool sort key compares false before true" {
  let s = Series::from_bool_options("b", [Some(false), Some(true), None])
  let key = s.build_sort_key(false, false)
  assert_eq(key.compare_one_key(0, 1), -1)
  assert_eq(key.compare_one_key(1, 0), 1)
  assert_eq(key.compare_one_key(0, 0), 0)
}
