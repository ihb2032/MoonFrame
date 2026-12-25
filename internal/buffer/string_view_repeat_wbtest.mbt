///|
test "empty string view array has no slots" {
  let e = StringViewArray::empty()
  assert_eq(e.len(), 0)
  assert_eq(e.to_strings(), [])
  let idx : Array[Int32] = [-1]
  assert_eq(e.take_view(idx.exact_view()).len(), 1)
}

///|
test "repeat_fits: inline strings, payload-bearing strings, and the bound" {
  // An empty or negative repeat always fits.
  assert_true(StringViewArray::repeat_fits("a-long-string-value", 0))
  assert_true(StringViewArray::repeat_fits("a-long-string-value", -2))
  // Up to 12 UTF-8 bytes stays inline and takes no payload.
  assert_true(StringViewArray::repeat_fits("abcdefghijkl", 2_000_000_000))
  assert_true(StringViewArray::repeat_fits("λ🙂", 2_000_000_000))
  // Longer cells count their bytes against the payload bound.
  assert_true(StringViewArray::repeat_fits("abcdefghijklmnopqrst", 100))
  assert_false(
    StringViewArray::repeat_fits("abcdefghijklmnopqrst", 120_000_000),
  )
}
