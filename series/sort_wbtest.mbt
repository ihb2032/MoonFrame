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

///|
/// The comparator merge-sort order the multi-key radix passes must match.
fn reference_permutation(keys : Array[SortKey], n : Int32) -> Array[Int32] {
  @order.stable_mergesort_indices(n, (i, j) => {
    for k in 0..<keys.length() {
      let c = keys[k].compare_one_key(i, j)
      if c != 0 {
        return c
      }
    }
    0
  })
}

///|
test "multi-key radix passes match the comparator order on small frames" {
  let i = Series::from_int_options("i", [
    Some(2L),
    None,
    Some(1L),
    Some(2L),
    Some(1L),
    None,
  ])
  let f = Series::from_float_options("f", [
    Some(1.5),
    Some(2.0),
    None,
    Some(0.0),
    Some(1.5),
    Some(-1.0),
  ])
  let b = Series::from_bool_options("b", [
    Some(true),
    Some(false),
    Some(true),
    None,
    Some(false),
    Some(true),
  ])
  let d = dict_series(
    "d",
    @types.DataType::Int,
    [@types.Scalar::Int(10), @types.Scalar::Int(20)],
    [(1, true), (0, true), (0, true), (1, false), (1, true), (0, false)],
  )
  let cases : Array[Array[SortKey]] = [
    [i.build_sort_key(false, true), f.build_sort_key(false, false)],
    [
      i.build_sort_key(true, true),
      f.build_sort_key(false, true),
      b.build_sort_key(false, false),
    ],
    [f.build_sort_key(false, false), b.build_sort_key(true, true)],
    [i.build_sort_key(false, false), d.build_sort_key(true, true)],
    [d.build_sort_key(false, true), i.build_sort_key(true, false)],
  ]
  for keys in cases {
    assert_eq(sort_keys_permutation(keys, 6), reference_permutation(keys, 6))
  }
}

///|
test "multi-key radix passes match the comparator order over the radix threshold" {
  let n = 150
  let ints : Array[Int64?] = Array::makei(n, k => {
    if k % 11 == 0 {
      None
    } else {
      Some((k * 37 % 13).to_int64())
    }
  })
  let floats : Array[Double?] = Array::makei(n, k => {
    if k % 9 == 0 {
      None
    } else {
      Some((k * 19 % 7).to_double() - 3.0)
    }
  })
  let bools : Array[Bool?] = Array::makei(n, k => {
    if k % 13 == 0 {
      None
    } else {
      Some(k % 2 == 0)
    }
  })
  let i = Series::from_int_options("i", ints)
  let f = Series::from_float_options("f", floats)
  let b = Series::from_bool_options("b", bools)
  let keys = [
    i.build_sort_key(false, true),
    f.build_sort_key(true, false),
    b.build_sort_key(false, true),
  ]
  assert_eq(sort_keys_permutation(keys, n), reference_permutation(keys, n))
}

///|
test "sort_order_by_radix_key declines keys only the comparator orders" {
  let s = Series::from_strings("s", ["b", "a"])
  let key = s.build_sort_key(false, true)
  assert_false(key.radix_sortable())
  assert_true(sort_order_by_radix_key([1, 0], key) is None)
  let i = Series::from_ints("i", [2L, 1L])
  assert_true(i.build_sort_key(false, true).radix_sortable())
}
