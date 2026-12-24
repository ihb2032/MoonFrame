///|
/// Differential fuzzer for the optimizer/executor equivalence contract over
/// the WIDENED data domain the fixed-shape example tests and the Int-only
/// `frame` properties never reach: frames carrying nulls, NaN, infinities,
/// signed zero, near-Double::MAX values, >2^53 integers, strings, and several
/// columns at once. The invariant under test is the
/// optimizer's own contract — `collect()` (which runs `optimize` in front of
/// the executor) is equal, with error parity, to the eager verb chain
/// it defers. Each case builds the SAME pipeline two ways: lazily (optimized)
/// and eagerly (the as-built reference), then asserts the two agree cell for
/// cell (NaN-aware), with error parity. Value equality is the contract: a
/// backend flip that changes a value surfaces in the cells, while the backend
/// tag itself is an implementation detail the oracle intentionally ignores.
///
/// Driven by core quickcheck: each case draws a rich frame and a pipeline
/// shape from `@gen` combinators, `check` runs the property over a fixed
/// sweep, and its `Shrink` pass collapses a failing case to a MINIMAL
/// counterexample — row-by-row for the data (and verb-by-verb for the
/// stacked pipelines). Modelling a row as a plain tuple of `Option`s lets
/// core `@shrink`'s built-in Array / tuple / Option instances do that row
/// shrinking for free, so a failure reports the smallest frame that still
/// diverges rather than an opaque seed number. The seed is pinned (37), so
/// the generated cases — and hence coverage — are reproducible run to run. The
/// generators bias hard toward the documented hazards — all-null groups,
/// signed-zero float keys, NaN/non-finite/extreme cells, dtype-changing maps
/// under grouped reductions, nullable derived columns whose nulls line up with
/// the rows a filter drops, and file projections matching no header. A per-test
/// `rewrites` counter guards
/// against a vacuous pass: the generators must actually exercise the pushdown
/// in a meaningful fraction of cases. `MOONFRAME_FUZZ_SCALE` multiplies each
/// test's fixed case count — CI sets it on every run, since the seeds are
/// fixed and the expanded sweep is seconds; absent, invalid, out-of-range
/// (the ceiling is 20), and non-positive values keep the bare scale of 1, so a
/// plain `moon test` stays at the baseline size.

///|
fn fuzz_scale() -> Int32 {
  match @env.get_env_var("MOONFRAME_FUZZ_SCALE") {
    Some(raw) =>
      match @text.parse_decimal_int_opt(raw) {
        Some(value) if value > 0L && value <= 20L => value.to_int()
        _ => 1
      }
    None => 1
  }
}

///|
/// The applicative lifts this fuzzer was written against (`liftA2` …
/// `liftA6`, once spelled `@gen.liftA*`) — rebuilt over the core
/// `Generator`'s zips, which is the combinators' canonical form; the
/// arities in use are kept so the generators below read as one lift each.
fn[A, B, C] liftA2(
  f : (A, B) -> C,
  ga : @gen.Generator[A],
  gb : @gen.Generator[B],
) -> @gen.Generator[C] {
  ga.zip_with(gb, f)
}

///|
fn[A, B, C, D] liftA3(
  f : (A, B, C) -> D,
  ga : @gen.Generator[A],
  gb : @gen.Generator[B],
  gc : @gen.Generator[C],
) -> @gen.Generator[D] {
  ga.zip_with3(gb, gc, f)
}

///|
fn[A, B, C, D, E] liftA4(
  f : (A, B, C, D) -> E,
  ga : @gen.Generator[A],
  gb : @gen.Generator[B],
  gc : @gen.Generator[C],
  gd : @gen.Generator[D],
) -> @gen.Generator[E] {
  ga
  .zip_with3(gb, gc, (a, b, c) => (a, b, c))
  .zip_with(gd, (t, d) => f(t.0, t.1, t.2, d))
}

///|
fn[A, B, C, D, E, F, G] liftA6(
  f : (A, B, C, D, E, F) -> G,
  ga : @gen.Generator[A],
  gb : @gen.Generator[B],
  gc : @gen.Generator[C],
  gd : @gen.Generator[D],
  ge : @gen.Generator[E],
  gf : @gen.Generator[F],
) -> @gen.Generator[G] {
  let abc = ga.zip_with3(gb, gc, (a, b, c) => (a, b, c))
  let def = gd.zip_with3(ge, gf, (d, e, x) => (d, e, x))
  abc.zip_with(def, (l, r) => f(l.0, l.1, l.2, r.0, r.1, r.2))
}

///|
fn fuzz_cases(base : Int32) -> Int32 {
  base * fuzz_scale()
}

// ── Generators over the rich five-column domain ──────────────────────

///|
/// One rich row — `(g, fk, a, b, s, dt, ts, dec)` — with every cell
/// independently nullable (~1/4 null). A plain tuple (rather than a struct)
/// so `@shrink` can shrink a frame row-by-row and cell-by-cell out of the
/// box. `dt` / `ts` / `dec` carry a `Date` day count, a `Timestamp`
/// microsecond count, and a `Dec128` value, so the rider dtypes ride every
/// row-selection path the differential exercises (a rebuild that dropped
/// its dtype identity shows up as a frame-equality divergence).
type RichRow = (
  Int64?,
  Double?,
  Int64?,
  Int64?,
  String?,
  Int64?,
  Int64?,
  @types.Dec128?,
)

///|
/// A `Bool` that is `true` with probability `1/n` — the generator counterpart
/// of the old `Rng::one_in`, kept so the pipeline-shape probabilities (and thus
/// the covered branches) match the previous hand-rolled fuzzer exactly.
fn gen_one_in(n : Int32) -> @gen.Generator[Bool] {
  @gen.int_range(0, n - 1, inclusive=false).map(x => x == 0)
}

///|
/// A low-cardinality grouping key `g` (values 0..2, ~1/4 null) so groups
/// actually collide and all-null groups are reachable.
fn gen_g_cell() -> @gen.Generator[Int64?] {
  @gen.frequency([
    (1, @gen.pure(None)),
    (3, @gen.int_range(0, 2, inclusive=false).map(x => Some(x.to_int64()))),
  ])
}

///|
/// An `Int64` payload pool including the additive identity, negatives (so sums
/// cancel and min/max straddle zero), the exact 2^53 boundary and its first
/// inexact successor, and `Int64::MAX`, ~1/4 null.
fn gen_int_cell() -> @gen.Generator[Int64?] {
  @gen.frequency([
    (1, @gen.pure(None)),
    (
      3,
      @gen.elements([
        0L, 1L, -1L, 2L, 5L, 50L, 100L, -50L, 9007199254740992L, 9007199254740993L,
        9223372036854775807L,
      ]).map(x => Some(x)),
    ),
  ])
}

///|
/// A `Double` pool that deliberately includes both signed zeros, NaN, both
/// infinities, and both signs of the largest finite value and a nearby value —
/// the values the signed-zero fence, grouping rules, and Welford overflow
/// guards turn on — ~1/4 null.
fn gen_float_cell() -> @gen.Generator[Double?] {
  @gen.frequency([
    (1, @gen.pure(None)),
    (
      3,
      @gen.elements([
        0.0, -0.0, 1.0, -1.0, 2.5, @double.not_a_number, 100.0, -100.0, 1.7976931348623157e308,
        1.7976931348623155e308, -1.7976931348623157e308, -1.7976931348623155e308,
        @double.infinity, @double.neg_infinity,
      ]).map(x => Some(x)),
    ),
  ])
}

///|
/// The string grab-bag, including the empty string and repeats (so string
/// keys collide).
let string_choices : Array[String] = ["", "a", "b", "west", "east", "north"]

///|
/// A string cell drawn from `string_choices`, ~1/4 null.
fn gen_string_cell() -> @gen.Generator[String?] {
  @gen.frequency([
    (1, @gen.pure(None)),
    (3, @gen.elements(string_choices).map(x => Some(x))),
  ])
}

///|
/// A `Date` day-count pool: the epoch, its neighbours, the 2024 cluster the
/// acceptance suite renders, and one negative day (pre-epoch dates order and
/// group below everything), ~1/4 null. The generated expressions never
/// reference `dt` — it is payload, so the differential asserts the rider's
/// dtype survives every carried path rather than exercising date semantics.
fn gen_date_cell() -> @gen.Generator[Int64?] {
  @gen.frequency([
    (1, @gen.pure(None)),
    (3, @gen.elements([0L, 1L, -1L, 19723L, 19753L, 19754L]).map(x => Some(x))),
  ])
}

///|
/// A `Timestamp` microsecond count: the epoch, ±1 µs around it (the
/// pre-epoch sign seam), the ±day bound, and a 2024 instant, ~1/4 null.
/// Payload like `dt` — the generated expressions never reference `ts`.
fn gen_ts_cell() -> @gen.Generator[Int64?] {
  @gen.frequency([
    (1, @gen.pure(None)),
    (
      3,
      @gen.elements([
        0L, 1L, -1L, 86_400_000_000L, -86_400_000_000L, 1_704_067_200_000_000L,
      ]).map(x => Some(x)),
    ),
  ])
}

