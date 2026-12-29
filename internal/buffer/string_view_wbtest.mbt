// The StringViewArray codec: 16-byte slot layout invariants (inline vs
// payload references), prefix ordering and equality, UTF-8/WTF-8 round
// trips, zero-copy slices, byte-copy gathers, and the payload bound refusal.

///|
fn lone_surrogate(code_unit : Int32) -> String {
  let b = StringBuilder()
  b.write_char(Int32::unsafe_to_char(code_unit))
  b.to_string()
}

///|
/// Reference lexicographic byte compare over two views (unsigned bytes).
fn bytes_cmp(a : BytesView, b : BytesView) -> Int32 {
  let shared = if a.length() < b.length() { a.length() } else { b.length() }
  for k in 0..<shared {
    let x = a.at(k).to_uint()
    let y = b.at(k).to_uint()
    if x != y {
      return if x < y { -1 } else { 1 }
    }
  }
  if a.length() < b.length() {
    -1
  } else if a.length() > b.length() {
    1
  } else {
    0
  }
}

///|
/// Independent reference encoding of one cell: UTF-8, with unpaired
/// surrogates spelled as their 3-byte WTF-8 units.
fn ref_encode(s : String) -> Bytes {
  let out : Array[Byte] = []
  let n = s.length()
  let mut i = 0
  fn push3(out : Array[Byte], u : Int32) -> Unit {
    out.push((0xE0 | (u >> 12)).to_byte())
    out.push((0x80 | ((u >> 6) & 0x3F)).to_byte())
    out.push((0x80 | (u & 0x3F)).to_byte())
  }
  while i < n {
    let u = s[i].to_int()
    if u < 0x80 {
      out.push(u.to_byte())
      i = i + 1
    } else if u < 0x800 {
      out.push((0xC0 | (u >> 6)).to_byte())
      out.push((0x80 | (u & 0x3F)).to_byte())
      i = i + 1
    } else if u >= 0xD800 && u <= 0xDBFF && i + 1 < n {
      let v = s[i + 1].to_int()
      if v >= 0xDC00 && v <= 0xDFFF {
        let cp = 0x10000 + ((u - 0xD800) << 10) + (v - 0xDC00)
        out.push((0xF0 | (cp >> 18)).to_byte())
        out.push((0x80 | ((cp >> 12) & 0x3F)).to_byte())
        out.push((0x80 | ((cp >> 6) & 0x3F)).to_byte())
        out.push((0x80 | (cp & 0x3F)).to_byte())
        i = i + 2
      } else {
        push3(out, u)
        i = i + 1
      }
    } else {
      push3(out, u)
      i = i + 1
    }
  }
  Bytes::from_array(out)
}

///|
/// Reference ASCII range test over encoded bytes.
fn ref_ascii(bytes : Bytes) -> Bool {
  for i in 0..<bytes.length() {
    if bytes[i].to_int() >= 0x80 {
      return false
    }
  }
  true
}

///|
test "layout: short cells stay inline and long cells reference the payload" {
  let twelve_ascii = "abcdefghijkl"
  let thirteen_ascii = "abcdefghijklm"
  let twelve_lambda = "λλλλλλ"
  let seven_lambda = "λλλλλλλ"
  let twelve_emoji = "🙂🙂🙂"
  let four_emoji = "🙂🙂🙂🙂"
  let values = [
    "", "a", "abcd", "abcde", twelve_ascii, thirteen_ascii, twelve_lambda, seven_lambda,
    twelve_emoji, four_emoji, "region-name-7-with-a-long-padding-suffix-0123456789",
    "λ🙂tail-longer-than-twelve-bytes",
  ]
  let a = StringViewArray::from_strings(values)
  assert_eq(a.len(), values.length())
  assert_eq(a.base, 0)
  assert_eq(a.views.length(), values.length() * 16)
  // Only the five long cells contribute payload bytes; the rest stay inline.
  let long_total = 13 + 14 + 16 + 51 + 35
  assert_eq(a.buffers.length(), 1)
  assert_eq(a.buffers[0].length(), long_total)
  let expected_lens = [0, 1, 4, 5, 12, 13, 12, 14, 12, 16, 51, 35]
  for i, expected in expected_lens {
    assert_eq(a.byte_len(i), expected)
    assert_eq(a.get(i), values[i])
  }
  // Inline cells carry their bytes inside the slot (prefix at +4, tail after)
  // and read back through a view over the slot itself; long cells point into
  // the single payload buffer.
  for i in 0..<values.length() {
    let cell = a.cell_bytes(i)
    assert_eq(cell.to_owned(), ref_encode(values[i]))
    if expected_lens[i] <= 12 {
      assert_eq(cell.start_offset(), i * 16 + 4)
      assert_eq(cell.data(), a.views)
    } else {
      assert_eq(cell.data(), a.buffers[0])
    }
  }
  assert_eq(a.buffers[0].length(), long_total)
}

