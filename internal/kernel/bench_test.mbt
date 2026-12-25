// Micro-benchmarks for the expression kernel — the vectorized column passes
// behind `eval_binary` / `eval_unary` / `eval_str` / `eval_positional` and
// the remaining expression entries. Run them with `moon bench`; under
// `moon test` every block executes once, so the benches stay compiled and
// cannot bit-rot.

///|
test "kernel numeric binary and unary @ 100k" (b : @bench.T) {
  let n = 100000
  let ints_a = @series.Series::from_ints(
    "a",
    Array::makei(n, i => {
      let x = i.to_int64()
      (x * 2654435761L + 1013904223L) % 100000L
    }),
  )
  let ints_b = @series.Series::from_ints(
    "b",
    Array::makei(n, i => (i % 1000 + 1).to_int64()),
  )
  let floats = @series.Series::from_floats(
    "f",
    Array::makei(n, i => (i % 100000).to_double() * 1.5),
  )
  let nullable = @series.Series::from_int_options(
    "a?",
    Array::makei(n, i => if i % 7 == 0 { None } else { Some(i.to_int64()) }),
  )
  let bools_a = @series.Series::from_bools(
    "p",
    Array::makei(n, i => i % 3 != 0),
  )
  let bools_b = @series.Series::from_bools(
    "q",
    Array::makei(n, i => i % 5 != 0),
  )
  let decimals = @series.Series::from_decimals(
    "d",
    Array::makei(n, i => Some(@types.Dec128::of_int64(i.to_int64()))),
  )
  let const_int = @series.Series::from_constant(
    "ci",
    @types.DataType::Int,
    @types.Scalar::Int(7L),
    n,
  ).unwrap()
  let const_float = @series.Series::from_constant(
    "cf",
    @types.DataType::Float,
    @types.Scalar::Float(1.5),
    n,
  ).unwrap()
  b.bench(name="kernel/binary/add-int/100000", () => {
    b.keep(eval_binary(@ir.BinOp::Add, ints_a, ints_b) catch { _ => ints_a })
  })
  b.bench(name="kernel/binary/add-int-const/100000", () => {
    b.keep(eval_binary(@ir.BinOp::Add, ints_a, const_int) catch { _ => ints_a })
  })
  b.bench(name="kernel/binary/mul-float/100000", () => {
    b.keep(eval_binary(@ir.BinOp::Mul, floats, floats) catch { _ => floats })
  })
  b.bench(name="kernel/binary/mul-float-const/100000", () => {
    b.keep(
      eval_binary(@ir.BinOp::Mul, floats, const_float) catch {
        _ => floats
      },
    )
  })
  b.bench(name="kernel/binary/gt-int/100000", () => {
    b.keep(eval_binary(@ir.BinOp::Gt, ints_a, ints_b) catch { _ => bools_a })
  })
  b.bench(name="kernel/binary/gt-int-const/100000", () => {
    b.keep(eval_binary(@ir.BinOp::Gt, ints_a, const_int) catch { _ => bools_a })
  })
  b.bench(name="kernel/binary/and-bool/100000", () => {
    b.keep(eval_binary(@ir.BinOp::And, bools_a, bools_b) catch { _ => bools_a })
  })
  b.bench(name="kernel/binary/add-int-nullable/100000", () => {
    b.keep(
      eval_binary(@ir.BinOp::Add, nullable, nullable) catch {
        _ => nullable
      },
    )
  })
  b.bench(name="kernel/binary/add-dec128/100000", () => {
    b.keep(
      eval_binary(@ir.BinOp::Add, decimals, decimals) catch {
        _ => decimals
      },
    )
  })
  b.bench(name="kernel/unary/abs-float/100000", () => {
    b.keep(eval_unary(@ir.UnOp::Abs, floats) catch { _ => floats })
  })
  b.bench(name="kernel/unary/is-null-nullable/100000", () => {
    b.keep(eval_unary(@ir.UnOp::IsNull, nullable) catch { _ => bools_a })
  })
}