///|
/// A `Decimal` value pool: small values either side of zero, ~1/4 null, one
/// straining magnitude, and the exceptional shapes the IEEE dtype carries
/// as values. The decimal arithmetic is total — an overflow is ±∞, never a
/// refusal — so the differential exercises the value face; the generated
/// expressions reference `dec` directly (the predicate pool, the
/// with_columns arithmetic, and the group aggregation below), so its dtype
/// rides every path.
fn gen_dec_cell() -> @gen.Generator[@types.Dec128?] {
  // The specials pool mirrors `gen_float_cell`'s: signed zeroes, NaN,
  // both infinities, exact magnitudes — the exceptional shapes the IEEE
  // dtype carries as values.
  @gen.frequency([
    (1, @gen.pure(None)),
    (
      3,
      @gen.elements([
        @types.Dec128::of_int64_scale(-456L, scale=2),
        @types.Dec128::of_int64_scale(-1L, scale=2),
        @types.Dec128::zero(),
        @types.Dec128::of_int64(1L),
        @types.Dec128::of_int64(123L),
        @types.Dec128::of_int64_scale(5000000000000000000L, scale=2),
        @types.Dec128::nan(),
        @types.Dec128::infinity(),
        @types.Dec128::infinity(neg=true),
      ]).map(x => Some(x)),
    ),
  ])
}

///|
fn gen_rich_row() -> @gen.Generator[RichRow] {
  liftA6(
    (g, fk, a, b, s, dt) => (g, fk, a, b, s, dt),
    gen_g_cell(),
    gen_float_cell(),
    gen_int_cell(),
    gen_int_cell(),
    gen_string_cell(),
    gen_date_cell(),
  )
  .zip_with(gen_ts_cell(), (r, ts) => (r.0, r.1, r.2, r.3, r.4, r.5, ts))
  .zip_with(gen_dec_cell(), (r, dec) => (r.0, r.1, r.2, r.3, r.4, r.5, r.6, dec))
}

///|
/// A frame of `0..=max_rows` rich rows (the empty frame is in range).
fn gen_rows(max_rows : Int32) -> @gen.Generator[Array[RichRow]] {
  @gen.int_range(0, max_rows, inclusive=false).flat_map(n => {
    gen_rich_row().array_with_size(n)
  })
}

///|
/// Build the eight-column rich frame from generated rows. The fixed schema
/// spans every dtype; by construction all columns share `rows.length()`, so
/// `DataFrame::DataFrame` never actually raises here.
fn rows_to_frame(rows : Array[RichRow]) -> DataFrame raise @types.DataError {
  DataFrame::DataFrame([
    @series.Series::from_int_options("g", rows.map(r => r.0)),
    @series.Series::from_float_options("fk", rows.map(r => r.1)),
    @series.Series::from_int_options("a", rows.map(r => r.2)),
    @series.Series::from_int_options("b", rows.map(r => r.3)),
    @series.Series::from_string_options("s", rows.map(r => r.4)),
    @series.Series::from_date_options("dt", rows.map(r => r.5)),
    @series.Series::from_timestamp_options("ts", rows.map(r => r.6)),
    @series.Series::from_decimals("dec", rows.map(r => r.7)),
  ])
}

// ── Oracle (NaN-aware structural equivalence) ────────────────────────

///|
/// NaN-aware structural equivalence of two frames — the oracle the
/// differential fuzzer needs over a domain that includes NaN. Plain
/// frame equality derives Eq down to Double, where IEEE makes NaN
/// unequal to itself, so a frame holding a NaN is unequal even to
/// itself.
/// This comparator instead requires identical column names and order,
/// identical per-column dtype, and cell-for-cell equality where two NaN
/// cells count as equal (both Float and decimal NaNs).
fn frames_equiv(
  opt : DataFrame,
  eag : DataFrame,
) -> String? raise @types.DataError {
  if opt.columns() != eag.columns() {
    return Some(
      "column sets differ: \{opt.columns().join(",")} vs \{eag.columns().join(",")}",
    )
  }
  if opt.nrows() != eag.nrows() {
    return Some("row counts differ: \{opt.nrows()} vs \{eag.nrows()}")
  }
  for name in opt.columns() {
    let oc = opt.get_column(name)
    let ec = eag.get_column(name)
    if oc.dtype() != ec.dtype() {
      return Some("col \{name}: dtype \{oc.dtype()} vs \{ec.dtype()}")
    }
    let ocells = oc.to_scalars()
    let ecells = ec.to_scalars()
    for i in 0..<ocells.length() {
      if !scalars_equiv(ocells[i], ecells[i]) {
        return Some(
          "col \{name} row \{i}: \{ocells[i]} vs \{ecells[i]} (NaN-aware)",
        )
      }
    }
  }
  None
}

///|
/// Cell equality matching the package's own `==`-based equivalence contract
/// (`DataFrame::==`, what every shipped equivalence test asserts), with one
/// correction: two NaN cells count as equal, so a NaN that legitimately
/// survives BOTH chains is not reported as a divergence (plain `Double` `==`
/// gives `NaN != NaN`, which makes a NaN frame unequal even to itself). For
/// every other value — including signed zeros, which `==` treats as equal,
/// matching the contract — this defers to `==`, so the fuzzer flags exactly the
/// divergences the real contract would, no stricter.
fn scalars_equiv(a : @types.Scalar, b : @types.Scalar) -> Bool {
  match (a, b) {
    (@types.Scalar::Float(x), @types.Scalar::Float(y)) =>
      if x.is_nan() || y.is_nan() {
        x.is_nan() && y.is_nan()
      } else {
        x == y
      }
    (@types.Scalar::Decimal(x), @types.Scalar::Decimal(y)) =>
      if x.is_nan() || y.is_nan() {
        x.is_nan() && y.is_nan()
      } else {
        x == y
      }
    _ => a == b
  }
}

///|
/// Run one lazy pipeline and its eager twin and require identical results,
/// with error parity. `lazy_chain` collects the optimized plan; `eager_chain`
/// runs the same verbs eagerly (the reference the optimizer must not perturb).
/// Returns `None` on agreement, or a diagnostic `String` on the first
/// divergence (value mismatch, error mismatch, or a broken-invariant result).
fn check_equiv(
  label : String,
  lazy_chain : () -> LazyFrame raise @types.DataError,
  eager_chain : () -> DataFrame raise @types.DataError,
  strict_errors~ : Bool = false,
) -> String? {
  // `.collect()` (the optimizer entry point) lives here, in one fixed place, so
  // each call site only has to build the LazyFrame. Frame construction happens
  // inside the chains too, so a build that raised would surface here as an
  // error on both sides — caught by the same `Ok(...) catch` below.
  let lazy_res = Ok(lazy_chain().collect()) catch { e => Err(e) }
  let eager_res = Ok(eager_chain()) catch { e => Err(e) }
  match (lazy_res, eager_res) {
    (Ok(lhs), Ok(rhs)) =>
      // `frames_equiv` only touches columns both frames share by construction,
      // so its `get_column` never raises here; map the impossible error to a
      // loud diagnostic rather than leave a dead arm.
      match (Ok(frames_equiv(lhs, rhs)) catch { e => Err(e) }) {
        Err(e) => Some("\{label}: frames_equiv raised unexpectedly: \{e}")
        Ok(Some(reason)) =>
          Some(
            "\{label}: \{reason}\n  optimized:\n\{lhs.to_markdown()}\n  eager:\n\{rhs.to_markdown()}",
          )
        Ok(None) =>
          if lhs.check_invariants() != Ok(()) {
            Some(
              "\{label}: optimized result breaks invariants:\n\{lhs.to_markdown()}",
            )
          } else {
            None
          }
      }
    // Both chains raise. The optimizer's documented contract is that a
    // *single-fault* plan keeps its EXACT error, while a plan with several
    // independent faults may surface a different one of them once a filter
    // sinks below another broken stage ("which one wins was an artifact of
    // stage order to begin with"). With `strict_errors` (the single-stage
    // tests, whose pipelines reference only existing columns and so are
    // single-fault by construction) the two errors must match exactly; the
    // stacked test, which deliberately builds multi-fault plans, leaves it off
    // and accepts any (DataError, DataError) pair. The soundness-critical
    // outcomes are the asymmetric ones below — one chain raises and the other
    // does not (e.g. a cast / Map value fence failing would let the optimized
    // plan succeed where eager raised) — and those are always hard failures.
    (Err(le), Err(re)) =>
      if strict_errors && le != re {
        Some(
          "\{label}: ERROR mismatch (single-fault)\n  optimized: \{le}\n  eager:     \{re}",
        )
      } else {
        None
      }
    (Ok(lhs), Err(re)) =>
      Some(
        "\{label}: optimized SUCCEEDED but eager RAISED (soundness)\n  optimized:\n\{lhs.to_markdown()}\n  eager err: \{re}",
      )
    (Err(le), Ok(rhs)) =>
      Some(
        "\{label}: optimized RAISED but eager SUCCEEDED (soundness)\n  optimized err: \{le}\n  eager:\n\{rhs.to_markdown()}",
      )
  }
}

