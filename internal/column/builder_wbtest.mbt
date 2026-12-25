///|
test "ColumnBuilder::new_i64 writes values and validity" {
  let b = ColumnBuilder::new_i64(@types.DataType::Int, 4)
  b.push_i64(10L, true)
  b.push_i64(999L, false)
  b.push_i64(-3L, true)
  b.push_i64(7L, true)
  let col = b.finish()
  assert_eq(col.dtype(), @types.DataType::Int)
  assert_eq(col.len(), 4)
  assert_eq(col.null_count(), 1)
  assert_eq(col.get(0), @types.Scalar::Int(10L))
  assert_eq(col.get(1), @types.Scalar::Null)
  assert_eq(col.get(2), @types.Scalar::Int(-3L))
  assert_eq(col.get(3), @types.Scalar::Int(7L))
  assert_eq(col.validity().is_null(1), true)
}

///|
test "ColumnBuilder::new_i64 carries a rider dtype and clamps negative len" {
  let b = ColumnBuilder::new_i64(@types.DataType::Date, 2)
  b.push_i64(3L, true)
  b.push_i64(0L, false)
  let col = b.finish()
  assert_eq(col.dtype(), @types.DataType::Date)
  assert_eq(col.get(0), @types.Scalar::Date(3L))
  assert_eq(col.get(1), @types.Scalar::Null)
  let empty = ColumnBuilder::new_i64(@types.DataType::Int, -5).finish()
  assert_eq(empty.len(), 0)
  assert_eq(empty.dtype(), @types.DataType::Int)
}

///|
test "ColumnBuilder::new_f64 writes values, null placeholder and empty len" {
  let b = ColumnBuilder::new_f64(3)
  b.push_f64(1.5, true)
  b.push_f64(9.0, false)
  b.push_f64(-2.5, true)
  let col = b.finish()
  assert_eq(col.dtype(), @types.DataType::Float)
  assert_eq(col.len(), 3)
  assert_eq(col.get(0), @types.Scalar::Float(1.5))
  assert_eq(col.get(1), @types.Scalar::Null)
  assert_eq(col.get(2), @types.Scalar::Float(-2.5))
  let empty = ColumnBuilder::new_f64(-1).finish()
  assert_eq(empty.len(), 0)
  assert_eq(empty.null_count(), 0)
}

///|
test "ColumnBuilder::new_bool writes values and nulls" {
  let b = ColumnBuilder::new_bool(3)
  b.push_bool(true, true)
  b.push_bool(true, false)
  b.push_bool(false, true)
  let col = b.finish()
  assert_eq(col.dtype(), @types.DataType::Bool)
  assert_eq(col.get(0), @types.Scalar::Bool(true))
  assert_eq(col.get(1), @types.Scalar::Null)
  assert_eq(col.get(2), @types.Scalar::Bool(false))
}

///|
test "ColumnBuilder::new_decimal writes values and nulls" {
  let b = ColumnBuilder::new_decimal(2)
  b.push_decimal(@types.Dec128::of_int64(42L), true)
  b.push_decimal(@types.Dec128::of_int64(9L), false)
  let col = b.finish()
  assert_eq(col.dtype(), @types.DataType::Decimal)
  assert_eq(col.get(0), @types.Scalar::Decimal(@types.Dec128::of_int64(42L)))
  assert_eq(col.get(1), @types.Scalar::Null)
}

///|
test "ColumnBuilder ignores wrong-type pushes and pushes past capacity" {
  let i64 = ColumnBuilder::new_i64(@types.DataType::Int, 2)
  i64.push_i64(1L, true)
  i64.push_f64(9.0, true)
  i64.push_bool(true, true)
  i64.push_decimal(@types.Dec128::of_int64(5L), true)
  i64.push_i64(2L, true)
  i64.push_i64(3L, true)
  let ci = i64.finish()
  assert_eq(ci.len(), 2)
  assert_eq(ci.get(0), @types.Scalar::Int(1L))
  assert_eq(ci.get(1), @types.Scalar::Int(2L))

  let f64 = ColumnBuilder::new_f64(1)
  f64.push_i64(7L, true)
  f64.push_f64(1.5, true)
  assert_eq(f64.finish().get(0), @types.Scalar::Float(1.5))

  let bools = ColumnBuilder::new_bool(1)
  bools.push_i64(7L, true)
  bools.push_bool(true, true)
  assert_eq(bools.finish().get(0), @types.Scalar::Bool(true))

  let decs = ColumnBuilder::new_decimal(1)
  decs.push_i64(7L, true)
  decs.push_decimal(@types.Dec128::of_int64(8L), true)
  assert_eq(
    decs.finish().get(0),
    @types.Scalar::Decimal(@types.Dec128::of_int64(8L)),
  )
}

