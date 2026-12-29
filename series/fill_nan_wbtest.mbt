// Whitebox pins for `Series::fill_nan_cells`: the typed fill replaces
// present Float and Decimal NaN cells with the value, leaves nulls and finite
// cells alone, canonicalises a now all-valid column to Numeric, and returns
// other dtypes verbatim.

///|
test "fill_nan_cells replaces present NaN cells in Float and Decimal columns" {
  let nan = @double.not_a_number
  let floats = Series::from_float_options("f", [
    Some(nan),
    None,
    Some(1.5),
    Some(-0.0),
  ])
  let filled = floats.fill_nan_cells(2.5)
  assert_eq(filled.name(), "f")
  assert_eq(filled.dtype(), @types.DataType::Float)
  assert_eq(filled.to_scalars(), [
    @types.Scalar::Float(2.5),
    @types.Scalar::Null,
    @types.Scalar::Float(1.5),
    @types.Scalar::Float(-0.0),
  ])
  assert_eq(filled.storage_kind(), @column.StorageKind::Builtin)
  // A column that becomes all-valid after the fill converges onto Numeric.
  let valid_only = Series::from_floats("f", [nan, 1.0])
  let all_valid = valid_only.fill_nan_cells(3.0)
  assert_eq(all_valid.to_scalars(), [
    @types.Scalar::Float(3.0),
    @types.Scalar::Float(1.0),
  ])
  assert_eq(all_valid.storage_kind(), @column.StorageKind::Numeric)
  let decs = Series::from_decimals("d", [
    Some(@types.Dec128::nan()),
    None,
    Some(@types.Dec128::of_int64_scale(15L, scale=1)),
  ])
  let dec_filled = decs.fill_nan_cells(1.25)
  assert_eq(dec_filled.to_scalars(), [
    @types.Scalar::Decimal(@types.Dec128::from_double(1.25)),
    @types.Scalar::Null,
    @types.Scalar::Decimal(@types.Dec128::of_int64_scale(15L, scale=1)),
  ])
}

///|
test "fill_nan_cells returns every non-floating column verbatim" {
  let ints = Series::from_ints("i", [1L, 2L])
  let filled = ints.fill_nan_cells(0.0)
  assert_eq(filled.to_scalars(), [
    @types.Scalar::Int(1L),
    @types.Scalar::Int(2L),
  ])
  assert_eq(filled.storage_kind(), ints.storage_kind())
  let strings = Series::from_strings("s", ["a", "b"])
  let s_filled = strings.fill_nan_cells(0.0)
  assert_eq(s_filled.to_scalars(), [
    @types.Scalar::String("a"),
    @types.Scalar::String("b"),
  ])
}
