// Whitebox pins for row-group statistics pruning: the conservative
// may-match answer over comparisons, null tests, Boolean combinations,
// aliases and unsupported/unknown shapes, plus the private order/swap helpers.

///|
fn stats_may(
  e : Expr,
  stats : Array[(String, @types.Scalar?, @types.Scalar?, Int64?)],
  rows : Int64,
) -> Bool {
  e.may_match_group_stats(stats, rows)
}

///|
test "may_match_group_stats evaluates comparison bounds" {
  let stats : Array[(String, @types.Scalar?, @types.Scalar?, Int64?)] = [
    (
      "i",
      Some(@types.Scalar::Int(10L)),
      Some(@types.Scalar::Int(20L)),
      Some(1L),
    ),
    (
      "f",
      Some(@types.Scalar::Float(1.0)),
      Some(@types.Scalar::Float(2.0)),
      Some(0L),
    ),
    (
      "b",
      Some(@types.Scalar::Bool(false)),
      Some(@types.Scalar::Bool(true)),
      Some(0L),
    ),
    (
      "d",
      Some(@types.Scalar::Date(100L)),
      Some(@types.Scalar::Date(200L)),
      Some(0L),
    ),
    (
      "t",
      Some(@types.Scalar::Timestamp(100L)),
      Some(@types.Scalar::Timestamp(200L)),
      Some(0L),
    ),
    ("all_null", None, None, Some(3L)),
    (
      "no_nulls",
      Some(@types.Scalar::Int(5L)),
      Some(@types.Scalar::Int(5L)),
      Some(0L),
    ),
    (
      "bad_span",
      Some(@types.Scalar::Int(20L)),
      Some(@types.Scalar::Int(10L)),
      None,
    ),
    (
      "missing_nulls",
      Some(@types.Scalar::Int(1L)),
      Some(@types.Scalar::Int(2L)),
      None,
    ),
    ("no_stats", None, None, None),
  ]
  let rows = 3L
  assert_true(stats_may(col("i").eq(lit_int(15)), stats, rows))
  assert_false(stats_may(col("i").eq(lit_int(9)), stats, rows))
  assert_false(stats_may(col("i").eq(lit_int(25)), stats, rows))
  assert_true(stats_may(col("i").eq(lit_int(10)), stats, rows))
  assert_true(stats_may(col("i").ne(lit_int(15)), stats, rows))
  assert_false(stats_may(col("no_nulls").ne(lit_int(5)), stats, rows))
  assert_true(stats_may(col("no_nulls").ne(lit_int(6)), stats, rows))
  assert_false(stats_may(col("i").lt(lit_int(10)), stats, rows))
  assert_true(stats_may(col("i").lt(lit_int(11)), stats, rows))
  assert_true(stats_may(col("i").le(lit_int(10)), stats, rows))
  assert_false(stats_may(col("i").le(lit_int(9)), stats, rows))
  assert_false(stats_may(col("i").gt(lit_int(20)), stats, rows))
  assert_true(stats_may(col("i").gt(lit_int(19)), stats, rows))
  assert_true(stats_may(col("i").ge(lit_int(20)), stats, rows))
  assert_false(stats_may(col("i").ge(lit_int(21)), stats, rows))
  // Literal-left comparisons transpose.
  assert_true(stats_may(lit_int(15).eq(col("i")), stats, rows))
  assert_true(stats_may(lit_int(15).ne(col("i")), stats, rows))
  assert_false(stats_may(lit_int(5).eq(col("i")), stats, rows))
  assert_true(stats_may(lit_int(5).lt(col("i")), stats, rows))
  assert_false(stats_may(lit_int(25).lt(col("i")), stats, rows))
  assert_true(stats_may(lit_int(5).le(col("i")), stats, rows))
  assert_true(stats_may(lit_int(15).gt(col("i")), stats, rows))
  assert_true(stats_may(lit_int(15).ge(col("i")), stats, rows))

  // Float bounds: less / greater / equal / NaN literal.
  assert_true(stats_may(col("f").lt(lit_float(1.5)), stats, rows))
  assert_false(stats_may(col("f").lt(lit_float(1.0)), stats, rows))
  assert_true(stats_may(col("f").gt(lit_float(1.5)), stats, rows))
  assert_false(stats_may(col("f").gt(lit_float(2.0)), stats, rows))
  assert_true(stats_may(col("f").eq(lit_float(2.0)), stats, rows))
  assert_false(stats_may(col("f").eq(lit_float(0.5)), stats, rows))
  assert_true(stats_may(col("f").ge(lit_float(1.0)), stats, rows))
  assert_true(stats_may(col("f").eq(lit_float(0.0 / 0.0)), stats, rows))
  assert_true(stats_may(col("f").gt(lit_int(1L)), stats, rows))

  // Bool and temporal bounds.
  assert_true(stats_may(col("b").gt(lit_bool(false)), stats, rows))
  assert_false(stats_may(col("b").lt(lit_bool(false)), stats, rows))
  assert_true(stats_may(col("b").ge(lit_bool(false)), stats, rows))
  assert_true(stats_may(col("b").lt(lit_int(1L)), stats, rows))
  assert_true(
    stats_may(col("d").gt(lit(@types.Scalar::Date(199L))), stats, rows),
  )
  assert_false(
    stats_may(col("d").gt(lit(@types.Scalar::Date(200L))), stats, rows),
  )
  assert_true(
    stats_may(col("t").ge(lit(@types.Scalar::Timestamp(100L))), stats, rows),
  )
  assert_false(
    stats_may(col("t").lt(lit(@types.Scalar::Timestamp(100L))), stats, rows),
  )
  assert_true(stats_may(col("d").eq(lit_int(1L)), stats, rows))

  // All-null groups reject comparisons; missing / contradictory statistics
  // and non-comparison operators stay unknown (may match).
  assert_false(stats_may(col("all_null").eq(lit_int(1)), stats, rows))
  assert_true(stats_may(col("bad_span").eq(lit_int(15)), stats, rows))
  assert_true(stats_may(col("missing_nulls").eq(lit_int(1)), stats, rows))
  assert_true(stats_may(col("no_stats").eq(lit_int(1)), stats, rows))
  assert_true(stats_may(col("i").eq(lit_int(15)), stats, rows))
  assert_true(stats_may(col("zz").eq(lit_int(1)), stats, rows))
  assert_true(stats_may(col("i").add(lit_int(1)), stats, rows))
  assert_true(stats_may(lit_int(1).add(col("i")), stats, rows))
  assert_true(stats_may(col("i").eq(lit(@types.Scalar::Null)), stats, rows))
}