///|
test "ColumnBuilder all-valid and under-pushed columns finish correctly" {
  let all_valid = ColumnBuilder::new_i64(@types.DataType::Int, 2)
  all_valid.push_i64(4L, true)
  all_valid.push_i64(5L, true)
  let cv = all_valid.finish()
  assert_eq(cv.null_count(), 0)
  assert_eq(cv.get(1), @types.Scalar::Int(5L))

  let partial = ColumnBuilder::new_i64(@types.DataType::Int, 3)
  partial.push_i64(4L, true)
  let cp = partial.finish()
  assert_eq(cp.len(), 3)
  assert_eq(cp.null_count(), 2)
  assert_eq(cp.get(0), @types.Scalar::Int(4L))
  assert_eq(cp.get(1), @types.Scalar::Null)
  assert_eq(cp.get(2), @types.Scalar::Null)
}

///|
test "raw ownership constructors adopt buffers and validity masks" {
  let ints : Array[Int64] = [1L, 0L, 3L]
  let int_valid = @buffer.Bitmap::from_options([Some(0), None, Some(0)])
  let ic = BuiltinColumn::from_raw_ints(ints.exact_view(), int_valid)
  assert_eq(ic.dtype(), @types.DataType::Int)
  assert_eq(ic.get(1), @types.Scalar::Null)
  assert_eq(ic.get(2), @types.Scalar::Int(3L))

  let floats : Array[Double] = [1.5, 0.0]
  let fc = BuiltinColumn::from_raw_floats(
    floats.exact_view(),
    @buffer.Bitmap::from_options([Some(0), None]),
  )
  assert_eq(fc.get(0), @types.Scalar::Float(1.5))
  assert_eq(fc.get(1), @types.Scalar::Null)

  let bools : Array[Bool] = [true, false]
  let bc = BuiltinColumn::from_raw_bools(
    bools.exact_view(),
    @buffer.Bitmap::from_options([Some(0), None]),
  )
  assert_eq(bc.get(0), @types.Scalar::Bool(true))
  assert_eq(bc.get(1), @types.Scalar::Null)

  let decs : Array[@types.Dec128] = [
    @types.Dec128::of_int64(4L),
    @types.Dec128::nan(),
  ]
  let dc = BuiltinColumn::from_raw_decs(
    decs.exact_view(),
    @buffer.Bitmap::from_options([Some(0), None]),
  )
  assert_eq(dc.get(0), @types.Scalar::Decimal(@types.Dec128::of_int64(4L)))
  assert_eq(dc.get(1), @types.Scalar::Null)

  let utf8 = @buffer.StringViewArray::from_strings(["a", "", "c"])
  let uc = BuiltinColumn::from_raw_utf8(
    utf8,
    @buffer.Bitmap::from_options([Some(0), None, Some(0)]),
  )
  assert_eq(uc.dtype(), @types.DataType::String)
  assert_eq(uc.get(0), @types.Scalar::String("a"))
  assert_eq(uc.get(1), @types.Scalar::Null)
  assert_eq(uc.get(2), @types.Scalar::String("c"))

  let days : Array[Int64] = [7L, 0L]
  let day_c = BuiltinColumn::from_raw_i64_with_dtype(
    @types.DataType::Date,
    days.exact_view(),
    @buffer.Bitmap::from_options([Some(0), None]),
  )
  assert_eq(day_c.dtype(), @types.DataType::Date)
  assert_eq(day_c.get(0), @types.Scalar::Date(7L))
  assert_eq(day_c.get(1), @types.Scalar::Null)
}
