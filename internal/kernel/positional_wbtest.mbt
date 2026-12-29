// Whitebox coverage pins for the positional, conditional and rolling kernel
// arms: typed shift cells, null-condition paths across branch dtypes, null
// branch cells, and the sliding integer rolling window.

///|
test "shift reads bool, decimal and nested cells with a null fill" {
  let bools = @series.Series::from_bool_options("b", [
    Some(true),
    None,
    Some(false),
  ])
  assert_eq(
    eval_positional(@ir.PositionalOp::Shift(1, @types.Scalar::Null), bools).to_scalars(),
    [@types.Scalar::Null, @types.Scalar::Bool(true), @types.Scalar::Null],
  )
  let decs = @series.Series::from_decimals("d", [
    Some(@types.Dec128::of_int64(5L)),
    None,
    Some(@types.Dec128::of_int64(7L)),
  ])
  let shifted = eval_positional(
    @ir.PositionalOp::Shift(1, @types.Scalar::Null),
    decs,
  ).to_scalars()
  assert_true(shifted[0] is @types.Scalar::Null)
  assert_true(
    shifted[1] is @types.Scalar::Decimal(v) &&
    v.equal(@types.Dec128::of_int64(5L)),
  )
  assert_true(shifted[2] is @types.Scalar::Null)
  let nested = @series.Series::from_scalars(
    "l",
    [
      @types.Scalar::List(@types.ListValue::ListValue([@types.Scalar::Int(1L)])),
      @types.Scalar::Null,
    ],
    dtype=@types.DataType::List(@types.DataType::Int),
  )
  assert_eq(
    eval_positional(@ir.PositionalOp::Shift(1, @types.Scalar::Null), nested).to_scalars(),
    [
      @types.Scalar::Null,
      @types.Scalar::List(@types.ListValue::ListValue([@types.Scalar::Int(1L)])),
    ],
  )
}

///|
test "ternary null conditions and null branches across branch dtypes" {
  let c = @series.Series::from_bool_options("c", [Some(true), Some(false), None])
  let floats = @series.Series::from_float_options("f", [
    Some(1.5),
    None,
    Some(2.5),
  ])
  let ints = @series.Series::from_int_options("i", [
    Some(3L),
    Some(4L),
    Some(5L),
  ])
  assert_eq(eval_ternary(c, floats, ints).to_scalars(), [
    @types.Scalar::Float(1.5),
    @types.Scalar::Float(4.0),
    @types.Scalar::Null,
  ])
  assert_eq(eval_ternary(c, ints, floats).to_scalars(), [
    @types.Scalar::Float(3.0),
    @types.Scalar::Null,
    @types.Scalar::Null,
  ])
  let more_floats = @series.Series::from_float_options("g", [
    Some(4.0),
    Some(5.0),
    Some(6.0),
  ])
  assert_eq(eval_ternary(c, floats, more_floats).to_scalars(), [
    @types.Scalar::Float(1.5),
    @types.Scalar::Float(5.0),
    @types.Scalar::Null,
  ])
  let bools = @series.Series::from_bool_options("b", [
    Some(true),
    Some(true),
    Some(false),
  ])
  assert_eq(eval_ternary(c, bools, bools).to_scalars(), [
    @types.Scalar::Bool(true),
    @types.Scalar::Bool(true),
    @types.Scalar::Null,
  ])
  let cond = @series.Series::from_bools("c", [false])
  let then_d = @series.Series::from_decimals("t", [
    Some(@types.Dec128::of_int64(1L)),
  ])
  let else_d = @series.Series::from_decimals("e", [None])
  assert_eq(eval_ternary(cond, then_d, else_d).to_scalars(), [
    @types.Scalar::Null,
  ])
}

///|
test "rolling integer sum slides over nulls and centred windows" {
  let s = @series.Series::from_int_options("v", [
    Some(1L),
    None,
    Some(3L),
    Some(4L),
  ])
  let trailing = eval_positional(
    @ir.PositionalOp::Rolling(@ir.RollStat::Sum, 2, Some(1), false),
    s,
  )
  assert_eq(trailing.to_scalars(), [
    @types.Scalar::Int(1L),
    @types.Scalar::Int(1L),
    @types.Scalar::Int(3L),
    @types.Scalar::Int(7L),
  ])
  let centered = eval_positional(
    @ir.PositionalOp::Rolling(@ir.RollStat::Sum, 3, Some(2), true),
    s,
  )
  assert_eq(centered.to_scalars(), [
    @types.Scalar::Null,
    @types.Scalar::Int(4L),
    @types.Scalar::Int(7L),
    @types.Scalar::Int(7L),
  ])
  let wrap = @series.Series::from_ints("w", [9_223_372_036_854_775_807L, 1L])
  let wrapped = eval_positional(
    @ir.PositionalOp::Rolling(@ir.RollStat::Sum, 2, None, false),
    wrap,
  )
  assert_eq(wrapped.to_scalars(), [
    @types.Scalar::Null,
    @types.Scalar::Int(-9_223_372_036_854_775_808L),
  ])
}

///|
test "ewm_reader reads Int and Float buffers directly" {
  let ints : Array[Int64] = [2L, -3L]
  let floats : Array[Double] = [1.5, 2.5]
  let read_i = ewm_reader(@column.ColumnData::I64(ints.exact_view()))
  assert_eq(read_i(0), 2.0)
  assert_eq(read_i(1), -3.0)
  let read_f = ewm_reader(@column.ColumnData::F64(floats.exact_view()))
  assert_eq(read_f(0), 1.5)
  assert_eq(read_f(1), 2.5)
  // The unreachable non-numeric arm reads zero rather than aborting.
  let bools : Array[Bool] = [true]
  let read_b = ewm_reader(@column.ColumnData::Bool(bools.exact_view()))
  assert_eq(read_b(0), 0.0)
}
