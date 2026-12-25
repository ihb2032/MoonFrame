// Micro-benchmarks for the columnar buffer layer — the word-level validity
// `Bitmap` and the UTF-8 string buffer `Utf8Array`. Run them with
// `moon bench`; under `moon test` every block executes once, so the benches
// stay compiled and cannot bit-rot.

///|
/// Count the valid slots by reading one bit at a time — the access pattern
/// per-cell kernels use when they walk a validity mask.
fn count_valid_bits(bm : Bitmap, n : Int32) -> Int32 {
  let mut valid = 0
  for i in 0..<n {
    if bm.is_valid_total(i) {
      valid = valid + 1
    }
  }
  valid
}

///|
/// Count the valid slots through the set-bit visitor.
fn count_visited_bits(bm : Bitmap) -> Int32 {
  let mut count = 0
  bm.for_each_set_bit(_ => count = count + 1)
  count
}

///|
/// Sum the UTF-16 lengths of every decoded cell — a consumer that reads the
/// buffer through `get` one cell at a time.
fn sum_decoded_lengths(a : Utf8Array, n : Int32) -> Int32 {
  let mut total = 0
  for i in 0..<n {
    total = total + a.get(i).length()
  }
  total
}

///|
/// Count the cells that compare equal byte-wise across two buffers.
fn count_equal_cells(a : Utf8Array, b : Utf8Array, n : Int32) -> Int32 {
  let mut hits = 0
  for i in 0..<n {
    if a.cell_eq(i, b, i) {
      hits = hits + 1
    }
  }
  hits
}

///|
/// Sum the byte lengths of every cell's zero-copy view.
fn sum_cell_byte_lengths(a : Utf8Array, n : Int32) -> Int32 {
  let mut total = 0
  for i in 0..<n {
    total = total + a.cell_bytes(i).length()
  }
  total
}

///|
/// Count the cells whose bytes are all 7-bit ASCII.
fn count_ascii_cells(a : Utf8Array, n : Int32) -> Int32 {
  let mut count = 0
  for i in 0..<n {
    if a.is_ascii_range(i) {
      count = count + 1
    }
  }
  count
}

///|
test "bitmap operations @ 1M" (b : @bench.T) {
  let n = 1000000
  let opts : Array[Int32?] = Array::makei(n, i => {
    if i % 3 == 0 {
      None
    } else {
      Some(i)
    }
  })
  let bm = Bitmap::from_options(opts)
  let bm_b = Bitmap::from_options(
    Array::makei(n, i => if i % 5 == 0 { None } else { Some(i) }),
  )
  let selected = Array::make(bm.count_ones(), 0)
  let view = bm.slice_view(3, n - 3)
  let idx = Array::makei(n / 2, i => i * 7 % n)
  b.bench(name="bitmap/all_valid/1000000", () => b.keep(Bitmap::all_valid(n)))
  b.bench(name="bitmap/from_options/half-null/1000000", () => {
    b.keep(Bitmap::from_options(opts))
  })
  b.bench(name="bitmap/null_count/aligned/1000000", () => {
    b.keep(bm.null_count())
  })
  b.bench(name="bitmap/null_count/unaligned/999997", () => {
    b.keep(view.null_count())
  })
  b.bench(name="bitmap/count_ones/1000000", () => b.keep(bm.count_ones()))
  b.bench(name="bitmap/to_bools/aligned/1000000", () => b.keep(bm.to_bools()))
  b.bench(name="bitmap/to_bools/unaligned/999997", () => b.keep(view.to_bools()))
  b.bench(name="bitmap/is_valid_total/1000000", () => {
    b.keep(count_valid_bits(bm, n))
  })
  b.bench(name="bitmap/for_each_set_bit/1000000", () => {
    b.keep(count_visited_bits(bm))
  })
  b.bench(name="bitmap/selected_indices_into/666666", () => {
    b.keep(bm.selected_indices_into(selected))
  })
  b.bench(name="bitmap/take_view/500000", () => b.keep(bm.take_view(idx)))
  b.bench(name="bitmap/and_with/1000000", () => {
    b.keep(bm.and_with(bm_b) catch { _ => bm })
  })
  b.bench(name="bitmap/or/1000000", () => b.keep(bm.or(bm_b) catch { _ => bm }))
  b.bench(name="bitmap/and_not/1000000", () => {
    b.keep(bm.and_not(bm_b) catch { _ => bm })
  })
  b.bench(name="bitmap/not/1000000", () => b.keep(bm.not()))
}

