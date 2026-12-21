// Whitebox word-layout tests for the validity `Bitmap`: the 64-bit and
// 32-bit word packing, every partial head/tail mask, the all-valid
// allocation-free marker, the mask combinators, and the set-bit traversal
// paths (full word, zero word, sparse ctz, dense overwrite) against naive
// per-bit references.

///|
fn word_ref_pattern(n : Int32, seed : Int32) -> Array[Bool] {
  Array::makei(n, i => {
    let mix = (i * 37 + seed * 11 + i / 5 * 13) % 17
    mix < 8 || i % 11 == 3
  })
}

///|
fn word_ref_count(pattern : Array[Bool]) -> Int32 {
  let mut count = 0
  for v in pattern {
    if v {
      count = count + 1
    }
  }
  count
}

///|
fn word_ref_window(
  pattern : Array[Bool],
  start : Int32,
  length : Int32,
) -> Array[Bool] {
  Array::makei(length, i => pattern[start + i])
}

///|
fn word_ref_zip(a : Array[Bool], b : Array[Bool], op : Int32) -> Array[Bool] {
  Array::makei(a.length(), i => {
    if op == 0 {
      a[i] && b[i]
    } else if op == 1 {
      a[i] || b[i]
    } else {
      a[i] && !b[i]
    }
  })
}

///|
fn word_ref_indices(pattern : Array[Bool]) -> Array[Int32] {
  let out : Array[Int32] = []
  for i, v in pattern {
    if v {
      out.push(i)
    }
  }
  out
}

///|
fn word_mask_of(pattern : Array[Bool]) -> Bitmap {
  Bitmap::from_options(pattern.map(v => if v { Some(0) } else { None }))
}

///|
fn word_collect_set_bits(bm : Bitmap) -> Array[Int32] {
  let out : Array[Int32] = []
  bm.for_each_set_bit(i => out.push(i))
  out
}

///|
test "word layout: lengths, offsets and partial words match per-bit references" {
  let lengths = [
    0, 1, 7, 8, 9, 15, 16, 17, 31, 32, 33, 63, 64, 65, 127, 128, 129, 1000,
  ]
  for n in lengths {
    let pattern = word_ref_pattern(n, 1)
    let bm = word_mask_of(pattern)
    assert_eq(bm.len, n)
    assert_eq(bm.count_ones(), word_ref_count(pattern))
    assert_eq(bm.null_count(), n - word_ref_count(pattern))
    assert_eq(bm.to_bools(), pattern)
    let starts = [
      0,
      1,
      7,
      31,
      33,
      63,
      if n > 2 {
        n / 2
      } else {
        0
      },
      if n > 0 {
        n - 1
      } else {
        0
      },
    ]
    for start in starts {
      if start <= n {
        let rest = n - start
        let lens = [
          0,
          if rest >= 1 {
            1
          } else {
            0
          },
          if rest >= 17 {
            17
          } else {
            rest
          },
          rest,
        ]
        for length in lens {
          let view = bm.slice_view(start, length)
          let expected = word_ref_window(pattern, start, length)
          let expected_idx = word_ref_indices(expected)
          assert_eq(view.to_bools(), expected)
          assert_eq(view.count_ones(), word_ref_count(expected))
          assert_eq(view.null_count(), length - word_ref_count(expected))
          assert_eq(word_collect_set_bits(view), expected_idx)
          let exact : Array[Int32] = Array::make(expected_idx.length(), -1)
          assert_eq(view.selected_indices_into(exact), expected_idx.length())
          for i in 0..<expected_idx.length() {
            assert_eq(exact[i], expected_idx[i])
          }
          let partial_len = expected_idx.length() / 2
          let partial : Array[Int32] = Array::make(partial_len, -1)
          assert_eq(view.selected_indices_into(partial), partial_len)
          for i in 0..<partial_len {
            assert_eq(partial[i], expected_idx[i])
          }
        }
      }
    }
    // Take with out-of-range indices maps them to null, never aborts.
    let indices : Array[Int32] = [0, -1, n, if n > 0 { n - 1 } else { 0 }, 0]
    let taken = bm.take_view(indices)
    let expected_taken = Array::makei(indices.length(), k => {
      let idx = indices[k]
      idx >= 0 && idx < n && pattern[idx]
    })
    assert_eq(taken.to_bools(), expected_taken)
    // All-`Some` options collapse to the allocation-free all-valid marker.
    let all_present : Array[Int32?] = Array::makei(n, i => Some(i))
    let fast = Bitmap::from_options(all_present)
    assert_eq(fast.words.length(), 0)
    assert_eq(fast.to_bools(), Array::make(n, true))
  }
}

