// The index-generic reduction kernel, and the **canonical** statement of the
// null / `NaN` rules every column reduction follows.
//
// `Series::sum` / `mean` / `min` / `max`, the grouped `agg`
// reducers, and the scoped `eval_agg` all route through the factories here
// rather than carrying null-skipping / `NaN`-handling folds of their own: each
// resolves the dtype dispatch and (for the `Builtin` backend) the validity
// mask **once**, returning a total fold that reduces an index window — a count
// `n` plus an indexing function `at` mapping `0 ..< n` onto source rows — to a
// single `Scalar`. The whole-column callers fold `(len, k => k)`; the per-group
// caller hoists the factory once and folds each group `(g.length(), k => g[k])`,
// so the grouped reduction stays a single linear pass over the column rather
// than re-materialising the validity mask per group.
//
// The expression layer's aggregation family (`Expr::std` / `variance` / `median` /
// `n_unique` / `first` / `last`) reduces through the same kernel: each is a
// window reducer here, so it serves the whole-column, per-group, and per-scope
// surfaces with one fold and one set of null / `NaN` rules.
//
// The rules, canonically: `NaN` is a value, only `Null` is missing.
// `sum` / `mean` add `NaN` in so it propagates — and `var` / `std`, built on
// the mean, propagate it too; `median`, an order statistic, propagates it the
// same way. The extremum fold skips it (the one value-following fold that
// does), and `sort` orders it by the IEEE total order — larger than
// every other value, so it trails an ascending sort and leads a
// descending one. `n_unique` keys a `NaN` into one
// bucket (it is one value), and `first` / `last` are positional, so they skip
// nothing — a present `NaN` is returned verbatim.
//
// One qualification, since "canonical" is not "only": four of the `Series`
// reductions — `sum` / `mean` / `min` / `max` — dispatch a `Numeric`-backed
// column to the bitmap-free fold beside the fast-path layout
// before reaching here, and that fold implements the empty-column and `NaN`
// rules above a second time. So these are the rules to *read*, and to change
// first, but not the only code that encodes them: the two are held cell-for-cell
// in step by the differential parity harness, which runs every
// backend-sensitive `Series` op on both representations of the same column and
// asserts the results identical. The remaining reductions take no such fast
// path — this kernel already skips the validity materialisation for an all-valid
// `Numeric` column (`reduce_present` hands back a constant-`true` predicate),
// which is most of what the fast path buys.

///|
/// The always-present and never-present row predicates `reduce_present`
/// hands back for a `Numeric` / all-valid `Constant` and an all-null
/// `Constant` column.
fn present_always(_i : Int32) -> Bool {
  true
}

///|
fn present_never(_i : Int32) -> Bool {
  false
}

///|
/// Per-row presence predicate, hoisted once per reduction. A `Builtin` or
/// `Dictionary` column reads its validity bitmap directly; an all-valid
/// `Numeric` column needs none (every slot is present) and a `Constant`
/// column answers one repeated bit (all present or all null), so neither
/// allocates a bitmap. Read at a *source* row index, which the reducers
/// reach through their `at` mapping.
fn reduce_present(storage : @column.ColumnStorage) -> (Int32) -> Bool {
  match storage {
    @column.ColumnStorage::Numeric(_) => present_always
    @column.ColumnStorage::Builtin(_) | @column.ColumnStorage::Dictionary(_) => {
      let valid = storage.validity()
      i => @buffer.Bitmap::is_valid_total(valid, i)
    }
    @column.ColumnStorage::Constant(c) =>
      if c.value().is_null() {
        present_never
      } else {
        present_always
      }
  }
}