///|
test "utf8 buffer operations @ 100k" (b : @bench.T) {
  let n = 100000
  let strings : Array[String] = Array::makei(n, i => {
    let tail = if i % 5 == 0 { "λ€" } else { "abc" }
    "row-\{i}-\{tail}"
  })
  let opts : Array[String?] = Array::makei(n, i => {
    if i % 7 == 0 {
      None
    } else {
      Some(strings[i])
    }
  })
  let arr = Utf8Array::from_strings(strings)
  let other = Utf8Array::from_strings(
    Array::makei(n, i => if i % 2 == 0 { strings[i] } else { "other-\{i}" }),
  )
  let idx = Array::makei(n / 2, i => i * 7 % n)
  b.bench(name="utf8/from_strings/mixed/100000", () => {
    b.keep(Utf8Array::from_strings(strings) catch { _ => arr })
  })
  b.bench(name="utf8/from_string_options/half-null/100000", () => {
    b.keep(Utf8Array::from_string_options(opts) catch { _ => arr })
  })
  b.bench(name="utf8/to_strings/mixed/100000", () => b.keep(arr.to_strings()))
  b.bench(name="utf8/get/mixed/100000", () => {
    b.keep(sum_decoded_lengths(arr, n))
  })
  b.bench(name="utf8/cell_eq/mixed/100000", () => {
    b.keep(count_equal_cells(arr, other, n))
  })
  b.bench(name="utf8/cell_bytes/mixed/100000", () => {
    b.keep(sum_cell_byte_lengths(arr, n))
  })
  b.bench(name="utf8/is_ascii_range/mixed/100000", () => {
    b.keep(count_ascii_cells(arr, n))
  })
  b.bench(name="utf8/slice_view/mixed/50000", () => {
    b.keep(arr.slice_view(1, n / 2))
  })
  b.bench(name="utf8/take_view/50000", () => {
    b.keep(arr.take_view(idx) catch { _ => arr })
  })
}

///|
/// Count the cells that compare equal byte-wise across two string-view
/// buffers through the prefix-first equality path.
fn count_equal_view_cells(
  a : StringViewArray,
  b : StringViewArray,
  n : Int32,
) -> Int32 {
  let mut hits = 0
  for i in 0..<n {
    if a.cell_eq(i, b, i) {
      hits = hits + 1
    }
  }
  hits
}

///|
/// Sum the byte lengths of every string-view cell's zero-copy view.
fn sum_view_byte_lengths(a : StringViewArray, n : Int32) -> Int32 {
  let mut total = 0
  for i in 0..<n {
    total = total + a.cell_bytes(i).length()
  }
  total
}

///|
/// Count the cells whose bytes are all 7-bit ASCII.
fn count_ascii_view_cells(a : StringViewArray, n : Int32) -> Int32 {
  let mut count = 0
  for i in 0..<n {
    if a.is_ascii_range(i) {
      count = count + 1
    }
  }
  count
}

///|
/// Count the cells whose prefix orders below the next cell's prefix.
fn count_prefix_lt(a : StringViewArray, n : Int32) -> Int32 {
  let mut count = 0
  for i in 0..<(n - 1) {
    if a.prefix_be(i) < a.prefix_be(i + 1) {
      count = count + 1
    }
  }
  count
}

///|
test "string-view buffer operations @ 100k" (b : @bench.T) {
  let n = 100000
  let strings : Array[String] = Array::makei(n, i => {
    let tail = if i % 5 == 0 { "λ€" } else { "abc" }
    "row-\{i}-\{tail}"
  })
  let opts : Array[String?] = Array::makei(n, i => {
    if i % 7 == 0 {
      None
    } else {
      Some(strings[i])
    }
  })
  let arr = StringViewArray::from_strings(strings)
  let other = StringViewArray::from_strings(
    Array::makei(n, i => if i % 2 == 0 { strings[i] } else { "other-\{i}" }),
  )
  let idx = Array::makei(n / 2, i => i * 7 % n)
  b.bench(name="string-view/from_strings/mixed/100000", () => {
    b.keep(StringViewArray::from_strings(strings) catch { _ => arr })
  })
  b.bench(name="string-view/from_string_options/half-null/100000", () => {
    b.keep(StringViewArray::from_string_options(opts) catch { _ => arr })
  })
  b.bench(name="string-view/to_strings/mixed/100000", () => {
    b.keep(arr.to_strings())
  })
  b.bench(name="string-view/get/mixed/100000", () => {
    b.keep(sum_decoded_view_lengths(arr, n))
  })
  b.bench(name="string-view/cell_eq/mixed/100000", () => {
    b.keep(count_equal_view_cells(arr, other, n))
  })
  b.bench(name="string-view/cell_bytes/mixed/100000", () => {
    b.keep(sum_view_byte_lengths(arr, n))
  })
  b.bench(name="string-view/is_ascii_range/mixed/100000", () => {
    b.keep(count_ascii_view_cells(arr, n))
  })
  b.bench(name="string-view/prefix_be/mixed/100000", () => {
    b.keep(count_prefix_lt(arr, n))
  })
  b.bench(name="string-view/slice_view/mixed/50000", () => {
    b.keep(arr.slice_view(1, n / 2))
  })
  b.bench(name="string-view/take_view/50000", () => {
    b.keep(arr.take_view(idx) catch { _ => arr })
  })
}

///|
/// Sum the UTF-16 lengths of every decoded string-view cell — reads through
/// `get`, mirroring `sum_decoded_lengths` for the UTF-8 buffer.
fn sum_decoded_view_lengths(a : StringViewArray, n : Int32) -> Int32 {
  let mut total = 0
  for i in 0..<n {
    total = total + a.get(i).length()
  }
  total
}
