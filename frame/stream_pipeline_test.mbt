// Blackbox battery for the fused flow run and streaming aggregation: a
// micro-batched flow run with surviving-row selection matches the eager
// verb chain, a flow feeding a composable grouped reduction streams through
// the incremental accumulators and matches the eager group-by+agg frame, and
// the fallback shapes (non-flow input, scope-dependent keys, unsupported
// expressions, dtypes and ops) take the whole-frame path with the same
// values and first error.

///|
/// A frame above the micro-batch cap (4,096 rows): five repeating group
/// keys (one null), nullable integer values, and nullable float values —
/// enough rows that a flow run and a following streaming aggregation see
/// multiple batches while groups span batches.
fn stream_frame(n : Int32) -> DataFrame raise @types.DataError {
  let groups : Array[String?] = []
  let ints : Array[Int64?] = []
  let floats : Array[Double?] = []
  for i in 0..<n {
    let rem = i % 5
    groups.push(
      if rem == 0 {
        Some("alpha")
      } else if rem == 1 {
        Some("beta")
      } else if rem == 2 {
        None
      } else if rem == 3 {
        Some("gamma")
      } else {
        Some("alpha")
      },
    )
    ints.push(if i % 7 == 0 { None } else { Some((i % 13).to_int64() - 6L) })
    floats.push(
      if i % 11 == 0 {
        None
      } else {
        Some((i % 17).to_double() - 8.0)
      },
    )
  }
  DataFrame::DataFrame([
    @series.Series::from_string_options("g", groups),
    @series.Series::from_int_options("v", ints),
    @series.Series::from_float_options("f", floats),
  ])
}

///|
test "a fused flow run matches the eager chain across micro-batches" {
  let df = stream_frame(5000)
  let const_expr = @expr.lit_int(7).with_alias("const7")
  let score_expr = (@expr.col("v") * @expr.lit_int(3) + @expr.col("const7")).with_alias(
    "score",
  )
  let plan = LazyFrame::LazyFrame(df)
    .filter(@expr.col("v").is_not_null())
    .filter(@expr.col("f").is_not_null())
    .select([@expr.col("g"), @expr.col("v"), @expr.col("f"), const_expr])
    .with_columns([score_expr])
    .filter(@expr.col("score").gt(@expr.lit_int(-100)))
    .drop([@expr.col("f")])
    .rename([("score", "rank_score")])
    .filter(@expr.col("rank_score").lt(@expr.lit_int(1000)))
  let eager = df
    .filter(@expr.col("v").is_not_null())
    .filter(@expr.col("f").is_not_null())
    .select([
      @expr.col("g"),
      @expr.col("v"),
      @expr.col("f"),
      @expr.lit_int(7).with_alias("const7"),
    ])
    .with_columns([
      (@expr.col("v") * @expr.lit_int(3) + @expr.col("const7")).with_alias(
        "score",
      ),
    ])
    .filter(@expr.col("score").gt(@expr.lit_int(-100)))
    .drop([@expr.col("f")])
    .rename([("score", "rank_score")])
    .filter(@expr.col("rank_score").lt(@expr.lit_int(1000)))
  let out = plan.collect()
  assert_eq(out, eager)
  assert_eq(out.check_invariants(), Ok(()))
  // The trailing flow streams in cache-sized batches.
  let stream = plan.collect_batches()
  let mut total = 0
  while true {
    match stream.next() {
      Some(batch) => {
        assert_true(batch.nrows() <= 4_096)
        total = total + batch.nrows()
      }
      None => break
    }
  }
  assert_eq(total, out.nrows())
}

///|
test "opaque flow steps materialise the surviving selection first" {
  let df = stream_frame(5000)
  let keep_f = @expr.col("f").is_not_null()
  let plan = LazyFrame::LazyFrame(df)
    .filter(keep_f)
    .select([@expr.col("v")])
    .fill_null(@types.Scalar::Int(0))
    .drop_nulls()
    .filter(@expr.col("v").gt(@expr.lit_int(0)))
  let eager = df
    .filter(keep_f)
    .select([@expr.col("v")])
    .fill_null(@types.Scalar::Int(0))
    .drop_nulls()
    .filter(@expr.col("v").gt(@expr.lit_int(0)))
  assert_eq(plan.collect(), eager)
}