// ── Test 1: group-by then key-filter ─────────────────────────────────

///|
/// One generated `group_by(keys).agg(aggs).filter(pred)` case. The pipeline
/// pieces are generated as `Expr`s directly (they are `Debug`, so a failing
/// case prints them verbatim) and only `rows` shrinks — the pipeline shape is
/// held fixed, since shrinking it would change which optimizer path the case
/// exercises.
#derive(Debug)
struct AggFilterCase {
  rows : Array[RichRow]
  keys : Array[@expr.Expr]
  aggs : Array[@expr.Expr]
  pred : @expr.Expr
}

///|
pub extend AggFilterCase with Debug::{to_repr}

///|
/// Keys: always `g`; the ±0.0 / NaN float key `fk` with prob 1/2 and the string
/// key `s` with prob 1/3 (the mix the old fuzzer used, so key cardinality and
/// the signed-zero / NaN folding paths stay covered).
fn gen_agg_keys() -> @gen.Generator[Array[@expr.Expr]] {
  liftA2(
    (with_fk, with_s) => {
      let keys = [@expr.col("g")]
      if with_fk {
        keys.push(@expr.col("fk"))
      }
      if with_s {
        keys.push(@expr.col("s"))
      }
      keys
    },
    gen_one_in(2),
    gen_one_in(3),
  )
}

///|
/// Aggregations spanning the backend-flip boundary: sum/count never null;
/// mean/min/max/variance/std exercise nullable and insufficient-group paths.
/// A nullable payload (`a`) makes all-null groups reachable, while `fk`
/// carries NaN, infinities, signed zero, and near-Double::MAX values. Every
/// case also runs two dtype-changing maps under reductions: String to Int via
/// `map_elements`, and String+Int to Float via `map_many`. This exercises real
/// group scopes and the empty-scope dtype probe used for error parity.
fn gen_agg_aggs() -> @gen.Generator[Array[@expr.Expr]] {
  liftA2(
    (int_choice, float_choice) => {
      let aggs = [
        @expr.col("a").sum().with_alias("sa"),
        @expr.col("a").count().with_alias("ca"),
      ]
      match int_choice {
        0 => aggs.push(@expr.col("a").mean().with_alias("ma"))
        1 => aggs.push(@expr.col("a").min().with_alias("mn"))
        2 => aggs.push(@expr.col("a").max().with_alias("mx"))
        _ => ()
      }
      match float_choice {
        0 => aggs.push(@expr.col("fk").sum().with_alias("fsum"))
        1 => aggs.push(@expr.col("fk").mean().with_alias("fmean"))
        2 => aggs.push(@expr.col("fk").max().with_alias("fmax"))
        3 => aggs.push(@expr.col("fk").variance().with_alias("fvar"))
        4 => aggs.push(@expr.col("fk").std().with_alias("fstd"))
        _ => aggs.push(@expr.col("fk").min().with_alias("fmin"))
      }
      aggs.push(
        @expr.col("s")
        .map_elements(label="string-to-int", cell => {
          match cell {
            @types.Scalar::String(_) => @types.Scalar::Int(1)
            _ => @types.Scalar::Null
          }
        })
        .sum()
        .with_alias("mapped_s_sum"),
      )
      aggs.push(
        @expr.map_many(
          label="string-int-to-float",
          [@expr.col("s"), @expr.col("a")],
          cells => {
            match (cells[0], cells[1]) {
              (@types.Scalar::String(_), @types.Scalar::Int(v)) =>
                @types.Scalar::Float(v.to_double())
              _ => @types.Scalar::Null
            }
          },
        )
        .sum()
        .with_alias("mapped_sa_sum"),
      )
      aggs
    },
    @gen.int_range(0, 3, inclusive=false),
    @gen.int_range(0, 5, inclusive=false),
  )
}

///|
/// A key predicate on the bare Int key `g` (eligible to sink past the
/// aggregate): `g == v` for `v` in 0..2, or `g.is_not_null()` (which exercises
/// the null-key group), each with probability 1/2.
fn gen_agg_pred() -> @gen.Generator[@expr.Expr] {
  @gen.frequency([
    (
      1,
      @gen.int_range(0, 2, inclusive=false).map(v => {
        @expr.col("g").eq(@expr.lit_int(v.to_int64()))
      }),
    ),
    (1, @gen.pure(@expr.col("g").is_not_null())),
  ])
}

///|
fn gen_agg_filter_case() -> @gen.Generator[AggFilterCase] {
  liftA4(
    (rows, keys, aggs, pred) => AggFilterCase::{ rows, keys, aggs, pred, },
    gen_rows(6),
    gen_agg_keys(),
    gen_agg_aggs(),
    gen_agg_pred(),
  )
}

///|
/// Shrink only the frame rows; the pipeline stays fixed.
fn shrink_agg_filter_case(c : AggFilterCase) -> Iter[AggFilterCase] {
  @shrink.Shrink::shrink(c.rows).map(rows => AggFilterCase::{ ..c, rows, })
}

///|
/// Core's `check` draws each case through `Arbitrary` — the generator above
/// run at the driver's size and state — and shrinks a falsified one through
/// `Shrink`, the case shrinker above. The other case types below carry the
/// same instance pair for the same reason.
impl @gen.Arbitrary for AggFilterCase with fn arbitrary(size, state) {
  gen_agg_filter_case().run(size, state)
}

///|
impl @shrink.Shrink for AggFilterCase with fn shrink(self) {
  shrink_agg_filter_case(self)
}

///|
/// The hazard at the heart of the review: a key predicate sinking below an
/// `Aggregate` whose grouped cells line up with all-null groups, signed-zero /
/// NaN float keys, and string keys. For every generated frame this builds a
/// `group_by(keys).agg(aggs).filter(pred)` and compares optimized vs eager —
/// the optimizer decides per-list whether the filter sinks, and either way the
/// two chains must agree.
test "fuzz: group-by then key-filter is optimizer/eager equivalent on rich frames" {
  let mut rewrites = 0
  let prop = (c : AggFilterCase) => {
    let lazy_chain = () => {
      LazyFrame::LazyFrame(rows_to_frame(c.rows))
      .group_by(c.keys)
      .agg(c.aggs)
      .filter(c.pred)
    }
    let eager_chain = () => {
      rows_to_frame(c.rows).group_by(c.keys).agg(c.aggs).filter(c.pred)
    }
    // Did the optimizer actually rewrite this plan? (Guards against a vacuous
    // pass — the assertion after the run checks it.)
    let rewritten = try {
      let plan = lazy_chain()
      plan.explain(optimized=true) != plan.explain()
    } catch {
      _ => false
    }
    if rewritten {
      rewrites += 1
    }
    match
      check_equiv("agg-filter", lazy_chain, eager_chain, strict_errors=true) {
      None => true
      Some(msg) => fail(msg)
    }
  }
  @gen.check(prop, count=fuzz_cases(800).reinterpret_as_uint(), seed=37UL)
  // The fuzzer must actually exercise the pushdown in a meaningful fraction of
  // cases, or it is silently testing nothing.
  if rewrites < fuzz_cases(50) {
    fail("fuzzer never exercised the pushdown (rewrites=\{rewrites})")
  }
}

// ── Test 2: select / with_columns then filter ────────────────────────

///|
/// A `select`-or-`with_columns` stage carrying a nullable derived column,
/// terminated by a filter on a bare pass-through column.
#derive(Debug)
struct SelectFilterCase {
  rows : Array[RichRow]
  use_select : Bool // select (with a bare pass-through) vs with_columns
  pred : @expr.Expr
}

///|
pub extend SelectFilterCase with Debug::{to_repr}

///|
/// The trailing predicate on a bare pass-through column (eligible to sink):
/// `a.is_not_null()`, `g == v`, or `s == <grab-bag string>`, uniformly.
fn gen_select_pred() -> @gen.Generator[@expr.Expr] {
  @gen.frequency([
    (1, @gen.pure(@expr.col("a").is_not_null())),
    (
      1,
      @gen.int_range(0, 2, inclusive=false).map(v => {
        @expr.col("g").eq(@expr.lit_int(v.to_int64()))
      }),
    ),
    (
      1,
      @gen.elements(string_choices).map(str => {
        @expr.col("s").eq(@expr.lit_str(str))
      }),
    ),
  ])
}

