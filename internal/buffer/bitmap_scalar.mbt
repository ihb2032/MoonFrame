// Scalar word-batch backend for the bitmap (`wasm-gc`, `js`).
//
// The same hooks as the SIMD batch path, one word at a time: `wasm-gc` lowers
// `UInt64` natively and `js` uses its `UInt32` word alias, so both keep the
// batch operations on the target's word width without an experimental SIMD
// package.
//
// SAFETY NOTE: every `unsafe_get` / `unsafe_set` index is bounded by the
// caller's `n` (never above `words_needed(len)`), inside the padded word
// array (`words_needed(len) + 1` entries).

///|
fn words_and_into(
  dst : FixedArray[Word],
  a : FixedArray[Word],
  b : FixedArray[Word],
  n : Int32,
) -> Unit {
  for i in 0..<n {
    dst.unsafe_set(i, a.unsafe_get(i) & b.unsafe_get(i))
  }
}

///|
fn words_or_into(
  dst : FixedArray[Word],
  a : FixedArray[Word],
  b : FixedArray[Word],
  n : Int32,
) -> Unit {
  for i in 0..<n {
    dst.unsafe_set(i, a.unsafe_get(i) | b.unsafe_get(i))
  }
}

///|
fn words_andnot_into(
  dst : FixedArray[Word],
  a : FixedArray[Word],
  b : FixedArray[Word],
  n : Int32,
) -> Unit {
  for i in 0..<n {
    dst.unsafe_set(i, a.unsafe_get(i) & b.unsafe_get(i).lnot())
  }
}

///|
fn words_not_into(
  dst : FixedArray[Word],
  a : FixedArray[Word],
  n : Int32,
) -> Unit {
  for i in 0..<n {
    dst.unsafe_set(i, a.unsafe_get(i).lnot())
  }
}
