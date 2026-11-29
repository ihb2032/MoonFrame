///|
/// Blackbox behavior tests for the lazy layer's contract: builders are
/// total and only defer; `collect` is a faithful deferred executor —
/// equal to the eager chain, node by node and composed; the two
/// entry points agree; and every failure surfaces at collect time as the
/// underlying eager operator's error. Rendering has its own snapshot
/// battery; the shared fixture frames live here.

///|
/// 4×3 mixed frame: a plain Int column, a nullable Int column, and a
/// String key column — enough surface for every deferred verb.
fn plan_sales_df() -> DataFrame raise @types.DataError {
  DataFrame::DataFrame([
    @series.Series::from_ints("qty", [5, 120, 80, 200]),
    @series.Series::from_int_options("bonus", [Some(1), None, Some(3), None]),
    @series.Series::from_strings("region", ["west", "east", "west", "east"]),
  ])
}

///|
/// Join left side: order ids and amounts (3×2).
fn orders_df() -> DataFrame raise @types.DataError {
  DataFrame::DataFrame([
    @series.Series::from_ints("id", [1, 2, 3]),
    @series.Series::from_ints("amount", [10, 20, 30]),
  ])
}

///|
/// Join right side: partially overlapping ids (3×2) — id 1 is only on the
/// left, id 4 only here, so Inner / Left / Right / Outer all differ.
fn cities_df() -> DataFrame raise @types.DataError {
  DataFrame::DataFrame([
    @series.Series::from_ints("id", [2, 3, 4]),
    @series.Series::from_strings("city", ["bern", "cork", "delft"]),
  ])
}

///|
test "an unmodified plan collects back to the source frame" {
  let df = plan_sales_df()
  let out = LazyFrame::LazyFrame(df).collect()
  assert_eq(out, df)
  assert_eq(out.check_invariants(), Ok(()))
}

///|
test "the LazyFrame constructor wraps a frame as a Scan leaf" {
  let df = plan_sales_df()
  assert_eq(LazyFrame::LazyFrame(df).explain(), "SCAN [4×3]")
  assert_eq(LazyFrame::LazyFrame(df).collect(), df)
}

///|
test "to_lazy is the method spelling of the constructor" {
  let df = plan_sales_df()
  assert_eq(df.to_lazy().explain(), LazyFrame::LazyFrame(df).explain())
  assert_eq(df.to_lazy().collect(), df)
  assert_eq(
    df.to_lazy().filter(@expr.col("qty").gt(@expr.lit_int(50))).collect(),
    df.filter(@expr.col("qty").gt(@expr.lit_int(50))),
  )
}

///|
test "each deferred verb collects to its eager equivalent" {
  let df = plan_sales_df()
  let predicate = @expr.col("qty").gt(@expr.lit_int(50))
  assert_eq(
    LazyFrame::LazyFrame(df).filter(predicate).collect(),
    df.filter(predicate),
  )
  let derived = [(@expr.col("qty") * @expr.lit_int(2)).with_alias("dbl")]
  assert_eq(
    LazyFrame::LazyFrame(df).with_columns(derived).collect(),
    df.with_columns(derived),
  )
  let projection = [
    @expr.col("region"),
    @expr.col("qty").sum().with_alias("total"),
  ]
  assert_eq(
    LazyFrame::LazyFrame(df).select(projection).collect(),
    df.select(projection),
  )
  let keys = [
    (@expr.col("bonus"), false, true),
    (@expr.col("qty"), true, false),
  ]
  assert_eq(LazyFrame::LazyFrame(df).sort(keys).collect(), df.sort(keys))
  assert_eq(LazyFrame::LazyFrame(df).head(2).collect(), df.head(2))
  assert_eq(LazyFrame::LazyFrame(df).tail(2).collect(), df.tail(2))
  assert_eq(
    LazyFrame::LazyFrame(df).slice(1, length=2).collect(),
    df.slice(1, length=2),
  )
}

///|
test "each whole-frame reduction collects to its eager equivalent" {
  // qty (Int, all-valid), bonus (nullable Int), region (String) exercise the
  // numeric, nullable-numeric, and non-numeric (nulled) cell rules together.
  let df = plan_sales_df()
  assert_eq(LazyFrame::LazyFrame(df).sum().collect(), df.sum())
  assert_eq(LazyFrame::LazyFrame(df).mean().collect(), df.mean())
  assert_eq(LazyFrame::LazyFrame(df).min().collect(), df.min())
  assert_eq(LazyFrame::LazyFrame(df).max().collect(), df.max())
  assert_eq(LazyFrame::LazyFrame(df).count().collect(), df.count())
  assert_eq(LazyFrame::LazyFrame(df).null_count().collect(), df.null_count())
  assert_eq(LazyFrame::LazyFrame(df).median().collect(), df.median())
  assert_eq(
    LazyFrame::LazyFrame(df).quantile(0.25).collect(),
    df.quantile(0.25),
  )
  assert_eq(
    LazyFrame::LazyFrame(df)
    .quantile(0.75, interpolation=@series.QuantileInterpolation::Linear)
    .collect(),
    df.quantile(0.75, interpolation=@series.QuantileInterpolation::Linear),
  )
  assert_eq(LazyFrame::LazyFrame(df).std().collect(), df.std())
  assert_eq(LazyFrame::LazyFrame(df).variance().collect(), df.variance())
  assert_eq(LazyFrame::LazyFrame(df).n_unique().collect(), df.n_unique())
}

///|
test "a reduction caps an optimized pipeline; a filter above it stays above" {
  let df = plan_sales_df()
  let predicate = @expr.col("qty").gt(@expr.lit_int(50))
  // Reduction over a filtered input: the input still optimizes, collect matches
  // the eager chain, and the reduction renders at the top.
  let capped = LazyFrame::LazyFrame(df).filter(predicate).sum()
  assert_eq(capped.collect(), df.filter(predicate).sum())
  assert_true(capped.explain(optimized=true).has_prefix("SUM"))
  // A filter *above* the reduction can't sink past it (that would filter the
  // input rows and change the sum) — the reduction is a barrier.
  let above = LazyFrame::LazyFrame(df)
    .sum()
    .filter(@expr.col("qty").gt(@expr.lit_int(0)))
  assert_eq(
    above.collect(),
    df.sum().filter(@expr.col("qty").gt(@expr.lit_int(0))),
  )
  assert_true(above.explain(optimized=true).has_prefix("FILTER"))
}

