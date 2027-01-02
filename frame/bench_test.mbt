// Micro-benchmarks for `DataFrame` operators — filter, with_columns, unique,
// inner join, sort, and group-by aggregation. Run them with `moon bench`;
// under `moon test` every block executes once, so the benches stay compiled
// and cannot bit-rot.

///|
/// An `n`-row fact frame: an integer `key` with 1000 distinct groups, a
/// scrambled integer `value`, and a float `fvalue`. The scramble is a cheap
/// wrap-on-overflow hash (no RNG in this toolchain), so `value` is unsorted.
/// Byte-identical twin: the lazy bench builds the same rows so its
/// eager-vs-lazy contrast stays comparable to these operator benches —
/// change one, change both.
fn fact_frame(n : Int32) -> DataFrame raise @types.DataError {
  let keys = Array::makei(n, i => (i % 1000).to_int64())
  let values = Array::makei(n, i => {
    let x = i.to_int64()
    (x * 2654435761L + 1013904223L) % 100000L
  })
  let fvalues = Array::makei(n, i => (i % 100000).to_double() * 1.5)
  DataFrame::DataFrame([
    Series::from_ints("key", keys),
    Series::from_ints("value", values),
    Series::from_floats("fvalue", fvalues),
  ])
}

///|
/// A `groups`-row dimension frame keyed by `key`, for the join benchmark.
fn dim_frame(groups : Int32) -> DataFrame raise @types.DataError {
  DataFrame::DataFrame([
    Series::from_ints("key", Array::makei(groups, i => i.to_int64())),
    Series::from_strings("kname", Array::makei(groups, i => "g\{i}")),
  ])
}

///|
test "frame light operators @ 100k" (b : @bench.T) {
  let n = 100000
  let df = fact_frame(n)
  let dim = dim_frame(1000)
  b.bench(name="filter/value>50k/\{n}", () => {
    b.keep(
      df.filter(@expr.col("value").gt(@expr.lit_int(50000L))) catch {
        _ => df
      },
    )
  })
  b.bench(name="with_columns/derived-bool/\{n}", () => {
    b.keep(
      df.with_columns([
        @expr.col("value").gt(@expr.lit_int(50000L)).with_alias("hot"),
      ]) catch {
        _ => df
      },
    )
  })
  b.bench(name="unique/\{n}", () => b.keep(df.unique() catch { _ => df }))
  b.bench(name="join/inner/1000-keys/\{n}", () => {
    b.keep(df.join(dim, JoinOptions::on([@expr.col("key")])) catch { _ => df })
  })
}

///|
test "frame sort scaling" (b : @bench.T) {
  for n in [1000, 100000, 1000000] {
    let df = fact_frame(n)
    b.bench(name="sort/value-asc/\{n}", () => {
      b.keep(df.sort([(@expr.col("value"), false, true)]) catch { _ => df })
    })
  }
}

///|
test "frame group_by+sum scaling" (b : @bench.T) {
  for n in [1000, 100000, 1000000] {
    let df = fact_frame(n)
    b.bench(name="group_by+sum/1000-groups/\{n}", () => {
      b.keep(
        df.group_by([@expr.col("key")]).agg([@expr.col("value").sum()]) catch {
          _ => df
        },
      )
    })
  }
}

// Micro-benchmarks contrasting eager and lazy execution of the same pipeline.
// The lazy path runs through the predicate/projection-pushdown optimizer
// before executing. Run them with `moon bench`; under `moon test` every block
// executes once, so the benches stay compiled and cannot bit-rot.
// The fixture `fact_frame` above is shared with the eager benches, so the
// eager side of each contrast below matches the operator benches over
// there — change one, change both.

///|
test "eager vs lazy: filter + group_by + sum @ 100k" (b : @bench.T) {
  let n = 100000
  let df = fact_frame(n)
  b.bench(name="eager/filter+groupby+sum/\{n}", () => {
    b.keep(
      df
      .filter(@expr.col("value").gt(@expr.lit_int(25000L)))
      .group_by([@expr.col("key")])
      .agg([@expr.col("value").sum()]) catch {
        _ => df
      },
    )
  })
  b.bench(name="lazy/filter+groupby+sum/\{n}", () => {
    b.keep(
      LazyFrame::LazyFrame(df)
      .filter(@expr.col("value").gt(@expr.lit_int(25000L)))
      .group_by([@expr.col("key")])
      .agg([@expr.col("value").sum()])
      .collect() catch {
        _ => df
      },
    )
  })
}

