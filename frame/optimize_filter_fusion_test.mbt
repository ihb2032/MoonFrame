// Blackbox battery for adjacent-filter fusion: row-stable filters clear of
// the value fence fuse into one ordered predicate list that evaluates each
// predicate only on the rows its predecessors kept — the same rows, the
// same evaluation order and the same first error as the separate stages —
// while the fences (value risk, row stability) keep stages apart.

///|
test "adjacent filters fuse into one ordered stage and collect equal" {
  let df = plan_sales_df()
  let qty_ok = @expr.col("qty").gt(@expr.lit_int(50))
  let west = @expr.col("region").eq(@expr.lit_str("west"))
  let plan = LazyFrame::LazyFrame(df).filter(qty_ok).filter(west)
  assert_eq(
    plan.explain(optimized=true),
    "FILTER (col(qty) > 50) AND (col(region) == \"west\")\n  SCAN [4×3]",
  )
  let out = plan.collect()
  assert_eq(out, df.filter(qty_ok).filter(west))
  assert_eq(out.check_invariants(), Ok(()))
  // The as-built plan still shows both filter stages.
  assert_eq(
    plan.explain(),
    "FILTER (col(region) == \"west\")\n" +
    "  FILTER (col(qty) > 50)\n" +
    "    SCAN [4×3]",
  )
}

///|
test "three stacked filters append to one predicate list in order" {
  let df = plan_sales_df()
  let qty_ok = @expr.col("qty").gt(@expr.lit_int(50))
  let west = @expr.col("region").eq(@expr.lit_str("west"))
  let has_bonus = @expr.col("bonus").is_not_null()
  let plan = LazyFrame::LazyFrame(df)
    .filter(qty_ok)
    .filter(west)
    .filter(has_bonus)
  assert_eq(
    plan.explain(optimized=true),
    "FILTER (col(qty) > 50) AND (col(region) == \"west\") AND col(bonus).is_not_null()\n" +
    "  SCAN [4×3]",
  )
  assert_eq(plan.collect(), df.filter(qty_ok).filter(west).filter(has_bonus))
}

///|
test "fused filters cross a select and narrow in place" {
  let df = plan_sales_df()
  let projection = [@expr.col("qty"), @expr.col("region")]
  let qty_ok = @expr.col("qty").gt(@expr.lit_int(50))
  let west = @expr.col("region").eq(@expr.lit_str("west"))
  let plan = LazyFrame::LazyFrame(df)
    .select(projection)
    .filter(qty_ok)
    .filter(west)
  assert_eq(
    plan.explain(optimized=true),
    "SELECT [col(qty), col(region)]\n" +
    "  FILTER (col(qty) > 50) AND (col(region) == \"west\")\n" +
    "    SELECT [col(qty), col(region)]\n" +
    "      SCAN [4×3]",
  )
  assert_eq(plan.collect(), df.select(projection).filter(qty_ok).filter(west))
}

///|
test "a fused filter keeps every row when both predicates keep every row" {
  let df = plan_sales_df()
  let positive = @expr.col("qty").gt(@expr.lit_int(0))
  let below_limit = @expr.col("qty").lt(@expr.lit_int(1000))
  let plan = LazyFrame::LazyFrame(df).filter(positive).filter(below_limit)
  assert_eq(
    plan.explain(optimized=true),
    "FILTER (col(qty) > 0) AND (col(qty) < 1000)\n  SCAN [4×3]",
  )
  assert_eq(plan.collect(), df.filter(positive).filter(below_limit))
}

///|
test "fused filters keep evaluation order and the first error" {
  let df = plan_sales_df()
  let first_missing = @expr.col("ghost_a").gt(@expr.lit_int(1))
  let second_missing = @expr.col("ghost_b").gt(@expr.lit_int(1))
  let plan = LazyFrame::LazyFrame(df)
    .filter(first_missing)
    .filter(second_missing)
  assert_eq(
    plan.explain(optimized=true),
    "FILTER (col(ghost_a) > 1) AND (col(ghost_b) > 1)\n  SCAN [4×3]",
  )
  assert_eq(
    Ok(plan.collect()) catch {
      e => Err(e)
    },
    Ok(df.filter(first_missing).filter(second_missing)) catch {
      e => Err(e)
    },
  )
  assert_eq(
    Ok(plan.collect()) catch {
      e => Err(e)
    },
    Err(@types.DataError::ColumnNotFound("ghost_a")),
  )
}