///|
test "a whole-frame reduction on an empty frame matches eager" {
  let empty = DataFrame::DataFrame([
    @series.Series::from_ints("a", []),
    @series.Series::from_strings("b", []),
  ])
  assert_eq(LazyFrame::LazyFrame(empty).sum().collect(), empty.sum())
  assert_eq(LazyFrame::LazyFrame(empty).count().collect(), empty.count())
  assert_eq(
    LazyFrame::LazyFrame(empty).null_count().collect(),
    empty.null_count(),
  )
}

///|
test "is_in / is_between are row-stable predicates through the optimizer" {
  let df = plan_sales_df()
  // `is_in` as a filter over a projection: row-stable, so the optimizer sinks
  // it below the select — collect stays faithful to the eager chain.
  let inx = @expr.col("region").is_in([
    @types.Scalar::String("west"),
    @types.Scalar::String("north"),
  ])
  let proj = [@expr.col("region"), @expr.col("qty")]
  assert_eq(
    LazyFrame::LazyFrame(df).select(proj).filter(inx).collect(),
    df.select(proj).filter(inx),
  )
  // `is_between` inside an aggregation, with the `is_in` key-filter above it:
  // pushing that filter below the aggregate walks `group_cell_stable` over the
  // `is_between` cell and `row_stable` over the `is_in` predicate, and the
  // result must still match eager.
  let keys = [@expr.col("region")]
  let aggs = [
    @expr.col("qty")
    .sum()
    .is_between(@expr.lit_int(0), @expr.lit_int(1000))
    .with_alias("ok"),
  ]
  let plan = LazyFrame::LazyFrame(df).group_by(keys).agg(aggs).filter(inx)
  assert_eq(plan.collect(), df.group_by(keys).agg(aggs).filter(inx))
  assert_eq(plan.collect().check_invariants(), Ok(()))
}

///|
test "a dtype-changing map under a grouped reduction collects like eager" {
  // The deferred dtype probe must behave identically through the lazy
  // Aggregate node: the closure's Int output types the reduction, not the
  // Map's String input column.
  let df = DataFrame::DataFrame([
    @series.Series::from_strings("g", ["x", "x", "y"]),
    @series.Series::from_strings("s", ["a", "bb", "ccc"]),
  ])
  let strlen = @expr.col("s").map_elements(label="len", s => {
    match s {
      @types.Scalar::String(v) => @types.Scalar::Int(v.length().to_int64())
      _ => @types.Scalar::Null
    }
  })
  let aggs = [strlen.sum().with_alias("total")]
  let out = LazyFrame::LazyFrame(df)
    .group_by([@expr.col("g")])
    .agg(aggs)
    .collect()
  assert_eq(out, df.group_by([@expr.col("g")]).agg(aggs))
  assert_eq(out.get_column("total").to_scalars(), [
    @types.Scalar::Int(3),
    @types.Scalar::Int(3),
  ])
}

///|
test "a batched map collects like eager, row-wise and as a group reduction" {
  let df = DataFrame::DataFrame([
    @series.Series::from_strings("g", ["x", "x", "y"]),
    @series.Series::from_ints("v", [10, 20, 30]),
  ])
  // Row-wise (returns_scalar=false) through with_columns.
  let doubled = @expr.col("v").map_batches(label="double", s => {
    @series.Series::from_ints(
      s.name(),
      s
      .to_scalars()
      .map(sc => {
        match sc {
          @types.Scalar::Int(x) => x * 2
          _ => 0
        }
      }),
    )
  })
  let rowwise = LazyFrame::LazyFrame(df).with_columns([doubled.with_alias("v2")])
  assert_eq(rowwise.collect(), df.with_columns([doubled.with_alias("v2")]))
  // Reducing (returns_scalar=true) as a custom aggregation.
  let total = @expr.col("v").map_batches(label="sum", returns_scalar=true, s => {
    @series.Series::from_ints("sum", [s.sum().as_int()])
  })
  let reduced = LazyFrame::LazyFrame(df)
    .group_by([@expr.col("g")])
    .agg([total.with_alias("t")])
  assert_eq(
    reduced.collect(),
    df.group_by([@expr.col("g")]).agg([total.with_alias("t")]),
  )
}

///|
test "nested self-joins execute each shared subplan once, not once per occurrence" {
  // `lf.join(lf, …)` shares one plan object under both Join inputs; 26
  // nestings make a DAG whose tree expansion holds 2^26 nodes. The
  // memoised executor runs each distinct node once, so this collects
  // instantly and equals the eager chain — the per-occurrence fold
  // OOM-aborted at depth ~24.
  let df = DataFrame::DataFrame([@series.Series::from_ints("a", [1])])
  let opts = JoinOptions::on([@expr.col("a")])
  let mut lf = LazyFrame::LazyFrame(df)
  let mut eager = df
  for _ in 0..<26 {
    lf = lf.join(lf, opts)
    eager = eager.join(eager, opts)
  }
  let out = lf.collect()
  assert_eq(out, eager)
  assert_eq(out.check_invariants(), Ok(()))
}

///|
test "a shared subplan renders once, with a marker on re-encounter" {
  // The right Join input is the same node object as the left, so the
  // printer marks the repeat instead of re-expanding it — explain stays
  // linear (and total) on DAG-shaped plans.
  let df = DataFrame::DataFrame([@series.Series::from_ints("a", [1])])
  let shared = LazyFrame::LazyFrame(df).filter(
    @expr.col("a").gt(@expr.lit_int(0)),
  )
  let joined = shared.join(shared, JoinOptions::on([@expr.col("a")]))
  inspect(
    joined.explain(),
    content=(
      #|JOIN Inner on [col(a)]
      #|  FILTER (col(a) > 0)
      #|    SCAN [1×1]
      #|  FILTER (col(a) > 0) (shared, rendered above)
    ),
  )
  // A DAG-shaped plan skips the rewrite passes (the tree-wise rebuild
  // would duplicate every shared subplan), so the optimized view is the
  // as-built plan under a leading note that says so — without it the
  // identical tree would read as optimized.
  assert_eq(
    joined.explain(optimized=true),
    "NOTE: shared subplan — optimization skipped; the tree below is the as-built plan\n" +
    joined.explain(),
  )
  // Two equal-but-separate builds share nothing, so both sides expand.
  let left = LazyFrame::LazyFrame(df).filter(
    @expr.col("a").gt(@expr.lit_int(0)),
  )
  let right = LazyFrame::LazyFrame(df).filter(
    @expr.col("a").gt(@expr.lit_int(0)),
  )
  let separate = left.join(right, JoinOptions::on([@expr.col("a")]))
  inspect(
    separate.explain(),
    content=(
      #|JOIN Inner on [col(a)]
      #|  FILTER (col(a) > 0)
      #|    SCAN [1×1]
      #|  FILTER (col(a) > 0)
      #|    SCAN [1×1]
    ),
  )
}