///|
fn gen_select_filter_case() -> @gen.Generator[SelectFilterCase] {
  liftA3(
    (rows, use_select, pred) => SelectFilterCase::{ rows, use_select, pred, },
    gen_rows(6),
    gen_one_in(2),
    gen_select_pred(),
  )
}

///|
fn shrink_select_filter_case(c : SelectFilterCase) -> Iter[SelectFilterCase] {
  @shrink.Shrink::shrink(c.rows).map(rows => SelectFilterCase::{ ..c, rows, })
}

///|
impl @gen.Arbitrary for SelectFilterCase with fn arbitrary(size, state) {
  gen_select_filter_case().run(size, state)
}

///|
impl @shrink.Shrink for SelectFilterCase with fn shrink(self) {
  shrink_select_filter_case(self)
}

///|
/// The select / with_columns canonicalisation hazard: a derived nullable
/// column (`a + b`) whose nulls fall exactly on rows a trailing filter drops.
/// Eager computes the column over all rows (nullable ⇒ `Builtin`) then
/// filters; the optimizer sinks the filter and computes it over the survivors
/// (all-valid ⇒ `Numeric` unless the gather canonicalises). Equality compares
/// content rather than backend, so what this pins is that the *cells* agree
/// either way. Also exercises the
/// row-count-preservation and bare-column pass-through fences with strings.
test "fuzz: select/with_columns then filter is optimizer/eager equivalent" {
  let mut rewrites = 0
  let prop = (c : SelectFilterCase) => {
    // select: the predicate's bare column plus a nullable derived one.
    let proj = [
      @expr.col("a"),
      @expr.col("g"),
      @expr.col("s"),
      (@expr.col("a") + @expr.col("b")).with_alias("sum_ab"),
    ]
    // with_columns: derive a nullable column whose nulls align with dropped rows.
    let derived = [
      (@expr.col("a") + @expr.col("b")).with_alias("sum_ab"),
      @expr.col("fk").with_alias("fk2"),
    ]
    let lazy_chain = () => {
      let lf = LazyFrame::LazyFrame(rows_to_frame(c.rows))
      if c.use_select {
        lf.select(proj).filter(c.pred)
      } else {
        lf.with_columns(derived).filter(c.pred)
      }
    }
    let eager_chain = () => {
      let df = rows_to_frame(c.rows)
      if c.use_select {
        df.select(proj).filter(c.pred)
      } else {
        df.with_columns(derived).filter(c.pred)
      }
    }
    // Did the optimizer actually rewrite this plan? A regression that
    // stops the filter sink would leave every case green but vacuous.
    let rewritten = try {
      let plan = lazy_chain()
      plan.explain(optimized=true) != plan.explain()
    } catch {
      _ => false
    }
    if rewritten {
      rewrites += 1
    }
    match
      check_equiv("select-filter", lazy_chain, eager_chain, strict_errors=true) {
      None => true
      Some(msg) => fail(msg)
    }
  }
  @gen.check(prop, count=fuzz_cases(500).reinterpret_as_uint(), seed=37UL)
  // The fuzzer must actually exercise the sink in a meaningful fraction
  // of cases, or it is silently testing nothing.
  if rewrites < fuzz_cases(50) {
    fail("fuzzer never exercised the rewrite (rewrites=\{rewrites})")
  }
}

// ── Test 3: randomly stacked pipelines ───────────────────────────────

///|
/// A verb specification shared by the lazy and eager appliers, so a stacked
/// pipeline is literally the same sequence of operations on both carriers.
///
/// Domain inventory — a new `LazyFrame` builder updates one of the two
/// columns in the change that adds it, and a new optimizer rewrite widens
/// the verb or expression shapes that rewrite touches, so the domain
/// cannot silently freeze again (it did once: ten verbs landed before the
/// next widening, and the second-generation slice pass once arrived
/// without the row-window verbs its fusion composes): in the domain —
/// filter (bare-column, `NaN`-probe, `dt` predicate, the decimal
/// value-checked predicate, and column-free
/// literal predicates), with_columns (arithmetic, the positional derived
/// column, decimal arithmetic over the envelope-straining pool, and
/// column-free literal arithmetic that the folding rule
/// collapses — integer and the decimal lift alike), select, sort, head
/// (negative bounds included), tail (likewise), first / last, slice
/// (small, negative, and saturating-huge offsets, bounded and unbounded
/// spans — the fusion's refused pairs as much as its composed ones), the
/// directional fills, unique, top_k, gather_every, group_by+agg, the
/// semi / anti join against a same-rows frame, and — as its own test below
/// — the merging joins, whose right side is a distinct per-case schema with
/// a clashing column and whose predicate vocabulary spans the three naming
/// domains the split attributes (left column, right bare name, right
/// suffixed spelling); deliberately out — the
/// reshape pair (pivot / unpivot name their output columns off cell
/// values, which the fixed-name stages around them cannot reference), the
/// metadata verbs (drop / rename — their barrier is pinned by plan-shape
/// snapshots instead), derived join keys (their per-shape attribution is
/// the fixed matrix's to pin), and the verbs with no lazy entry at all
/// (sample and friends: a seeded draw sees a specific row set pushdown
/// would reorder). The rich
/// frame's `dt` / `ts` columns are payload — those riders ride each
/// row-selection path, so a rebuild that drops a dtype tag shows up as a
/// divergence — while `dec` is referenced directly (predicate, arithmetic,
/// aggregation): its value face rides the differential, and the optimized
/// chain must match the eager one cell for cell.
#derive(Debug)
enum VerbSpec {
  VFilter(@expr.Expr)
  VWithColumns(Array[@expr.Expr])
  VSelect(Array[@expr.Expr])
  VSort(Array[(@expr.Expr, Bool, Bool)])
  VHead(Int32)
  // Group by the bare keys, re-emitting `a` as its per-group sum (so the
  // post-aggregate frame still carries the names `g` / `s` / `a` the terminal
  // filter and the other verbs reference; a verb that reads a column the
  // aggregate dropped raises the SAME `ColumnNotFound` on both chains, which
  // `check_equiv` verifies as error parity).
  VAggregate(Array[@expr.Expr], Array[@expr.Expr])
  // A history-dependent derived column (shift / cum / rank / rolling / the
  // directional fill / unique counts), aliased to one fixed name `pos` the
  // terminal predicate vocabulary can also read — exercising both sides of
  // the positional fence: a filter over the bare columns may sink below the
  // stage defining `pos`, a filter reading `pos` itself must not.
  VPositional(Array[@expr.Expr])
  // The frame-wide directional fill, forward or backward, `limit` drawn from
  // unlimited / 1 / 2.
  VFillDir(Bool, Int32?)
  VUnique
  VTopK(Int32, Bool)
  VGatherEvery(Int32)
  // Semi / anti join against a second frame built from the same rows —
  // the right side is supplied by the caller (one frame per chain), so
  // both carriers run the same join.
  VSemiAnti(Bool)
  // The row-window family the slice pass sinks and fuses: `head` (negative
  // `n` included — the eager "drop from the far end" reading), `tail`
  // (likewise), `first` / `last` (the lazy-only spellings; eager reaches
  // the same rows through `head(1)` / `tail(1)`), and `slice` with an
  // offset pool that spans the fuseable (small, non-negative), the
  // refused (negative), and the saturating-huge (whose two-window sum
  // leaves `Int32`, the fusion's overflow guard).
  VSlice(Int32, Int32?)
  VTail(Int32)
  VFirstLast(Bool)
}

///|
pub extend VerbSpec with Debug::{to_repr}

///|
fn apply_lazy(lf : LazyFrame, v : VerbSpec, right : DataFrame) -> LazyFrame {
  match v {
    VFilter(p) => lf.filter(p)
    VWithColumns(es) => lf.with_columns(es)
    VSelect(es) => lf.select(es)
    VSort(by) => lf.sort(by)
    VHead(n) => lf.head(n)
    VAggregate(keys, exprs) => lf.group_by(keys).agg(exprs)
    VPositional(es) => lf.with_columns(es)
    VFillDir(backward, limit) =>
      if backward {
        lf.fill_null_backward(limit?)
      } else {
        lf.fill_null_forward(limit?)
      }
    VUnique => lf.unique()
    VTopK(k, reverse) => lf.top_k(k, by=[@expr.col("a")], reverse~)
    VGatherEvery(n) => lf.gather_every(n)
    VSemiAnti(anti) =>
      lf.join(
        LazyFrame::LazyFrame(right),
        JoinOptions::on(
          [@expr.col("g")],
          how=if anti { JoinType::Anti } else { JoinType::Semi },
        ),
      )
    VSlice(offset, length) =>
      match length {
        Some(len) => lf.slice(offset, length=len)
        None => lf.slice(offset)
      }
    VTail(n) => lf.tail(n)
    VFirstLast(first) => if first { lf.first() } else { lf.last() }
  }
}

