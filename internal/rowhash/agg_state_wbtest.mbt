///|
test "stream_aggregate covers decimal extrema and numeric fallbacks" {
  let keys = @series.Series::from_ints("k", [1L, 1L, 1L, 2L, 2L, 2L])
  let table = RowTable::build([keys], 6)
  let decs = @series.Series::from_decimals("d", [
    Some(dec_of("2.0")),
    Some(@types.Dec128::nan()),
    Some(dec_of("1.0")),
    Some(dec_of("3")),
    None,
    Some(dec_of("5")),
  ])
  let min_cells = stream_aggregate(decs, table, @series.ReduceOp::Min)
  let max_cells = stream_aggregate(decs, table, @series.ReduceOp::Max)
  assert_true(
    min_cells is Some(cells) &&
    cells.length() == 2 &&
    cells[0] is @types.Scalar::Decimal(a) &&
    a.equal(dec_of("1.0")) &&
    cells[1] is @types.Scalar::Decimal(b) &&
    b.equal(dec_of("3")),
  )
  assert_true(
    max_cells is Some(cells) &&
    cells.length() == 2 &&
    cells[0] is @types.Scalar::Decimal(a) &&
    a.equal(dec_of("2.0")) &&
    cells[1] is @types.Scalar::Decimal(b) &&
    b.equal(dec_of("5")),
  )
  // Non-numeric sum / mean / variance fall back to the per-group reducer.
  let dates = @series.Series::from_date_options("t", [
    Some(1L),
    None,
    Some(2L),
    Some(3L),
    Some(4L),
    Some(5L),
  ])
  assert_true(stream_aggregate(dates, table, @series.ReduceOp::Sum) is None)
  assert_true(stream_aggregate(dates, table, @series.ReduceOp::Mean) is None)
  assert_true(stream_aggregate(dates, table, @series.ReduceOp::Var) is None)
  assert_true(stream_aggregate(dates, table, @series.ReduceOp::Std) is None)
  // Nested columns and decimals fall back for mean / variance.
  let list_table = RowTable::build([list_keys()], 4)
  assert_true(
    stream_aggregate(list_keys(), list_table, @series.ReduceOp::Sum) is None,
  )
  assert_true(
    stream_aggregate(list_keys(), list_table, @series.ReduceOp::Mean) is None,
  )
  assert_true(
    stream_aggregate(list_keys(), list_table, @series.ReduceOp::Var) is None,
  )
  let struct_table = RowTable::build([struct_keys()], 4)
  assert_true(
    stream_aggregate(struct_keys(), struct_table, @series.ReduceOp::Sum) is None,
  )
  assert_true(
    stream_aggregate(struct_keys(), struct_table, @series.ReduceOp::Mean)
    is None,
  )
  assert_true(
    stream_aggregate(struct_keys(), struct_table, @series.ReduceOp::Var) is None,
  )
  let small = @series.Series::from_decimals("d", [Some(dec_of("1")), None])
  let small_table = RowTable::build(
    [@series.Series::from_ints("k", [1L, 2L])],
    2,
  )
  assert_true(
    stream_aggregate(small, small_table, @series.ReduceOp::Mean) is None,
  )
  assert_true(
    stream_aggregate(small, small_table, @series.ReduceOp::Var) is None,
  )
  let bools = @series.Series::from_bool_options("b", [Some(true), None])
  assert_true(
    stream_aggregate(bools, small_table, @series.ReduceOp::Mean) is None,
  )
  assert_true(
    stream_aggregate(bools, small_table, @series.ReduceOp::Var) is None,
  )
  let strs = @series.Series::from_string_options("s", [Some("a"), None])
  assert_true(
    stream_aggregate(strs, small_table, @series.ReduceOp::Mean) is None,
  )
  assert_true(
    stream_aggregate(strs, small_table, @series.ReduceOp::Var) is None,
  )
}

///|
test "stream_variance saturates finite overflow and skips non-numeric" {
  let fs = @series.Series::from_float_options("f", [
    Some(1.0e308),
    Some(-1.0e308),
  ])
  let table = RowTable::build([@series.Series::from_ints("k", [1L, 1L])], 2)
  let var_cells = stream_aggregate(fs, table, @series.ReduceOp::Var)
  let std_cells = stream_aggregate(fs, table, @series.ReduceOp::Std)
  assert_true(
    var_cells is Some(cells) &&
    cells.length() == 1 &&
    cells[0] is @types.Scalar::Float(v) &&
    v == @double.infinity,
  )
  assert_true(
    std_cells is Some(cells) &&
    cells.length() == 1 &&
    cells[0] is @types.Scalar::Float(v) &&
    v == @double.infinity,
  )
  let unsupported = @series.Series::from_scalars(
    "l",
    [@types.Scalar::Null, @types.Scalar::Null],
    dtype=list_dtype(),
  )
  assert_true(
    stream_aggregate(unsupported, table, @series.ReduceOp::Var) is None,
  )
}