///|
test "builders copy their array arguments — later mutation is unobservable" {
  let df = plan_sales_df()
  let sel = [@expr.col("qty")]
  let planned_select = LazyFrame::LazyFrame(df).select(sel)
  sel.clear()
  assert_eq(planned_select.collect(), df.select([@expr.col("qty")]))
  let derived = [(@expr.col("qty") * @expr.lit_int(2)).with_alias("dbl")]
  let planned_wc = LazyFrame::LazyFrame(df).with_columns(derived)
  ignore(derived.pop())
  assert_eq(
    planned_wc.collect(),
    df.with_columns([(@expr.col("qty") * @expr.lit_int(2)).with_alias("dbl")]),
  )
  let keys = [(@expr.col("qty"), true, true)]
  let planned_sort = LazyFrame::LazyFrame(df).sort(keys)
  keys.clear()
  assert_eq(planned_sort.collect(), df.sort([(@expr.col("qty"), true, true)]))
  let dropped = [@expr.col("bonus")]
  let planned_drop = LazyFrame::LazyFrame(df).drop(dropped)
  dropped.push(@expr.col("qty"))
  assert_eq(planned_drop.collect(), df.drop([@expr.col("bonus")]))
  let pairs = [("qty", "quantity")]
  let planned_rename = LazyFrame::LazyFrame(df).rename(pairs)
  pairs.push(("region", "zone"))
  assert_eq(planned_rename.collect(), df.rename([("qty", "quantity")]))
  let subset = [@expr.col("bonus")]
  let planned_dn = LazyFrame::LazyFrame(df).drop_nulls(subset~)
  subset.clear()
  assert_eq(planned_dn.collect(), df.drop_nulls(subset=[@expr.col("bonus")]))
  let gkeys = [@expr.col("region")]
  let aggs = [@expr.col("qty").sum().with_alias("total")]
  let grouped = LazyFrame::LazyFrame(df).group_by(gkeys)
  gkeys.clear()
  let planned_agg = grouped.agg(aggs)
  aggs.clear()
  assert_eq(
    planned_agg.collect(),
    df
    .group_by([@expr.col("region")])
    .agg([@expr.col("qty").sum().with_alias("total")]),
  )
}

///|
test "the column / row verbs collect to their eager equivalents" {
  let df = plan_sales_df()
  assert_eq(
    LazyFrame::LazyFrame(df).drop([@expr.col("bonus")]).collect(),
    df.drop([@expr.col("bonus")]),
  )
  assert_eq(
    LazyFrame::LazyFrame(df).rename([("qty", "quantity")]).collect(),
    df.rename([("qty", "quantity")]),
  )
  assert_eq(
    LazyFrame::LazyFrame(df).rename_with(name => "col_\{name}").collect(),
    df.rename_with(name => "col_\{name}"),
  )
  assert_eq(LazyFrame::LazyFrame(df).reverse().collect(), df.reverse())
  assert_eq(
    LazyFrame::LazyFrame(df).with_row_index().collect(),
    df.with_row_index(),
  )
  assert_eq(
    LazyFrame::LazyFrame(df).with_row_index(name="row", offset=5).collect(),
    df.with_row_index(name="row", offset=5),
  )
  // A colliding counter name is a build-time no-op that fails at collect.
  assert_true(
    (Ok(LazyFrame::LazyFrame(df).with_row_index(name="region").collect()) catch {
      e => Err(e)
    })
    is Err(@types.DataError::DuplicateColumn("region")),
  )
  assert_eq(LazyFrame::LazyFrame(df).unique().collect(), df.unique())
  // Every keep strategy matches its eager counterpart, so the lazy verb is a
  // faithful deferral rather than a first-only shortcut.
  for keep in [KeepStrategy::First, KeepStrategy::Last, KeepStrategy::None] {
    assert_eq(
      LazyFrame::LazyFrame(df).unique(keep~).collect(),
      df.unique(keep~),
    )
  }
  // A subset key defers the same way, and an unknown name surfaces at collect.
  assert_eq(
    LazyFrame::LazyFrame(df).unique(subset=[@expr.col("region")]).collect(),
    df.unique(subset=[@expr.col("region")]),
  )
  assert_true(
    (Ok(LazyFrame::LazyFrame(df).unique(subset=[@expr.col("nope")]).collect()) catch {
      e => Err(e)
    })
    is Err(@types.DataError::ColumnNotFound("nope")),
  )
  assert_eq(LazyFrame::LazyFrame(df).drop_nulls().collect(), df.drop_nulls())
  assert_eq(
    LazyFrame::LazyFrame(df).drop_nulls(subset=[@expr.col("bonus")]).collect(),
    df.drop_nulls(subset=[@expr.col("bonus")]),
  )
  // Frame-wide fill_null fills the dtype-compatible columns (the Int `bonus`).
  assert_eq(
    LazyFrame::LazyFrame(df).fill_null(@types.Scalar::Int(0)).collect(),
    df.fill_null(@types.Scalar::Int(0)),
  )
}

