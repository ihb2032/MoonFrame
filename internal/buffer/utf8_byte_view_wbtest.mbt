// Whitebox tests for the zero-copy UTF-8 byte views: raw-part assembly,
// cell byte ranges across slices (non-zero base), ASCII range detection
// through the byte scanner (including WTF-8 surrogate spellings), and the
// block-copy gather path.

///|
test "from_parts_unchecked assembles raw bytes and offsets" {
  let values = ["a", "λ", "", "xyz", "🙂"]
  let raw = b"a\xce\xbbxyz\xf0\x9f\x99\x82"
  let offsets : FixedArray[Int32] = FixedArray::make(6, 0)
  offsets[1] = 1
  offsets[2] = 3
  offsets[3] = 3
  offsets[4] = 6
  offsets[5] = 10
  let parts = Utf8Array::from_parts_unchecked(raw, offsets, 5)
  assert_eq(parts.len(), 5)
  assert_eq(parts.to_strings(), values)
  assert_eq(parts.get(1), "λ")
  assert_eq(parts.cell_bytes(0).to_owned(), b"a")
  assert_eq(parts.cell_bytes(1).to_owned(), b"\xce\xbb")
  assert_eq(parts.cell_bytes(2).length(), 0)
  assert_eq(parts.cell_bytes(3).to_owned(), b"xyz")
  assert_eq(parts.cell_bytes(4).to_owned(), b"\xf0\x9f\x99\x82")
  let view = parts.slice_view(1, 3)
  assert_eq(view.to_strings(), ["λ", "", "xyz"])
  assert_eq(view.cell_bytes(2).to_owned(), b"xyz")
  let gathered = view.take_view([2, 0, 0])
  assert_eq(gathered.to_strings(), ["xyz", "λ", "λ"])
  let from_strings = Utf8Array::from_strings(values)
  for i in 0..<5 {
    assert_true(parts.cell_eq(i, from_strings, i))
    assert_eq(
      parts.cell_bytes(i).to_owned(),
      from_strings.cell_bytes(i).to_owned(),
    )
  }
  let empty = Utf8Array::from_parts_unchecked(b"", FixedArray::make(1, 0), 0)
  assert_eq(empty.len(), 0)
  assert_eq(empty.to_strings(), [])
}

///|
test "cell_bytes and is_ascii_range across cells, slices and WTF-8" {
  fn lone(code_unit : Int32) -> String {
    let b = StringBuilder()
    b.write_char(Int32::unsafe_to_char(code_unit))
    b.to_string()
  }

  let high = lone(0xD800)
  let values = ["ascii", "λ", "", "a🙂b", high, "12345"]
  let a = Utf8Array::from_strings(values)
  assert_eq(a.cell_bytes(0).to_owned(), b"ascii")
  assert_eq(a.cell_bytes(1).to_owned(), b"\xce\xbb")
  assert_eq(a.cell_bytes(2).length(), 0)
  assert_eq(a.cell_bytes(3).to_owned(), b"a\xf0\x9f\x99\x82b")
  assert_eq(a.cell_bytes(4).length(), 3)
  assert_eq(a.cell_bytes(5).to_owned(), b"12345")
  assert_eq(a.is_ascii_range(0), true)
  assert_eq(a.is_ascii_range(1), false)
  assert_eq(a.is_ascii_range(2), true)
  assert_eq(a.is_ascii_range(3), false)
  assert_eq(a.is_ascii_range(4), false)
  assert_eq(a.is_ascii_range(5), true)
  // A slice view rebases `base`; byte views and ASCII probes follow it.
  let view = a.slice_view(1, 4)
  assert_eq(view.cell_bytes(0).to_owned(), b"\xce\xbb")
  assert_eq(view.cell_bytes(1).length(), 0)
  assert_eq(view.cell_bytes(2).to_owned(), b"a\xf0\x9f\x99\x82b")
  assert_eq(view.is_ascii_range(0), false)
  assert_eq(view.is_ascii_range(1), true)
  assert_eq(view.is_ascii_range(2), false)
  assert_eq(view.is_ascii_range(3), false)
  let taken = view.take_view([1, 0, 1])
  assert_eq(taken.to_strings(), ["", "λ", ""])
  assert_eq(taken.is_ascii_range(0), true)
  assert_eq(taken.is_ascii_range(1), false)
}