///|
test "all-valid marker is allocation-free and combines without word arrays" {
  for n in [0, 1, 7, 8, 31, 32, 33, 63, 64, 65, 128, 129, 1000] {
    let all = Bitmap::all_valid(n)
    assert_eq(all.words.length(), 0)
    assert_eq(all.null_count(), 0)
    assert_eq(all.count_ones(), n)
    assert_eq(all.to_bools(), Array::make(n, true))
    assert_eq(all.slice_view(0, n).words.length(), 0)
    let pattern = word_ref_pattern(n, 2)
    let b = word_mask_of(pattern)
    assert_eq(all.and_with(b).to_bools(), pattern)
    assert_eq(b.and_with(all).to_bools(), pattern)
    assert_eq(all.or(b).to_bools(), Array::make(n, true))
    assert_eq(b.or(all).to_bools(), Array::make(n, true))
    let inverted = pattern.map(v => !v)
    assert_eq(all.and_not(b).to_bools(), inverted)
    assert_eq(b.and_not(all).to_bools(), Array::make(n, false))
    assert_eq(all.not().to_bools(), Array::make(n, false))
    assert_eq(b.not().to_bools(), inverted)
    assert_eq(word_collect_set_bits(all), Array::makei(n, i => i))
    let cut = if n > 2 { n - 2 } else { 0 }
    let dst : Array[Int32] = Array::make(cut, -1)
    assert_eq(all.selected_indices_into(dst), cut)
    for i in 0..<cut {
      assert_eq(dst[i], i)
    }
    let big : Array[Int32] = Array::make(n + 2, -1)
    assert_eq(all.selected_indices_into(big), n)
    for i in 0..<n {
      assert_eq(big[i], i)
    }
    assert_eq(big[n], -1)
  }
}

///|
test "mask combinators over aligned words, shifted views and length mismatches" {
  let lengths = [
    0, 1, 7, 8, 9, 15, 16, 17, 31, 32, 33, 63, 64, 65, 127, 128, 129, 1000,
  ]
  for n in lengths {
    let a = word_ref_pattern(n, 3)
    let b = word_ref_pattern(n, 4)
    let ba = word_mask_of(a)
    let bb = word_mask_of(b)
    assert_eq(ba.and_with(bb).to_bools(), word_ref_zip(a, b, 0))
    assert_eq(ba.or(bb).to_bools(), word_ref_zip(a, b, 1))
    assert_eq(ba.and_not(bb).to_bools(), word_ref_zip(a, b, 2))
    assert_eq(ba.not().to_bools(), a.map(v => !v))
    if n >= 5 {
      let length = n - 2
      let va = ba.slice_view(1, length)
      let vb = bb.slice_view(2, length)
      let ea = word_ref_window(a, 1, length)
      let eb = word_ref_window(b, 2, length)
      assert_eq(va.and_with(vb).to_bools(), word_ref_zip(ea, eb, 0))
      assert_eq(va.or(vb).to_bools(), word_ref_zip(ea, eb, 1))
      assert_eq(va.and_not(vb).to_bools(), word_ref_zip(ea, eb, 2))
      assert_eq(va.not().to_bools(), ea.map(v => !v))
      let aligned = ba.slice_view(0, length)
      let ealigned = word_ref_window(a, 0, length)
      assert_eq(aligned.and_with(vb).to_bools(), word_ref_zip(ealigned, eb, 0))
      assert_eq(aligned.or(vb).to_bools(), word_ref_zip(ealigned, eb, 1))
      assert_eq(aligned.and_not(vb).to_bools(), word_ref_zip(ealigned, eb, 2))
    }
  }
  // Concrete zero-length masks exercise the empty word loop.
  let z1 = Bitmap::all_valid(0).take_view([])
  let z2 = Bitmap::all_valid(0).take_view([])
  assert_eq(z1.and_with(z2).to_bools(), [])
  assert_eq(z1.or(z2).to_bools(), [])
  assert_eq(z1.and_not(z2).to_bools(), [])
  assert_eq(z1.not().to_bools(), [])
  let x = word_mask_of([true, false, true])
  let y = word_mask_of([true, false])
  assert_true(
    (Ok(ignore(x.and_with(y))) catch { e => Err(e) })
    is Err(@types.DataError::LengthMismatch(3, 2)),
  )
  assert_true(
    (Ok(ignore(x.or(y))) catch { e => Err(e) })
    is Err(@types.DataError::LengthMismatch(3, 2)),
  )
  assert_true(
    (Ok(ignore(x.and_not(y))) catch { e => Err(e) })
    is Err(@types.DataError::LengthMismatch(3, 2)),
  )
}