///|
test "streaming aggregate matches eager over multiple micro-batches" {
  let df = stream_frame(5000)
  let keep = @expr.col("v").gt(@expr.lit_int(-1000)) | @expr.col("v").is_null()
  let aggs = [
    @expr.col("v").count().with_alias("cnt"),
    @expr.col("v").sum().with_alias("sum_v"),
    @expr.col("v").mean().with_alias("mean_v"),
    @expr.col("v").min().with_alias("min_v"),
    @expr.col("v").max().with_alias("max_v"),
    @expr.col("v").std().with_alias("std_v"),
    @expr.col("v").variance().with_alias("var_v"),
    @expr.col("v").first().with_alias("first_v"),
    @expr.col("v").last().with_alias("last_v"),
    @expr.col("f").sum().with_alias("sum_f"),
    @expr.col("f").mean().with_alias("mean_f"),
    @expr.col("f").std().with_alias("std_f"),
    @expr.col("f").variance().with_alias("var_f"),
    @expr.col("f").min().with_alias("min_f"),
    @expr.col("f").max().with_alias("max_f"),
    @expr.col("f").first().with_alias("first_f"),
    @expr.col("f").last().with_alias("last_f"),
  ]
  let keys = [@expr.col("g")]
  let plan = LazyFrame::LazyFrame(df).filter(keep).group_by(keys).agg(aggs)
  let eager = df.filter(keep).group_by(keys).agg(aggs)
  let out = plan.collect()
  assert_eq(out, eager)
  assert_eq(out.check_invariants(), Ok(()))
}

///|
test "empty first flow micro-batch keeps streaming aggregation" {
  let n = 5000
  let base = stream_frame(n)
  let ids = @series.Series::from_ints("id", Array::makei(n, i => i.to_int64()))
  let df = DataFrame::DataFrame([
    ids,
    base.get_column("g"),
    base.get_column("v"),
  ])
  // The first 4096-row micro-batch is filtered away entirely; only the
  // trailing batch carries rows, so the aggregation sees a zero-row first
  // batch with the full schema and then a non-empty one.
  let keep = @expr.col("id").gt(@expr.lit_int(4096L))
  let keys = [@expr.col("g")]
  let aggs = [
    @expr.col("v").sum().with_alias("sum_v"),
    @expr.col("v").count().with_alias("cnt"),
  ]
  let eager = df.filter(keep).group_by(keys).agg(aggs)
  let out = LazyFrame::LazyFrame(df)
    .filter(keep)
    .group_by(keys)
    .agg(aggs)
    .collect()
  assert_eq(out, eager)
  assert_eq(out.check_invariants(), Ok(()))
}

///|
test "streaming aggregate falls back to the source dtype on all-null cells" {
  let df = stream_frame(5000)
  let nulls : Array[Int64?] = Array::make(5000, None)
  let with_n = DataFrame::DataFrame([
    df.get_column("g"),
    @series.Series::from_int_options("n", nulls),
  ])
  let keep = @expr.col("n").is_null().not() | @expr.col("n").is_null()
  let aggs = [
    @expr.col("n").min().with_alias("lo"),
    @expr.col("n").mean().with_alias("mn"),
    @expr.col("n").first().with_alias("fst"),
    @expr.col("n").last().with_alias("lst"),
  ]
  let keys = [@expr.col("g")]
  let plan = LazyFrame::LazyFrame(with_n).filter(keep).group_by(keys).agg(aggs)
  let eager = with_n.filter(keep).group_by(keys).agg(aggs)
  let out = plan.collect()
  assert_eq(out, eager)
  assert_eq(out.check_invariants(), Ok(()))
}

///|
test "streaming AggregateAll matches eager for every composable op" {
  let df = stream_frame(5000)
  let keep = @expr.col("v").gt(@expr.lit_int(-1000)) | @expr.col("v").is_null()
  let lazy_base = LazyFrame::LazyFrame(df).filter(keep)
  let eager_base = df.filter(keep)
  let keys = [@expr.col("g")]
  let lazy_plans : Array[LazyFrame] = [
    lazy_base.group_by(keys).sum(),
    lazy_base.group_by(keys).mean(),
    lazy_base.group_by(keys).std(),
    lazy_base.group_by(keys).variance(),
    lazy_base.group_by(keys).min(),
    lazy_base.group_by(keys).max(),
    lazy_base.group_by(keys).count(),
    lazy_base.group_by(keys).first(),
    lazy_base.group_by(keys).last(),
  ]
  let eager_frames : Array[DataFrame] = [
    eager_base.group_by(keys).sum(),
    eager_base.group_by(keys).mean(),
    eager_base.group_by(keys).std(),
    eager_base.group_by(keys).variance(),
    eager_base.group_by(keys).min(),
    eager_base.group_by(keys).max(),
    eager_base.group_by(keys).count(),
    eager_base.group_by(keys).first(),
    eager_base.group_by(keys).last(),
  ]
  for i in 0..<lazy_plans.length() {
    assert_eq(lazy_plans[i].collect(), eager_frames[i])
  }
}