///|
test "the column / row verbs render in explain, with each fill-value form" {
  let df = plan_sales_df()
  inspect(
    LazyFrame::LazyFrame(df).drop([@expr.col("bonus")]).explain(),
    content=(
      #|DROP [col(bonus)]
      #|  SCAN [4×3]
    ),
  )
  inspect(
    LazyFrame::LazyFrame(df).rename([("qty", "quantity")]).explain(),
    content=(
      #|RENAME ["qty" -> "quantity"]
      #|  SCAN [4×3]
    ),
  )
  // The callable form's closure is opaque, so it renders as a bare label.
  inspect(
    LazyFrame::LazyFrame(df).rename_with(name => "col_\{name}").explain(),
    content=(
      #|RENAME_WITH
      #|  SCAN [4×3]
    ),
  )
  inspect(
    LazyFrame::LazyFrame(df).reverse().explain(),
    content=(
      #|REVERSE
      #|  SCAN [4×3]
    ),
  )
  // The counter's name is always shown; a non-zero offset is appended.
  inspect(
    LazyFrame::LazyFrame(df).with_row_index().explain(),
    content=(
      #|WITH_ROW_INDEX "index"
      #|  SCAN [4×3]
    ),
  )
  inspect(
    LazyFrame::LazyFrame(df).with_row_index(name="row", offset=5).explain(),
    content=(
      #|WITH_ROW_INDEX "row" offset=5
      #|  SCAN [4×3]
    ),
  )
  inspect(
    LazyFrame::LazyFrame(df).unique().explain(),
    content=(
      #|UNIQUE
      #|  SCAN [4×3]
    ),
  )
  // A non-default keep strategy shows in the plan line; the default stays bare.
  inspect(
    LazyFrame::LazyFrame(df).unique(keep=Last).explain(),
    content=(
      #|UNIQUE keep=Last
      #|  SCAN [4×3]
    ),
  )
  inspect(
    LazyFrame::LazyFrame(df).unique(keep=None).explain(),
    content=(
      #|UNIQUE keep=None
      #|  SCAN [4×3]
    ),
  )
  // A subset key renders next to the verb, before any keep marker.
  inspect(
    LazyFrame::LazyFrame(df).unique(subset=[@expr.col("region")]).explain(),
    content=(
      #|UNIQUE ON [col(region)]
      #|  SCAN [4×3]
    ),
  )
  inspect(
    LazyFrame::LazyFrame(df)
    .unique(subset=[@expr.col("region")], keep=Last)
    .explain(),
    content=(
      #|UNIQUE ON [col(region)] keep=Last
      #|  SCAN [4×3]
    ),
  )
  inspect(
    LazyFrame::LazyFrame(df).drop_nulls().explain(),
    content=(
      #|DROP_NULLS
      #|  SCAN [4×3]
    ),
  )
  inspect(
    LazyFrame::LazyFrame(df).drop_nulls(subset=[@expr.col("bonus")]).explain(),
    content=(
      #|DROP_NULLS [col(bonus)]
      #|  SCAN [4×3]
    ),
  )
  // fill_null renders every scalar value form (through
  // the shared scalar-display renderer), including a whole-valued Float, which
  // keeps its `.0` so it stays distinct from an Int literal.
  inspect(
    LazyFrame::LazyFrame(df).fill_null(@types.Scalar::Int(0)).explain(),
    content=(
      #|FILL_NULL 0
      #|  SCAN [4×3]
    ),
  )
  inspect(
    LazyFrame::LazyFrame(df).fill_null(@types.Scalar::Float(1.5)).explain(),
    content=(
      #|FILL_NULL 1.5
      #|  SCAN [4×3]
    ),
  )
  inspect(
    LazyFrame::LazyFrame(df).fill_null(@types.Scalar::Float(1.0)).explain(),
    content=(
      #|FILL_NULL 1.0
      #|  SCAN [4×3]
    ),
  )
  // Negative zero keeps its sign — the two zeros evaluate observably
  // differently under division, so the plan line must distinguish them.
  inspect(
    LazyFrame::LazyFrame(df).fill_null(@types.Scalar::Float(-0.0)).explain(),
    content=(
      #|FILL_NULL -0.0
      #|  SCAN [4×3]
    ),
  )
  inspect(
    LazyFrame::LazyFrame(df).fill_null(@types.Scalar::Bool(true)).explain(),
    content=(
      #|FILL_NULL true
      #|  SCAN [4×3]
    ),
  )
  inspect(
    LazyFrame::LazyFrame(df).fill_null(@types.Scalar::String("x")).explain(),
    content=(
      #|FILL_NULL "x"
      #|  SCAN [4×3]
    ),
  )
  inspect(
    LazyFrame::LazyFrame(df).fill_null(@types.Scalar::Null).explain(),
    content=(
      #|FILL_NULL null
      #|  SCAN [4×3]
    ),
  )
}

///|
test "a scan-source path with control characters is escaped in explain" {
  // A hostile file path cannot inject a control sequence or a line break into
  // a rendered plan: the ESC and the newline both become escapes, so the line stays single and safe.
  inspect(
    @io.scan_csv("a\u{1b}\nb").explain(),
    content=(
      #|SCAN_CSV "a\u001b\nb"
    ),
  )
}

///|
test "head, tail, and limit inherit the eager total clamp" {
  let df = plan_sales_df()
  // Beyond the frame: every row survives, nothing raises.
  assert_eq(LazyFrame::LazyFrame(df).head(100).collect(), df)
  assert_eq(LazyFrame::LazyFrame(df).tail(100).collect(), df)
  // Beyond the frame: every row survives, nothing raises. A negative n
  // drops from the opposite end, mirroring the eager verbs.
  assert_eq(LazyFrame::LazyFrame(df).head(-1).collect(), df.head(-1))
  assert_eq(LazyFrame::LazyFrame(df).head(-1).collect().nrows(), df.nrows() - 1)
  // limit is head under its SQL name.
  assert_eq(LazyFrame::LazyFrame(df).limit(2).collect(), df.head(2))
}

///|
test "every join type collects to its eager equivalent" {
  let l = orders_df()
  let r = cities_df()
  for how in [JoinType::Inner, JoinType::Left, JoinType::Right, JoinType::Outer] {
    let opts = JoinOptions::on([@expr.col("id")], how~)
    assert_eq(
      LazyFrame::LazyFrame(l).join(LazyFrame::LazyFrame(r), opts).collect(),
      l.join(r, opts),
    )
  }
  let cross = JoinOptions::cross()
  assert_eq(
    LazyFrame::LazyFrame(l).join(LazyFrame::LazyFrame(r), cross).collect(),
    l.join(r, cross),
  )
}

///|
test "a composite pipeline collects equal to the eager chain" {
  let df = plan_sales_df()
  let predicate = @expr.col("qty").gt(@expr.lit_int(10))
  let derived = [(@expr.col("qty") - @expr.col("bonus")).with_alias("net")]
  let keys = [(@expr.col("net"), true, true)]
  let projection = [@expr.col("region"), @expr.col("net")]
  let lazy_out = LazyFrame::LazyFrame(df)
    .filter(predicate)
    .with_columns(derived)
    .sort(keys)
    .select(projection)
    .head(2)
    .collect()
  let eager_out = df
    .filter(predicate)
    .with_columns(derived)
    .sort(keys)
    .select(projection)
    .head(2)
  assert_eq(lazy_out, eager_out)
  assert_eq(lazy_out.check_invariants(), Ok(()))
}

