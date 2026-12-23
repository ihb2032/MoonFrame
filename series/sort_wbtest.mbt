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

///|
test "typed top-k comparators handle float and bool null placements" {
  let f = Series::from_float_options("f", [
    Some(3.0),
    None,
    Some(1.0),
    Some(2.0),
  ])
  let asc = f.build_sort_key(false, true)
  assert_eq(sort_keys_top_k([asc], 4, 2), [2, 3])
  let nulls_first = f.build_sort_key(false, false)
  assert_eq(sort_keys_top_k([nulls_first], 4, 2), [1, 2])
  let desc = f.build_sort_key(true, true)
  assert_eq(sort_keys_top_k([desc], 4, 2), [0, 3])
  let b = Series::from_bool_options("b", [
    Some(true),
    Some(false),
    None,
    Some(true),
  ])
  let bdesc = b.build_sort_key(true, true)
  assert_eq(sort_keys_top_k([bdesc], 4, 2), [0, 3])
  let basc = b.build_sort_key(false, false)
  assert_eq(sort_keys_top_k([basc], 4, 2), [2, 1])
}

///|
test "typed top-k comparators cover missing directions and string fallback" {
  let b = @buffer.BitmapBuilder::new(3)
  b.push(true)
  b.push(false)
  b.push(true)
  let mask = b.finish()
  let iv : Array[Int64] = [2L, 0L, 1L]
  let ivv = iv.exact_view()
  assert_eq(cmp_i64_top(ivv, mask, false, false, 1, 0), -1)
  assert_eq(cmp_i64_top(ivv, mask, false, false, 0, 1), 1)
  assert_eq(cmp_i64_top(ivv, mask, false, false, 1, 1), 0)
  assert_eq(cmp_i64_top(ivv, mask, true, true, 0, 2), -1)
  let fv : Array[Double] = [2.0, 0.0, 1.0]
  assert_eq(cmp_f64_top(fv.exact_view(), mask, false, false, 1, 1), 0)
  assert_eq(cmp_f64_top(fv.exact_view(), mask, false, true, 1, 0), 1)
  let bv : Array[Bool] = [true, false, false]
  assert_eq(cmp_bool_top(bv.exact_view(), mask, false, false, 1, 1), 0)
  assert_eq(cmp_bool_top(bv.exact_view(), mask, false, true, 0, 1), -1)
  let s = Series::from_strings("s", ["b", "a", "c"])
  let key = s.build_sort_key(false, true)
  assert_eq(sort_keys_top_k([key], 3, 2), [1, 0])
}