///|
test "may_match_group_stats handles null tests and boolean combinations" {
  let stats : Array[(String, @types.Scalar?, @types.Scalar?, Int64?)] = [
    (
      "i",
      Some(@types.Scalar::Int(10L)),
      Some(@types.Scalar::Int(20L)),
      Some(1L),
    ),
    (
      "no_nulls",
      Some(@types.Scalar::Int(5L)),
      Some(@types.Scalar::Int(5L)),
      Some(0L),
    ),
    ("all_null", None, None, Some(3L)),
    (
      "missing_nulls",
      Some(@types.Scalar::Int(1L)),
      Some(@types.Scalar::Int(2L)),
      None,
    ),
    ("no_stats", None, None, None),
  ]
  let rows = 3L
  assert_true(stats_may(col("i").is_null(), stats, rows))
  assert_false(stats_may(col("no_nulls").is_null(), stats, rows))
  assert_true(stats_may(col("all_null").is_null(), stats, rows))
  assert_true(stats_may(col("no_nulls").is_not_null(), stats, rows))
  assert_false(stats_may(col("all_null").is_not_null(), stats, rows))
  assert_true(stats_may(col("missing_nulls").is_null(), stats, rows))
  assert_true(stats_may(col("missing_nulls").is_not_null(), stats, rows))
  assert_true(stats_may(col("zz").is_null(), stats, rows))

  assert_true(stats_may(lit_bool(true), stats, rows))
  assert_false(stats_may(lit_bool(false), stats, rows))
  assert_false(
    stats_may(col("i").eq(lit_int(9)) & col("i").eq(lit_int(15)), stats, rows),
  )
  assert_false(
    stats_may(col("i").eq(lit_int(15)) & col("i").eq(lit_int(9)), stats, rows),
  )
  assert_true(
    stats_may(
      col("i").eq(lit_int(15)) & col("no_nulls").eq(lit_int(5)),
      stats,
      rows,
    ),
  )
  assert_true(
    stats_may(col("i").eq(lit_int(15)) | col("i").eq(lit_int(9)), stats, rows),
  )
  assert_false(
    stats_may(
      col("i").eq(lit_int(9)) | col("no_nulls").eq(lit_int(4)),
      stats,
      rows,
    ),
  )
  assert_true(stats_may(col("i").gt(lit_int(25)).not(), stats, rows))
  assert_true(
    stats_may(col("i").gt(lit_int(15)).with_alias("flag"), stats, rows),
  )
  assert_false(
    stats_may(col("i").gt(lit_int(25)).with_alias("flag"), stats, rows),
  )
  assert_true(stats_may(col("i").abs(), stats, rows))
}