///|
test "join inputs run their own deferred sub-pipelines" {
  let l = orders_df()
  let r = cities_df()
  let amount_gate = @expr.col("amount").ge(@expr.lit_int(20))
  let opts = JoinOptions::on([@expr.col("id")], how=JoinType::Left)
  let lazy_out = LazyFrame::LazyFrame(l)
    .filter(amount_gate)
    .join(LazyFrame::LazyFrame(r).head(2), opts)
    .collect()
  assert_eq(lazy_out, l.filter(amount_gate).join(r.head(2), opts))
  assert_eq(lazy_out.check_invariants(), Ok(()))
}

///|
test "join on left_on / right_on and derived keys collects to the eager equivalent" {
  let l = DataFrame::DataFrame([
    @series.Series::from_ints("lk", [1, 2, 3]),
    @series.Series::from_strings("lv", ["a", "b", "c"]),
  ])
  let r = DataFrame::DataFrame([
    @series.Series::from_ints("rk", [2, 3, 4]),
    @series.Series::from_ints("rv", [20, 30, 40]),
  ])
  // Differently-named keys via left_on / right_on.
  let sided = JoinOptions::left_on([@expr.col("lk")], right_on=[@expr.col("rk")])
  assert_eq(
    LazyFrame::LazyFrame(l).join(LazyFrame::LazyFrame(r), sided).collect(),
    l.join(r, sided),
  )
  // A derived key on the right side, paired with a bare left key.
  let derived = JoinOptions::left_on([@expr.col("lk")], right_on=[
    @expr.col("rk") - @expr.lit_int(1),
  ])
  assert_eq(
    LazyFrame::LazyFrame(l).join(LazyFrame::LazyFrame(r), derived).collect(),
    l.join(r, derived),
  )
}

///|
test "builders share structure: extending a plan leaves the base intact" {
  let df = plan_sales_df()
  let predicate = @expr.col("qty").gt(@expr.lit_int(10))
  let base = LazyFrame::LazyFrame(df).filter(predicate)
  let eager = df.filter(predicate)
  // Two diverging extensions of the same base…
  let first = base.head(2)
  let last = base.tail(1)
  assert_not_eq(first.collect(), last.collect())
  assert_eq(first.collect(), eager.head(2))
  assert_eq(last.collect(), eager.tail(1))
  // …and the base plan itself is untouched by either.
  assert_eq(base.collect(), eager)
}

///|
test "building a doomed plan succeeds; the error waits for collect" {
  let plan = LazyFrame::LazyFrame(plan_sales_df()).filter(
    @expr.col("zzz").gt(@expr.lit_int(0)),
  )
  // Building and introspecting are total even though collecting will fail
  // — inspect first, compute later.
  assert_eq(plan.explain(), "FILTER (col(zzz) > 0)\n  SCAN [4×3]")
  assert_eq(
    Ok(plan.collect()) catch {
      e => Err(e)
    },
    Err(@types.DataError::ColumnNotFound("zzz")),
  )
}

///|
test "collect surfaces the eager operators' errors unchanged" {
  let df = plan_sales_df()
  // Non-Bool predicate → the eager filter TypeMismatch.
  assert_eq(
    Ok(LazyFrame::LazyFrame(df).filter(@expr.col("qty")).collect()) catch {
      e => Err(e)
    },
    Err(
      @types.DataError::TypeMismatch(
        @types.TypeMismatchDetail::Message(
          "filter predicate must be Bool, got Int",
        ),
      ),
    ),
  )
  // Saturating slice windows collect to what the eager verb produces —
  // saturation against the collected height, never an error.
  assert_eq(
    LazyFrame::LazyFrame(df).slice(2, length=99).collect(),
    df.slice(2, length=99),
  )
  assert_eq(LazyFrame::LazyFrame(df).slice(-1).collect(), df.slice(-1))
  assert_eq(
    LazyFrame::LazyFrame(df).slice(0, length=-1).collect(),
    df.slice(0, length=-1),
  )
  let bad_keys = [(@expr.col("zzz"), false, false)]
  assert_eq(
    Ok(LazyFrame::LazyFrame(df).sort(bad_keys).collect()) catch {
      e => Err(e)
    },
    Ok(df.sort(bad_keys)) catch {
      e => Err(e)
    },
  )
}

///|
test "a deferred group-by collects to the eager agg equivalent" {
  let df = plan_sales_df()
  let aggs = [
    @expr.col("qty").sum().with_alias("total"),
    @expr.col("bonus").mean().with_alias("avg_bonus"),
    (@expr.col("qty") * @expr.col("bonus")).sum().with_alias("weighted"),
    (@expr.col("qty").max() - @expr.col("qty").min()).with_alias("spread"),
  ]
  let lazy_out = LazyFrame::LazyFrame(df)
    .group_by([@expr.col("region")])
    .agg(aggs)
    .collect()
  assert_eq(lazy_out, df.group_by([@expr.col("region")]).agg(aggs))
  assert_eq(lazy_out.check_invariants(), Ok(()))
}

///|
test "a deferred derived-key group-by collects to the eager equivalent" {
  let df = plan_sales_df()
  // The grouping key is an expression, not a bare column: bucket on
  // qty > 50. Both faces evaluate it at collect / call time, so the lazy
  // result stays equal to the eager one.
  let keys = [@expr.col("qty").gt(@expr.lit_int(50)).with_alias("big")]
  let aggs = [@expr.col("qty").sum().with_alias("total")]
  let lazy_out = LazyFrame::LazyFrame(df).group_by(keys).agg(aggs).collect()
  assert_eq(lazy_out, df.group_by(keys).agg(aggs))
  assert_eq(lazy_out.check_invariants(), Ok(()))
}

