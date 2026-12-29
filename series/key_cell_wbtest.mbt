///|
test "key_cell normalises each Scalar variant" {
  // Direct pins for the single-cell spelling `mode`'s windowed reduction
  // rides — the column path (key_cells) reads the buffer, so these arms
  // need their own witness.
  assert_true(key_cell(@types.Scalar::Int(5L)) == KInt(5L))
  assert_true(key_cell(@types.Scalar::Float(-0.0)) == KFloat(0.0))
  assert_true(key_cell(@types.Scalar::Float(@double.not_a_number)) == KNaN)
  assert_true(key_cell(@types.Scalar::Bool(true)) == KBool(true))
  assert_true(key_cell(@types.Scalar::String("x")) == KStr("x"))
  assert_true(key_cell(@types.Scalar::Date(11016L)) == KInt(11016L))
  assert_true(key_cell(@types.Scalar::Timestamp(1L)) == KInt(1L))
  let dec_key = key_cell(
    @types.Scalar::Decimal(@types.Dec128::of_int64_scale(25L, scale=2)),
  )
  assert_true(dec_key == KDec("0.25"))
  // Both zero signs share one key; a decimal NaN joins the one bucket.
  let p0 = @types.Dec128::zero()
  let n0 = @types.Dec128::zero(neg=true)
  assert_true(key_cell(@types.Scalar::Decimal(p0)) == KDec("0"))
  assert_true(key_cell(@types.Scalar::Decimal(n0)) == KDec("0"))
  assert_true(key_cell(@types.Scalar::Decimal(@types.Dec128::nan())) == KNaN)
  assert_true(key_cell(@types.Scalar::Null) == KNull)
}

///|
test "a Duration cell keys by its raw microsecond span" {
  assert_true(key_cell(@types.Scalar::Duration(61L)) == KInt(61L))
}

///|
test "key_cells keys a decimal buffer and KeyCell::is_null spots the null bucket" {
  let s = Series::from_decimals("d", [
    Some(@types.Dec128::of_int64_scale(150L, scale=2)),
    Some(@types.Dec128::nan()),
    None,
  ])
  let keys = s.key_cells()
  assert_true(keys[0] == KDec("1.5"))
  assert_true(keys[1] == KNaN)
  assert_true(keys[2] == KNull)
  assert_true(KNull.is_null())
  assert_false(KInt(1).is_null())
}

///|
test "key_cells keys a Bool buffer with nulls" {
  let s = Series::from_bool_options("b", [Some(true), None, Some(false)])
  let keys = s.key_cells()
  assert_true(keys[0] == KBool(true))
  assert_true(keys[1] == KNull)
  assert_true(keys[2] == KBool(false))
}