///|
/// `sum` / `mean` reducer over an index window. The accumulation is the
/// shared folds in `internal/numeric` — `fold_int64_sum` (the exact `Int64`
/// sum, wrapping past 2^63) and `fold_double_sum` (the `Double` accumulator
/// that widens an `Int` cell before adding, so a mean cannot wrap, and that
/// sums a present `NaN` in, so it propagates) — whose docstrings state those
/// rules once; this reducer adds the window mapping and the empty-window
/// translation. The reducer's signature stays raising for the dtype gate
/// and the refusals the callers translate; the decimal arm itself never
/// refuses (NaN and ±∞ are values). With `want_mean` the
/// running total divides by the non-null count and is `Scalar::Null` for an
/// empty / all-null window (the surfaces translate that: `Series::mean` to
/// `InvalidOperation`, the grouped / scoped reducers to a null cell);
/// otherwise the result is the dtype-preserving sum, the additive identity
/// for an empty / all-null window. A non-numeric column (the registry
/// numericity flag: `Bool` / `String`, and an I64-riding dtype like `Date`)
/// `raise`s `TypeMismatch` here — at factory time, before any window is
/// folded — matching the previous per-surface reducers, which rejected the
/// dtype up front (and so reject it even for zero groups).
fn reduce_arith(
  storage : @column.ColumnStorage,
  want_mean~ : Bool,
) -> ((Int32, (Int32) -> Int32) -> @types.Scalar raise @types.DataError) raise @types.DataError {
  let present = reduce_present(storage)
  match storage.data() {
    // The dtype gate, not the buffer variant, decides numericity: a Date
    // The summable gate keeps `Int` (`is_summable() == true`) while refusing
    // the I64 temporal riders (`Date` / `Timestamp` / `Duration`). Non-summable
    // columns raise at factory time, before any window is folded.
    @column.ColumnData::I64(a) if storage.dtype().is_summable() =>
      if want_mean {
        // The mean's output is `Double`, so the accumulator widens each cell
        // before adding (`fold_double_sum`) — the mean-safe form the shared
        // fold documents; a count of 0 is the empty / all-null window.
        fn(n : Int32, at : (Int32) -> Int32) {
          let (acc, cnt) = @numeric.fold_double_sum(
            n,
            k => a[at(k)].to_double(),
            k => present(at(k)),
          )
          if cnt == 0 {
            @types.Scalar::Null
          } else {
            @types.Scalar::Float(acc / cnt.to_double())
          }
        }
        // `sum` keeps the `Int` dtype, so it stays the exact `Int64` fold
        // (`fold_int64_sum`) — sums past 2^63 overflow, the documented price
        // of an integer sum.
      } else {
        fn(n : Int32, at : (Int32) -> Int32) {
          @types.Scalar::Int(
            @numeric.fold_int64_sum(n, k => a[at(k)], k => present(at(k))),
          )
        }
      }
    // The decimal buffer's own arm — `sum` folds the exact IEEE
    // addition (a NaN cell propagates, +∞ with −∞ makes the NaN, an
    // overflowing total is ±∞: a value, never a refusal), while `mean` —
    // approximate, `Double`-valued — refuses at factory time.
    @column.ColumnData::Dec(a) => {
      if want_mean {
        raise @types.DataError::TypeMismatch(
          @types.TypeMismatchDetail::Message(
            "mean undefined for \{storage.dtype()}: the mean is approximate (a Double), so it stays fenced to numeric dtypes — sum is the exact form",
          ),
        )
      }
      fn(n : Int32, at : (Int32) -> Int32) {
        let mut total = @types.Dec128::zero()
        for k in 0..<n {
          if present(at(k)) {
            total = total.add(a[at(k)])
          }
        }
        @types.Scalar::Decimal(total)
      }
    }
    @column.ColumnData::F64(a) =>
      fn(n : Int32, at : (Int32) -> Int32) {
        // `NaN` is a value, not missing: it participates and propagates to a
        // `NaN` total; only a null cell (`!present`) is skipped — the shared
        // `fold_double_sum` rule.
        let (acc, cnt) = @numeric.fold_double_sum(n, k => a[at(k)], k => {
          present(at(k))
        })
        if want_mean {
          if cnt == 0 {
            @types.Scalar::Null
          } else {
            @types.Scalar::Float(acc / cnt.to_double())
          }
        } else {
          @types.Scalar::Float(acc)
        }
      }
    @column.ColumnData::I64(_)
    | @column.ColumnData::Bool(_)
    | @column.ColumnData::Utf8(_)
    | @column.ColumnData::List(_)
    | @column.ColumnData::Struct(_) => {
      let verb = if want_mean { "mean" } else { "sum" }
      raise @types.DataError::TypeMismatch(
        @types.TypeMismatchDetail::Message(
          "\{verb} undefined for \{storage.dtype()}",
        ),
      )
    }
  }
}

///|
/// The missing-cell skip both extremum reducers read: present
/// decided, the window position mapped through `at`.
fn missing_skip(
  present : (Int32) -> Bool,
  at : (Int32) -> Int32,
) -> (Int32) -> Bool {
  k => !present(at(k))
}

///|
/// The min-or-max comparator over a natively ordered cell type —
/// `want_min` picks the direction. The `Bool` and string arms spell
/// their own orders (`false < true`; the lexicographic comparator),
/// not the native one.
fn[T : Compare] cmp_better(want_min : Bool) -> (T, T) -> Bool {
  (x, y) => if want_min { x < y } else { x > y }
}

///|
/// The decimal twin of `cmp_better`, over the total order — the trait's
/// `Compare` is not Dec128's to carry, the closure is (and a NaN never
/// reaches it: the skip closures close NaN out first).
fn dec_better(want_min : Bool) -> (@types.Dec128, @types.Dec128) -> Bool {
  (x, y) => {
    let c = x.cmp_total(y)
    if want_min {
      c < 0
    } else {
      c > 0
    }
  }
}