///|
test "multi-key and empty aggregation lists mirror eager group-by" {
  let df = plan_sales_df()
  let count = [@expr.col("bonus").count().with_alias("n")]
  assert_eq(
    LazyFrame::LazyFrame(df)
    .group_by([@expr.col("region"), @expr.col("qty")])
    .agg(count)
    .collect(),
    df.group_by([@expr.col("region"), @expr.col("qty")]).agg(count),
  )
  // No aggregations: the distinct-over-keys frame, exactly as eager.
  assert_eq(
    LazyFrame::LazyFrame(df).group_by([@expr.col("region")]).agg([]).collect(),
    df.group_by([@expr.col("region")]).agg([]),
  )
}

///|
test "a group-by pipeline composes with the other deferred verbs" {
  let df = plan_sales_df()
  let predicate = @expr.col("qty").gt(@expr.lit_int(10))
  let derived = [(@expr.col("qty") * @expr.lit_int(2)).with_alias("dbl")]
  let aggs = [@expr.col("dbl").sum().with_alias("total")]
  let keys = [(@expr.col("total"), true, true)]
  let lazy_out = LazyFrame::LazyFrame(df)
    .filter(predicate)
    .with_columns(derived)
    .group_by([@expr.col("region")])
    .agg(aggs)
    .sort(keys)
    .head(1)
    .collect()
  let eager_out = df
    .filter(predicate)
    .with_columns(derived)
    .group_by([@expr.col("region")])
    .agg(aggs)
    .sort(keys)
    .head(1)
  assert_eq(lazy_out, eager_out)
  assert_eq(lazy_out.check_invariants(), Ok(()))
}

///|
test "one LazyGroupBy serves diverging aggregations" {
  let df = plan_sales_df()
  let grouped = LazyFrame::LazyFrame(df).group_by([@expr.col("region")])
  let total = [@expr.col("qty").sum().with_alias("total")]
  let n = [@expr.col("qty").count().with_alias("n")]
  // Two aggregations off the same LazyGroupBy fork the plan — neither
  // disturbs the other, like every other shared builder.
  assert_eq(
    grouped.agg(total).collect(),
    df.group_by([@expr.col("region")]).agg(total),
  )
  assert_eq(grouped.agg(n).collect(), df.group_by([@expr.col("region")]).agg(n))
}

///|
test "group-by building is total; the errors wait for collect" {
  let df = plan_sales_df()
  // Missing key: the plan builds and explains, then collect surfaces the
  // eager group_by's ColumnNotFound.
  let missing = LazyFrame::LazyFrame(df).group_by([@expr.col("zzz")]).agg([])
  assert_eq(missing.explain(), "AGGREGATE [] BY [col(zzz)]\n  SCAN [4×3]")
  assert_eq(
    Ok(missing.collect()) catch {
      e => Err(e)
    },
    Err(@types.DataError::ColumnNotFound("zzz")),
  )
  // Repeated key → the eager group_by DuplicateColumn, at the repeat.
  assert_eq(
    Ok(
      LazyFrame::LazyFrame(df)
      .group_by([@expr.col("region"), @expr.col("region")])
      .agg([])
      .collect(),
    ) catch {
      e => Err(e)
    },
    Err(@types.DataError::DuplicateColumn("region")),
  )
  // A bare column is not reduction-shaped → the eager agg
  // InvalidOperation, message for message.
  assert_eq(
    Ok(
      LazyFrame::LazyFrame(df)
      .group_by([@expr.col("region")])
      .agg([@expr.col("qty")])
      .collect(),
    ) catch {
      e => Err(e)
    },
    Ok(df.group_by([@expr.col("region")]).agg([@expr.col("qty")])) catch {
      e => Err(e)
    },
  )
  // Summing a String column → the eager agg TypeMismatch.
  assert_eq(
    Ok(
      LazyFrame::LazyFrame(df)
      .group_by([@expr.col("qty")])
      .agg([@expr.col("region").sum()])
      .collect(),
    ) catch {
      e => Err(e)
    },
    Ok(df.group_by([@expr.col("qty")]).agg([@expr.col("region").sum()])) catch {
      e => Err(e)
    },
  )
}

///|
test "a zero-row source aggregates to zero groups" {
  let df = DataFrame::DataFrame([
    @series.Series::from_ints("qty", []),
    @series.Series::from_strings("region", []),
  ])
  let aggs = [@expr.col("qty").sum().with_alias("total")]
  let lazy_out = LazyFrame::LazyFrame(df)
    .group_by([@expr.col("region")])
    .agg(aggs)
    .collect()
  assert_eq(lazy_out, df.group_by([@expr.col("region")]).agg(aggs))
  assert_eq(lazy_out.shape(), (0, 2))
  assert_eq(lazy_out.check_invariants(), Ok(()))
}

///|
test "a zero-row source flows through the whole pipeline" {
  let df = DataFrame::DataFrame([
    @series.Series::from_ints("qty", []),
    @series.Series::from_strings("region", []),
  ])
  let predicate = @expr.col("qty").gt(@expr.lit_int(0))
  let derived = [(@expr.col("qty") * @expr.lit_int(2)).with_alias("dbl")]
  let lazy_out = LazyFrame::LazyFrame(df)
    .filter(predicate)
    .with_columns(derived)
    .head(5)
    .collect()
  let eager_out = df.filter(predicate).with_columns(derived).head(5)
  assert_eq(lazy_out, eager_out)
  assert_eq(lazy_out.shape(), (0, 3))
  assert_eq(lazy_out.check_invariants(), Ok(()))
}

///|
test "the directional fills and fill_nan collect to their eager equivalents" {
  let df = plan_sales_df()
  assert_eq(
    LazyFrame::LazyFrame(df).fill_null_forward().collect(),
    df.fill_null_forward(),
  )
  assert_eq(
    LazyFrame::LazyFrame(df).fill_null_forward(limit=1).collect(),
    df.fill_null_forward(limit=1),
  )
  assert_eq(
    LazyFrame::LazyFrame(df).fill_null_backward(limit=1).collect(),
    df.fill_null_backward(limit=1),
  )
  assert_eq(
    LazyFrame::LazyFrame(df).fill_null_backward().collect(),
    df.fill_null_backward(),
  )
  assert_eq(LazyFrame::LazyFrame(df).fill_nan(0.0).collect(), df.fill_nan(0.0))
  // The plan renders its own verb lines, the limit shown when set.
  let base = LazyFrame::LazyFrame(df)
  assert_eq(
    base.fill_null_forward().explain(),
    "FILL_NULL_FORWARD\n  SCAN [4×3]",
  )
  assert_eq(
    base.fill_null_backward(limit=2).explain(),
    "FILL_NULL_BACKWARD limit=2\n  SCAN [4×3]",
  )
  assert_eq(base.fill_nan(1.5).explain(), "FILL_NAN 1.5\n  SCAN [4×3]")
}