///|
test "prefix_be: big-endian first four bytes, zero-padded past the end" {
  let a = StringViewArray::from_strings([
    "", "a", "ab", "abcd", "abcde", "abcdefghijklm", "λ", "🙂",
  ])
  assert_eq(a.prefix_be(0), 0U)
  assert_eq(a.prefix_be(1), 0x61000000U)
  assert_eq(a.prefix_be(2), 0x61620000U)
  assert_eq(a.prefix_be(3), 0x61626364U)
  assert_eq(a.prefix_be(4), 0x61626364U)
  assert_eq(a.prefix_be(5), 0x61626364U)
  assert_eq(a.prefix_be(6), 0xCEBB0000U)
  assert_eq(a.prefix_be(7), 0xF09F9982U)
}

///|
test "differential: StringViewArray agrees with reference UTF-8 encoding cell for cell" {
  let values = [
    "",
    "a",
    "abc",
    "\u{0}",
    "a\u{0}b",
    "abcdefghijkl",
    "abcdefghijklm",
    "abcdefghijklmnopqrstuvwxyz",
    "é",
    "€",
    "a🙂b",
    "λλλλλλ",
    "λλλλλλλ",
    "café" + String::make(20, 'x'),
    lone_surrogate(0xD800),
    lone_surrogate(0xDC00),
    "a" + lone_surrogate(0xD800) + lone_surrogate(0xDC00) + "b",
    lone_surrogate(0xD800).repeat(6),
    String::make(13, Int32::unsafe_to_char(0)),
  ]
  let sv = StringViewArray::from_strings(values)
  assert_eq(sv.to_strings(), values)
  for i in 0..<values.length() {
    let expected = ref_encode(values[i])
    assert_eq(sv.get(i), values[i])
    assert_eq(sv.byte_len(i), expected.length())
    assert_eq(sv.cell_bytes(i).to_owned(), expected)
    assert_eq(sv.is_ascii_range(i), ref_ascii(expected))
    assert_true(sv.cell_eq(i, sv, i))
    for j in 0..<values.length() {
      let eq = sv.cell_eq(i, sv, j)
      assert_eq(eq, values[i] == values[j])
      let cmp = sv.cell_cmp(i, sv, j)
      assert_eq(cmp, bytes_cmp(sv.cell_bytes(i), sv.cell_bytes(j)))
      assert_eq(cmp == 0, values[i] == values[j])
    }
  }
}

///|
test "equality and ordering reject on length and prefix before tail bytes" {
  // Same length, same prefix, different tails (inline and long cells).
  let a = StringViewArray::from_strings([
    "abcdef", "abcdeg", "abcdefghijklm", "abcdefghijkln", "abcdefghijklmnopqrstuvwxyz",
    "abcdefghijklmnopqrstuvwxyA",
  ])
  assert_false(a.cell_eq(0, a, 1))
  assert_true(a.cell_cmp(0, a, 1) < 0)
  assert_false(a.cell_eq(2, a, 3))
  assert_true(a.cell_cmp(2, a, 3) < 0)
  assert_false(a.cell_eq(4, a, 5))
  assert_true(a.cell_cmp(4, a, 5) > 0)
  // Differing byte length rejects equality without consulting bytes.
  assert_false(a.cell_eq(0, a, 2))
  assert_true(a.cell_cmp(0, a, 2) < 0)
  // NUL bytes and prefix-of relationships follow byte order, not String
  // lexicographic shortcuts: "" < NUL < "a" < "aNUL".
  let n = StringViewArray::from_strings([
    "",
    "\u{0}",
    "a",
    "a\u{0}",
    "\u{0}\u{0}\u{0}\u{0}\u{0}",
    String::make(14, Int32::unsafe_to_char(0)),
  ])
  assert_true(n.cell_cmp(0, n, 1) < 0)
  assert_true(n.cell_cmp(1, n, 2) < 0)
  assert_true(n.cell_cmp(2, n, 3) < 0)
  assert_true(n.cell_cmp(1, n, 4) < 0)
  assert_true(n.cell_cmp(4, n, 5) < 0)
  assert_false(n.cell_eq(3, n, 2))
}