///|
test "non-streaming shapes fall back to the whole-frame aggregation path" {
  let df = stream_frame(5000)
  let keep = @expr.col("v").gt(@expr.lit_int(-1000)) | @expr.col("v").is_null()
  let keys = [@expr.col("g")]
  // A derived aggregation expression is not bare-column: the runtime
  // declines it and the buffered fallback computes the same answer.
  let derived = [
    (@expr.col("v") + @expr.lit_int(1)).sum().with_alias("shifted_sum"),
  ]
  let derived_plan = LazyFrame::LazyFrame(df)
    .filter(keep)
    .group_by(keys)
    .agg(derived)
  assert_eq(derived_plan.collect(), df.filter(keep).group_by(keys).agg(derived))
  // A non-composable op (median) declines at creation.
  let median = [@expr.col("v").median().with_alias("med")]
  let median_plan = LazyFrame::LazyFrame(df)
    .filter(keep)
    .group_by(keys)
    .agg(median)
  assert_eq(median_plan.collect(), df.filter(keep).group_by(keys).agg(median))
  // A scope-dependent key disables streaming at build time.
  let agg_key = [@expr.col("v").sum()]
  let key_plan = LazyFrame::LazyFrame(df)
    .filter(keep)
    .group_by(agg_key)
    .agg([@expr.col("v").count().with_alias("c")])
  assert_eq(
    key_plan.collect(),
    df
    .filter(keep)
    .group_by(agg_key)
    .agg([@expr.col("v").count().with_alias("c")]),
  )
  let all_agg_key = LazyFrame::LazyFrame(df)
    .filter(keep)
    .group_by(agg_key)
    .count()
  assert_eq(all_agg_key.collect(), df.filter(keep).group_by(agg_key).count())
}

///|
test "unsupported aggregation dtypes fall back with the eager error" {
  let df = stream_frame(5000)
  let keep = @expr.col("v").gt(@expr.lit_int(-1000)) | @expr.col("v").is_null()
  let aggs = [@expr.col("g").sum().with_alias("bad")]
  let plan = LazyFrame::LazyFrame(df)
    .filter(keep)
    .group_by([@expr.col("g")])
    .agg(aggs)
  assert_eq(
    Ok(plan.collect()) catch {
      e => Err(e)
    },
    Ok(df.filter(keep).group_by([@expr.col("g")]).agg(aggs)) catch {
      e => Err(e)
    },
  )
  // AggregateAll over a String non-key column declines and falls back with
  // the same error.
  let ks : Array[Int64] = Array::makei(5000, i => i.to_int64())
  let ss : Array[String] = Array::makei(5000, i => "s" + (i % 3).to_string())
  let text_df = DataFrame::DataFrame([
    @series.Series::from_ints("k", ks),
    @series.Series::from_strings("s", ss),
  ])
  let all_plan = LazyFrame::LazyFrame(text_df)
    .filter(@expr.col("k").gt(@expr.lit_int(-1)))
    .group_by([@expr.col("k")])
    .sum()
  let eager_base = text_df.filter(@expr.col("k").gt(@expr.lit_int(-1)))
  assert_eq(
    Ok(all_plan.collect()) catch {
      e => Err(e)
    },
    Ok(eager_base.group_by([@expr.col("k")]).sum()) catch {
      e => Err(e)
    },
  )
}

