// Blackbox battery for the safe algebraic identities the simplification
// rule applies after constant folding: double negation, the validity-probe
// complements, neutral Bool connectives, and redundant aliases. Each case
// pins the rewritten plan shape and the eager-equivalence of the collected
// frame; the non-Bool operands stay untouched so their dtype errors survive.

///|
test "double negation over a comparison simplifies to the comparison" {
  let df = plan_sales_df()
  let predicate = @expr.col("qty").gt(@expr.lit_int(50)).not().not()
  let plan = LazyFrame::LazyFrame(df).filter(predicate)
  assert_eq(
    plan.explain(optimized=true),
    "FILTER (col(qty) > 50)\n  SCAN [4×3]",
  )
  assert_eq(plan.collect(), df.filter(predicate))
}

///|
test "negated equality comparisons invert to their complement" {
  let df = plan_sales_df()
  let eq_pred = @expr.col("qty").eq(@expr.lit_int(50)).not()
  let eq_plan = LazyFrame::LazyFrame(df).filter(eq_pred)
  assert_eq(
    eq_plan.explain(optimized=true),
    "FILTER (col(qty) != 50)\n  SCAN [4×3]",
  )
  assert_eq(eq_plan.collect(), df.filter(eq_pred))
  let ne_pred = @expr.col("qty").ne(@expr.lit_int(50)).not()
  let ne_plan = LazyFrame::LazyFrame(df).filter(ne_pred)
  assert_eq(
    ne_plan.explain(optimized=true),
    "FILTER (col(qty) == 50)\n  SCAN [4×3]",
  )
  assert_eq(ne_plan.collect(), df.filter(ne_pred))
  // The equality kernel is its own complement for IEEE NaN too.
  let nan = 0.0 / 0.0
  let floats = DataFrame::DataFrame([
    @series.Series::from_floats("x", [nan, 1.0, 2.0]),
  ])
  let nan_pred = @expr.col("x").eq(@expr.lit_float(1.0)).not()
  let out = LazyFrame::LazyFrame(floats).filter(nan_pred).collect()
  assert_eq(out.nrows(), 2)
  assert_true(out.item(0, "x") is @types.Scalar::Float(v) && v.is_nan())
  assert_eq(out.item(1, "x"), @types.Scalar::Float(2.0))
}

///|
test "neutral boolean literals drop from And and Or in either position" {
  let df = plan_sales_df()
  let base = @expr.col("qty").gt(@expr.lit_int(50))
  let predicates : Array[@expr.Expr] = [
    @expr.lit_bool(true) & base,
    base & @expr.lit_bool(true),
    @expr.lit_bool(false) | base,
    base | @expr.lit_bool(false),
  ]
  for predicate in predicates {
    let plan = LazyFrame::LazyFrame(df).filter(predicate)
    assert_eq(
      plan.explain(optimized=true),
      "FILTER (col(qty) > 50)\n  SCAN [4×3]",
    )
    assert_eq(plan.collect(), df.filter(predicate))
    assert_eq(plan.collect(), df.filter(base))
  }
}

///|
test "negated validity probes flip to their complement" {
  let df = plan_sales_df()
  let not_null = @expr.col("bonus").is_null().not()
  let plan = LazyFrame::LazyFrame(df).filter(not_null)
  assert_eq(
    plan.explain(optimized=true),
    "FILTER col(bonus).is_not_null()\n  SCAN [4×3]",
  )
  assert_eq(plan.collect(), df.filter(not_null))
  let is_null = @expr.col("bonus").is_not_null().not()
  let flipped = LazyFrame::LazyFrame(df).filter(is_null)
  assert_eq(
    flipped.explain(optimized=true),
    "FILTER col(bonus).is_null()\n  SCAN [4×3]",
  )
  assert_eq(flipped.collect(), df.filter(is_null))
}

