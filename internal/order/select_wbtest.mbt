// Whitebox pins for the top-k heap and the 3-way quickselect: heap right-child
// sift-down, small/empty/saturated k, equal-key index stability and the
// out-of-range quickselect fallback.

///|
test "top-k heap handles empty, saturated and bounded k stably" {
  let data : ReadOnlyArray[Int32] = [7, 2, 9, 4, 1, 8, 3, 6, 5, 0]
  let cmp = (i : Int32, j : Int32) => data[i] - data[j]
  assert_eq(stable_top_k_indices(0, 2, cmp), [])
  assert_eq(stable_top_k_indices(5, 0, cmp), [])
  assert_eq(stable_top_k_indices(10, 3, cmp), [9, 4, 1])
  assert_eq(stable_top_k_indices(10, 20, cmp), [9, 4, 1, 6, 3, 8, 7, 0, 5, 2])
  // Equal keys keep input order, and an equal pair compares 0.
  let tied : ReadOnlyArray[Int32] = [1, 1, 1, 1, 1]
  assert_eq(
    stable_top_k_indices(5, 3, (i : Int32, j : Int32) => tied[i] - tied[j]),
    [0, 1, 2],
  )
  assert_eq(index_total_cmp(2, 2, (a : Int32, b : Int32) => a - b), 0)
}

///|
test "quickselect returns every order statistic and its fallback" {
  let a : Array[Double] = [5.0, 1.0, 3.0, 3.0, 2.0, 4.0]
  assert_eq(select_kth_double(a, 0), 1.0)
  assert_eq(select_kth_double(a, 1), 2.0)
  assert_eq(select_kth_double(a, 2), 3.0)
  assert_eq(select_kth_double(a, 3), 3.0)
  assert_eq(select_kth_double(a, 4), 4.0)
  assert_eq(select_kth_double(a, 5), 5.0)
  assert_eq(select_kth_double(a, -1), 0.0)
  assert_eq(select_kth_double(a, 6), 0.0)
  assert_eq(select_kth_double([], 0), 0.0)
}