///|
test "fused filters type-check each predicate in list order, even on no rows" {
  let df = plan_sales_df()
  let qty_ok = @expr.col("qty").gt(@expr.lit_int(50))
  let non_bool = @expr.col("qty")
  let plan = LazyFrame::LazyFrame(df).filter(qty_ok).filter(non_bool)
  assert_eq(
    plan.explain(optimized=true),
    "FILTER (col(qty) > 50) AND col(qty)\n  SCAN [4×3]",
  )
  assert_eq(
    Ok(plan.collect()) catch {
      e => Err(e)
    },
    Ok(df.filter(qty_ok).filter(non_bool)) catch {
      e => Err(e)
    },
  )
  // Even when the first predicate drops every row, the second predicate is
  // still evaluated and its dtype error still surfaces.
  let drops_all = @expr.col("qty").gt(@expr.lit_int(1000))
  let empty_plan = LazyFrame::LazyFrame(df).filter(drops_all).filter(non_bool)
  assert_eq(
    Ok(empty_plan.collect()) catch {
      e => Err(e)
    },
    Ok(df.filter(drops_all).filter(non_bool)) catch {
      e => Err(e)
    },
  )
}

///|
test "a value-raising predicate keeps its own stage" {
  let ts_df = DataFrame::DataFrame([
    @series.Series::from_timestamp_options("ts", [
      Some(0L),
      Some(9_223_372_036_854_775_807L),
    ]),
    @series.Series::from_ints("v", [1, 2]),
  ])
  let safe = @expr.col("v").gt(@expr.lit_int(0))
  let risky = (@expr.col("ts") + @expr.lit(@types.Scalar::Duration(1L))).gt(
    @expr.col("ts"),
  )
  let risky_last = LazyFrame::LazyFrame(ts_df).filter(safe).filter(risky)
  assert_eq(risky_last.explain(optimized=true), risky_last.explain())
  assert_eq(
    Ok(risky_last.collect()) catch {
      e => Err(e)
    },
    Ok(ts_df.filter(safe).filter(risky)) catch {
      e => Err(e)
    },
  )
  // The risky predicate first is not chainable either when the later one
  // climbs onto it.
  let risky_first = LazyFrame::LazyFrame(ts_df).filter(risky).filter(safe)
  assert_eq(risky_first.explain(optimized=true), risky_first.explain())
  assert_eq(
    Ok(risky_first.collect()) catch {
      e => Err(e)
    },
    Ok(ts_df.filter(risky).filter(safe)) catch {
      e => Err(e)
    },
  )
}

///|
test "a scope-dependent predicate keeps its own stage" {
  let df = plan_sales_df()
  let simple = @expr.col("bonus").is_not_null()
  let scope_dependent = @expr.col("qty").gt(@expr.col("qty").mean())
  let plan = LazyFrame::LazyFrame(df).filter(simple).filter(scope_dependent)
  assert_eq(plan.explain(optimized=true), plan.explain())
  assert_eq(plan.collect(), df.filter(simple).filter(scope_dependent))
  // And one already below a fusable predicate forbids the climb too.
  let below = LazyFrame::LazyFrame(df).filter(scope_dependent).filter(simple)
  assert_eq(below.explain(optimized=true), below.explain())
  assert_eq(below.collect(), df.filter(scope_dependent).filter(simple))
}

///|
test "a fused filter on a shared subplan runs through the memoised engine" {
  let df = plan_sales_df()
  let qty_ok = @expr.col("qty").gt(@expr.lit_int(50))
  let west = @expr.col("region").eq(@expr.lit_str("west"))
  let base = LazyFrame::LazyFrame(df).filter(qty_ok).filter(west)
  let joined = base.join(base, JoinOptions::on([@expr.col("qty")]))
  let eager_base = df.filter(qty_ok).filter(west)
  let expected = eager_base.join(
    eager_base,
    JoinOptions::on([@expr.col("qty")]),
  )
  assert_eq(joined.collect(), expected)
}