///|
test "redundant aliases fold to the bare column" {
  let df = plan_sales_df()
  // The alias wrapper stays through the passes (the projection pass sees an
  // alias, not a bare column, so it narrows the scan with a Select of its
  // own); the simplification rule then drops the alias from the projection,
  // leaving both bare-column Selects.
  let expected = "SELECT [col(qty)]\n  SELECT [col(qty)]\n    SCAN [4×3]"
  let single = [@expr.col("qty").with_alias("qty")]
  let plan = LazyFrame::LazyFrame(df).select(single)
  assert_eq(plan.explain(optimized=true), expected)
  assert_eq(plan.collect(), df.select(single))
  let repeated = [@expr.col("qty").with_alias("qty").with_alias("qty")]
  let doubled = LazyFrame::LazyFrame(df).select(repeated)
  assert_eq(doubled.explain(optimized=true), expected)
  assert_eq(doubled.collect(), df.select(repeated))
}

///|
test "the Bool proof keeps dtype errors on non-Bool operands" {
  let df = plan_sales_df()
  // `col(qty)` is not proven Bool, so both negations stay and the inner one
  // still raises its dtype error as the as-built plan does.
  let negated = @expr.col("qty").not().not()
  let plan = LazyFrame::LazyFrame(df).filter(negated)
  assert_eq(plan.explain(optimized=true), plan.explain())
  assert_eq(
    Ok(plan.collect()) catch {
      e => Err(e)
    },
    Ok(df.filter(negated)) catch {
      e => Err(e)
    },
  )
  // Nor may the neutral `true` drop a non-Bool And operand.
  let connective = @expr.lit_bool(true) & @expr.col("qty")
  let and_plan = LazyFrame::LazyFrame(df).filter(connective)
  assert_eq(and_plan.explain(optimized=true), and_plan.explain())
  assert_eq(
    Ok(and_plan.collect()) catch {
      e => Err(e)
    },
    Ok(df.filter(connective)) catch {
      e => Err(e)
    },
  )
}

///|
test "boolean literal comparisons fold to the operand or its negation" {
  let df = plan_sales_df()
  let base = @expr.col("qty").gt(@expr.lit_int(50))
  let positive : Array[@expr.Expr] = [
    base.eq(@expr.lit_bool(true)),
    @expr.lit_bool(true).eq(base),
    base.ne(@expr.lit_bool(false)),
    @expr.lit_bool(false).ne(base),
  ]
  for predicate in positive {
    let plan = LazyFrame::LazyFrame(df).filter(predicate)
    assert_eq(
      plan.explain(optimized=true),
      "FILTER (col(qty) > 50)\n  SCAN [4×3]",
    )
    assert_eq(plan.collect(), df.filter(predicate))
    assert_eq(plan.collect(), df.filter(base))
  }
  let negated : Array[@expr.Expr] = [
    base.eq(@expr.lit_bool(false)),
    @expr.lit_bool(false).eq(base),
    base.ne(@expr.lit_bool(true)),
    @expr.lit_bool(true).ne(base),
  ]
  for predicate in negated {
    let plan = LazyFrame::LazyFrame(df).filter(predicate)
    assert_eq(
      plan.explain(optimized=true),
      "FILTER (not (col(qty) > 50))\n  SCAN [4×3]",
    )
    assert_eq(plan.collect(), df.filter(predicate))
    assert_eq(plan.collect(), df.filter(base.not()))
  }
  // A non-Bool-valued operand keeps the comparison so its dtype error still
  // surfaces exactly as the as-built plan reports it.
  let bad_right = @expr.col("qty").eq(@expr.lit_bool(true))
  let bad_left = @expr.lit_bool(true).eq(@expr.col("qty"))
  for predicate in [bad_right, bad_left] {
    let plan = LazyFrame::LazyFrame(df).filter(predicate)
    assert_eq(plan.explain(optimized=true), plan.explain())
    assert_eq(
      Ok(plan.collect()) catch {
        e => Err(e)
      },
      Ok(df.filter(predicate)) catch {
        e => Err(e)
      },
    )
  }
}