///|
test "streaming aggregate streams derived operands and compound expressions" {
  let df = stream_frame(5000)
  let keep = @expr.col("v").gt(@expr.lit_int(-1000)) | @expr.col("v").is_null()
  let keys = [@expr.col("g")]
  let aggs = [
    (@expr.col("v") + @expr.lit_int(1)).sum().with_alias("shifted_sum"),
    (@expr.col("v") * @expr.lit_int(2) - @expr.col("f"))
    .mean()
    .with_alias("mix_mean"),
    (@expr.col("f") + @expr.lit_float(0.5)).max().with_alias("shifted_max"),
    (@expr.col("v").sum() - @expr.col("v").min()).with_alias("span"),
    (@expr.col("f").mean() * @expr.lit_float(2.0)).with_alias("double_mean"),
    (@expr.col("v").count() + @expr.col("f").count()).with_alias("total_count"),
    @expr.col("v").count().with_alias("cnt"),
  ]
  let plan = LazyFrame::LazyFrame(df).filter(keep).group_by(keys).agg(aggs)
  let eager = df.filter(keep).group_by(keys).agg(aggs)
  let out = plan.collect()
  assert_eq(out, eager)
  assert_eq(out.check_invariants(), Ok(()))
}

///|
test "derived streaming aggregate handles a zero-row first micro-batch" {
  let n = 5000
  let base = stream_frame(n)
  let ids = @series.Series::from_ints("id", Array::makei(n, i => i.to_int64()))
  let df = DataFrame::DataFrame([
    ids,
    base.get_column("g"),
    base.get_column("v"),
  ])
  let keep = @expr.col("id").gt(@expr.lit_int(4096L))
  let keys = [@expr.col("g")]
  let aggs = [
    (@expr.col("v") + @expr.lit_int(1)).sum().with_alias("sum_v"),
    (@expr.col("v").max() - @expr.col("v").min()).with_alias("span_v"),
  ]
  let eager = df.filter(keep).group_by(keys).agg(aggs)
  let out = LazyFrame::LazyFrame(df)
    .filter(keep)
    .group_by(keys)
    .agg(aggs)
    .collect()
  assert_eq(out, eager)
  assert_eq(out.check_invariants(), Ok(()))
}

///|
test "empty streaming input keeps the eager dtype for derived aggregates" {
  let df = stream_frame(5000)
  let keep = @expr.col("v").gt(@expr.lit_int(1000))
  let keys = [@expr.col("g")]
  let aggs = [
    (@expr.col("v") + @expr.lit_int(1)).sum().with_alias("shifted_sum"),
    (@expr.col("v").sum() + @expr.col("v").min()).with_alias("compound"),
    (@expr.col("f").mean() * @expr.lit_float(2.0)).with_alias("double_mean"),
  ]
  let eager = df.filter(keep).group_by(keys).agg(aggs)
  let out = LazyFrame::LazyFrame(df)
    .filter(keep)
    .group_by(keys)
    .agg(aggs)
    .collect()
  assert_eq(out, eager)
  assert_eq(out.schema(), eager.schema())
}

///|
test "non-streamable aggregate shapes fall back to the eager reduction" {
  let df = stream_frame(5000)
  let keep = @expr.col("v").gt(@expr.lit_int(-1000)) | @expr.col("v").is_null()
  let keys = [@expr.col("g")]
  let cases : Array[Array[@expr.Expr]] = [
    [@expr.col("v").cast(@types.DataType::Float).sum().with_alias("cast_sum")],
    [@expr.lit_int(5).sum().with_alias("lit_sum")],
    [(@expr.col("v") + @expr.col("v").sum()).with_alias("bare_col")],
    [
      (@expr.col("v").sum() + @expr.lit_int(1))
      .cast(@types.DataType::Float)
      .with_alias("cast_residual"),
    ],
    [@expr.col("g").str_to_uppercase().sum().with_alias("bad_sum")],
    [
      (@expr.col("v").sum() + @expr.col("v").cast(@types.DataType::Float).sum()).with_alias(
        "partly_cast",
      ),
    ],
  ]
  for aggs in cases {
    let plan = LazyFrame::LazyFrame(df).filter(keep).group_by(keys).agg(aggs)
    assert_eq(
      Ok(plan.collect()) catch {
        e => Err(e)
      },
      Ok(df.filter(keep).group_by(keys).agg(aggs)) catch {
        e => Err(e)
      },
    )
  }
}

