// The coalesce gate's own battery: `Series::coalesce_columns` is a hidden
// engine seam, so the mismatch its dtype gate refuses compiles inside the
// package rather than beside it. The equal-dtype path is the join's, pinned
// by the join blackbox suite.

///|
test "coalesce_columns refuses a fill of another dtype" {
  // The merge reads `fill`'s raw I64 cells through `base`'s buffer, so a
  // dtype mismatch would re-type them silently — a decimal fill even
  // discards its scale. The gate makes the caller's precondition a checked
  // one.
  let base = Series::from_decimals("k", [
    Some(@types.Dec128::of_int64_scale(5L, scale=2)),
    None,
  ])
  let same_dtype = Series::from_decimals("f", [
    Some(@types.Dec128::of_int64_scale(500L, scale=3)),
    None,
  ])
  let filled = Ok(base.coalesce_columns(same_dtype, "k")) catch { e => Err(e) }
  assert_true(filled is Ok(_))
  let wrong_variant = Series::from_ints("f", [1, 2])
  let retyped = Ok(base.coalesce_columns(wrong_variant, "k")) catch {
    e => Err(e)
  }
  assert_true(retyped is Err(@types.DataError::TypeMismatch(_)))
  // The equal-dtype merge itself is unchanged.
  let fill = Series::from_decimals("f", [
    Some(@types.Dec128::of_int64_scale(500L, scale=2)),
    Some(@types.Dec128::of_int64_scale(7L, scale=2)),
  ])
  let merged = base.coalesce_columns(fill, "k")
  assert_eq(merged.to_scalars(), [
    @types.Scalar::Decimal(@types.Dec128::of_int64_scale(5L, scale=2)),
    @types.Scalar::Decimal(@types.Dec128::of_int64_scale(7L, scale=2)),
  ])
}

///|
test "coalesce_columns refuses a fill shorter than the column" {
  // The equal-length half of the contract, checked like the dtype half: a
  // shorter fill would index past its own cells. Public API (the join
  // assembly) builds equal-length sides, so the branch lives here.
  let base = Series::from_int_options("k", [Some(1), None, Some(3)])
  let short = Series::from_ints("k", [9])
  assert_true(
    (Ok(base.coalesce_columns(short, "k")) catch { e => Err(e) })
    is Err(@types.DataError::LengthMismatch(_, _)),
  )
}

///|
test "coalesce_columns refuses mismatched physical buffers" {
  let raw : Array[Int64] = [1L, 2L]
  let base = Series::from_builtin(
    "k",
    @column.BuiltinColumn::from_raw_i64_with_dtype(
      @types.DataType::Float,
      raw.exact_view(),
      @buffer.Bitmap::all_valid(2),
    ),
  )
  let fill = Series::from_floats("k", [1.0, 2.0])
  let refused = Ok(ignore(base.coalesce_columns(fill, "k"))) catch {
    e => Err(e)
  }
  assert_true(refused is Err(@types.DataError::InvalidOperation(_)))
}

///|
test "mask_true_indices keeps true valid slots only" {
  let mask = Series::from_bool_options("m", [
    Some(true),
    None,
    Some(false),
    Some(true),
  ])
  assert_eq(mask.mask_true_indices(), Some([0, 3]))
  let all_true = Series::from_bools("m", [true, true])
  assert_eq(all_true.mask_true_indices(), Some([0, 1]))
  let all_null = Series::from_bool_options("m", [None, None])
  assert_eq(all_null.mask_true_indices(), Some([]))
}

///|
test "gather_series_opt uses the -1 sentinel for unmatched rows" {
  let builtin = Series::from_int_options("x", [Some(1), None, Some(3)])
  let gathered = builtin.gather_series_opt(
    FixedArray::from_array([2, -1, 1, 0, 99]),
    "y",
  )
  assert_eq(gathered.name(), "y")
  assert_eq(gathered.to_scalars(), [
    @types.Scalar::Int(3),
    @types.Scalar::Null,
    @types.Scalar::Null,
    @types.Scalar::Int(1),
    @types.Scalar::Null,
  ])
  let numeric = Series::from_ints("x", [10, 20])
  let matched = numeric.gather_series_opt(FixedArray::from_array([1, 0]), "y")
  assert_eq(matched.storage_kind(), @column.StorageKind::Numeric)
  assert_eq(matched.to_scalars(), [
    @types.Scalar::Int(20),
    @types.Scalar::Int(10),
  ])
  let unmatched = numeric.gather_series_opt(
    FixedArray::from_array([1, -1]),
    "y",
  )
  assert_eq(unmatched.storage_kind(), @column.StorageKind::Builtin)
  assert_eq(unmatched.to_scalars(), [
    @types.Scalar::Int(20),
    @types.Scalar::Null,
  ])
  let floats = Series::from_floats("x", [1.5, 2.5])
  let f_matched = floats.gather_series_opt(FixedArray::from_array([1, 0]), "y")
  assert_eq(f_matched.storage_kind(), @column.StorageKind::Numeric)
  assert_eq(f_matched.to_scalars(), [
    @types.Scalar::Float(2.5),
    @types.Scalar::Float(1.5),
  ])
}