///|
/// `min` / `max` reducer over an index window (`want_min` picks which),
/// keeping the source dtype. Total over every dtype — `Bool` orders
/// `false < true`, `String` by `compare_string_lex` — returning the dtype's
/// `Scalar` variant or `Scalar::Null` for an empty / all-null / all-`NaN`
/// (`Float`) window. `NaN` is treated as missing (skipped; `sort` instead
/// orders `NaN` as the largest value); only a null slot is otherwise
/// skipped. Shares the single `fold_extremum` accumulation.
fn reduce_extremum(
  storage : @column.ColumnStorage,
  want_min~ : Bool,
) -> (Int32, (Int32) -> Int32) -> @types.Scalar {
  let present = reduce_present(storage)
  match storage.data() {
    @column.ColumnData::I64(a) =>
      fn(n : Int32, at : (Int32) -> Int32) {
        let get = k => a[at(k)]
        let skip = missing_skip(present, at)
        let better = cmp_better(want_min)
        match @numeric.fold_extremum(n, get, skip, better) {
          // The extremum lifts through the dtype via the registry's rider
          // lift (`i64_rider_scalar`): a Date column min/maxes to a Date,
          // not to the day count its I64 buffer holds.
          Some(b) =>
            match storage.dtype().i64_rider_scalar(b) {
              Some(s) => s
              None => @types.Scalar::Int(b)
            }
          None => @types.Scalar::Null
        }
      }
    @column.ColumnData::Dec(a) =>
      fn(n : Int32, at : (Int32) -> Int32) {
        let get = k => a[at(k)]
        // A NaN decimal is missing to an extremum, exactly as the Float
        // arm's NaN — and the total order's −0/+0 bucket keeps the two
        // zeroes interchangeable as a min.
        let skip = k => !present(at(k)) || a[at(k)].is_nan()
        let better = dec_better(want_min)
        match @numeric.fold_extremum(n, get, skip, better) {
          Some(b) => @types.Scalar::Decimal(b)
          None => @types.Scalar::Null
        }
      }
    @column.ColumnData::F64(a) =>
      fn(n : Int32, at : (Int32) -> Int32) {
        let get = k => a[at(k)]
        // `NaN` is treated as missing (skipped), as in `Series::min`.
        let skip = k => !present(at(k)) || a[at(k)].is_nan()
        let better = cmp_better(want_min)
        match @numeric.fold_extremum(n, get, skip, better) {
          Some(b) => @types.Scalar::Float(b)
          None => @types.Scalar::Null
        }
      }
    @column.ColumnData::Bool(a) =>
      fn(n : Int32, at : (Int32) -> Int32) {
        let get = k => a[at(k)]
        let skip = missing_skip(present, at)
        // `false < true`: under min `false` beats `true`, under max reverse.
        let better = (x, y) => if want_min { !x && y } else { x && !y }
        match @numeric.fold_extremum(n, get, skip, better) {
          Some(b) => @types.Scalar::Bool(b)
          None => @types.Scalar::Null
        }
      }
    @column.ColumnData::Utf8(a) =>
      fn(n : Int32, at : (Int32) -> Int32) {
        // Compare row positions through the view's prefix-first cell order;
        // only the winning cell decodes to a String.
        let skip = missing_skip(present, at)
        let better = (x : Int32, y : Int32) => {
          let c = a.cell_cmp(x, a, y)
          if want_min {
            c < 0
          } else {
            c > 0
          }
        }
        match @numeric.fold_extremum(n, k => at(k), skip, better) {
          Some(i) => @types.Scalar::String(a.get(i))
          None => @types.Scalar::Null
        }
      }
    // A nested column orders by the one total order its sort key reads
    // (`cmp_scalar_total`): its extremum is the value a sort would place
    // first (`min`) or last (`max`).
    @column.ColumnData::List(_) | @column.ColumnData::Struct(_) => {
      let data = storage.data()
      let dtype = storage.dtype()
      fn(n : Int32, at : (Int32) -> Int32) -> @types.Scalar {
        let get = k => @column.scalar_of(dtype, data, at(k))
        let skip = missing_skip(present, at)
        let better = (x, y) => {
          let c = cmp_scalar_total(x, y)
          if want_min {
            c < 0
          } else {
            c > 0
          }
        }
        match @numeric.fold_extremum(n, get, skip, better) {
          Some(b) => b
          None => @types.Scalar::Null
        }
      }
    }
  }
}

///|
/// `count` reducer over an index window: the number of non-null cells, as a
/// `Scalar::Int`. Dtype-independent (it reads only the presence predicate), so
/// it needs no per-dtype dispatch and is total over every column.
fn reduce_count(
  storage : @column.ColumnStorage,
) -> (Int32, (Int32) -> Int32) -> @types.Scalar {
  let present = reduce_present(storage)
  fn(n : Int32, at : (Int32) -> Int32) {
    let mut c : Int64 = 0
    for k in 0..<n {
      if present(at(k)) {
        c = c + 1
      }
    }
    @types.Scalar::Int(c)
  }
}

///|
/// Resolve a numeric column's dtype dispatch once into a `(Int) -> Double` cell
/// reader: an `Int` cell widens through `to_double`, a `Float` cell reads
/// directly. Shared by the numeric-only reductions `variance` / `std` and
/// `median`, which otherwise repeat this same three-arm match. A non-numeric
/// column (registry numericity: `Bool` / `String`, and an I64-riding dtype
/// like `Date`) has no such reading, so it `raise`s `TypeMismatch`
/// here — naming the operation (`op`) that asked — at factory time, before any
/// window is folded, exactly as `reduce_arith` rejects a non-numeric column.
fn numeric_double_reader(
  storage : @column.ColumnStorage,
  op : String,
) -> ((Int32) -> Double) raise @types.DataError {
  match storage.data() {
    @column.ColumnData::I64(a) if storage.dtype().is_numeric() =>
      i => a[i].to_double()
    @column.ColumnData::F64(a) => i => a[i]
    @column.ColumnData::I64(_)
    | @column.ColumnData::Bool(_)
    | @column.ColumnData::Utf8(_)
    | @column.ColumnData::Dec(_)
    | @column.ColumnData::List(_)
    | @column.ColumnData::Struct(_) =>
      raise @types.DataError::TypeMismatch(
        @types.TypeMismatchDetail::Message(
          "\{op} undefined for \{storage.dtype()}",
        ),
      )
  }
}

