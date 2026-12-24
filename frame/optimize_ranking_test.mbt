// Blackbox battery for the ranking rewrite rule: a `Sort` followed by a
// non-negative `Head` becomes `TopK` / `BottomK` when the key list shares one
// direction and places nulls last. Equivalence is pinned against the eager
// chain; structural snapshots pin the rewritten and guarded plan shapes.

///|
test "ranking rewrite: descending sort plus head becomes TopK" {
  let df = plan_sales_df()
  let by = [(@expr.col("qty"), true, true)]
  let lf = LazyFrame::LazyFrame(df).sort(by).head(2)
  assert_eq(lf.collect(), df.sort(by).head(2))
  assert_eq(lf.explain(optimized=true), "TOP_K 2 [col(qty)]\n  SCAN [4×3]")
}

///|
test "ranking rewrite: ascending sort plus head becomes BottomK" {
  let df = plan_sales_df()
  let by = [(@expr.col("qty"), false, true)]
  let lf = LazyFrame::LazyFrame(df).sort(by).head(3)
  assert_eq(lf.collect(), df.sort(by).head(3))
  assert_eq(lf.explain(optimized=true), "BOTTOM_K 3 [col(qty)]\n  SCAN [4×3]")
}

///|
test "ranking rewrite: multi-key descending and saturation" {
  let df = plan_sales_df()
  let by = [(@expr.col("qty"), true, true), (@expr.col("region"), true, true)]
  for k in [0, 2, 99] {
    let lf = LazyFrame::LazyFrame(df).sort(by).head(k)
    assert_eq(lf.collect(), df.sort(by).head(k))
    assert_true(lf.explain(optimized=true).has_prefix("TOP_K \{k} ["))
  }
}

///|
test "ranking rewrite: guards keep the as-built window above sort" {
  let df = plan_sales_df()
  let mixed = [
    (@expr.col("qty"), true, true),
    (@expr.col("region"), false, true),
  ]
  let nulls_first = [(@expr.col("qty"), false, false)]
  let cases = [
    LazyFrame::LazyFrame(df).sort(mixed).head(2),
    LazyFrame::LazyFrame(df).sort(nulls_first).head(2),
    LazyFrame::LazyFrame(df).sort([(@expr.col("qty"), true, true)]).head(-1),
    LazyFrame::LazyFrame(df).sort([]).head(2),
    LazyFrame::LazyFrame(df).sort([(@expr.col("qty"), true, true)]).tail(2),
  ]
  for lf in cases {
    assert_eq(lf.explain(optimized=true), lf.explain())
  }
}

///|
test "ranking rewrite: nullable key keeps nulls last on both ends" {
  let df = plan_sales_df()
  let desc = [(@expr.col("bonus"), true, true)]
  let lf_desc = LazyFrame::LazyFrame(df).sort(desc).head(3)
  assert_eq(lf_desc.collect(), df.sort(desc).head(3))
  assert_eq(
    lf_desc.explain(optimized=true),
    "TOP_K 3 [col(bonus)]\n  SCAN [4×3]",
  )
  let asc = [(@expr.col("bonus"), false, true)]
  let lf_asc = LazyFrame::LazyFrame(df).sort(asc).head(3)
  assert_eq(lf_asc.collect(), df.sort(asc).head(3))
  assert_eq(
    lf_asc.explain(optimized=true),
    "BOTTOM_K 3 [col(bonus)]\n  SCAN [4×3]",
  )
}