///|
test "kernel string and temporal @ 100k" (b : @bench.T) {
  let n = 100000
  let strings = @series.Series::from_strings(
    "s",
    Array::makei(n, i => "row-\{i % 1000}-value"),
  )
  let dates = @series.Series::from_date_options(
    "d",
    Array::makei(n, i => Some((i % 20000).to_int64() - 10000L)),
  )
  let timestamps = @series.Series::from_timestamp_options(
    "ts",
    Array::makei(n, i => Some(i.to_int64() * 3_600_000_000L % 86_400_000_000L)),
  )
  let bools = @series.Series::from_bools("b", Array::makei(n, i => i % 2 == 0))
  b.bench(name="kernel/str/contains/100000", () => {
    b.keep(eval_str(@ir.StrOp::Contains("value"), strings) catch { _ => bools })
  })
  b.bench(name="kernel/str/starts-with/100000", () => {
    b.keep(
      eval_str(@ir.StrOp::StartsWith("row-"), strings) catch {
        _ => bools
      },
    )
  })
  b.bench(name="kernel/str/len-chars/100000", () => {
    b.keep(eval_str(@ir.StrOp::LenChars, strings) catch { _ => bools })
  })
  b.bench(name="kernel/str/to-uppercase/100000", () => {
    b.keep(eval_str(@ir.StrOp::ToUppercase, strings) catch { _ => strings })
  })
  b.bench(name="kernel/str/replace-all/100000", () => {
    b.keep(
      eval_str(@ir.StrOp::ReplaceAll("-", "_"), strings) catch {
        _ => strings
      },
    )
  })
  b.bench(name="kernel/unary/dt-year/100000", () => {
    b.keep(eval_unary(@ir.UnOp::DtYear, dates) catch { _ => dates })
  })
  b.bench(name="kernel/unary/dt-hour/100000", () => {
    b.keep(eval_unary(@ir.UnOp::DtHour, timestamps) catch { _ => timestamps })
  })
}

///|
test "kernel positional and predicates @ 100k" (b : @bench.T) {
  let n = 100000
  let ints = @series.Series::from_ints(
    "x",
    Array::makei(n, i => {
      let x = i.to_int64()
      (x * 2654435761L + 1013904223L) % 100000L
    }),
  )
  let floats = @series.Series::from_floats(
    "f",
    Array::makei(n, i => (i % 100000).to_double() * 1.5),
  )
  let bools = @series.Series::from_bools("b", Array::makei(n, i => i % 2 == 0))
  let members : Array[@types.Scalar] = Array::makei(100, i => {
    @types.Scalar::Int((i * 1000).to_int64())
  })
  let lo = @series.Series::from_ints("lo", [10000L])
  let hi = @series.Series::from_ints("hi", [50000L])
  let lower_bound = @series.Series::from_floats("lo", [1000.0])
  let upper_bound = @series.Series::from_floats("hi", [100000.0])
  b.bench(name="kernel/positional/shift-1/100000", () => {
    b.keep(
      eval_positional(@ir.PositionalOp::Shift(1, @types.Scalar::Null), ints) catch {
        _ => ints
      },
    )
  })
  b.bench(name="kernel/positional/cum-sum/100000", () => {
    b.keep(
      eval_positional(@ir.PositionalOp::CumSum(false), ints) catch {
        _ => ints
      },
    )
  })
  b.bench(name="kernel/positional/rolling-sum-100/100000", () => {
    b.keep(
      eval_positional(
        @ir.PositionalOp::Rolling(@ir.RollStat::Sum, 100, Some(100), false),
        ints,
      ) catch {
        _ => ints
      },
    )
  })
  b.bench(name="kernel/positional/ewm-mean/100000", () => {
    b.keep(
      eval_positional(
        @ir.PositionalOp::Ewm(@ir.EwmStat::EwmMean, 0.2, true, 1, false),
        floats,
      ) catch {
        _ => floats
      },
    )
  })
  b.bench(name="kernel/diff/1/100000", () => {
    b.keep(eval_diff(ints, 1) catch { _ => ints })
  })
  b.bench(name="kernel/predicate/is-in/100000", () => {
    b.keep(eval_is_in(ints, members.exact_view()) catch { _ => bools })
  })
  b.bench(name="kernel/predicate/is-between/100000", () => {
    b.keep(
      eval_is_between(ints, lo, hi, @types.ClosedInterval::Both) catch {
        _ => bools
      },
    )
  })
  b.bench(name="kernel/ternary/when/100000", () => {
    b.keep(eval_ternary(bools, ints, ints) catch { _ => ints })
  })
  b.bench(name="kernel/clip/float/100000", () => {
    b.keep(
      eval_clip(floats, lower=lower_bound, upper=upper_bound) catch {
        _ => floats
      },
    )
  })
}