///|
/// `var` / `std` reducer over an index window (`want_std` square-roots the
/// result): the **sample** statistics with `ddof = 1`. The
/// variance is `Σ(xᵢ − mean)² / (cnt − 1)` over the `cnt` non-null cells and
/// the standard deviation its square root, both `Scalar::Float` — `Int` widens
/// to `Double`, so the output always types `Float`. Computed by Welford's
/// online algorithm — `@numeric.fold_welford_m2`, the one fold this reducer
/// and the rolling kernel share — a single pass that never forms the raw sum,
/// so a finite-variance window of near-`Double`-max values — whose sum would
/// overflow to `±inf` and poison a two-pass mean, reporting `+inf` for a true
/// variance of 0 — still yields its finite variance; when the true variance
/// itself exceeds `Double`'s range, the fold saturates to `+inf` — never a
/// negative variance or a `NaN` std from the internal overflow. Numeric
/// only: a non-numeric column (registry numericity: `Bool` / `String`, and an
/// I64-riding dtype like `Date`) `raise`s `TypeMismatch` here at
/// factory time, before any window is folded, exactly as `reduce_arith` does.
/// A `NaN` is a present value: when at least two non-null cells are present it
/// counts toward `cnt` and **propagates** — the mean is `NaN`, hence every
/// deviation and the result — matching `sum` / `mean`. The fewer-than-two rule
/// takes precedence, though: a window with fewer than two non-null cells has no
/// sample variance (the `cnt − 1` denominator is zero or negative), so it
/// reduces to `Scalar::Null` (the empty / single-value / all-null cases — so a
/// lone `NaN` cell is `Null`, not `NaN`), which the surfaces translate the way
/// they do `mean`'s null cell.
fn reduce_variance(
  storage : @column.ColumnStorage,
  want_std~ : Bool,
) -> ((Int32, (Int32) -> Int32) -> @types.Scalar raise @types.DataError) raise @types.DataError {
  let present = reduce_present(storage)
  let read = numeric_double_reader(
    storage,
    if want_std {
      "std"
    } else {
      "variance"
    },
  )
  fn(n : Int32, at : (Int32) -> Int32) {
    // Welford's fold over the window's present cells — the shared
    // `@numeric` primitive, saturation rescue included (its docstring owns
    // the algorithm's overflow semantics).
    let (m2, cnt, _) = @numeric.fold_welford_m2(n, k => read(at(k)), k => {
      present(at(k))
    })
    // The sample denominator `cnt - 1` is zero or negative for an empty,
    // single-value, or all-null window — no sample variance, a null cell (so a
    // lone `NaN` cell is `Null`, not `NaN`); the fewer-than-two rule precedes
    // NaN propagation.
    if cnt < 2 {
      @types.Scalar::Null
    } else {
      let variance = m2 / (cnt - 1).to_double()
      @types.Scalar::Float(if want_std { variance.sqrt() } else { variance })
    }
  }
}

///|
/// Collect a window's present values, noting whether any was `NaN` —
/// the shared collection of the median and quantile reducers (a `NaN`
/// anywhere in the window is the whole answer, so it is detected
/// before the sorted middles are read).
fn collect_present_skipping_nan(
  n : Int32,
  at : (Int32) -> Int32,
  present : (Int32) -> Bool,
  read : (Int32) -> Double,
) -> (Array[Double], Bool) {
  let vals : Array[Double] = []
  let mut saw_nan = false
  for k in 0..<n {
    let i = at(k)
    if present(i) {
      let v = read(i)
      if v.is_nan() {
        saw_nan = true
      } else {
        vals.push(v)
      }
    }
  }
  (vals, saw_nan)
}

///|
/// The median of an order-statistic window whose present non-NaN values are
/// `vals`: the middle by order for an odd count, the mean of the two middles
/// for an even one, as a `Scalar::Float` — `Int` widens to `Double`. A
/// `saw_nan` window is `NaN` whatever the values, and an empty window is
/// `Scalar::Null`. Reads `vals` in place through the order-statistic select.
/// Shared by the `median` reducer and the streaming median accumulator so
/// both read the same rule.
#doc(hidden)
#internal(engine, "MoonFrame execution engine API")
pub fn median_cell(vals : Array[Double], saw_nan : Bool) -> @types.Scalar {
  if saw_nan {
    @types.Scalar::Float(@double.not_a_number)
  } else {
    let m = vals.length()
    if m == 0 {
      @types.Scalar::Null
    } else if m % 2 == 1 {
      @types.Scalar::Float(@order.select_kth_double(vals, m / 2))
    } else {
      let lo = @order.select_kth_double(vals, m / 2 - 1)
      let hi = @order.select_kth_double(vals, m / 2)
      @types.Scalar::Float(@numeric.midpoint(lo, hi))
    }
  }
}

///|
/// The `q`-th quantile of an order-statistic window whose present non-NaN
/// values are `vals`, under `interpolation`, as a `Scalar::Float`: the
/// sorted order read at `q * (m - 1)` under the interpolation's rule (and
/// the median's midpoint overflow rule). A `saw_nan` window is `NaN`, an
/// empty window is `Scalar::Null`. `q` must already lie in `[0, 1]` (the
/// range `reduce_quantile` validates before handing a window here). Reads
/// `vals` in place through the order-statistic select. Shared by the
/// `quantile` reducer and the streaming quantile accumulator.
#doc(hidden)
#internal(engine, "MoonFrame execution engine API")
pub fn quantile_cell(
  vals : Array[Double],
  saw_nan : Bool,
  q : Double,
  interpolation : QuantileInterpolation,
) -> @types.Scalar {
  if saw_nan {
    @types.Scalar::Float(@double.not_a_number)
  } else {
    let m = vals.length()
    if m == 0 {
      @types.Scalar::Null
    } else if m == 1 {
      @types.Scalar::Float(vals[0])
    } else {
      let pos = q * (m - 1).to_double()
      let lo_idx = pos.floor().to_int()
      let hi_idx = pos.ceil().to_int()
      let lower = @order.select_kth_double(vals, lo_idx)
      let higher = if hi_idx == lo_idx {
        lower
      } else {
        @order.select_kth_double(vals, hi_idx)
      }
      @types.Scalar::Float(
        match interpolation {
          // The `x + 0.5` idiom rounds a `pos` one ulp below a half up
          // as well — the addition's own rounding carries it onto the
          // integer — so compare the exact fraction instead: halves
          // round up, everything below them stays.
          Nearest =>
            if pos - lo_idx.to_double() >= 0.5 {
              higher
            } else {
              lower
            }
          Linear => {
            let frac = pos - lo_idx.to_double()
            if frac == 0.0 {
              lower
            } else {
              // The convex combination, not `lower + frac * (higher -
              // lower)`: the difference of opposite-sign neighbours
              // adds their magnitudes and can round to `+inf` before
              // the fraction shrinks it, while each weighted term here
              // stays within the larger magnitude and the sum of the
              // two is the finite value between the neighbours — the
              // median's overflow rule, spelled for the general
              // fraction.
              (1.0 - frac) * lower + frac * higher
            }
          }
          Lower => lower
          Higher => higher
          Midpoint =>
            if lo_idx == hi_idx {
              lower
            } else {
              @numeric.midpoint(lower, higher)
            }
        },
      )
    }
  }
}