///|
fn apply_eager(
  d : DataFrame,
  v : VerbSpec,
  right : DataFrame,
) -> DataFrame raise @types.DataError {
  match v {
    VFilter(p) => d.filter(p)
    VWithColumns(es) => d.with_columns(es)
    VSelect(es) => d.select(es)
    VSort(by) => d.sort(by)
    VHead(n) => d.head(n)
    VAggregate(keys, exprs) => d.group_by(keys).agg(exprs)
    VPositional(es) => d.with_columns(es)
    VFillDir(backward, limit) =>
      if backward {
        d.fill_null_backward(limit?)
      } else {
        d.fill_null_forward(limit?)
      }
    VUnique => d.unique()
    VTopK(k, reverse) => d.top_k(k, by=[@expr.col("a")], reverse~)
    VGatherEvery(n) => d.gather_every(n)
    VSemiAnti(anti) =>
      d.join(
        right,
        JoinOptions::on(
          [@expr.col("g")],
          how=if anti { JoinType::Anti } else { JoinType::Semi },
        ),
      )
    VSlice(offset, length) =>
      match length {
        Some(len) => d.slice(offset, length=len)
        None => d.slice(offset)
      }
    VTail(n) => d.tail(n)
    VFirstLast(first) => if first { d.head(1) } else { d.tail(1) }
  }
}

///|
/// One verb drawn uniformly from the pushdown-relevant set. Most variants carry
/// a fixed payload; the ones with a choice draw it from a nested generator.
fn gen_verb() -> @gen.Generator[VerbSpec] {
  @gen.frequency([
    (
      1,
      @gen.elements([
        @expr.col("g").is_not_null(),
        @expr.col("a").gt(@expr.lit_int(0)),
        @expr.col("dt").dt_year().gt(@expr.lit_int(2020)),
        @expr.col("fk").is_nan(),
        // A decimal predicate: its evaluation is value-checked, so the
        // decimal fence keeps it above every stage — the same keep-set
        // either way, refusal included.
        @expr.col("dec").gt(
          @expr.lit(
            @types.Scalar::Decimal(@types.Dec128::of_int64_scale(0L, scale=2)),
          ),
        ),
        // A column-free comparison folds to a literal under the optimizer
        // while eager evaluates it per row — both must land on the same
        // keep-set.
        (@expr.lit_int(7) * @expr.lit_int(6)).gt(@expr.lit_int(41)),
      ]).map(p => VFilter(p)),
    ),
    (
      1,
      @gen.pure(
        VWithColumns([
          (@expr.col("a") + @expr.col("b")).with_alias("sum_ab"),
          @expr.col("a").is_null().with_alias("a_null"),
          // Decimal arithmetic over the envelope-straining pool: the fence
          // keeps the window / predicate passes from pruning the row the
          // refusal lives on.
          (@expr.col("dec") + @expr.col("dec")).with_alias("dec_dbl"),
          // Column-free arithmetic (integer and the decimal lift) folds
          // under the optimizer; eager computes it as a broadcast literal
          // column — the cells must agree either way.
          (@expr.lit_int(2) * @expr.lit_int(21) + @expr.lit_int(1)).with_alias(
            "folded_int",
          ),
          (@expr.lit(
            @types.Scalar::Decimal(@types.Dec128::of_int64_scale(105L, scale=2)),
          ) +
          @expr.lit_int(1L)).with_alias("folded_dec"),
        ]),
      ),
    ),
    (
      1,
      // The decimal `round` alone in its stage: the pool's straining cell
      // widened by `decimals=3` exercises the quantize path, so this is the
      // round entry's own regression face — a stage whose only decimal
      // operation is the round, not the arithmetic the entry above already
      // exercises.
      @gen.pure(
        VWithColumns([@expr.col("dec").round(decimals=3).with_alias("dec_r3")]),
      ),
    ),
    (
      1,
      @gen.elements([
        [@expr.col("a").shift(1).with_alias("pos")],
        [@expr.col("a").cum_sum().with_alias("pos")],
        [@expr.col("b").rank(how=@types.RankMethod::Min).with_alias("pos")],
        [@expr.col("fk").rolling_mean(2).with_alias("pos")],
        [@expr.col("a").forward_fill().with_alias("pos")],
        [@expr.col("fk").unique_counts().with_alias("pos")],
      ]).map(es => VPositional(es)),
    ),
    (
      1,
      @gen.elements([None, Some(1), Some(2)]).flat_map(limit => {
        gen_one_in(2).map(backward => VFillDir(backward, limit))
      }),
    ),
    (
      1,
      @gen.pure(
        VSelect([
          @expr.col("g"),
          @expr.col("a"),
          @expr.col("s"),
          @expr.col("fk"),
          @expr.col("b"),
        ]),
      ),
    ),
    (
      1,
      @gen.elements([
        [(@expr.col("a"), false, true)],
        [(@expr.col("a"), true, true)],
        [(@expr.col("a"), false, true), (@expr.col("b"), false, true)],
        [(@expr.col("a"), true, false)],
      ]).map(by => VSort(by)),
    ),
    (1, @gen.pure(VUnique)),
    (
      1,
      gen_one_in(2).flat_map(reverse => {
        @gen.int_range(0, 2, inclusive=false).map(k => VTopK(k, reverse))
      }),
    ),
    (1, @gen.int_range(1, 2, inclusive=false).map(n => VGatherEvery(n))),
    (1, gen_one_in(2).map(anti => VSemiAnti(anti))),
    (
      1,
      // Group by `g` (and, with prob 1/2, the bare string key `s`), re-emitting
      // `a` as its per-group sum under the same name so downstream `col("g")` /
      // `col("s")` / `col("a")` still resolve.
      gen_one_in(2).map(add_s => {
        let keys = [@expr.col("g")]
        if add_s {
          keys.push(@expr.col("s"))
        }
        // The decimal sum rides beside the integer one: over the
        // envelope-straining pool its checked fold refuses, and the fence
        // keeps the refusal on both sides of the differential.
        VAggregate(keys, [
          @expr.col("a").sum().with_alias("a"),
          @expr.col("dec").sum().with_alias("dec_sum"),
        ])
      }),
    ),
    (
      1,
      // Negative bounds included: the eager reading drops rows from the
      // far end, the one window shape a naive smaller-of-two fusion gets
      // wrong.
      @gen.int_range(-2, 3, inclusive=false).map(n => VHead(n)),
    ),
    (1, @gen.elements([-2, -1, 0, 1, 2]).map(n => VTail(n))),
    (
      1,
      @gen.elements([0, 2, 1_500_000_000]).flat_map(offset => {
        @gen.elements([None, Some(0), Some(2), Some(-1), Some(-2147483648)]).map(len => {
            VSlice(offset, len)
          },
        )
      }),
    ),
    (1, gen_one_in(2).map(first => VFirstLast(first))),
  ])
}

///|
/// A chain of 2..4 verbs.
fn gen_verbs() -> @gen.Generator[Array[VerbSpec]] {
  @gen.int_range(2, 4, inclusive=false).flat_map(n => {
    gen_verb().array_with_size(n)
  })
}

///|
/// A deeper, randomly-stacked pipeline: a chain of 2..4 verbs terminated by a
/// filter on a bare pass-through column.
#derive(Debug)
struct StackedCase {
  rows : Array[RichRow]
  verbs : Array[VerbSpec]
  pred : @expr.Expr
}

///|
pub extend StackedCase with Debug::{to_repr}

///|
/// The terminal predicate on a bare pass-through column: `a.is_not_null()`,
/// `g.is_not_null()`, `s == <grab-bag string>`, the `pos` column a positional
/// verb may or may not have defined (absent → the same `ColumnNotFound` on
/// both chains), a `dt` calendar predicate, or a `NaN` probe on the float
/// column — uniformly.
fn gen_stacked_pred() -> @gen.Generator[@expr.Expr] {
  @gen.frequency([
    (1, @gen.pure(@expr.col("a").is_not_null())),
    (1, @gen.pure(@expr.col("g").is_not_null())),
    (
      1,
      @gen.elements(string_choices).map(str => {
        @expr.col("s").eq(@expr.lit_str(str))
      }),
    ),
    (1, @gen.pure(@expr.col("pos").is_not_null())),
    (1, @gen.pure(@expr.col("dt").dt_year().gt(@expr.lit_int(2020)))),
    (1, @gen.pure(@expr.col("fk").is_nan())),
    // A column-free predicate: the folding rule collapses it to a literal
    // before the slice pass sees the plan; eager keeps every row (42 > 41),
    // and the optimizer must land on the same keep-set after folding.
    (1, @gen.pure((@expr.lit_int(7) * @expr.lit_int(6)).gt(@expr.lit_int(41)))),
  ])
}