///|
test "slice_view shares slots and payload with a shifted base" {
  let values = [
    "short", "a-longer-string-past-inline-bound", "", "🔑🔑🔑🔑", "region-name-7-with-a-long-padding-suffix-0123456789",
    "tail",
  ]
  let full = StringViewArray::from_strings(values)
  let view = full.slice_view(1, 4)
  assert_eq(view.len(), 4)
  assert_eq(view.base, 1)
  assert_eq(view.views, full.views)
  assert_eq(view.buffers, full.buffers)
  assert_eq(view.to_strings(), values[1:5].to_owned())
  for i in 0..<4 {
    let src = i + 1
    let expected = ref_encode(values[src])
    assert_eq(view.get(i), values[src])
    assert_eq(view.byte_len(i), full.byte_len(src))
    assert_eq(view.prefix_be(i), full.prefix_be(src))
    assert_eq(view.cell_bytes(i).to_owned(), expected)
    assert_eq(view.is_ascii_range(i), ref_ascii(expected))
    assert_true(view.cell_eq(i, full, src))
    assert_true(full.cell_eq(src, view, i))
  }
  // A slice of a slice re-bases again off the parent's shared views.
  let nested = full.slice_view(1, 4).slice_view(2, 2)
  assert_eq(nested.base, 3)
  assert_eq(nested.to_strings(), values[3:5].to_owned())
  let empty = full.slice_view(2, 0)
  assert_eq(empty.len(), 0)
  assert_eq(empty.to_strings(), [])
}

///|
test "take_view copies views and payload under a fresh buffer id" {
  let values = [
    "x", "a-longer-string-past-inline-bound", "λλ", "🔑🔑🔑🔑", "", "region-name-7-with-a-long-padding-suffix-0123456789",
  ]
  let a = StringViewArray::from_strings(values)
  let indices : Array[Int32] = [5, 0, 1, 1, 3, 4, 2]
  let taken = a.take_view(indices)
  assert_eq(taken.len(), indices.length())
  assert_eq(taken.base, 0)
  assert_eq(taken.buffers.length(), 1)
  assert_eq(taken.to_strings(), indices.map(i => values[i]))
  for k in 0..<indices.length() {
    let expected = ref_encode(values[indices[k]])
    assert_eq(taken.cell_bytes(k).to_owned(), expected)
    assert_eq(taken.byte_len(k), expected.length())
    assert_eq(taken.prefix_be(k), a.prefix_be(indices[k]))
    assert_eq(taken.is_ascii_range(k), ref_ascii(expected))
    assert_true(taken.cell_eq(k, a, indices[k]))
    assert_true(a.cell_eq(indices[k], taken, k))
  }
  // The gathered long cells live in the new payload buffer, not the source's.
  assert_eq(taken.cell_bytes(2).data(), taken.buffers[0])
  assert_eq(taken.buffers[0].length(), 33 + 33 + 51 + 16)
  // Taking from a slice reads through the slice's shifted base.
  let view = a.slice_view(2, 3)
  let from_view = view.take_view([1, 0, 1])
  assert_eq(from_view.to_strings(), [values[3], values[2], values[3]])
  // Empty gathers build an empty array.
  let empty = a.take_view([])
  assert_eq(empty.len(), 0)
  assert_eq(empty.to_strings(), [])
}