///|
test "take_view maps out-of-range indices to null for both mask kinds" {
  let all = Bitmap::all_valid(3)
  assert_eq(all.take_view([0, 2, -1, 3, 1]).to_bools(), [
    true, true, false, false, true,
  ])
  let concrete = word_mask_of([true, false, true])
  assert_eq(concrete.take_view([0, 1, 2, -1, 3, 2]).to_bools(), [
    true, false, true, false, false, true,
  ])
  // More than one word of gathered bytes flushes the word builder mid-pack.
  let wide_pattern = Array::makei(70, i => i % 3 != 0)
  let wide = word_mask_of(wide_pattern)
  let indices = Array::makei(70, i => i * 7 % 70)
  let expected = Array::makei(70, i => wide_pattern[i * 7 % 70])
  assert_eq(wide.take_view(indices).to_bools(), expected)
  assert_eq(
    Bitmap::all_valid(70).take_view(indices).to_bools(),
    Array::make(70, true),
  )
}

///|
test "set-bit traversal: full words, zero words, sparse, dense and capacities" {
  // Full word, zero word, and a single bit in the following word.
  let mixed = word_mask_of(Array::makei(129, i => i < 64 || i == 128))
  let mixed_idx : Array[Int32] = Array::makei(65, i => {
    if i < 64 {
      i
    } else {
      128
    }
  })
  assert_eq(word_collect_set_bits(mixed), mixed_idx)
  let dst : Array[Int32] = Array::make(65, -1)
  assert_eq(mixed.selected_indices_into(dst), 65)
  for i in 0..<65 {
    assert_eq(dst[i], mixed_idx[i])
  }
  let roomy : Array[Int32] = Array::make(100, -1)
  assert_eq(mixed.selected_indices_into(roomy), 65)
  for i in 0..<65 {
    assert_eq(roomy[i], mixed_idx[i])
  }
  assert_eq(roomy[65], -1)
  // A concrete bitmap whose first word is all ones (one false at 64 keeps it
  // off the all-valid marker): capacity cutting inside that word.
  let ones_word = word_mask_of(Array::makei(65, i => i < 64))
  let cut33 : Array[Int32] = Array::make(33, -1)
  assert_eq(ones_word.selected_indices_into(cut33), 33)
  for i in 0..<33 {
    assert_eq(cut33[i], i)
  }
  let cut1 : Array[Int32] = Array::make(1, -1)
  assert_eq(ones_word.selected_indices_into(cut1), 1)
  assert_eq(cut1[0], 0)
  // Sparse words walk ctz; a one-slot destination stops mid-word.
  let sparse = word_mask_of(Array::makei(100, i => i == 1 || i == 70))
  assert_eq(word_collect_set_bits(sparse), [1, 70])
  let sparse_one : Array[Int32] = Array::make(1, -1)
  assert_eq(sparse.selected_indices_into(sparse_one), 1)
  assert_eq(sparse_one[0], 1)
  let sparse_exact : Array[Int32] = Array::make(2, -1)
  assert_eq(sparse.selected_indices_into(sparse_exact), 2)
  assert_eq(sparse_exact, [1, 70])
  // Dense word: exact capacity takes the overwrite path; a capacity smaller
  // than the word's highest set bit falls back to ctz and stops at capacity.
  let dense = word_mask_of(Array::makei(100, i => i < 16 || i == 40))
  let dense_idx : Array[Int32] = []
  for i in 0..<16 {
    dense_idx.push(i)
  }
  dense_idx.push(40)
  assert_eq(word_collect_set_bits(dense), dense_idx)
  let dense_exact : Array[Int32] = Array::make(17, -1)
  assert_eq(dense.selected_indices_into(dense_exact), 17)
  assert_eq(dense_exact, dense_idx)
  let dense_cut : Array[Int32] = Array::make(4, -1)
  assert_eq(dense.selected_indices_into(dense_cut), 4)
  assert_eq(dense_cut, [0, 1, 2, 3])
  let dense_last : Array[Int32] = Array::make(17, -1)
  assert_eq(dense.selected_indices_into(dense_last), 17)
  // Empty concrete mask and empty destination.
  let empty = Bitmap::all_valid(0).take_view([])
  let no_room : Array[Int32] = []
  assert_eq(empty.selected_indices_into(no_room), 0)
  assert_eq(word_collect_set_bits(empty), [])
}
