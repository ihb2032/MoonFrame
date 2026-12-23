// Scalar pair kernels for all-valid numeric operands (`wasm-gc`, `js`).
//
// SAFETY NOTE: every `unsafe_get` / `unsafe_set` index is bounded by
// `out.length()`, which the `0..<n` loops read once.

///|
fn fast_int_pair_into(
  op : FastIntArith,
  a : ArrayView[Int64],
  b : ArrayView[Int64],
  out : Array[Int64],
) -> Unit {
  let n = out.length()
  match op {
    FastIntArith::Add =>
      for i in 0..<n {
        out.unsafe_set(i, a.unsafe_get(i) + b.unsafe_get(i))
      }
    FastIntArith::Sub =>
      for i in 0..<n {
        out.unsafe_set(i, a.unsafe_get(i) - b.unsafe_get(i))
      }
    FastIntArith::Mul =>
      for i in 0..<n {
        out.unsafe_set(i, a.unsafe_get(i) * b.unsafe_get(i))
      }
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
  match op {
    FastFloatArith::Add =>
      for i in 0..<n {
        out.unsafe_set(i, a.unsafe_get(i) + b.unsafe_get(i))
      }
    FastFloatArith::Sub =>
      for i in 0..<n {
        out.unsafe_set(i, a.unsafe_get(i) - b.unsafe_get(i))
      }
    FastFloatArith::Mul =>
      for i in 0..<n {
        out.unsafe_set(i, a.unsafe_get(i) * b.unsafe_get(i))
      }
    FastFloatArith::Div =>
      for i in 0..<n {
        out.unsafe_set(i, a.unsafe_get(i) / b.unsafe_get(i))
      }
  }
}