///|
fn gen_stacked_case() -> @gen.Generator[StackedCase] {
  liftA3(
    (rows, verbs, pred) => StackedCase::{ rows, verbs, pred, },
    gen_rows(7),
    gen_verbs(),
    gen_stacked_pred(),
  )
}

///|
/// Shrink the rows (via `@shrink`) and, independently, drop one verb at a time
/// — collapsing a failing stack to the shortest verb chain that still diverges.
fn shrink_stacked_case(c : StackedCase) -> Iter[StackedCase] {
  let out : Array[StackedCase] = []
  for rows in @shrink.Shrink::shrink(c.rows) {
    out.push(StackedCase::{ ..c, rows, })
  }
  for i in 0..<c.verbs.length() {
    let verbs : Array[VerbSpec] = []
    for j in 0..<c.verbs.length() {
      if j != i {
        verbs.push(c.verbs[j])
      }
    }
    out.push(StackedCase::{ ..c, verbs, })
  }
  out.iter()
}

///|
impl @gen.Arbitrary for StackedCase with fn arbitrary(size, state) {
  gen_stacked_case().run(size, state)
}

///|
impl @shrink.Shrink for StackedCase with fn shrink(self) {
  shrink_stacked_case(self)
}

///|
/// The broadest net for an unfenced interaction the single-stage tests miss:
/// both optimizer passes (predicate sink + projection narrowing) fire together
/// over rich data, and a scan-narrowing SELECT is inserted under a sunk filter.
/// `strict_errors` is off — a stack can build a multi-fault plan whose winning
/// error legitimately changes once a filter sinks past a broken stage.
test "fuzz: randomly stacked pipelines stay optimizer/eager equivalent" {
  let mut rewrites = 0
  let prop = (c : StackedCase) => {
    let lazy_chain = () => {
      // The join verb's right side: a second frame over the same rows, one
      // per chain, so both carriers run the same semi / anti join.
      let right = rows_to_frame(c.rows)
      let mut lf = LazyFrame::LazyFrame(rows_to_frame(c.rows))
      for v in c.verbs {
        lf = apply_lazy(lf, v, right)
      }
      lf.filter(c.pred)
    }
    let eager_chain = () => {
      let right = rows_to_frame(c.rows)
      let mut d = rows_to_frame(c.rows)
      for v in c.verbs {
        d = apply_eager(d, v, right)
      }
      d.filter(c.pred)
    }
    let rewritten = try {
      let plan = lazy_chain()
      plan.explain(optimized=true) != plan.explain()
    } catch {
      _ => false
    }
    if rewritten {
      rewrites += 1
    }
    match check_equiv("stacked", lazy_chain, eager_chain) {
      None => true
      Some(msg) => fail(msg)
    }
  }
  @gen.check(prop, count=fuzz_cases(1000).reinterpret_as_uint(), seed=37UL)
  if rewrites < fuzz_cases(50) {
    fail("fuzzer never exercised the pushdown (rewrites=\{rewrites})")
  }
}

// ── Test 4: file-source projections with no matching header ─────────────

///|
/// A generated zero-match file projection. `missing` is guaranteed not to
/// occur in either fixture's schema, and `head` varies the row-count-sensitive
/// stage between scan and select. Every generated case runs against both lazy
/// file sources rather than relying on random source selection.
#derive(Debug)
struct FileProjectionCase {
  missing : String
  head : Int32
}

///|
pub extend FileProjectionCase with Debug::{to_repr}

///|
fn gen_file_projection_case() -> @gen.Generator[FileProjectionCase] {
  liftA2(
    (missing, head) => FileProjectionCase::{ missing, head, },
    @gen.elements(["missing", "ghost", "G", "a ", ""]),
    @gen.int_range(0, 7, inclusive=false),
  )
}

///|
/// Shrink only the row limit; the invalid header stays fixed so a
/// counterexample keeps exercising the same projection-pushdown branch.
fn shrink_file_projection_case(
  c : FileProjectionCase,
) -> Iter[FileProjectionCase] {
  @shrink.Shrink::shrink(c.head).map(head => FileProjectionCase::{ ..c, head, })
}

///|
impl @gen.Arbitrary for FileProjectionCase with fn arbitrary(size, state) {
  gen_file_projection_case().run(size, state)
}

///|
impl @shrink.Shrink for FileProjectionCase with fn shrink(self) {
  shrink_file_projection_case(self)
}

///|
/// Write equivalent CSV and NDJSON fixtures for the file-source differential
/// property. The schema intentionally matches `RichRow`, while none of the
/// generated projection names do.
fn write_projection_fuzz_fixtures(
  csv_path : String,
  ndjson_path : String,
) -> Unit raise @types.DataError {
  let df = rows_to_frame([
    (
      Some(0L),
      Some(0.0),
      Some(1L),
      Some(2L),
      Some("west"),
      Some(19723L),
      Some(0L),
      Some(@types.Dec128::of_int64(1L)),
    ),
    (
      Some(1L),
      Some(-0.0),
      Some(3L),
      None,
      Some("east"),
      None,
      Some(-1L),
      Some(@types.Dec128::of_int64_scale(-456L, scale=2)),
    ),
    (
      None,
      Some(@double.infinity),
      Some(9007199254740993L),
      Some(4L),
      None,
      Some(-1L),
      None,
      None,
    ),
    (
      Some(2L),
      None,
      Some(9223372036854775807L),
      Some(-1L),
      Some("north"),
      Some(19753L),
      Some(86_400_000_000L),
      Some(@types.Dec128::zero()),
    ),
  ])
  @io.write_csv(csv_path, df)
  @io.write_ndjson(ndjson_path, df)
}

///|
/// Projection pushdown writes requested names into a file scan before the
/// header is known. When no name matches, the optimized reader must preserve
/// the as-built plan's exact `ColumnNotFound` variant rather than collapsing
/// the source to a zero-row frame and letting `head` expose a different error.
/// This turns the fixed CSV regression into a differential property over both
/// file sources, several invalid names, and row limits around the fixture size.
test "fuzz: zero-match file projections preserve exact eager errors" {
  let csv_path = "_build/lazy_optimize_fuzz_zero_match.csv"
  let ndjson_path = "_build/lazy_optimize_fuzz_zero_match.ndjson"
  write_projection_fuzz_fixtures(csv_path, ndjson_path)
  let mut rewrites = 0
  let prop = (c : FileProjectionCase) => {
    let check_source = (use_ndjson : Bool) => {
      let lazy_chain : () -> LazyFrame raise @types.DataError = () => {
        let source = if use_ndjson {
          @io.scan_ndjson(ndjson_path)
        } else {
          @io.scan_csv(csv_path)
        }
        source.head(c.head).select([@expr.col(c.missing)])
      }
      let eager_chain = () => {
        let source = if use_ndjson {
          @io.read_ndjson(ndjson_path)
        } else {
          @io.read_csv(csv_path)
        }
        source.head(c.head).select([@expr.col(c.missing)])
      }
      // The projection pass must still have narrowed the scan — the
      // error being preserved is the narrowed plan's own.
      let rewritten = try {
        let plan = lazy_chain()
        plan.explain(optimized=true) != plan.explain()
      } catch {
        _ => false
      }
      if rewritten {
        rewrites += 1
      }
      check_equiv(
        "zero-match-file-projection",
        lazy_chain,
        eager_chain,
        strict_errors=true,
      )
    }
    match check_source(false) {
      Some(msg) => fail("CSV: \{msg}")
      None =>
        match check_source(true) {
          Some(msg) => fail("NDJSON: \{msg}")
          None => true
        }
    }
  }
  @gen.check(prop, count=fuzz_cases(200).reinterpret_as_uint(), seed=37UL)
  if rewrites < fuzz_cases(50) {
    fail("fuzzer never exercised the projection (rewrites=\{rewrites})")
  }
}

// ── Test 5: predicate push-down into file sources ──────────────────────

///|
/// A generated file + predicate: random rows written to disk, then a filter
/// that references a real column (so the optimizer absorbs it into the scan and
/// drives the CSV driver's row-pruning read, which Test 4's projection-only
/// pipeline never reaches; the NDJSON twin shares the pruning path and is
/// covered by its own tests).
#derive(Debug)
struct PrunedFileCase {
  rows : Array[RichRow]
  pred : @expr.Expr
}

///|
pub extend PrunedFileCase with Debug::{to_repr}

///|
fn gen_pruned_file_case() -> @gen.Generator[PrunedFileCase] {
  liftA2(
    (rows, pred) => PrunedFileCase::{ rows, pred, },
    gen_rows(7),
    gen_stacked_pred(),
  )
}

///|
fn shrink_pruned_file_case(c : PrunedFileCase) -> Iter[PrunedFileCase] {
  @shrink.Shrink::shrink(c.rows).map(rows => PrunedFileCase::{ ..c, rows, })
}

///|
impl @gen.Arbitrary for PrunedFileCase with fn arbitrary(size, state) {
  gen_pruned_file_case().run(size, state)
}

