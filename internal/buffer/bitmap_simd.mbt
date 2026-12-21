// V128 SIMD word-batch backend for the bitmap (`wasm`, `native`).
//
// Two 64-bit words are packed into a `V128` and combined with one vector
// instruction (`v128.and` / `v128.or` / `v128.andnot` / `v128.not`); the tail
// below two words falls back to the scalar word op. Population count stays a
// scalar word popcount (see the common helper): the single-word intrinsic
// beat the vector popcount reduction on every target measured.
//
// SAFETY NOTE: every `unsafe_get` / `unsafe_set` index is bounded by the
// caller's `n` (never above `words_needed(len)`), inside the padded word
// array (`words_needed(len) + 1` entries).

///|
fn simd_load_pair(words : FixedArray[Word], i : Int32) -> V128 {
  @simd.i64x2_const(words.unsafe_get(i), words.unsafe_get(i + 1))
}

///|
fn simd_store_pair(words : FixedArray[Word], i : Int32, value : V128) -> Unit {
  words.unsafe_set(i, @simd.i64x2_extract_lane(value, 0))
  words.unsafe_set(i + 1, @simd.i64x2_extract_lane(value, 1))
}

///|
fn words_and_into(
  dst : FixedArray[Word],
  a : FixedArray[Word],
  b : FixedArray[Word],
  n : Int32,
) -> Unit {
  let mut i = 0
  while i + 2 <= n {
    simd_store_pair(
      dst,
      i,
      @simd.v128_and_(simd_load_pair(a, i), simd_load_pair(b, i)),
    )
    i = i + 2
  }
  while i < n {
    dst.unsafe_set(i, a.unsafe_get(i) & b.unsafe_get(i))
    i = i + 1
  }
}

///|
fn words_or_into(
  dst : FixedArray[Word],
  a : FixedArray[Word],
  b : FixedArray[Word],
  n : Int32,
) -> Unit {
  let mut i = 0
  while i + 2 <= n {
    simd_store_pair(
      dst,
      i,
      @simd.v128_or_(simd_load_pair(a, i), simd_load_pair(b, i)),
    )
    i = i + 2
  }
  while i < n {
    dst.unsafe_set(i, a.unsafe_get(i) | b.unsafe_get(i))
    i = i + 1
  }
}

///|
fn words_andnot_into(
  dst : FixedArray[Word],
  a : FixedArray[Word],
  b : FixedArray[Word],
  n : Int32,
) -> Unit {
  let mut i = 0
  while i + 2 <= n {
    simd_store_pair(
      dst,
      i,
      @simd.v128_andnot(simd_load_pair(a, i), simd_load_pair(b, i)),
    )
    i = i + 2
  }
  while i < n {
    dst.unsafe_set(i, a.unsafe_get(i) & b.unsafe_get(i).lnot())
    i = i + 1
  }
}

///|
fn words_not_into(
  dst : FixedArray[Word],
  a : FixedArray[Word],
  n : Int32,
) -> Unit {
  let mut i = 0
  while i + 2 <= n {
    simd_store_pair(dst, i, @simd.v128_not(simd_load_pair(a, i)))
    i = i + 2
  }
  while i < n {
    dst.unsafe_set(i, a.unsafe_get(i).lnot())
    i = i + 1
  }
}