///|
test "lazy: projection + filter collect @ 100k" (b : @bench.T) {
  let n = 100000
  let df = fact_frame(n)
  b.bench(name="lazy/select+filter/\{n}", () => {
    b.keep(
      LazyFrame::LazyFrame(df)
      .filter(@expr.col("value").gt(@expr.lit_int(25000L)))
      .select([@expr.col("key"), @expr.col("value")])
      .collect() catch {
        _ => df
      },
    )
  })
}

///|
/// The star-share question, measured where it could cost: over a file
/// source. The same logical query spelled with a shared base — one
/// `scan_csv` value on both sides of the join, the natural CTE-style
/// reuse — against two independently built scans. Each row carries a
/// distinct `key`, so the join keeps the filtered rows instead of fanning
/// out on duplicate right-side keys. At 100k rows (eight columns, one
/// filter, a two-column right projection) the shared side is faster: the
/// memoised executor parses the file once for both consumers and the
/// optimizer keeps the shared scan node as a floor (it does not narrow it
/// into two private copies), while the independent pair parses it twice
/// (the absorbed filter still walks every row for its predicate columns,
/// and the narrowed right read is a second pass over the file). The
/// star-share exit is a tax only on shapes whose pushdown would save more
/// than a second parse — this pair pins the common shape where keeping the
/// shared scan whole is the better deal, the number any DAG rewrite that
/// splits shared scans would have to beat.
test "star-shared vs independent csv scans @ 100k" (b : @bench.T) {
  let n = 100000
  let fallback = fact_frame(1)
  let path = "_build/lazy_star_share_bench.csv"
  let buf = StringBuilder()
  buf.write_string("key,value,fvalue,c1,c2,c3,c4,c5\n")
  for i = 0; i < n; i = i + 1 {
    let x = i.to_int64()
    let value = (x * 2654435761L + 1013904223L) % 100000L
    buf.write_string("\{i},\{value},\{(i % 100000) * 15},pad\{i},x,y,z,w\n")
  }
  @fs.write_string_to_file(path, buf.to_string()) catch {
    @fs.IOError(msg) => raise @types.DataError::IoError(msg)
  }
  fn shared() -> DataFrame raise @types.DataError {
    let lf = @io.scan_csv(path)
    lf
    .filter(@expr.col("value").gt(@expr.lit_int(25000L)))
    .join(
      lf.select([@expr.col("key"), @expr.col("fvalue")]),
      JoinOptions::on([@expr.col("key")]),
    )
    .collect()
  }
  fn independent() -> DataFrame raise @types.DataError {
    let l = @io.scan_csv(path)
    let r = @io.scan_csv(path)
    l
    .filter(@expr.col("value").gt(@expr.lit_int(25000L)))
    .join(
      r.select([@expr.col("key"), @expr.col("fvalue")]),
      JoinOptions::on([@expr.col("key")]),
    )
    .collect()
  }
  // The two spellings are the same query: their results agree before the
  // timings mean anything.
  assert_eq(shared(), independent())
  b.bench(name="star-shared/memoised-single-parse/\{n}", () => {
    b.keep(shared() catch { _ => fallback })
  })
  b.bench(name="star-independent/pushdown-runs/\{n}", () => {
    b.keep(independent() catch { _ => fallback })
  })
}

///|
/// A frame carrying a low-cardinality string column (64 labels) in either a
/// short inline-sized distribution or a long common-prefix distribution, for
/// the string-buffer deep baseline.
fn string_dist_frame(
  n : Int32,
  long : Bool,
) -> DataFrame raise @types.DataError {
  let labels = Array::makei(n, i => {
    let code = (i % 64).to_string()
    if long {
      "region-name-" + code + "-with-a-long-padding-suffix-0123456789"
    } else {
      "c" + code
    }
  })
  let values = Array::makei(n, i => (i % 1000 * 7).to_int64())
  DataFrame::DataFrame([
    Series::from_strings("label", labels),
    Series::from_ints("value", values),
  ])
}

