// Scalar comparison kernels for all-valid numeric operands
// (`native`, `wasm-gc`, `js`): the verb is hoisted outside the cell loop so
// each loop is a straight arithmetic comparison pass.

///|
fn fast_i64_cmp_into(
  verb : CmpVerb,
  a : ArrayView[Int64],
  b : ArrayView[Int64],
  out : Array[Bool],
) -> Unit {
  let n = out.length()
  match verb {
    CmpVerb::Eq =>
      for i in 0..<n {
        out.unsafe_set(i, a.unsafe_get(i) == b.unsafe_get(i))
      }
    CmpVerb::Ne =>
      for i in 0..<n {
        out.unsafe_set(i, a.unsafe_get(i) != b.unsafe_get(i))
      }
    CmpVerb::Lt =>
      for i in 0..<n {
        out.unsafe_set(i, a.unsafe_get(i) < b.unsafe_get(i))
      }
    CmpVerb::Le =>
      for i in 0..<n {
        out.unsafe_set(i, a.unsafe_get(i) <= b.unsafe_get(i))
      }
    CmpVerb::Gt =>
      for i in 0..<n {
        out.unsafe_set(i, a.unsafe_get(i) > b.unsafe_get(i))
      }
    CmpVerb::Ge =>
      for i in 0..<n {
        out.unsafe_set(i, a.unsafe_get(i) >= b.unsafe_get(i))
      }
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
  match verb {
    CmpVerb::Eq =>
      for i in 0..<n {
        out.unsafe_set(i, a.unsafe_get(i) == b.unsafe_get(i))
      }
    CmpVerb::Ne =>
      for i in 0..<n {
        let x = a.unsafe_get(i)
        let y = b.unsafe_get(i)
        out.unsafe_set(i, !(x == y))
      }
    CmpVerb::Lt =>
      for i in 0..<n {
        out.unsafe_set(i, a.unsafe_get(i) < b.unsafe_get(i))
      }
    CmpVerb::Le =>
      for i in 0..<n {
        let x = a.unsafe_get(i)
        let y = b.unsafe_get(i)
        out.unsafe_set(i, x < y || x == y)
      }
    CmpVerb::Gt =>
      for i in 0..<n {
        out.unsafe_set(i, b.unsafe_get(i) < a.unsafe_get(i))
      }
    CmpVerb::Ge =>
      for i in 0..<n {
        let x = a.unsafe_get(i)
        let y = b.unsafe_get(i)
        out.unsafe_set(i, y < x || x == y)
      }
  }
}