///|
test "from_string_options maps None to the empty placeholder" {
  let a = StringViewArray::from_string_options([
    Some("x"),
    None,
    Some("a-longer-string-past-inline-bound"),
  ])
  assert_eq(a.len(), 3)
  assert_eq(a.get(0), "x")
  assert_eq(a.get(1), "")
  assert_eq(a.get(2), "a-longer-string-past-inline-bound")
}

///|
test "payload bounds refuse inline-exempt construction and amplified gathers" {
  // Inline cells carry no payload bytes, so a zero payload cap still builds.
  let inline = StringViewArray::from_strings_capped(["a", "abcdefghijkl"], 0L)
  assert_eq(inline.to_strings(), ["a", "abcdefghijkl"])
  // Long cells count against the cap; exact capacity builds, one less refuses.
  let over = Ok(
    ignore(
      StringViewArray::from_strings_capped(
        ["abcdefghijklm", "abcdefghijklm"],
        25L,
      ),
    ),
  ) catch {
    e => Err(e)
  }
  assert_true(over is Err(@types.DataError::InvalidOperation(_)))
  let at = StringViewArray::from_strings_capped(
    ["abcdefghijklm", "abcdefghijklm"],
    26L,
  )
  assert_eq(at.to_strings(), ["abcdefghijklm", "abcdefghijklm"])
  // A long cell gathered past the layout's payload bound refuses before
  // allocating on the same path `from_strings` uses.
  let big = StringViewArray::from_strings([String::make(1_048_576, 'a')])
  let indices = Array::make(2148, 0)
  let result = Ok(ignore(big.take_view(indices))) catch { e => Err(e) }
  assert_true(result is Err(@types.DataError::InvalidOperation(_)))
}

///|
test "take_view maps negative sentinel indices to empty placeholder cells" {
  let a = StringViewArray::from_strings([
    "x", "a-longer-string-past-inline-bound", "λ",
  ])
  let taken = a.take_view([-1, 1, -1, 0, -1, 2])
  assert_eq(taken.len(), 6)
  assert_eq(taken.to_strings(), [
    "", "a-longer-string-past-inline-bound", "", "x", "", "λ",
  ])
  for k in [0, 2, 4] {
    assert_eq(taken.byte_len(k), 0)
    assert_eq(taken.cell_bytes(k).length(), 0)
    assert_eq(taken.prefix_be(k), 0U)
  }
  assert_eq(
    taken.cell_bytes(1).to_owned(),
    b"a-longer-string-past-inline-bound",
  )
  // An empty source gathered through all-sentinel indices still builds the
  // zero-filled placeholder cells.
  let empty = StringViewArray::from_strings([])
  let nulls = empty.take_view([-1, -1])
  assert_eq(nulls.len(), 2)
  assert_eq(nulls.to_strings(), ["", ""])
}

///|
test "concat copies inline and payload cells in part order" {
  let long_a = "a-long-payload-string-over-twelve-bytes"
  let long_b = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
  let a = StringViewArray::from_string_options([Some("ab"), None, Some(long_a)])
  let b = StringViewArray::from_strings([long_b, "cd"])
  let c = StringViewArray::empty()
  let out = StringViewArray::concat([a, b, c])
  assert_eq(out.len(), 5)
  assert_eq(out.get(0), "ab")
  assert_eq(out.byte_len(1), 0)
  assert_eq(out.get(2), long_a)
  assert_eq(out.get(3), long_b)
  assert_eq(out.get(4), "cd")
  // A sliced part keeps its shifted base offset.
  let shifted = StringViewArray::concat([a.slice_view(1, 2)])
  assert_eq(shifted.len(), 2)
  assert_eq(shifted.get(0), "")
  assert_eq(shifted.get(1), long_a)
  let none : Array[StringViewArray] = []
  assert_eq(StringViewArray::concat(none).len(), 0)
}

///|
test "concat refuses a long-cell payload past its bound" {
  let long = "a-long-payload-string-over-twelve-bytes"
  let part = StringViewArray::from_strings([long, "x"])
  assert_true(
    (Ok(ignore(StringViewArray::concat_capped([part], 8L))) catch {
      e => Err(e)
    })
    is Err(@types.DataError::InvalidOperation(_)),
  )
  assert_eq(StringViewArray::concat_capped([part], 1L << 20).get(0), long)
}