///|
/// `median` reducer over an index window: the middle of the sorted non-null
/// cells, or the mean of the two middles for an even count, as a
/// `Scalar::Float` — `Int` widens to `Double`, so a median always types
/// `Float`. Numeric only: a non-numeric column `raise`s
/// `TypeMismatch` at factory time, as `reduce_arith` does. A `NaN` is
/// **propagated** — the `sum` / `mean` rule, not the `min` / `max` skip: a
/// window that contains one has that value's order statistic. An empty /
/// all-null window reduces to `Scalar::Null`.
fn reduce_median(
  storage : @column.ColumnStorage,
) -> ((Int32, (Int32) -> Int32) -> @types.Scalar raise @types.DataError) raise @types.DataError {
  let present = reduce_present(storage)
  let read = numeric_double_reader(storage, "median")
  fn(n : Int32, at : (Int32) -> Int32) {
    let (vals, saw_nan) = collect_present_skipping_nan(n, at, present, read)
    median_cell(vals, saw_nan)
  }
}

///|
/// `quantile` reducer over an index window: the `q`-th order statistic of the
/// sorted non-null cells under `QuantileInterpolation`, as a `Scalar::Float` —
/// `Int` widens to `Double`, so a quantile always types `Float`.
/// Numeric only: a non-numeric column `raise`s `TypeMismatch` at factory time,
/// as `reduce_arith` does. A `NaN` is **propagated** — the `sum` / `mean` /
/// `median` rule, not the `min` / `max` skip: a window that contains one has
/// that value as every order statistic. An empty / all-null window reduces to
/// `Scalar::Null`. A `q` outside `[0, 1]` (or `NaN`) `raise`s
/// `InvalidOperation` here rather than indexing out of bounds — this closure
/// is total over every `q` a caller can build an `Expr` tree with, the tree
/// builder being total by design.
fn reduce_quantile(
  storage : @column.ColumnStorage,
  q : Double,
  interpolation : QuantileInterpolation,
) -> ((Int32, (Int32) -> Int32) -> @types.Scalar raise @types.DataError) raise @types.DataError {
  // `NaN` fails both comparisons, so one conjunction rejects it with the
  // out-of-range values rather than needing its own test.
  if !(q >= 0.0 && q <= 1.0) {
    raise @types.DataError::InvalidOperation("quantile q must lie in [0, 1]")
  }
  let present = reduce_present(storage)
  let read = numeric_double_reader(storage, "quantile")
  fn(n : Int32, at : (Int32) -> Int32) {
    let (vals, saw_nan) = collect_present_skipping_nan(n, at, present, read)
    quantile_cell(vals, saw_nan, q, interpolation)
  }
}

///|
/// `arg_min` / `arg_max` reducer over an index window: the **window-local
/// position** (`k`, not the source row `at(k)`) of the first extremum cell,
/// as a `Scalar::Int` — so a group's arg is the offset within the group
/// and the whole-frame arg the row index. The order, the
/// null skip, and the `NaN` skip are `reduce_extremum`'s exactly (total over
/// every dtype; `Bool` `false < true`; `String` lexicographic), and a tie
/// keeps the **earliest** position — a deterministic choice. An empty /
/// all-null / all-`NaN` window reduces to `Scalar::Null`.
fn reduce_arg_extremum(
  storage : @column.ColumnStorage,
  want_min~ : Bool,
) -> (Int32, (Int32) -> Int32) -> @types.Scalar {
  let present = reduce_present(storage)
  match storage.data() {
    @column.ColumnData::I64(a) =>
      fn(n : Int32, at : (Int32) -> Int32) {
        arg_extremum_of(
          n,
          k => a[at(k)],
          missing_skip(present, at),
          cmp_better(want_min),
        )
      }
    @column.ColumnData::Dec(a) =>
      fn(n : Int32, at : (Int32) -> Int32) {
        arg_extremum_of(
          n,
          k => a[at(k)],
          // A NaN decimal is missing, as in `reduce_extremum`.
          k => !present(at(k)) || a[at(k)].is_nan(),
          dec_better(want_min),
        )
      }
    @column.ColumnData::F64(a) =>
      fn(n : Int32, at : (Int32) -> Int32) {
        arg_extremum_of(
          n,
          k => a[at(k)],
          // `NaN` is treated as missing (skipped), as in `reduce_extremum`.
          k => !present(at(k)) || a[at(k)].is_nan(),
          cmp_better(want_min),
        )
      }
    @column.ColumnData::Bool(a) =>
      fn(n : Int32, at : (Int32) -> Int32) {
        arg_extremum_of(
          n,
          k => a[at(k)],
          missing_skip(present, at),
          // `false < true`: under min `false` beats `true`, under max
          // reverse — `reduce_extremum`'s Bool order.
          (x, y) => if want_min { !x && y } else { x && !y },
        )
      }
    @column.ColumnData::Utf8(a) =>
      fn(n : Int32, at : (Int32) -> Int32) {
        arg_extremum_of(n, k => at(k), missing_skip(present, at), (x, y) => {
          let c = a.cell_cmp(x, a, y)
          if want_min {
            c < 0
          } else {
            c > 0
          }
        })
      }
    // The nested arm reads `reduce_extremum`'s own order
    // (`cmp_scalar_total`), so `arg_min` names the row `min` answers.
    @column.ColumnData::List(_) | @column.ColumnData::Struct(_) => {
      let data = storage.data()
      let dtype = storage.dtype()
      // The reader and the comparator are named before the driver, so
      // neither closure opens a line of its own inside the arm.
      let better = (x, y) => {
        let c = cmp_scalar_total(x, y)
        if want_min {
          c < 0
        } else {
          c > 0
        }
      }
      fn(n : Int32, at : (Int32) -> Int32) -> @types.Scalar {
        let read = k => @column.scalar_of(dtype, data, at(k))
        arg_extremum_of(n, read, missing_skip(present, at), better)
      }
    }
  }
}

