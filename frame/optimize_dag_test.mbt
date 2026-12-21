// Optimizer behaviour on DAG-shaped plans: a `LazyFrame` shared across both
// sides of a join is rewritten once per distinct node and stays shared, so
// the push-down passes apply to its subplans without expanding them.

///|
test "a shared subplan is optimized and stays shared" {
  let df = plan_sales_df()
  let base = LazyFrame::LazyFrame(df)
    .select([@expr.col("qty"), @expr.col("bonus"), @expr.col("region")])
    .filter(@expr.col("region").eq(@expr.lit_str("west")))
  let joined = base.join(base, JoinOptions::on([@expr.col("qty")]))
  let eager_base = df
    .select([@expr.col("qty"), @expr.col("bonus"), @expr.col("region")])
    .filter(@expr.col("region").eq(@expr.lit_str("west")))
  let eager = eager_base.join(eager_base, JoinOptions::on([@expr.col("qty")]))
  assert_eq(joined.collect(), eager)
  let optimized = joined.explain(optimized=true)
  assert_eq(
    optimized,
    "JOIN Inner on [col(qty)]\n" +
    "  SELECT [col(qty), col(bonus), col(region)]\n" +
    "    FILTER (col(region) == \"west\")\n" +
    "      SCAN [4×3]\n" +
    "  SELECT [col(qty), col(bonus), col(region)] (shared, rendered above)",
  )
  assert_true(optimized != joined.explain())
}

///|
test "a shared scan receives the union of its consumers' requirements" {
  let df = plan_sales_df()
  let base = LazyFrame::LazyFrame(df).filter(
    @expr.col("qty").gt(@expr.lit_int(0)),
  )
  let left = base.select([@expr.col("qty")])
  let right = base.select([@expr.col("qty"), @expr.col("region")])
  let joined = left.join(right, JoinOptions::on([@expr.col("qty")]))
  let eager_base = df.filter(@expr.col("qty").gt(@expr.lit_int(0)))
  let eager = eager_base
    .select([@expr.col("qty")])
    .join(
      eager_base.select([@expr.col("qty"), @expr.col("region")]),
      JoinOptions::on([@expr.col("qty")]),
    )
  assert_eq(joined.collect(), eager)
  assert_eq(joined.collect().check_invariants(), Ok(()))
}

///|
test "a shared scan with one whole-output consumer stays whole" {
  let df = plan_sales_df()
  let base = LazyFrame::LazyFrame(df).filter(
    @expr.col("qty").gt(@expr.lit_int(0)),
  )
  let joined = base
    .select([@expr.col("qty")])
    .join(base.head(2), JoinOptions::on([@expr.col("qty")]))
  let eager_base = df.filter(@expr.col("qty").gt(@expr.lit_int(0)))
  let eager = eager_base
    .select([@expr.col("qty")])
    .join(eager_base.head(2), JoinOptions::on([@expr.col("qty")]))
  assert_eq(joined.collect(), eager)
}

///|
test "a filter above a shared node keeps the shared node as a floor" {
  let df = plan_sales_df()
  let base = LazyFrame::LazyFrame(df).filter(
    @expr.col("qty").gt(@expr.lit_int(0)),
  )
  let top = base.filter(@expr.col("region").eq(@expr.lit_str("west")))
  let joined = top.join(base, JoinOptions::on([@expr.col("qty")]))
  let eager_base = df.filter(@expr.col("qty").gt(@expr.lit_int(0)))
  let eager = eager_base
    .filter(@expr.col("region").eq(@expr.lit_str("west")))
    .join(eager_base, JoinOptions::on([@expr.col("qty")]))
  assert_eq(joined.collect(), eager)
}

///|
test "a window above a shared node keeps the shared node as a floor" {
  let df = plan_sales_df()
  let base = LazyFrame::LazyFrame(df).filter(
    @expr.col("qty").gt(@expr.lit_int(0)),
  )
  let joined = base.head(2).join(base, JoinOptions::on([@expr.col("qty")]))
  let eager_base = df.filter(@expr.col("qty").gt(@expr.lit_int(0)))
  let eager = eager_base
    .head(2)
    .join(eager_base, JoinOptions::on([@expr.col("qty")]))
  assert_eq(joined.collect(), eager)
}

///|
test "identical consumer requirements on a shared scan do not re-visit it" {
  let df = plan_sales_df()
  let base = LazyFrame::LazyFrame(df).filter(
    @expr.col("qty").gt(@expr.lit_int(0)),
  )
  let left = base.select([@expr.col("qty")])
  let right = base.select([@expr.col("qty")])
  let joined = left.join(right, JoinOptions::on([@expr.col("qty")]))
  let eager_base = df.filter(@expr.col("qty").gt(@expr.lit_int(0)))
  let eager = eager_base
    .select([@expr.col("qty")])
    .join(
      eager_base.select([@expr.col("qty")]),
      JoinOptions::on([@expr.col("qty")]),
    )
  assert_eq(joined.collect(), eager)
}