///|
test "temporal aggregates stream or fall back with the eager result" {
  let n = 5000
  let ks : Array[String] = Array::makei(n, i => {
    if i % 2 == 0 {
      "a"
    } else {
      "b"
    }
  })
  let ts : Array[Int64?] = Array::makei(n, i => Some(i.to_int64() * 1000L))
  let dur : Array[Int64?] = Array::makei(n, i => Some((i % 7).to_int64() * 10L))
  let df = DataFrame::DataFrame([
    @series.Series::from_strings("k", ks),
    @series.Series::from_timestamp_options("ts", ts),
    @series.Series::from_duration_options("dur", dur),
  ])
  let keep = @expr.col("ts").is_not_null()
  let keys = [@expr.col("k")]
  let cases : Array[Array[@expr.Expr]] = [
    [
      @expr.col("ts").min().with_alias("min_ts"),
      @expr.col("ts").max().with_alias("max_ts"),
    ],
    [(@expr.col("ts") + @expr.col("dur")).count().with_alias("shifted")],
    [(@expr.col("ts").min() + @expr.col("dur").max()).with_alias("span")],
  ]
  for aggs in cases {
    let eager = df.filter(keep).group_by(keys).agg(aggs)
    let out = LazyFrame::LazyFrame(df)
      .filter(keep)
      .group_by(keys)
      .agg(aggs)
      .collect()
    assert_eq(out, eager)
  }
}

///|
test "streaming derived aggregate uses the operand dtype on all-null cells" {
  let df = stream_frame(5000)
  let nulls : Array[Int64?] = Array::make(5000, None)
  let with_n = DataFrame::DataFrame([
    df.get_column("g"),
    @series.Series::from_int_options("n", nulls),
  ])
  let keep = @expr.col("n").is_null()
  let keys = [@expr.col("g")]
  let aggs = [
    (@expr.col("n") + @expr.lit_int(1)).first().with_alias("fst"),
    (@expr.col("n") + @expr.lit_int(1)).min().with_alias("lo"),
    ((@expr.col("n") + @expr.lit_int(1)).first() +
    (@expr.col("n") + @expr.lit_int(1)).last()).with_alias("sum_ends"),
  ]
  let eager = with_n.filter(keep).group_by(keys).agg(aggs)
  let out = LazyFrame::LazyFrame(with_n)
    .filter(keep)
    .group_by(keys)
    .agg(aggs)
    .collect()
  assert_eq(out, eager)
}

///|
test "streaming aggregate streams distinct, arg, and mode reductions" {
  let df = stream_frame(5000)
  let keep = @expr.col("v").gt(@expr.lit_int(-1000)) | @expr.col("v").is_null()
  let keys = [@expr.col("g")]
  let aggs = [
    @expr.col("v").n_unique().with_alias("v_nu"),
    @expr.col("f").n_unique().with_alias("f_nu"),
    @expr.col("g").n_unique().with_alias("g_nu"),
    @expr.col("v").arg_min().with_alias("v_argmin"),
    @expr.col("v").arg_max().with_alias("v_argmax"),
    @expr.col("f").arg_min().with_alias("f_argmin"),
    @expr.col("f").arg_max().with_alias("f_argmax"),
    @expr.col("g").arg_min().with_alias("g_argmin"),
    @expr.col("v").mode().with_alias("v_mode"),
    @expr.col("f").mode().with_alias("f_mode"),
    @expr.col("g").mode().with_alias("g_mode"),
    (@expr.col("v") + @expr.lit_int(1)).n_unique().with_alias("shifted_nu"),
    (@expr.col("v").n_unique() + @expr.col("f").n_unique()).with_alias("sum_nu"),
  ]
  let plan = LazyFrame::LazyFrame(df).filter(keep).group_by(keys).agg(aggs)
  let eager = df.filter(keep).group_by(keys).agg(aggs)
  let out = plan.collect()
  assert_eq(out, eager)
  assert_eq(out.check_invariants(), Ok(()))
}

///|
test "streaming AggregateAll n_unique matches eager over mixed dtypes" {
  let df = stream_frame(5000)
  let keep = @expr.col("v").gt(@expr.lit_int(-1000)) | @expr.col("v").is_null()
  let keys = [@expr.col("g")]
  let lazy_nu = LazyFrame::LazyFrame(df)
    .filter(keep)
    .group_by(keys)
    .n_unique()
    .collect()
  let eager_nu = df.filter(keep).group_by(keys).n_unique()
  assert_eq(lazy_nu, eager_nu)
  // A non-key String column also streams through the every-column form.
  let n = 5000
  let ks : Array[Int64] = Array::makei(n, i => i.to_int64() / 1000L)
  let ss : Array[String] = Array::makei(n, i => "s" + (i % 7).to_string())
  let mixed = DataFrame::DataFrame([
    @series.Series::from_ints("k", ks),
    @series.Series::from_strings("s", ss),
  ])
  let kk = [@expr.col("k")]
  let pos = @expr.col("k").gt(@expr.lit_int(-1))
  assert_eq(
    LazyFrame::LazyFrame(mixed).filter(pos).group_by(kk).n_unique().collect(),
    mixed.filter(pos).group_by(kk).n_unique(),
  )
}