///|
/// The fold behind `reduce_arg_extremum`'s six backend arms: the local
/// position of the first cell the strict `better` prefers, `Scalar::Int(k)`
/// — or `Scalar::Null` when every position is skipped. `better` strict means
/// a tie never displaces the earlier position.
fn[T] arg_extremum_of(
  n : Int32,
  read : (Int32) -> T,
  skip : (Int32) -> Bool,
  better : (T, T) -> Bool,
) -> @types.Scalar {
  let mut best : T? = None
  let mut best_k = 0
  for k in 0..<n {
    if !skip(k) {
      let v = read(k)
      match best {
        Some(b) =>
          if better(v, b) {
            best = Some(v)
            best_k = k
          }
        None => {
          best = Some(v)
          best_k = k
        }
      }
    }
  }
  match best {
    Some(_) => @types.Scalar::Int(best_k.to_int64())
    None => @types.Scalar::Null
  }
}

///|
/// Count the distinct values in an index window — the total core
/// behind both the `n_unique` reduction and `Series::n_unique`, so the two
/// agree on what "distinct" means cell-for-cell. Cells are keyed by the same
/// `key_cell` normalisation `group_by` / `join` use, so "distinct value" means
/// exactly "distinct group": every `NaN` collapses into one bucket and `-0.0`
/// folds into `+0.0`. A null cell counts as one distinct value — the null
/// bucket, when the window has one, adds one to the keyed buckets. The
/// dtype dispatch resolves once into a per-row key reader: `Float` and
/// `Decimal` normalise through `float_key_cell` / `dec_key_cell`, nested
/// `List` / `Struct` cells key recursively via `key_cell`, and the remaining
/// flat types key on their native value directly.
fn count_distinct(
  storage : @column.ColumnStorage,
) -> (Int32, (Int32) -> Int32) -> Int32 {
  let present = reduce_present(storage)
  let key_of : (Int32) -> KeyCell = match storage.data() {
    @column.ColumnData::I64(a) => i => KInt(a[i])
    // The `Float` arm shares `float_key_cell` with `key_cell` (NaN → KNaN,
    // -0.0 → +0.0) so it keys on the native `Double` without boxing a `Scalar`
    // per cell, like the scalar arms above — n_unique / group_by / join stay in
    // agreement on "distinct" by construction, not by hand-synced copies.
    @column.ColumnData::F64(a) => i => float_key_cell(a[i])
    @column.ColumnData::Bool(a) => i => KBool(a[i])
    @column.ColumnData::Utf8(a) => i => KStr(a.get(i))
    @column.ColumnData::Dec(a) => i => dec_key_cell(a[i])
    // A nested cell keys by its shape — the same whole-cell key
    // `Series::key_cells` builds, so a distinct nested value here is a
    // distinct group there.
    @column.ColumnData::List(_) | @column.ColumnData::Struct(_) =>
      fn(i) { key_cell(@column.storage_get_total(storage, i)) }
  }
  fn(n : Int32, at : (Int32) -> Int32) -> Int32 {
    let seen : @flat_map.FlatHashSet[KeyCell] = @flat_map.FlatHashSet::FlatHashSet([],
    )
    let mut has_null = false
    for k in 0..<n {
      let i = at(k)
      if present(i) {
        ignore(seen.insert(key_of(i)))
      } else {
        has_null = true
      }
    }
    seen.length() + (if has_null { 1 } else { 0 })
  }
}

///|
/// `first` / `last` reducer over an index window (`want_first` picks which):
/// the cell at the window's first / last position, in the window's row order,
/// keeping the source dtype. Total over every dtype, and — unlike the other
/// reductions — it skips nothing: a present cell yields its value verbatim
/// (`NaN` included), and a *null* first / last cell yields `Scalar::Null`, as
/// does an empty window.
fn reduce_first_last(
  storage : @column.ColumnStorage,
  want_first~ : Bool,
) -> (Int32, (Int32) -> Int32) -> @types.Scalar {
  let present = reduce_present(storage)
  // Resolve the dtype dispatch once: a reader that builds the source-dtype
  // `Scalar` at a source row. Only ever called on a present row (the null /
  // empty cases short-circuit to `Null` first), so it never reads a null slot.
  // The read lifts through the dtype registry, so an I64-riding dtype
  // (Date) surfaces its own Scalar rather than the buffer's Int.
  let dt = storage.dtype()
  let data = storage.data()
  let read : (Int32) -> @types.Scalar = i => @column.scalar_of(dt, data, i)
  fn(n : Int32, at : (Int32) -> Int32) {
    if n == 0 {
      @types.Scalar::Null
    } else {
      let i = at(if want_first { 0 } else { n - 1 })
      if present(i) {
        read(i)
      } else {
        @types.Scalar::Null
      }
    }
  }
}