///|
test "pivot and unpivot collect to their eager equivalents" {
  let df = plan_sales_df()
  let keyed = DataFrame::DataFrame([
    @series.Series::from_strings("region", ["west", "west", "east"]),
    @series.Series::from_strings("quarter", ["q1", "q2", "q1"]),
    @series.Series::from_ints("sales", [10, 20, 30]),
  ])
  assert_eq(
    LazyFrame::LazyFrame(keyed)
    .pivot(on=[@expr.col("quarter")], index=[@expr.col("region")])
    .collect(),
    keyed.pivot(on=[@expr.col("quarter")], index=[@expr.col("region")]),
  )
  assert_eq(
    LazyFrame::LazyFrame(keyed)
    .pivot(
      on=[@expr.col("quarter")],
      index=[@expr.col("region")],
      aggregate_function=PivotAgg::Sum,
    )
    .collect(),
    keyed.pivot(
      on=[@expr.col("quarter")],
      index=[@expr.col("region")],
      aggregate_function=PivotAgg::Sum,
    ),
  )
  assert_eq(
    LazyFrame::LazyFrame(df).unpivot(index=[@expr.col("region")]).collect(),
    df.unpivot(index=[@expr.col("region")]),
  )
  // The reshapes print their full shape: on always, the optional lists and
  // the aggregation when named.
  let scans = "\n  SCAN [3×3]"
  assert_eq(
    LazyFrame::LazyFrame(keyed)
    .pivot(on=[@expr.col("quarter")], index=[@expr.col("region")])
    .explain(),
    "PIVOT ON [col(quarter)] INDEX [col(region)]\{scans}",
  )
  assert_eq(
    LazyFrame::LazyFrame(keyed)
    .pivot(
      on=[@expr.col("quarter")],
      index=[@expr.col("region")],
      aggregate_function=PivotAgg::Sum,
    )
    .explain(),
    "PIVOT ON [col(quarter)] INDEX [col(region)] AGG sum\{scans}",
  )
  assert_eq(
    LazyFrame::LazyFrame(df)
    .unpivot(index=[@expr.col("region")], variable_name="col", value_name="amt")
    .explain(),
    "UNPIVOT INDEX [col(region)] AS col/amt\n  SCAN [4×3]",
  )
  assert_eq(
    LazyFrame::LazyFrame(df).unpivot().explain(),
    "UNPIVOT AS variable/value\n  SCAN [4×3]",
  )
}

///|
test "the reshape payload arms and labels all render and collect" {
  let keyed = DataFrame::DataFrame([
    @series.Series::from_strings("region", ["west", "west", "east"]),
    @series.Series::from_strings("quarter", ["q1", "q2", "q1"]),
    @series.Series::from_ints("sales", [10, 20, 30]),
    @series.Series::from_ints("cost", [1, 2, 3]),
  ])
  let base = LazyFrame::LazyFrame(keyed)
  // The full payload — on, index, values, and each aggregation's label —
  // both collects and renders.
  let aggs : Array[PivotAgg] = [
    PivotAgg::First,
    PivotAgg::Last,
    PivotAgg::Sum,
    PivotAgg::Min,
    PivotAgg::Max,
    PivotAgg::Mean,
    PivotAgg::Median,
    PivotAgg::Len,
  ]
  let labels : Array[String] = [
    "first", "last", "sum", "min", "max", "mean", "median", "len",
  ]
  for (agg, label) in aggs.zip(labels) {
    let plan = base.pivot(
      on=[@expr.col("quarter")],
      index=[@expr.col("region")],
      values=[@expr.col("sales"), @expr.col("cost")],
      aggregate_function=agg,
    )
    assert_eq(
      plan.collect(),
      keyed.pivot(
        on=[@expr.col("quarter")],
        index=[@expr.col("region")],
        values=[@expr.col("sales"), @expr.col("cost")],
        aggregate_function=agg,
      ),
    )
    assert_eq(
      plan.explain(),
      "PIVOT ON [col(quarter)] INDEX [col(region)] VALUES [col(sales), col(cost)] AGG \{label}\n  SCAN [3×4]",
    )
  }
  // on without an index: the omission resolves at collect.
  let no_index = base.pivot(on=[@expr.col("quarter")], values=[
    @expr.col("sales"),
  ])
  assert_eq(
    no_index.collect(),
    keyed.pivot(on=[@expr.col("quarter")], values=[@expr.col("sales")]),
  )
  assert_eq(
    no_index.explain(),
    "PIVOT ON [col(quarter)] VALUES [col(sales)]\n  SCAN [3×4]",
  )
  // unpivot's four payload arms, each collecting to its eager twin.
  let wide = DataFrame::DataFrame([
    @series.Series::from_strings("k", ["a", "b"]),
    @series.Series::from_ints("x", [1, 2]),
    @series.Series::from_ints("y", [3, 4]),
  ])
  let w = LazyFrame::LazyFrame(wide)
  assert_eq(
    w.unpivot(on=[@expr.col("x"), @expr.col("y")]).collect(),
    wide.unpivot(on=[@expr.col("x"), @expr.col("y")]),
  )
  assert_eq(
    w.unpivot(on=[@expr.col("x")], index=[@expr.col("k")]).collect(),
    wide.unpivot(on=[@expr.col("x")], index=[@expr.col("k")]),
  )
  assert_eq(
    w.unpivot(index=[@expr.col("k")]).collect(),
    wide.unpivot(index=[@expr.col("k")]),
  )
  // The bare unpivot folds every column, k included — the String / Int
  // mix has no unifying dtype, so both layers raise the same TypeMismatch.
  assert_true(
    (Ok(w.unpivot().collect()) catch { e => Err(e) })
    is Err(@types.DataError::TypeMismatch(_)),
  )
  assert_eq(
    w.unpivot(on=[@expr.col("x")]).explain(),
    "UNPIVOT ON [col(x)] AS variable/value\n  SCAN [2×3]",
  )
}

