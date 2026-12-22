// V128 SIMD pair kernels for all-valid numeric operands (`wasm`, `native`).
//
// SAFETY NOTE: every `unsafe_get` / `unsafe_set` index is bounded by
// `out.length()`. Each vector iteration consumes two indices while
// `i + 2 <= n`; the tails run while `i < n`, so every index stays in
// `[0, n)`.

///|
fn load_i64_pair(a : ArrayView[Int64], i : Int32) -> V128 {
  @simd.i64x2_const(
    a.unsafe_get(i).reinterpret_as_uint64(),
    a.unsafe_get(i + 1).reinterpret_as_uint64(),
  )
}

///|
fn store_i64_pair(out : Array[Int64], i : Int32, value : V128) -> Unit {
  out.unsafe_set(i, @simd.i64x2_extract_lane(value, 0).reinterpret_as_int64())
  out.unsafe_set(
    i + 1,
    @simd.i64x2_extract_lane(value, 1).reinterpret_as_int64(),
  )
}

///|
fn load_f64_pair(a : ArrayView[Double], i : Int32) -> V128 {
  @simd.f64x2_const(a.unsafe_get(i), a.unsafe_get(i + 1))
}

///|
fn store_f64_pair(out : Array[Double], i : Int32, value : V128) -> Unit {
  out.unsafe_set(i, @simd.f64x2_extract_lane(value, 0))
  out.unsafe_set(i + 1, @simd.f64x2_extract_lane(value, 1))
}

///|
fn fast_int_pair_into(
  op : FastIntArith,
  a : ArrayView[Int64],
  b : ArrayView[Int64],
  out : Array[Int64],
) -> Unit {
  let n = out.length()
  let mut i = 0
  match op {
    FastIntArith::Add =>
      while i + 2 <= n {
        store_i64_pair(
          out,
          i,
          @simd.i64x2_add(load_i64_pair(a, i), load_i64_pair(b, i)),
        )
        i = i + 2
      }
    FastIntArith::Sub =>
      while i + 2 <= n {
        store_i64_pair(
          out,
          i,
          @simd.i64x2_sub(load_i64_pair(a, i), load_i64_pair(b, i)),
        )
        i = i + 2
      }
    FastIntArith::Mul =>
      while i + 2 <= n {
        store_i64_pair(
          out,
          i,
          @simd.i64x2_mul(load_i64_pair(a, i), load_i64_pair(b, i)),
        )
        i = i + 2
      }
  }
  while i < n {
    let x = a.unsafe_get(i)
    let y = b.unsafe_get(i)
    out.unsafe_set(
      i,
      match op {
        FastIntArith::Add => x + y
        FastIntArith::Sub => x - y
        FastIntArith::Mul => x * y
      },
    )
    i = i + 1
  }
}

///|
fn fast_float_pair_into(
  op : FastFloatArith,
  a : ArrayView[Double],
  b : ArrayView[Double],
  out : Array[Double],
) -> Unit {
  let n = out.length()
  let mut i = 0
  match op {
    FastFloatArith::Add =>
      while i + 2 <= n {
        store_f64_pair(
          out,
          i,
          @simd.f64x2_add(load_f64_pair(a, i), load_f64_pair(b, i)),
        )
        i = i + 2
      }
    FastFloatArith::Sub =>
      while i + 2 <= n {
        store_f64_pair(
          out,
          i,
          @simd.f64x2_sub(load_f64_pair(a, i), load_f64_pair(b, i)),
        )
        i = i + 2
      }
    FastFloatArith::Mul =>
      while i + 2 <= n {
        store_f64_pair(
          out,
          i,
          @simd.f64x2_mul(load_f64_pair(a, i), load_f64_pair(b, i)),
        )
        i = i + 2
      }
    FastFloatArith::Div =>
      while i + 2 <= n {
        store_f64_pair(
          out,
          i,
          @simd.f64x2_div(load_f64_pair(a, i), load_f64_pair(b, i)),
        )
        i = i + 2
      }
  }
  while i < n {
    let x = a.unsafe_get(i)
    let y = b.unsafe_get(i)
    out.unsafe_set(
      i,
      match op {
        FastFloatArith::Add => x + y
        FastFloatArith::Sub => x - y
        FastFloatArith::Mul => x * y
        FastFloatArith::Div => x / y
      },
    )
    i = i + 1
  }
}