///|
/// How `quantile` reads an answer that falls between two cells. Over the `m`
/// sorted non-null values, position `pos = q * (m - 1)` names the answer;
/// these say what to return when `pos` is not itself an index:
///
/// - `Nearest` (the default) — the value at `round(pos)`, halves rounding
///   up;
/// - `Linear` — the two neighbours weighted by `frac = pos - floor(pos)`
///   (numpy's default);
/// - `Lower` — the value at `floor(pos)`;
/// - `Higher` — the value at `ceil(pos)`;
/// - `Midpoint` — the mean of the `Lower` and `Higher` neighbours.
///
/// `quantile(0.5, Linear)` over an even count is the median's two-middle
/// average; `Nearest` / `Lower` / `Higher` always return a cell that is in
/// the column, `Linear` / `Midpoint` can manufacture a value between two.
#derive(Eq, Debug)
pub(all) enum QuantileInterpolation {
  Nearest
  Linear
  Lower
  Higher
  Midpoint
}

///|
pub extend QuantileInterpolation with Eq::{equal, not_equal}

///|
pub extend QuantileInterpolation with Debug::{to_repr}

///|
/// The fifteen reductions the shared kernel resolves — the single aggregation
/// vocabulary, one fact with one home. The expression AST's `Agg` node carries
/// a `ReduceOp` directly (the AST package imports `series`), `frame`'s evaluator
/// and grouped-`agg` fast path dispatch on it, and `reducer_for` right below
/// resolves it — so adding a reduction is one variant here plus its
/// `reducer_for` arm and the public `Expr` builder, with no mirror enum and no
/// translation layer to keep in lockstep. `pub(all)` so the engine packages
/// can construct it.
#derive(Eq)
#doc(hidden)
#internal(engine, "MoonFrame execution engine API")
pub(all) enum ReduceOp {
  Sum
  Mean
  Min
  Max
  Count
  Std
  Var
  Median
  Quantile(Double, QuantileInterpolation)
  NUnique
  ArgMin
  ArgMax
  Mode
  First
  Last
}

///|
/// Equality for the engine packages: the expression AST carries a `ReduceOp`
/// inside its `Agg` node, and the AST's own `Eq` derive reaches this method
/// from another package. The attributes keep the promoted methods out of the
/// public interface, like the enum they belong to.
#doc(hidden)
#internal(engine, "MoonFrame execution engine API")
pub extend ReduceOp with Eq::{equal, not_equal}

///|
/// Resolve a `ReduceOp` to its window reducer plus the dtype probe that fixes
/// the output column's type: `Count` / `NUnique` / `ArgMin` / `ArgMax` are always `Int`, `Mean` /
/// `Std` / `Var` / `Median` / `Quantile` always `Float`, and `Sum` / `Min` /
/// `Max` / `Mode` / `First` / `Last` keep the source dtype. Shared by the grouped (`agg`)
/// and scoped (`eval_agg`) reductions so the op → reducer mapping lives in one
/// place. `Mean` / `Std` / `Var` / `Median` / `Quantile` `raise`
/// `TypeMismatch` here for a non-numeric column (and `Sum` for any non-summable
/// column — accepting `Int`, `Float`, and `Decimal`), before any window work
/// (`Quantile` also raising `InvalidOperation` for a `q` outside `[0, 1]`).
/// The decimal `sum` does not refuse mid-fold — a `NaN` cell propagates,
/// +∞ with −∞ makes a `NaN`, and an overflowing total is ±∞ — so the
/// caller's `raise` context covers the dtype gate and the quantile range,
/// not a per-window decimal overflow.
///
/// The probe is a logical `DataType`, not a physical witness column: the
/// caller (`frame`'s aggregation layer) only forwards it back into
/// `scalars_to_series`, and forwarding a dtype keeps the storage
/// representation on this side of the seam.
#doc(hidden)
#internal(engine, "MoonFrame execution engine API")
pub fn Series::reducer_for(
  self : Series,
  op : ReduceOp,
) -> (
  (Int32, (Int32) -> Int32) -> @types.Scalar raise @types.DataError,
  @types.DataType,
) raise @types.DataError {
  let storage = self.storage
  match op {
    Count => (lift_total(reduce_count(storage)), @types.DataType::Int)
    Sum => (reduce_arith(storage, want_mean=false), storage.dtype())
    Mean => (reduce_arith(storage, want_mean=true), @types.DataType::Float)
    Min =>
      (lift_total(reduce_extremum(storage, want_min=true)), storage.dtype())
    Max =>
      (lift_total(reduce_extremum(storage, want_min=false)), storage.dtype())
    Std => (reduce_variance(storage, want_std=true), @types.DataType::Float)
    Var => (reduce_variance(storage, want_std=false), @types.DataType::Float)
    Median => (reduce_median(storage), @types.DataType::Float)
    Quantile(q, interpolation) =>
      (reduce_quantile(storage, q, interpolation), @types.DataType::Float)
    // `ArgMin` / `ArgMax` are the extremum reducers' positional twins: an
    // `Int` cell holding the **window-local position** of the extremum (its
    // `k`, so a group's arg is the offset within the group), total over
    // every dtype like `Min` / `Max`.
    ArgMin =>
      (
        lift_total(reduce_arg_extremum(storage, want_min=true)),
        @types.DataType::Int,
      )
    ArgMax =>
      (
        lift_total(reduce_arg_extremum(storage, want_min=false)),
        @types.DataType::Int,
      )
    // `mode` keeps the source dtype (the winning cell itself, whatever it
    // is).
    Mode => (lift_total(reduce_mode(storage)), storage.dtype())
    NUnique => {
      // The `n_unique` reducer over an index window: distinct value count
      // as `Scalar::Int`, total over every dtype and never null (an empty
      // window counts zero), over the shared `count_distinct` core
      // `Series::n_unique` also uses.
      let counter = count_distinct(storage)
      (
        fn(n : Int32, at : (Int32) -> Int32) {
          @types.Scalar::Int(counter(n, at).to_int64())
        },
        @types.DataType::Int,
      )
    }
    First =>
      (lift_total(reduce_first_last(storage, want_first=true)), storage.dtype())
    Last =>
      (
        lift_total(reduce_first_last(storage, want_first=false)),
        storage.dtype(),
      )
  }
}

