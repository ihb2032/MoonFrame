// V128 SIMD comparison kernels for all-valid numeric operands (`wasm`).
//
// SAFETY NOTE: every `unsafe_get` / `unsafe_set` index is bounded by
// `out.length()`. Each vector iteration consumes two indices while
// `i + 2 <= n`; the tails run while `i < n`, so every index stays in
// `[0, n)`.

///|
fn cmp_load_i64_pair(a : ArrayView[Int64], i : Int32) -> V128 {
  @simd.i64x2_const(
    a.unsafe_get(i).reinterpret_as_uint64(),
    a.unsafe_get(i + 1).reinterpret_as_uint64(),
  )
}

///|
fn cmp_load_f64_pair(a : ArrayView[Double], i : Int32) -> V128 {
  @simd.f64x2_const(a.unsafe_get(i), a.unsafe_get(i + 1))
}

///|
fn cmp_store_bool_pair(out : Array[Bool], i : Int32, mask : V128) -> Unit {
  out.unsafe_set(i, @simd.i64x2_extract_lane(mask, 0) != 0UL)
  out.unsafe_set(i + 1, @simd.i64x2_extract_lane(mask, 1) != 0UL)
}

///|
fn fast_i64_cmp_into(
  verb : CmpVerb,
  a : ArrayView[Int64],
  b : ArrayView[Int64],
  out : Array[Bool],
) -> Unit {
  let n = out.length()
  let mut i = 0
  match verb {
    CmpVerb::Eq =>
      while i + 2 <= n {
        cmp_store_bool_pair(
          out,
          i,
          @simd.i64x2_eq(cmp_load_i64_pair(a, i), cmp_load_i64_pair(b, i)),
        )
        i = i + 2
      }
    CmpVerb::Ne =>
      while i + 2 <= n {
        cmp_store_bool_pair(
          out,
          i,
          @simd.i64x2_ne(cmp_load_i64_pair(a, i), cmp_load_i64_pair(b, i)),
        )
        i = i + 2
      }
    CmpVerb::Lt =>
      while i + 2 <= n {
        cmp_store_bool_pair(
          out,
          i,
          @simd.i64x2_lt_s(cmp_load_i64_pair(a, i), cmp_load_i64_pair(b, i)),
        )
        i = i + 2
      }
    CmpVerb::Le =>
      while i + 2 <= n {
        cmp_store_bool_pair(
          out,
          i,
          @simd.i64x2_le_s(cmp_load_i64_pair(a, i), cmp_load_i64_pair(b, i)),
        )
        i = i + 2
      }
    CmpVerb::Gt =>
      while i + 2 <= n {
        cmp_store_bool_pair(
          out,
          i,
          @simd.i64x2_gt_s(cmp_load_i64_pair(a, i), cmp_load_i64_pair(b, i)),
        )
        i = i + 2
      }
    CmpVerb::Ge =>
      while i + 2 <= n {
        cmp_store_bool_pair(
          out,
          i,
          @simd.i64x2_ge_s(cmp_load_i64_pair(a, i), cmp_load_i64_pair(b, i)),
        )
        i = i + 2
      }
  }
  while i < n {
    out.unsafe_set(i, cmp_i64(verb, a.unsafe_get(i), b.unsafe_get(i)))
    i = i + 1
  }
}

///|
fn fast_f64_cmp_into(
  verb : CmpVerb,
  a : ArrayView[Double],
  b : ArrayView[Double],
  out : Array[Bool],
) -> Unit {
  let n = out.length()
  let mut i = 0
  match verb {
    CmpVerb::Eq =>
      while i + 2 <= n {
        cmp_store_bool_pair(
          out,
          i,
          @simd.f64x2_eq(cmp_load_f64_pair(a, i), cmp_load_f64_pair(b, i)),
        )
        i = i + 2
      }
    CmpVerb::Ne =>
      while i + 2 <= n {
        cmp_store_bool_pair(
          out,
          i,
          @simd.f64x2_ne(cmp_load_f64_pair(a, i), cmp_load_f64_pair(b, i)),
        )
        i = i + 2
      }
    CmpVerb::Lt =>
      while i + 2 <= n {
        cmp_store_bool_pair(
          out,
          i,
          @simd.f64x2_lt(cmp_load_f64_pair(a, i), cmp_load_f64_pair(b, i)),
        )
        i = i + 2
      }
    CmpVerb::Le =>
      while i + 2 <= n {
        cmp_store_bool_pair(
          out,
          i,
          @simd.f64x2_le(cmp_load_f64_pair(a, i), cmp_load_f64_pair(b, i)),
        )
        i = i + 2
      }
    CmpVerb::Gt =>
      while i + 2 <= n {
        cmp_store_bool_pair(
          out,
          i,
          @simd.f64x2_gt(cmp_load_f64_pair(a, i), cmp_load_f64_pair(b, i)),
        )
        i = i + 2
      }
    CmpVerb::Ge =>
      while i + 2 <= n {
        cmp_store_bool_pair(
          out,
          i,
          @simd.f64x2_ge(cmp_load_f64_pair(a, i), cmp_load_f64_pair(b, i)),
        )
        i = i + 2
      }
  }
  while i < n {
    out.unsafe_set(i, cmp_f64(verb, a.unsafe_get(i), b.unsafe_get(i)))
    i = i + 1
  }
}