///|
test "streaming aggregate streams median and quantile reductions" {
  let df = stream_frame(5000)
  let keep = @expr.col("v").gt(@expr.lit_int(-1000)) | @expr.col("v").is_null()
  let keys = [@expr.col("g")]
  let aggs = [
    @expr.col("v").median().with_alias("med_v"),
    @expr.col("f").median().with_alias("med_f"),
    @expr.col("v").quantile(0.25).with_alias("q25_v"),
    @expr.col("f")
    .quantile(0.75, interpolation=@series.QuantileInterpolation::Linear)
    .with_alias("q75_f"),
    @expr.col("v")
    .quantile(0.5, interpolation=@series.QuantileInterpolation::Midpoint)
    .with_alias("q50_v"),
    (@expr.col("v") + @expr.lit_int(1)).median().with_alias("shifted_med"),
    (@expr.col("v").median() + @expr.col("f").median()).with_alias("med_sum"),
  ]
  let plan = LazyFrame::LazyFrame(df).filter(keep).group_by(keys).agg(aggs)
  let eager = df.filter(keep).group_by(keys).agg(aggs)
  let out = plan.collect()
  assert_eq(out, eager)
  assert_eq(out.check_invariants(), Ok(()))
}

///|
test "streaming AggregateAll median and quantile match eager" {
  let df = stream_frame(5000)
  let keep = @expr.col("v").gt(@expr.lit_int(-1000)) | @expr.col("v").is_null()
  let keys = [@expr.col("g")]
  let eager_base = df.filter(keep).group_by(keys)
  assert_eq(
    LazyFrame::LazyFrame(df).filter(keep).group_by(keys).median().collect(),
    eager_base.median(),
  )
  assert_eq(
    LazyFrame::LazyFrame(df)
    .filter(keep)
    .group_by(keys)
    .quantile(0.25)
    .collect(),
    eager_base.quantile(0.25),
  )
  assert_eq(
    LazyFrame::LazyFrame(df)
    .filter(keep)
    .group_by(keys)
    .quantile(0.75, interpolation=@series.QuantileInterpolation::Linear)
    .collect(),
    eager_base.quantile(
      0.75,
      interpolation=@series.QuantileInterpolation::Linear,
    ),
  )
  // An out-of-range q declines streaming and surfaces the eager error.
  let bad = LazyFrame::LazyFrame(df).filter(keep).group_by(keys).quantile(1.5)
  assert_eq(
    Ok(bad.collect()) catch {
      e => Err(e)
    },
    Ok(eager_base.quantile(1.5)) catch {
      e => Err(e)
    },
  )
}

///|
test "streaming AggregateAll len counts group rows across micro-batches" {
  let df = stream_frame(5000)
  let keep = @expr.col("v").gt(@expr.lit_int(-1000)) | @expr.col("v").is_null()
  let keys = [@expr.col("g")]
  let out = LazyFrame::LazyFrame(df).filter(keep).group_by(keys).len().collect()
  let eager = df.filter(keep).group_by(keys).len()
  assert_eq(out, eager)
  assert_eq(out.check_invariants(), Ok(()))
  // A filter that drops every row keeps the keys + empty len schema.
  let none = @expr.col("v").gt(@expr.lit_int(100000))
  let empty = LazyFrame::LazyFrame(df)
    .filter(none)
    .group_by(keys)
    .len()
    .collect()
  let eager_empty = df.filter(none).group_by(keys).len()
  assert_eq(empty, eager_empty)
  assert_eq(empty.schema(), eager_empty.schema())
  // A zero-row first micro-batch still streams the row counters.
  let n = 5000
  let base = stream_frame(n)
  let ids = @series.Series::from_ints("id", Array::makei(n, i => i.to_int64()))
  let with_id = DataFrame::DataFrame([
    ids,
    base.get_column("g"),
    base.get_column("v"),
  ])
  let keep2 = @expr.col("id").gt(@expr.lit_int(4096L))
  let out2 = LazyFrame::LazyFrame(with_id)
    .filter(keep2)
    .group_by(keys)
    .len()
    .collect()
  assert_eq(out2, with_id.filter(keep2).group_by(keys).len())
}
