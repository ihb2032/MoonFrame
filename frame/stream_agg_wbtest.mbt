///|
/// The empty-cursor arm of the streaming aggregation runner: a cursor that
/// yields no batch at all takes the whole-frame path over the same 0×0
/// assembled frame the blocking span drains to, so the first error matches.
test "run_stream_agg on an empty cursor mirrors the blocking path" {
  let cursor = @scan.BatchCursor::cursor(() => None)
  let keys = [@expr.col("k")]
  let exprs = [@expr.col("v").count().with_alias("c")]
  let got = Ok(run_stream_agg(cursor, Explicit(keys, exprs))) catch {
    e => Err(e)
  }
  let expected = Ok(DataFrame::from_parts([], 0).group_by(keys).agg(exprs)) catch {
    e => Err(e)
  }
  assert_eq(got, expected)
}

///|
test "plan_stream_aggs plans derived leaves and compound residuals" {
  let exprs = [
    @expr.col("k").count().with_alias("bare"),
    (@expr.col("v") + @expr.lit_int(1)).sum().with_alias("derived"),
    (@expr.col("v").sum() + @expr.col("v").min()).with_alias("compound"),
  ]
  let plan = match plan_stream_aggs(exprs) {
    Some(plan) => plan
    None => fail("expected a streaming plan")
  }
  assert_eq(plan.leaves.length(), 4)
  assert_eq(plan.outputs.length(), 3)
  assert_true(plan.outputs[0].residual is None)
  assert_eq(plan.outputs[0].leaves, [0])
  assert_true(plan.outputs[1].residual is None)
  assert_eq(plan.outputs[1].leaves, [1])
  assert_true(plan.outputs[1].out_name == "derived")
  assert_true(plan.outputs[2].residual is Some(_))
  assert_eq(plan.outputs[2].leaves, [2, 3])
  assert_true(plan.leaves[0].source is Bare("k"))
  assert_true(plan.leaves[1].source is Derived(_))
  assert_true(plan.leaves[2].source is Bare("v"))
}

///|
test "plan_stream_aggs declines shapes outside the streaming envelope" {
  assert_true(plan_stream_aggs([@expr.lit_int(5).sum()]) is None)
  assert_true(
    plan_stream_aggs([@expr.col("v").cast(@types.DataType::Float).sum()])
    is None,
  )
  assert_true(plan_stream_aggs([@expr.col("v") + @expr.col("v").sum()]) is None)
  assert_true(plan_stream_aggs([@expr.lit_int(5)]) is None)
  assert_true(
    plan_stream_aggs([@expr.col("v").sum().cast(@types.DataType::Float)])
    is None,
  )
  assert_true(
    plan_stream_aggs([
      @expr.col("v").sum() + @expr.col("v").cast(@types.DataType::Float).sum(),
    ])
    is None,
  )
  // An aliased derived operand still plans as one derived leaf.
  let plan = match plan_stream_aggs([@expr.col("v").with_alias("x").sum()]) {
    Some(plan) => plan
    None => fail("expected the aliased operand to stream")
  }
  assert_eq(plan.leaves.length(), 1)
  assert_true(plan.leaves[0].source is Derived(_))
}

///|
test "init_stream_runner streams derived operands and compound outputs" {
  let df = DataFrame::DataFrame([
    @series.Series::from_strings("k", ["a", "b", "a", "b", "a"]),
    @series.Series::from_ints("v", [1L, 2L, 3L, 4L, 5L]),
  ])
  let keys = [@expr.col("k")]
  let exprs = [
    (@expr.col("v") + @expr.lit_int(1)).sum().with_alias("s"),
    (@expr.col("v").max() - @expr.col("v").min()).with_alias("span"),
  ]
  let runner = match init_stream_runner(df, Explicit(keys, exprs)) {
    Some(runner) => runner
    None => fail("expected the derived aggregation to stream")
  }
  assert_eq(runner.finish(), df.group_by(keys).agg(exprs))
}

///|
test "init_stream_runner streams distinct, arg, and mode reductions" {
  let df = DataFrame::DataFrame([
    @series.Series::from_strings("k", ["a", "b", "a", "b", "a"]),
    @series.Series::from_ints("v", [1L, 2L, 3L, 2L, 1L]),
  ])
  let keys = [@expr.col("k")]
  let exprs = [
    @expr.col("v").n_unique().with_alias("nu"),
    @expr.col("v").arg_min().with_alias("lo"),
    @expr.col("v").arg_max().with_alias("hi"),
    @expr.col("v").mode().with_alias("md"),
  ]
  let runner = match init_stream_runner(df, Explicit(keys, exprs)) {
    Some(runner) => runner
    None => fail("expected the distinct/arg/mode aggregations to stream")
  }
  assert_eq(runner.finish(), df.group_by(keys).agg(exprs))
}

///|
test "init_stream_runner streams median and quantile reductions" {
  let df = DataFrame::DataFrame([
    @series.Series::from_strings("k", ["a", "b", "a", "b", "a"]),
    @series.Series::from_ints("v", [1L, 2L, 3L, 2L, 1L]),
  ])
  let keys = [@expr.col("k")]
  let exprs = [
    @expr.col("v").median().with_alias("med"),
    @expr.col("v")
    .quantile(0.25, interpolation=@series.QuantileInterpolation::Linear)
    .with_alias("q"),
  ]
  let runner = match init_stream_runner(df, Explicit(keys, exprs)) {
    Some(runner) => runner
    None => fail("expected the order-statistic aggregations to stream")
  }
  assert_eq(runner.finish(), df.group_by(keys).agg(exprs))
}

///|
test "init_stream_runner streams AggregateAll len across batches" {
  let full = DataFrame::DataFrame([
    @series.Series::from_strings("k", ["a", "b", "a", "b", "a", "b", "c"]),
    @series.Series::from_ints("v", [1L, 2L, 3L, 4L, 5L, 6L, 7L]),
  ])
  let keys = [@expr.col("k")]
  let runner = match
    init_stream_runner(full.slice(0, length=5), All(keys, LazyAggAll::Len)) {
    Some(runner) => runner
    None => fail("expected the row-count aggregation to stream")
  }
  runner.feed(full.slice(5, length=2))
  assert_eq(runner.finish(), full.group_by(keys).len())
}