///|
impl @shrink.Shrink for PrunedFileCase with fn shrink(self) {
  shrink_pruned_file_case(self)
}

///|
/// The round-trip-clean subset of the rich schema: the `Int` and `String`
/// columns (`g` / `a` / `b` / `s`), dropping the `Float` `fk`. `NaN` /
/// `±inf` / `-0.0` do not survive a default CSV write→read, and this
/// differential compares two reads of the same file, so isolating the pruned
/// reader's logic means keeping the fixture lossless rather than testing float
/// round-tripping (which `io`'s own tests own). `gen_stacked_pred` only
/// references `a` / `g` / `s`, all present here.
fn rows_to_clean_frame(
  rows : Array[RichRow],
) -> DataFrame raise @types.DataError {
  DataFrame::DataFrame([
    @series.Series::from_int_options("g", rows.map(r => r.0)),
    @series.Series::from_int_options("a", rows.map(r => r.2)),
    @series.Series::from_int_options("b", rows.map(r => r.3)),
    @series.Series::from_string_options("s", rows.map(r => r.4)),
  ])
}

///|
/// A filter on a `scan_csv` leaf is absorbed into the scan, which builds the
/// predicate's columns, prunes the rows, and parses the rest for survivors
/// alone (the CSV driver's row-pruning read). That row-pruning path —
/// distinct from the projection-only narrowing Test 4 covers — must collect
/// equal to an eager read-then-filter of the same file. Fuzz it: write
/// generated rows, then
/// compare the pruned scan against the eager read+filter. Clean Int/String data
/// round-trips losslessly through the CSV header, so both sides read identical
/// data and any divergence is the pruned reader's own.
test "fuzz: predicate push-down into a CSV source stays eager-equivalent" {
  let csv_path = "_build/lazy_optimize_fuzz_pruned.csv"
  let mut rewrites = 0
  let prop = (c : PrunedFileCase) => {
    // Write the fixture up front (the property itself must not raise; the chains
    // defer their reads to `check_equiv`). Clean Int/String data never actually
    // raises here, so a raise would be a real fault.
    let setup = Ok(@io.write_csv(csv_path, rows_to_clean_frame(c.rows))) catch {
      e => Err(e)
    }
    match setup {
      Err(_) => fail("fixture write raised")
      Ok(_) => {
        // The absorbed filter drives the CSV driver's row-pruning read; the
        // eager read+filter of the same file is the reference. A CSV header
        // always carries the
        // schema, so even an empty or all-null frame round-trips faithfully —
        // both sides read identical data and any divergence is the reader's own.
        let lazy_chain : () -> LazyFrame raise @types.DataError = () => {
          @io.scan_csv(csv_path).filter(c.pred)
        }
        let eager_chain = () => @io.read_csv(csv_path).filter(c.pred)
        // The absorption is the rewrite under test — the plan's own
        // rendering says whether it happened.
        let rewritten = try {
          let plan = lazy_chain()
          plan.explain(optimized=true) != plan.explain()
        } catch {
          _ => false
        }
        if rewritten {
          rewrites += 1
        }
        // A single filter over clean data is a single-fault plan, so any error
        // must match exactly.
        match
          check_equiv("pruned-csv", lazy_chain, eager_chain, strict_errors=true) {
          Some(msg) => fail(msg)
          None => true
        }
      }
    }
  }
  @gen.check(prop, count=fuzz_cases(150).reinterpret_as_uint(), seed=37UL)
  if rewrites < fuzz_cases(50) {
    fail("fuzzer never exercised the absorption (rewrites=\{rewrites})")
  }
}

///|
/// One dirty-cell row — `(g_dirty, b_dirty)`: whether each of the two
/// non-predicate columns holds an unparseable cell. The predicate's own
/// column `a` is always clean (rendered as `1`), so the errors this domain
/// generates are real parse failures in columns the plan keeps.
type DirtyRow = (Bool, Bool)

///|
fn gen_dirty_case() -> @gen.Generator[Array[DirtyRow]] {
  let gen_cell = @gen.frequency([(1, @gen.pure(true)), (4, @gen.pure(false))])
  @gen.int_range(0, 7, inclusive=false).flat_map(n => {
    liftA2((g, b) => (g, b), gen_cell, gen_cell).array_with_size(n)
  })
}

///|
/// The dirty fixture as its own case type: core's `check` draws through
/// `Arbitrary`, which bare `Array` has no instance for, while the built-in
/// `Shrink` for Array / tuple / `Bool` still shrinks the rows underneath.
#derive(Debug)
struct DirtyCase {
  rows : Array[DirtyRow]
}

///|
impl @gen.Arbitrary for DirtyCase with fn arbitrary(size, state) {
  { rows: gen_dirty_case().run(size, state), }
}

///|
impl @shrink.Shrink for DirtyCase with fn shrink(self) {
  @shrink.Shrink::shrink(self.rows).map(rows => { rows, })
}

///|
/// Write the fixture by hand: `@io.write_csv` can only render well-formed
/// cells, so the corrupting spelling has to reach the file as literal text.
/// The first data row stays clean whatever the generator said — with
/// `infer_schema_rows = 1` that row locks every column to `Int`, and each
/// later `bad` cell is then a real parse error rather than a String
/// inference.
fn write_dirty_csv(
  path : String,
  rows : Array[DirtyRow],
) -> Unit raise @types.DataError {
  let buf = StringBuilder()
  buf.write_string("g,a,b\n")
  for i, row in rows {
    let (g_dirty, b_dirty) = row
    let g = if g_dirty && i > 0 { "bad" } else { "3" }
    let b = if b_dirty && i > 0 { "bad" } else { "7" }
    buf.write_string("\{g},1,\{b}\n")
  }
  @fs.write_string_to_file(path, buf.to_string()) catch {
    @fs.IOError(msg) => raise @types.DataError::IoError(msg)
  }
}

///|
/// The pruned reader over a file that may hold real parse errors. The
/// predicate is tautological (`a > 0` over an always-`1` column), so the
/// pruning path has no row to drop and both reads parse every cell of `g`
/// and `b` — the differential stays symmetric even though the file is dirty
/// (a row the predicate dropped would legitimately vanish from the pruned
/// read's error set, the documented trade, and break the comparison).
/// `strict_errors` stays off deliberately: with both `g` and `b` dirty the
/// absorbed predicate builds `a` ahead of the header's order, so the two
/// reads may name different columns' errors — the several-broken-stages
/// carve-out, inside one scan. What must never happen is asymmetry: one
/// read failing where the other succeeds is a soundness fault.
test "fuzz: a dirty CSV stays eager-equivalent under predicate absorption" {
  let path = "_build/lazy_optimize_fuzz_dirty.csv"
  let mut rewrites = 0
  let prop = (c : DirtyCase) => {
    let rows = c.rows
    // The write is total in practice (a local `_build` path); a raise here
    // would be a real fault, so it lands as a counterexample rather than a
    // raise out of the property.
    let setup = Ok(write_dirty_csv(path, rows)) catch { e => Err(e) }
    match setup {
      Err(_) => fail("fixture write raised")
      Ok(_) => {
        let opts = @io.CsvReadOptions::CsvReadOptions(infer_schema_rows=1)
        let lazy_chain : () -> LazyFrame raise @types.DataError = () => {
          @io.scan_csv(path, options=opts).filter(
            @expr.col("a").gt(@expr.lit_int(0)),
          )
        }
        let eager_chain : () -> DataFrame raise @types.DataError = () => {
          @io.read_csv(path, options=opts).filter(
            @expr.col("a").gt(@expr.lit_int(0)),
          )
        }
        let rewritten = try {
          let plan = lazy_chain()
          plan.explain(optimized=true) != plan.explain()
        } catch {
          _ => false
        }
        if rewritten {
          rewrites += 1
        }
        match check_equiv("dirty-csv", lazy_chain, eager_chain) {
          Some(msg) => fail(msg)
          None => true
        }
      }
    }
  }
  @gen.check(prop, count=fuzz_cases(150).reinterpret_as_uint(), seed=37UL)
  if rewrites < fuzz_cases(50) {
    fail("fuzzer never exercised the absorption (rewrites=\{rewrites})")
  }
}