///|
test "a pivot deferring neither side collects the eager omission error" {
  // The arm exists for plan completeness; the eager verb rejects both
  // sides omitted, so collect surfaces that error — parity even here.
  let keyed = DataFrame::DataFrame([
    @series.Series::from_strings("q", ["x", "y"]),
  ])
  assert_true(
    (Ok(LazyFrame::LazyFrame(keyed).pivot(on=[@expr.col("q")]).collect()) catch {
      e => Err(e)
    })
    is Err(@types.DataError::InvalidOperation(_)),
  )
}

///|
test "semi / anti joins defer and collect to their eager equivalents" {
  let left = DataFrame::DataFrame([@series.Series::from_ints("a", [1, 2, 3])])
  let right = DataFrame::DataFrame([@series.Series::from_ints("b", [2, 3, 4])])
  for how in [JoinType::Semi, JoinType::Anti] {
    let options = JoinOptions::left_on(
      [@expr.col("a")],
      right_on=[@expr.col("b")],
      how~,
    )
    let plan = LazyFrame::LazyFrame(left).join(
      LazyFrame::LazyFrame(right),
      options,
    )
    assert_eq(plan.collect(), left.join(right, options))
    // The how rides the join label.
    let label = if how is JoinType::Semi { "Semi" } else { "Anti" }
    assert_true(plan.explain().contains(label))
  }
}

///|
test "collect_batches answers collect's result in order" {
  // The streaming contract's value half: stacking the batches in order
  // yields exactly `collect`'s frame — same rows, same order — and the
  // stream exhausts cleanly.
  let lf = LazyFrame::LazyFrame(
      DataFrame::DataFrame([
        Series::from_int_options("v", [Some(1), None, Some(3), Some(2)]),
        Series::from_string_options("s", [Some("a"), Some("b"), None, Some("a")]),
      ]),
    )
    .filter(@expr.col("v").is_not_null())
    .with_columns([(@expr.col("v") * @expr.lit_int(2)).with_alias("d")])
  let stream = lf.collect_batches()
  let collected = lf.collect()
  let mut stacked = None
  let mut count = 0
  while true {
    match stream.next() {
      Some(batch) => {
        count = count + 1
        stacked = match stacked {
          None => Some(batch)
          Some(acc) => Some(acc.vstack(batch))
        }
      }
      None => break
    }
  }
  assert_true(count >= 1)
  let answer = match stacked {
    Some(acc) => acc
    None => fail("the stream answered no batch")
  }
  assert_eq(answer.shape(), collected.shape())
  assert_eq(answer.columns(), collected.columns())
  for name in collected.columns() {
    assert_eq(
      answer.get_column(name).to_scalars(),
      collected.get_column(name).to_scalars(),
    )
  }
}

///|
test "a plan ending in a blocking verb answers one batch" {
  // A sort reads every row before it answers any, so the streaming face
  // of a sorted plan is its whole frame — one batch, then exhaustion.
  let lf = LazyFrame::LazyFrame(
    DataFrame::DataFrame([Series::from_ints("v", [3, 1, 2])]),
  ).sort([(@expr.col("v"), false, false)])
  let stream = lf.collect_batches()
  let only = stream.next()
  assert_true(only is Some(_))
  match only {
    Some(batch) =>
      assert_eq(batch.get_column("v").to_scalars(), [
        @types.Scalar::Int(1),
        @types.Scalar::Int(2),
        @types.Scalar::Int(3),
      ])
    None => fail("just asserted a batch")
  }
  assert_true(stream.next() is None)
  assert_true(stream.next() is None)
}

///|
test "a shared-subplan stream answers its whole frame once" {
  // The DAG fallback keeps the interpreter's path, and its one batch is
  // the whole frame — the stacked batches still equal `collect`.
  let shared = LazyFrame::LazyFrame(
    DataFrame::DataFrame([Series::from_ints("k", [1, 2])]),
  ).filter(@expr.col("k").gt(@expr.lit_int(0)))
  let dag = shared.join(shared, JoinOptions::on([@expr.col("k")]))
  let stream = dag.collect_batches()
  let first = stream.next()
  assert_true(first is Some(_))
  assert_true(stream.next() is None)
  match first {
    Some(batch) => assert_eq(batch.shape(), dag.collect().shape())
    None => fail("just asserted a batch")
  }
}

///|
test "the first pull raises the read the builder never made" {
  // Nothing reads until the first `next` — the missing column's error
  // surfaces there, the same error `collect` raises.
  let lf = LazyFrame::LazyFrame(
    DataFrame::DataFrame([Series::from_ints("v", [1])]),
  ).filter(@expr.col("nope").gt(@expr.lit_int(0)))
  let pulled = Ok(ignore(lf.collect_batches().next())) catch { e => Err(e) }
  let collected = Ok(ignore(lf.collect())) catch { e => Err(e) }
  match (pulled, collected) {
    (Err(p), Err(c)) => assert_eq(p.to_string(), c.to_string())
    _ => fail("both entries were expected to fail")
  }
}

///|
test "a stateful rename_with closure runs once per column, whole-frame" {
  // Two observable hazards ride this shape: the optimizer's risk walk would
  // call the closure on the temporal column's name, and a per-batch rename
  // would call it again for each morsel (70_000 rows cross the 65_536-row
  // cap). Either would advance the counter ahead of collect's own call, so
  // the schema would disagree with the eager verb. The closure is opaque to
  // both: exactly one call per column, at collect's whole-frame rename.
  let n = 70_000
  let df = DataFrame::DataFrame([
    Series::from_date_options("ts", Array::makei(n, i => Some(i.to_int64()))),
    Series::from_ints("v", Array::makei(n, i => i.to_int64())),
  ])
  let calls : FixedArray[Int32] = [0]
  let suffix = () => {
    let k = calls[0]
    calls[0] = k + 1
    "x\{k}"
  }
  let collected = LazyFrame::LazyFrame(df)
    .rename_with(_ => suffix())
    .filter(@expr.lit_bool(true))
    .collect()
  assert_eq(calls[0], 2)
  let eager_calls : FixedArray[Int32] = [0]
  let eager_suffix = () => {
    let k = eager_calls[0]
    eager_calls[0] = k + 1
    "x\{k}"
  }
  let eager = df.rename_with(_ => eager_suffix()).filter(@expr.lit_bool(true))
  assert_eq(eager_calls[0], 2)
  assert_eq(collected.columns(), eager.columns())
  assert_eq(collected.nrows(), eager.nrows())
}