///|
test "frame strings: short vs long distribution @ 100k" (b : @bench.T) {
  let n = 100000
  let short = string_dist_frame(n, false)
  let long = string_dist_frame(n, true)
  let short_target = "c7"
  let long_target = "region-name-7-with-a-long-padding-suffix-0123456789"
  let sum_agg = [@expr.col("value").sum()]
  let sort_key = [(@expr.col("label"), false, true)]
  b.bench(name="filter/string-eq/short/\{n}", () => {
    b.keep(
      short.filter(@expr.col("label").eq(@expr.lit_str(short_target))) catch {
        _ => short
      },
    )
  })
  b.bench(name="filter/string-eq/long/\{n}", () => {
    b.keep(
      long.filter(@expr.col("label").eq(@expr.lit_str(long_target))) catch {
        _ => long
      },
    )
  })
  b.bench(name="group_by+sum/strings-short/\{n}", () => {
    b.keep(
      short.group_by([@expr.col("label")]).agg(sum_agg) catch {
        _ => short
      },
    )
  })
  b.bench(name="group_by+sum/strings-long/\{n}", () => {
    b.keep(long.group_by([@expr.col("label")]).agg(sum_agg) catch { _ => long })
  })
  b.bench(name="sort/strings-short/\{n}", () => {
    b.keep(short.sort(sort_key) catch { _ => short })
  })
  b.bench(name="sort/strings-long/\{n}", () => {
    b.keep(long.sort(sort_key) catch { _ => long })
  })
  let short_members : Array[@types.Scalar] = Array::makei(8, i => {
    @types.Scalar::String("c" + (i * 8).to_string())
  })
  let long_members : Array[@types.Scalar] = Array::makei(8, i => {
    @types.Scalar::String(
      "region-name-" +
      (i * 8).to_string() +
      "-with-a-long-padding-suffix-0123456789",
    )
  })
  b.bench(name="filter/string-in/short/\{n}", () => {
    b.keep(
      short.filter(@expr.col("label").is_in(short_members)) catch {
        _ => short
      },
    )
  })
  b.bench(name="filter/string-in/long/\{n}", () => {
    b.keep(
      long.filter(@expr.col("label").is_in(long_members)) catch {
        _ => long
      },
    )
  })
}

///|
/// A frame whose `key` column has one unique value per row — the
/// high-cardinality fixture for group_by / join scaling past one million
/// distinct groups.
fn high_card_frame(n : Int32) -> DataFrame raise @types.DataError {
  let keys = Array::makei(n, i => i.to_int64())
  let values = Array::makei(n, i => {
    let x = i.to_int64()
    (x * 2654435761L + 1013904223L) % 100000L
  })
  DataFrame::DataFrame([
    Series::from_ints("key", keys),
    Series::from_ints("value", values),
  ])
}

///|
/// The probe partner for the high-cardinality join benchmark: every key
/// matches one row with a small integer rank.
fn high_card_dim(n : Int32) -> DataFrame raise @types.DataError {
  DataFrame::DataFrame([
    Series::from_ints("key", Array::makei(n, i => i.to_int64())),
    Series::from_ints("rank", Array::makei(n, i => (i % 97).to_int64())),
  ])
}

///|
test "frame high-cardinality (>1M groups) @ 1M" (b : @bench.T) {
  let n = 1_048_576
  let df = high_card_frame(n)
  let dim = high_card_dim(n)
  b.bench(name="group_by+sum/unique-keys/\{n}", () => {
    b.keep(
      df.group_by([@expr.col("key")]).agg([@expr.col("value").sum()]) catch {
        _ => df
      },
    )
  })
  b.bench(name="join/inner/unique-keys/\{n}", () => {
    b.keep(df.join(dim, JoinOptions::on([@expr.col("key")])) catch { _ => df })
  })
}

///|
/// A miss-heavy inner join: the build side holds even keys and the probe
/// side odd keys in the same numeric range, so every probe misses inside
/// the build side's `[min, max]` and the dynamic Bloom filter answers the
/// miss before the SwissTable probe.
test "join selective miss filter @ 100k" (b : @bench.T) {
  let n = 100000
  let dim = DataFrame::DataFrame([
    Series::from_ints("key", Array::makei(n, i => (i * 2).to_int64())),
    Series::from_ints("rank", Array::makei(n, i => (i % 97).to_int64())),
  ])
  let probe = DataFrame::DataFrame([
    Series::from_ints("key", Array::makei(n, i => (i * 2 + 1).to_int64())),
    Series::from_ints("value", Array::makei(n, i => i.to_int64())),
  ])
  b.bench(name="join/inner/mismatched-keys/\{n}", () => {
    b.keep(
      probe.join(dim, JoinOptions::on([@expr.col("key")])) catch {
        _ => probe
      },
    )
  })
}