///|
/// Adapt a total reducer to the raising reducer type `reducer_for` hands
/// out. The reducers that cannot refuse (a count, an extremum, a first /
/// last, a mode) keep their total signatures for their direct callers,
/// passing through here at the seam.
fn lift_total(
  reducer : (Int32, (Int32) -> Int32) -> @types.Scalar,
) -> (Int32, (Int32) -> Int32) -> @types.Scalar raise @types.DataError {
  fn(n, at) { reducer(n, at) }
}

///|
/// Project per-window reduction `Scalar`s into a typed output column: the
/// per-dtype projection is the column layer's `BuiltinColumn::from_scalars`
/// (the bulk write side of the identity/representation meet, whose read side
/// is `scalar_of`), and this wrapper adds what a `Series` needs — the column
/// name and the all-valid numeric convergence onto the `Numeric` fast path
/// (`try_column_to_numeric`, a no-op for a nullable, `Bool`, or `String`
/// column, which keeps `Builtin`). This is the single column builder behind
/// the grouped (`agg`) and scoped (`eval_agg`) reductions, so both agree on
/// backend as well as on every cell value: the projection's catch-all `None`
/// arm is reached by the nullable reductions (`mean` / `min` / `max` / `std` /
/// `var` / `median` over an empty / all-null window, and `first` / `last`
/// over a null cell), so no arm is dead.
///
/// `probe` is the logical dtype the caller resolved (`reducer_for`'s second
/// result, the cells' own inferred dtype, or an empty-scope evaluation's), so
/// no caller outside this package has to name a storage type to build a
/// column. `Null` is not a column dtype — it is a value-level concept with no
/// physical backend — so it `raise`s `Unsupported`, exactly as
/// `Series::empty_of` does.
#doc(hidden)
#internal(engine, "MoonFrame execution engine API")
pub fn scalars_to_series(
  probe : @types.DataType,
  name : String,
  cells : Array[@types.Scalar],
) -> Series raise @types.DataError {
  Series::from_builtin(
    name,
    @column.BuiltinColumn::from_scalars(probe, cells, name~),
  ).try_column_to_numeric()
}

///|
/// `mode` reducer over an index window: the most frequent non-null cell,
/// as that cell's own `Scalar` — total over every dtype, keyed by the
/// shared `KeyCell` normalisation (`NaN` one bucket, `-0.0` folded). A tie
/// keeps the **first-appearing** value among the tied — one deterministic
/// single value per window (where Polars returns a list of every tied value).
/// Nulls are skipped — the winning cell is a value; an empty /
/// all-null window reduces to `Scalar::Null`.
fn reduce_mode(
  storage : @column.ColumnStorage,
) -> (Int32, (Int32) -> Int32) -> @types.Scalar {
  let present = reduce_present(storage)
  let data = storage.data()
  let dtype = storage.dtype()
  // The every-dtype cell read: the column layer's `scalar_of` rider-aware
  // accessor, so a `Date` cell keys as its day count and reduces to a
  // `Date`.
  let cell_at = i => @column.scalar_of(dtype, data, i)
  fn(n : Int32, at : (Int32) -> Int32) {
    let count : @flat_map.FlatHashMap[KeyCell, Int64] = @flat_map.FlatHashMap::FlatHashMap([],
    )
    let first_key : @flat_map.FlatHashMap[KeyCell, Int32] = @flat_map.FlatHashMap::FlatHashMap([],
    )
    let mut best : KeyCell? = None
    let mut best_count : Int64 = 0
    let mut best_pos = 0
    for k in 0..<n {
      let i = at(k)
      if present(i) {
        let key = key_cell(cell_at(i))
        let c = count.get(key).unwrap_or(0L) + 1L
        ignore(count.set(key, c))
        if !first_key.contains(key) {
          ignore(first_key.set(key, k))
        }
        // Strictly-greater, or equal-count with an earlier first
        // appearance — so a tie resolves to the first-appearing value.
        // The tie arm spells out that its `best` is already set (a count
        // of at least 1 has passed the strictly-greater arm first)
        // instead of unwrapping: a `None` here is the one branch a
        // future edit could leave reachable, and this keeps it a typed
        // `false` rather than an abort.
        let earlier_tie = match best {
          Some(b) =>
            first_key.get(key).unwrap_or(0) < first_key.get(b).unwrap_or(0)
          None => false
        }
        if c > best_count || (c == best_count && earlier_tie) {
          best = Some(key)
          best_count = c
          // The winner reads at its key's **first** appearance, not at
          // the occurrence that tipped the count: the `KeyCell`
          // normalisation folds spellings (`-0.0` into `+0.0`), so a
          // later occurrence of the same key would surface its spelling
          // — `-0.0` where the first-appearing value was `+0.0`.
          best_pos = first_key.get(key).unwrap_or(k)
        }
      }
    }
    match best {
      Some(_) => cell_at(at(best_pos))
      None => @types.Scalar::Null
    }
  }
}
