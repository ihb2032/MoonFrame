// Whitebox coverage pins for the target-dispatched pair kernels: every
// operation and comparison verb on odd lengths (pair loop plus scalar tail)
// and the scalar mixed-operand helpers.

///|
test "int pair helper covers every op and an odd tail" {
  let a : Array[Int64] = [8L, -6L, 5L, 9L, 10L]
  let b : Array[Int64] = [2L, 4L, -1L, 3L, -5L]
  let av = a.exact_view()
  let bv = b.exact_view()
  let out = Array::make(5, 0L)
  fast_int_pair_into(FastIntArith::Add, av, bv, out)
  assert_eq(out, [10L, -2L, 4L, 12L, 5L])
  fast_int_pair_into(FastIntArith::Sub, av, bv, out)
  assert_eq(out, [6L, -10L, 6L, 6L, 15L])
  fast_int_pair_into(FastIntArith::Mul, av, bv, out)
  assert_eq(out, [16L, -24L, -5L, 27L, -50L])
}

///|
test "float pair helper covers every op and an odd tail" {
  let a : Array[Double] = [8.0, -6.0, 5.0, 9.0, 10.0]
  let b : Array[Double] = [2.0, 4.0, -1.0, 3.0, -5.0]
  let av = a.exact_view()
  let bv = b.exact_view()
  let out = Array::make(5, 0.0)
  fast_float_pair_into(FastFloatArith::Add, av, bv, out)
  assert_eq(out, [10.0, -2.0, 4.0, 12.0, 5.0])
  fast_float_pair_into(FastFloatArith::Sub, av, bv, out)
  assert_eq(out, [6.0, -10.0, 6.0, 6.0, 15.0])
  fast_float_pair_into(FastFloatArith::Mul, av, bv, out)
  assert_eq(out, [16.0, -24.0, -5.0, 27.0, -50.0])
  fast_float_pair_into(FastFloatArith::Div, av, bv, out)
  assert_eq(out, [4.0, -1.5, -5.0, 3.0, -2.0])
}

///|
test "int comparison helper covers every verb and an odd tail" {
  let a : Array[Int64] = [1L, 2L, 3L, 4L, 5L]
  let b : Array[Int64] = [2L, 2L, 3L, 5L, 4L]
  let av = a.exact_view()
  let bv = b.exact_view()
  let out = Array::make(5, false)
  fast_i64_cmp_into(CmpVerb::Eq, av, bv, out)
  assert_eq(out, [false, true, true, false, false])
  fast_i64_cmp_into(CmpVerb::Ne, av, bv, out)
  assert_eq(out, [true, false, false, true, true])
  fast_i64_cmp_into(CmpVerb::Lt, av, bv, out)
  assert_eq(out, [true, false, false, true, false])
  fast_i64_cmp_into(CmpVerb::Le, av, bv, out)
  assert_eq(out, [true, true, true, true, false])
  fast_i64_cmp_into(CmpVerb::Gt, av, bv, out)
  assert_eq(out, [false, false, false, false, true])
  fast_i64_cmp_into(CmpVerb::Ge, av, bv, out)
  assert_eq(out, [false, true, true, false, true])
}

///|
test "float comparison helper covers every verb, NaN and an odd tail" {
  let a : Array[Double] = [1.0, 2.0, 3.0, 4.0, 5.0]
  let b : Array[Double] = [2.0, 2.0, 3.0, 5.0, 4.0]
  let av = a.exact_view()
  let bv = b.exact_view()
  let out = Array::make(5, false)
  fast_f64_cmp_into(CmpVerb::Eq, av, bv, out)
  assert_eq(out, [false, true, true, false, false])
  fast_f64_cmp_into(CmpVerb::Ne, av, bv, out)
  assert_eq(out, [true, false, false, true, true])
  fast_f64_cmp_into(CmpVerb::Lt, av, bv, out)
  assert_eq(out, [true, false, false, true, false])
  fast_f64_cmp_into(CmpVerb::Le, av, bv, out)
  assert_eq(out, [true, true, true, true, false])
  fast_f64_cmp_into(CmpVerb::Gt, av, bv, out)
  assert_eq(out, [false, false, false, false, true])
  fast_f64_cmp_into(CmpVerb::Ge, av, bv, out)
  assert_eq(out, [false, true, true, false, true])
  let nan : Array[Double] = [1.0, 0.0 / 0.0, -0.0]
  let cmp : Array[Double] = [1.0, 1.0, 0.0]
  let nv = nan.exact_view()
  let cv = cmp.exact_view()
  let three = Array::make(3, false)
  fast_f64_cmp_into(CmpVerb::Eq, nv, cv, three)
  assert_eq(three, [true, false, true])
  fast_f64_cmp_into(CmpVerb::Ne, nv, cv, three)
  assert_eq(three, [false, true, false])
  fast_f64_cmp_into(CmpVerb::Le, nv, cv, three)
  assert_eq(three, [true, false, true])
  fast_f64_cmp_into(CmpVerb::Ge, nv, cv, three)
  assert_eq(three, [true, false, true])
  fast_f64_cmp_into(CmpVerb::Lt, nv, cv, three)
  assert_eq(three, [false, false, false])
  fast_f64_cmp_into(CmpVerb::Gt, nv, cv, three)
  assert_eq(three, [false, false, false])
}

///|
test "mixed scalar helpers cover every op" {
  let i : Array[Int64] = [8L, -6L, 5L, 9L, 10L]
  let f : Array[Double] = [2.0, 4.0, -1.0, 3.0, -5.0]
  let iv = i.exact_view()
  let fv = f.exact_view()
  let out = Array::make(5, 0.0)
  int_float_arith_into(FastFloatArith::Add, iv, fv, out)
  assert_eq(out, [10.0, -2.0, 4.0, 12.0, 5.0])
  int_float_arith_into(FastFloatArith::Sub, iv, fv, out)
  assert_eq(out, [6.0, -10.0, 6.0, 6.0, 15.0])
  int_float_arith_into(FastFloatArith::Mul, iv, fv, out)
  assert_eq(out, [16.0, -24.0, -5.0, 27.0, -50.0])
  int_float_arith_into(FastFloatArith::Div, iv, fv, out)
  assert_eq(out, [4.0, -1.5, -5.0, 3.0, -2.0])
  float_int_arith_into(FastFloatArith::Add, fv, iv, out)
  assert_eq(out, [10.0, -2.0, 4.0, 12.0, 5.0])
  float_int_arith_into(FastFloatArith::Sub, fv, iv, out)
  assert_eq(out, [-6.0, 10.0, -6.0, -6.0, -15.0])
  float_int_arith_into(FastFloatArith::Mul, fv, iv, out)
  assert_eq(out, [16.0, -24.0, -5.0, 27.0, -50.0])
  float_int_arith_into(FastFloatArith::Div, fv, iv, out)
  assert_eq(out, [0.25, -0.6666666666666666, -0.2, 0.3333333333333333, -0.5])
}