///|
test "optimizer: stacked filters, simplified predicates and streaming aggregation @ 100k" (
  b : @bench.T,
) {
  let n = 100000
  let df = fact_frame(n)
  let p1 = @expr.col("value").gt(@expr.lit_int(25000L))
  let p2 = @expr.col("value").lt(@expr.lit_int(75000L))
  let p3 = @expr.col("key").lt(@expr.lit_int(800L))
  let combined = p1 & p2 & p3
  b.bench(name="optimizer/stacked-filters/\{n}", () => {
    b.keep(
      LazyFrame::LazyFrame(df).filter(p1).filter(p2).filter(p3).collect() catch {
        _ => df
      },
    )
  })
  b.bench(name="optimizer/multi-predicate/\{n}", () => {
    b.keep(
      LazyFrame::LazyFrame(df).filter(combined).collect() catch {
        _ => df
      },
    )
  })
  let simplified = @expr.col("value").eq(@expr.lit_int(50000L)).not() &
    @expr.col("key").is_null().not()
  b.bench(name="optimizer/simplified-filter/\{n}", () => {
    b.keep(
      LazyFrame::LazyFrame(df).filter(simplified).collect() catch {
        _ => df
      },
    )
  })
  b.bench(name="optimizer/streaming-agg/\{n}", () => {
    b.keep(
      LazyFrame::LazyFrame(df)
      .filter(p1)
      .group_by([@expr.col("key")])
      .agg([
        @expr.col("value").sum(),
        @expr.col("value").mean(),
        @expr.col("value").n_unique(),
        @expr.col("value").median(),
      ])
      .collect() catch {
        _ => df
      },
    )
  })
}

///|
test "reshape: unpivot wide to long @ 100k rows x 4 on-columns" (b : @bench.T) {
  let n = 100000
  let keys = Array::makei(n, i => (i % 1000).to_int64())
  let a = Array::makei(n, i => i.to_int64())
  let c1 = Array::makei(n, i => (i * 3).to_int64())
  let c2 = Array::makei(n, i => (i * 5).to_int64())
  let c3 = Array::makei(n, i => (i * 7).to_int64())
  let wide = DataFrame::DataFrame([
    Series::from_ints("key", keys),
    Series::from_ints("a", a),
    Series::from_ints("b", c1),
    Series::from_ints("c", c2),
    Series::from_ints("d", c3),
  ])
  b.bench(name="unpivot/100000x4", () => {
    b.keep(wide.unpivot(index=[@expr.col("key")]) catch { _ => wide })
  })
}

///|
test "window: over aggregation and over group-length transform @ 100k" (
  b : @bench.T,
) {
  let n = 100000
  let df = fact_frame(n)
  let total = @expr.col("value")
    .sum()
    .over([@expr.col("key")])
    .with_alias("total")
  let cs = @expr.col("value")
    .cum_sum()
    .over([@expr.col("key")])
    .with_alias("cs")
  b.bench(name="window/over-sum/\{n}", () => {
    b.keep(df.with_columns([total]) catch { _ => df })
  })
  b.bench(name="window/over-cum-sum/\{n}", () => {
    b.keep(df.with_columns([cs]) catch { _ => df })
  })
}

///|
test "frame multi-key sort @ 100k" (b : @bench.T) {
  let n = 100000
  let df = fact_frame(n)
  let two = [(@expr.col("key"), false, true), (@expr.col("value"), true, true)]
  let three = [
    (@expr.col("key"), false, true),
    (@expr.col("fvalue"), false, true),
    (@expr.col("value"), true, true),
  ]
  b.bench(name="sort/two-keys/\{n}", () => {
    b.keep(df.sort(two) catch { _ => df })
  })
  b.bench(name="sort/three-keys/\{n}", () => {
    b.keep(df.sort(three) catch { _ => df })
  })
}

///|
test "drop_nulls @ 100k" (b : @bench.T) {
  let n = 100000
  let nullable = DataFrame::DataFrame([
    Series::from_int_options(
      "key",
      Array::makei(n, i => {
        if i % 7 == 0 {
          None
        } else {
          Some((i % 1000).to_int64())
        }
      }),
    ),
    Series::from_float_options(
      "fvalue",
      Array::makei(n, i => if i % 11 == 0 { None } else { Some(i.to_double()) }),
    ),
  ])
  let out = nullable.drop_nulls() catch { _ => nullable }
  b.bench(name="drop_nulls/\{n}", () => {
    b.keep(nullable.drop_nulls() catch { _ => out })
  })
}
