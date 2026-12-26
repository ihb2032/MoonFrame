///|
test "dictionary index sort ranks codes, handles nulls and stays stable" {
  // Codes into a value set whose ascending ranks are [10, 20, 30].
  let codes : Array[Int32] = [2, 0, 1, 0, 2]
  let ranks : Array[Int32] = [10, 20, 30]
  let valid = @buffer.BitmapBuilder::new(5)
  for i in 0..<5 {
    valid.push(i != 3)
  }
  let mask = valid.finish()
  let cv = codes.exact_view()
  let rv = ranks.exact_view()
  // Null first by default; equal ranks keep input order.
  assert_eq(sort_dictionary_indices(cv, rv, mask, false, false), [3, 1, 2, 0, 4])
  assert_eq(sort_dictionary_indices(cv, rv, mask, false, true), [1, 2, 0, 4, 3])
  assert_eq(sort_dictionary_indices(cv, rv, mask, true, true), [0, 4, 2, 1, 3])
}

///|
test "dictionary index sort spreads over the radix path with ties and nulls" {
  let n = 130
  let k = 23
  let codes : Array[Int32] = Array::make(n, 0)
  let ranks : Array[Int32] = Array::make(k, 0)
  for i in 0..<k {
    ranks.unsafe_set(i, (i * 7 % k).to_int())
  }
  let valid = @buffer.BitmapBuilder::new(n)
  for i in 0..<n {
    codes.unsafe_set(i, (i * 37 % k).to_int())
    valid.push(i % 11 != 0)
  }
  let mask = valid.finish()
  let asc = sort_dictionary_indices(
    codes.exact_view(),
    ranks.exact_view(),
    mask,
    false,
    true,
  )
  for pos in 1..<n {
    let prev = asc.unsafe_get(pos - 1)
    let cur = asc.unsafe_get(pos)
    let prev_ok = @buffer.Bitmap::is_valid_total(mask, prev)
    let cur_ok = @buffer.Bitmap::is_valid_total(mask, cur)
    if !prev_ok {
      assert_true(!cur_ok)
    } else if cur_ok {
      let a = ranks.unsafe_get(codes.unsafe_get(prev))
      let b = ranks.unsafe_get(codes.unsafe_get(cur))
      assert_true(a <= b)
      if a == b {
        assert_true(prev < cur)
      }
    }
  }
}