///|
/// Both non-predicate columns dirty at once: the eager read names the first
/// column in header order, the absorbed-predicate read names the key column
/// it built first — different `ParseError`s, the carve-out above in the
/// flesh. Both are real errors of the same file; that each side raises is
/// the contract, and which column it names is not.
test "a doubly-dirty CSV: both reads raise ParseError, whichever column each names" {
  // The first data row is clean — with `infer_schema_rows = 1` it locks
  // `g` / `b` to `Int`, so the dirty second row is a parse error, not a
  // String inference.
  let path = "_build/lazy_dirty_two_columns.csv"
  @fs.write_string_to_file(path, "g,a,b\n3,1,7\nbad,1,bad\n") catch {
    @fs.IOError(msg) => raise @types.DataError::IoError(msg)
  }
  let opts = @io.CsvReadOptions::CsvReadOptions(infer_schema_rows=1)
  let lazy_err = Ok(
    @io.scan_csv(path, options=opts)
    .filter(@expr.col("a").gt(@expr.lit_int(0)))
    .collect(),
  ) catch {
    e => Err(e)
  }
  let eager_err = Ok(
    @io.read_csv(path, options=opts).filter(@expr.col("a").gt(@expr.lit_int(0))),
  ) catch {
    e => Err(e)
  }
  assert_true(lazy_err is Err(@types.DataError::ParseError(_)))
  assert_true(eager_err is Err(@types.DataError::ParseError(_)))
}

// ── Test 6: merging joins — the split's name-attribution half ──────

///|
/// Which right-frame column rides into the join under a name the left frame
/// also carries — the clash that makes the join's output vocabulary depend on
/// `how` and `coalesce`, and the predicate's spellings depend on the
/// attribution rules. `A` clashes the integer payload column, `S` the string
/// one, so the suffixed spellings (`a_right` / `s_right`) span both dtypes.
#derive(Debug)
enum JoinClash {
  A
  S
}

///|
pub extend JoinClash with Debug::{to_repr}

///|
/// Which naming domain the terminal predicate reads — the three spellings the
/// join split has to attribute (and mis-attribution is exactly what this
/// differential is for):
/// - `LeftColumn` — a plain left frame column;
/// - `RightBare` — the right frame's uniquely-named column, bare on both
///   sides of the join under every `how`;
/// - `RightSuffixed` — the clashing right column under its suffixed output
///   spelling (`a_right` / `s_right`), the spelling only Inner / Left /
///   Outer / Cross ever produce (a `Right` join keeps the right column bare
///   and suffixes the LEFT one — so under `Right` this predicate raises
///   `ColumnNotFound` on both chains, an error-parity case in its own right);
/// - `Ghost` — a name neither side carries (both chains raise identically);
/// - `KeySuffix` — `g_right`, the right key's spelling when `coalesce=false`
///   keeps both key columns (bare on a coalescing join, a `ColumnNotFound`
///   pair there).
#derive(Debug)
enum JoinPredDomain {
  LeftColumn
  RightBare
  RightSuffixed
  Ghost
  KeySuffix
}

///|
pub extend JoinPredDomain with Debug::{to_repr}

///|
/// One merging-join case: two independently generated frames, a join flavour,
/// a clashing right column, a coalesce setting, and the predicate's naming
/// domain. The right frame reuses the left rows' generator but its own draw,
/// its schema folded to three columns — the shared bare key `g`, the clashing
/// payload, and the uniquely-named `rx` — so every clash and attribution rule
/// the split encodes has a name to land on.
#derive(Debug)
struct JoinSplitCase {
  left : Array[RichRow]
  right : Array[RichRow]
  how : JoinType
  clash : JoinClash
  coalesce_false : Bool
  domain : JoinPredDomain
}

///|
pub extend JoinSplitCase with Debug::{to_repr}

///|
/// The right frame for one case: the key column `g` and the clashing payload
/// from the case's own right-side row draw, plus `rx` carrying the drawn `b`
/// cells under a name only the right side owns.
fn join_right_frame(
  rows : Array[RichRow],
  clash : JoinClash,
) -> DataFrame raise @types.DataError {
  let (clash_name, clash_col) = match clash {
    A => ("a", @series.Series::from_int_options("a", rows.map(r => r.2)))
    S => ("s", @series.Series::from_string_options("s", rows.map(r => r.4)))
  }
  let _ = clash_name
  DataFrame::DataFrame([
    @series.Series::from_int_options("g", rows.map(r => r.0)),
    clash_col,
    @series.Series::from_int_options("rx", rows.map(r => r.3)),
  ])
}

///|
/// The terminal predicate for one case's naming domain.
fn join_split_pred(clash : JoinClash, domain : JoinPredDomain) -> @expr.Expr {
  match domain {
    LeftColumn => @expr.col("a").gt(@expr.lit_int(0))
    RightBare => @expr.col("rx").is_not_null()
    RightSuffixed =>
      match clash {
        A => @expr.col("a_right").gt(@expr.lit_int(0))
        S => @expr.col("s_right").eq(@expr.lit_str("west"))
      }
    Ghost => @expr.col("ghost").is_not_null()
    KeySuffix => @expr.col("g_right").is_not_null()
  }
}

///|
/// The join options for one case. `Cross` takes no keys; the keyed flavours
/// join on the shared bare `g`, with `coalesce=false` keeping both key
/// spellings when drawn.
fn join_split_options(c : JoinSplitCase) -> JoinOptions {
  match c.how {
    Cross => JoinOptions::cross()
    _ => {
      let coalesce = if c.coalesce_false { Some(false) } else { None }
      JoinOptions::on([@expr.col("g")], how=c.how, coalesce?)
    }
  }
}

///|
fn gen_join_split_case() -> @gen.Generator[JoinSplitCase] {
  liftA6(
    (left, right, how, clash, coalesce_false, domain) => JoinSplitCase::{
      left,
      right,
      how,
      clash,
      coalesce_false,
      domain,
    },
    gen_rows(6),
    gen_rows(6),
    @gen.elements([
      JoinType::Inner,
      JoinType::Left,
      JoinType::Right,
      JoinType::Outer,
      JoinType::Cross,
    ]),
    @gen.elements([JoinClash::A, JoinClash::S]),
    gen_one_in(2),
    @gen.elements([
      JoinPredDomain::LeftColumn,
      JoinPredDomain::RightBare,
      JoinPredDomain::RightSuffixed,
      JoinPredDomain::Ghost,
      JoinPredDomain::KeySuffix,
    ]),
  )
}

///|
/// Shrink only the two row sets — the shape fields (flavour, clash, coalesce,
/// domain) stay fixed so a counterexample keeps exercising the same
/// attribution branch.
fn shrink_join_split_case(c : JoinSplitCase) -> Iter[JoinSplitCase] {
  let out : Array[JoinSplitCase] = []
  for rows in @shrink.Shrink::shrink(c.left) {
    out.push(JoinSplitCase::{ ..c, left: rows, })
  }
  for rows in @shrink.Shrink::shrink(c.right) {
    out.push(JoinSplitCase::{ ..c, right: rows, })
  }
  out.iter()
}

///|
impl @gen.Arbitrary for JoinSplitCase with fn arbitrary(size, state) {
  gen_join_split_case().run(size, state)
}

///|
impl @shrink.Shrink for JoinSplitCase with fn shrink(self) {
  shrink_join_split_case(self)
}

///|
/// The merging joins — the half of `split_filter_into_join` the semi / anti
/// verb above never reaches: a filter above an Inner / Left / Right / Outer /
/// Cross join splits into the side its columns NAME, and the names themselves
/// depend on the join (`a_right` exists only where the clash actually
/// suffixes, `g_right` only under `coalesce=false`, a `Right` join swaps which
/// side wears the suffix). A mis-attributed spelling sinks the predicate into
/// the wrong side or rewires it to the wrong column — this differential holds
/// the split to the eager join on both the value and the error sides (a
/// spelling the join never outputs raises `ColumnNotFound` on both chains, an
/// error-parity case in its own right). Deliberately out, as before: derived
/// join keys (a `left_on` / `right_on` pair over computed expressions) stay
/// with the fixed-shape matrix, where their per-shape attribution is pinned
/// case by case.
test "fuzz: merging joins keep the filter split's name attribution honest" {
  let mut rewrites = 0
  let prop = (c : JoinSplitCase) => {
    let opts = join_split_options(c)
    let pred = join_split_pred(c.clash, c.domain)
    let lazy_chain = () => {
      let right = join_right_frame(c.right, c.clash)
      LazyFrame::LazyFrame(rows_to_frame(c.left))
      .join(LazyFrame::LazyFrame(right), opts)
      .filter(pred)
    }
    let eager_chain = () => {
      let right = join_right_frame(c.right, c.clash)
      rows_to_frame(c.left).join(right, opts).filter(pred)
    }
    let rewritten = try {
      let plan = lazy_chain()
      plan.explain(optimized=true) != plan.explain()
    } catch {
      _ => false
    }
    if rewritten {
      rewrites += 1
    }
    // Multi-fault is possible here (a ghost predicate over a clash-raising
    // join), so error parity stays non-strict like the stacked test.
    match check_equiv("join-split", lazy_chain, eager_chain) {
      None => true
      Some(msg) => fail(msg)
    }
  }
  @gen.check(prop, count=fuzz_cases(500).reinterpret_as_uint(), seed=37UL)
  if rewrites < fuzz_cases(25) {
    fail("fuzzer never split a join filter (rewrites=\{rewrites})")
  }
}
