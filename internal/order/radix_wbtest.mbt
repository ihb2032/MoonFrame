// Whitebox pins for the stable typed permutation sorts: insertion path,
// 8-bit radix path, null placement, descending stability, Float total-order
// keys and Bool ordering.

///|
test "int sort handles small nulls, descending and stable ties" {
  let data : Array[Int64] = [3L, 0L, 1L, 3L, 2L]
  let valid = @buffer.BitmapBuilder::new(5)
  for i in 0..<5 {
    valid.push(i != 1)
  }
  let mask = valid.finish()
  let view = data.exact_view()
  assert_eq(sort_i64_indices(view, mask, false, false), [1, 2, 4, 0, 3])
  assert_eq(sort_i64_indices(view, mask, false, true), [2, 4, 0, 3, 1])
  assert_eq(sort_i64_indices(view, mask, true, true), [0, 3, 4, 2, 1])
}

///|
test "int sort radix path orders large arrays stably in both directions" {
  let n = 130
  let data : Array[Int64] = Array::make(n, 0L)
  for i in 0..<n {
    data.unsafe_set(i, (i * 37 % 23).to_int64())
  }
  let mask = @buffer.Bitmap::all_valid(n)
  let asc = sort_i64_indices(data.exact_view(), mask, false, true)
  for k in 1..<n {
    let prev = data.unsafe_get(asc.unsafe_get(k - 1))
    let cur = data.unsafe_get(asc.unsafe_get(k))
    assert_true(prev <= cur)
    if prev == cur {
      assert_true(asc.unsafe_get(k - 1) < asc.unsafe_get(k))
    }
  }
  let desc = sort_i64_indices(data.exact_view(), mask, true, true)
  for k in 1..<n {
    let prev = data.unsafe_get(desc.unsafe_get(k - 1))
    let cur = data.unsafe_get(desc.unsafe_get(k))
    assert_true(prev >= cur)
    if prev == cur {
      assert_true(desc.unsafe_get(k - 1) < desc.unsafe_get(k))
    }
  }
}

///|
test "float sort folds zeros and puts NaN past infinity" {
  let nan = 0.0 / 0.0
  let data : Array[Double] = [nan, -0.0, 0.0, -1.0 / 0.0, 1.0 / 0.0, -1.0, 1.0]
  let mask = @buffer.Bitmap::all_valid(7)
  assert_eq(sort_f64_indices(data.exact_view(), mask, false, true), [
    3, 5, 1, 2, 6, 4, 0,
  ])
}

///|
test "float and bool sorts cover the radix bound and null placement" {
  let n = 130
  let data : Array[Double] = Array::make(n, 0.0)
  for i in 0..<n {
    data.unsafe_set(i, (i * 37 % 23).to_double())
  }
  let mask = @buffer.Bitmap::all_valid(n)
  let asc = sort_f64_indices(data.exact_view(), mask, false, true)
  for k in 1..<n {
    assert_true(
      data.unsafe_get(asc.unsafe_get(k - 1)) <=
      data.unsafe_get(asc.unsafe_get(k)),
    )
  }
  let bools : Array[Bool] = [true, false, true, false]
  let bvalid = @buffer.BitmapBuilder::new(4)
  for i in 0..<4 {
    bvalid.push(i != 2)
  }
  let bmask = bvalid.finish()
  assert_eq(sort_bool_indices(bools.exact_view(), bmask, false, false), [
    2, 1, 3, 0,
  ])
  assert_eq(sort_bool_indices(bools.exact_view(), bmask, true, true), [
    0, 1, 3, 2,
  ])
}
