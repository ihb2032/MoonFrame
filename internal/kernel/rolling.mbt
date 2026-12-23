// The rolling half of the positional family — the seven windowed
// statistics (`rolling_sum` / `mean` / `min` / `max` / `std` /
// `variance` / `median`) over a trailing or centred window. The rules are
// the reduction family's verbatim, and so are the folds: every statistic
// below runs through the shared accumulations of `@numeric` (the extremum
// fold, the `Double` sum, Welford's variance), so a rule change there is a
// rule change here by construction, not a second implementation to keep
// in step. The NaN split, the fewer-than-two precedence, and the
// numeric-only dtype gate (the registry's word, never the buffer
// variant's — a `Date` riding `I64` raises) are pinned in the rolling
// tests beside the positional ones.

///|
/// Row `i`'s rolling window span `[lo, hi]` over an `n`-row column: the
/// `back` rows behind and `forward` rows ahead, clamped to the column —
/// decided on comparisons that cannot overflow (`forward` near
/// `Int::MAX` and a large `i` would wrap `i + forward` negative), the
/// `gather_every` idiom. The rescan statistics and the extrema deque
/// read the same span through this one spelling.
fn window_bounds(
  i : Int32,
  back : Int32,
  forward : Int32,
  n : Int32,
) -> (Int32, Int32) {
  let lo = if i - back < 0 { 0 } else { i - back }
  let hi = if forward >= n - i { n - 1 } else { i + forward }
  (lo, hi)
}

///|
/// Evaluate the rolling statistic over an operand column, keeping the
/// operand's name — the window bounds are this function's own; `valid` is
/// the caller's materialised validity (shared with the other positional
/// kernels' prologue). Raises `InvalidOperation` for a window below 1 or a
/// `min_samples` outside `[1, window]`, and `TypeMismatch` for a
/// non-numeric operand.
fn eval_rolling(
  operand : Series,
  valid : @buffer.Bitmap,
  stat : @ir.RollStat,
  window : Int32,
  min_samples : Int32?,
  center : Bool,
) -> Series raise @types.DataError {
  let name = operand.name()
  let dtype = operand.dtype()
  let n = operand.len()
  // Validate once, before any window work: the trailing / centred
  // window itself is total over the remaining arguments.
  if window < 1 {
    raise @types.DataError::InvalidOperation(
      "rolling window must be at least 1",
    )
  }
  let need = match min_samples {
    Some(k) => {
      if k < 1 || k > window {
        raise @types.DataError::InvalidOperation(
          "rolling min_samples must lie in [1, window]",
        )
      }
      k
    }
    None => window
  }
  // The label sits at the window's end (`center = false`, the trailing
  // window) or at its middle — `floor(window / 2)` cells before the
  // label, the rest after (a 4-wide centred window spans [i-2, i+1]).
  let back = if center { window / 2 } else { window - 1 }
  let forward = window - 1 - back
  match operand.storage().data() {
    @column.ColumnData::List(_) | @column.ColumnData::Struct(_) =>
      raise @types.DataError::TypeMismatch(
        @types.TypeMismatchDetail::Message(
          "rolling \{roll_stat_label(stat)} requires a numeric operand, got \{dtype}",
        ),
      )
    // The dtype registry decides numericity, not the buffer — a
    // non-numeric `I64` rider (`Date`) raises, like every numeric
    // kernel.
    @column.ColumnData::I64(a) if dtype.is_numeric() => {
      // The extrema take the monotonic-deque pass below — O(n), the
      // per-cell rescan the statistics keep. `Int` has no `NaN`, so
      // every present cell is a candidate.
      if stat is @ir.RollStat::Min || stat is @ir.RollStat::Max {
        return @series.Series::from_int_options(
          name,
          rolling_extrema(n, valid, back, forward, need, stat is Min, j => {
            Some(a.unsafe_get(j))
          }),
        )
      }
      // `Sum` keeps the Int dtype and slides the window: entering cells
      // add, leaving cells subtract, and the modulo-`2^64` ring result is
      // the same value the per-window rescan would sum in any order.
      if stat is @ir.RollStat::Sum {
        let builder = @column.ColumnBuilder::new_i64(@types.DataType::Int, n)
        let mut sum = 0L
        let mut present = 0
        let mut cur_lo = 0
        let mut cur_hi = -1
        for i in 0..<n {
          let (lo, hi) = window_bounds(i, back, forward, n)
          while cur_hi < hi {
            cur_hi = cur_hi + 1
            if @buffer.Bitmap::is_valid_total(valid, cur_hi) {
              sum = sum + a.unsafe_get(cur_hi)
              present = present + 1
            }
          }
          while cur_lo < lo {
            if @buffer.Bitmap::is_valid_total(valid, cur_lo) {
              sum = sum - a.unsafe_get(cur_lo)
              present = present - 1
            }
            cur_lo = cur_lo + 1
          }
          if present >= need {
            @column.ColumnBuilder::push_i64(builder, sum, true)
          } else {
            @column.ColumnBuilder::push_i64(builder, 0L, false)
          }
        }
        return Series::from_builder(name, builder)
      }
      // The remaining statistics widen to Double, reusing one scratch
      // buffer across every window (an `Int` window has no `NaN`, so its
      // `saw_nan` is always false).
      let scratch_len = if n < window { n } else { window }
      let scratch : Array[Double] = Array::make(scratch_len, 0.0)
      let builder = @column.ColumnBuilder::new_f64(n)
      for i in 0..<n {
        let (lo, hi) = window_bounds(i, back, forward, n)
        let mut m = 0
        let mut present_count = 0
        for j in lo..<=hi {
          if @buffer.Bitmap::is_valid_total(valid, j) {
            present_count = present_count + 1
            scratch.unsafe_set(m, a.unsafe_get(j).to_double())
            m = m + 1
          }
        }
        if present_count >= need {
          match float_rolling_stat(stat, scratch, m, false, present_count) {
            Some(v) => @column.ColumnBuilder::push_f64(builder, v, true)
            None => @column.ColumnBuilder::push_f64(builder, 0.0, false)
          }
        } else {
          @column.ColumnBuilder::push_f64(builder, 0.0, false)
        }
      }
      Series::from_builder(name, builder)
    }
    @column.ColumnData::F64(a) => {
      // The extrema take the monotonic-deque pass below — a NaN satisfies
      // `min_samples` but is no candidate (skipped, exactly as the rescan
      // folds it), so the cell read hands back `None` for one and the
      // present count tracks it separately.
      if stat is @ir.RollStat::Min || stat is @ir.RollStat::Max {
        return @series.Series::from_float_options(
          name,
          rolling_extrema(n, valid, back, forward, need, stat is Min, j => {
            let v = a.unsafe_get(j)
            if v.is_nan() {
              None
            } else {
              Some(v)
            }
          }),
        )
      }
      // A NaN is a value: it satisfies `min_samples` and propagates
      // through Sum / Mean / Std / Var / Median (the reduction family's
      // rules), while Min / Max skip it. One scratch buffer is reused.
      let scratch_len = if n < window { n } else { window }
      let scratch : Array[Double] = Array::make(scratch_len, 0.0)
      let builder = @column.ColumnBuilder::new_f64(n)
      for i in 0..<n {
        let (lo, hi) = window_bounds(i, back, forward, n)
        let mut m = 0
        let mut saw_nan = false
        let mut present_count = 0
        for j in lo..<=hi {
          if @buffer.Bitmap::is_valid_total(valid, j) {
            // Each present cell counts once, `NaN` included — the
            // count is over every present cell, the median kernel's
            // discipline.
            present_count = present_count + 1
            let v = a.unsafe_get(j)
            if v.is_nan() {
              saw_nan = true
            } else {
              scratch.unsafe_set(m, v)
              m = m + 1
            }
          }
        }
        if present_count >= need {
          match float_rolling_stat(stat, scratch, m, saw_nan, present_count) {
            Some(v) => @column.ColumnBuilder::push_f64(builder, v, true)
            None => @column.ColumnBuilder::push_f64(builder, 0.0, false)
          }
        } else {
          @column.ColumnBuilder::push_f64(builder, 0.0, false)
        }
      }
      Series::from_builder(name, builder)
    }
    @column.ColumnData::I64(_)
    | @column.ColumnData::Bool(_)
    | @column.ColumnData::Utf8(_)
    | @column.ColumnData::Dec(_) =>
      raise @types.DataError::TypeMismatch(
        @types.TypeMismatchDetail::Message(
          "rolling \{roll_stat_label(stat)} requires a numeric operand, got \{dtype}",
        ),
      )
  }
}

///|
/// The statistic over one window's present values — `vals` holds the
/// non-`NaN` cells, `saw_nan` whether a `NaN` was among the present, the
/// count every present cell (`NaN` included, the median kernel's
/// discipline). Returns `None` where the statistic has no value at all
/// (an all-`NaN` window under the extrema — nothing to skip to; a window
/// with fewer than two present cells under `std` / `variance` — no sample
/// denominator, so a lone `NaN` cell is `Null`, the reduction family's
/// precedence), `Some(NaN)` where a present `NaN` propagates (sum / mean /
/// std / variance / median — after the fewer-than-two rule), and the
/// computed value otherwise. The sums, extrema, and variance all fold
/// through `@numeric`'s shared primitives.
fn float_rolling_stat(
  stat : @ir.RollStat,
  vals : Array[Double],
  m : Int32,
  saw_nan : Bool,
  present_count : Int32,
) -> Double? {
  match stat {
    Sum | Mean => {
      let (s, _) = @numeric.fold_double_sum(m, k => vals.unsafe_get(k), _ => {
        true
      })
      if saw_nan {
        Some(@double.not_a_number)
      } else if stat is Mean {
        Some(s / present_count.to_double())
      } else {
        Some(s)
      }
    }
    // The extrema never reach this fold — the deque pass intercepts them
    // in both buffer arms above. The arm keeps the rescan's own semantics
    // and stays live: the rescan-extrema reference test pins it, so a
    // future dispatch that routes here again has a reference verdict to
    // hold it to.
    Min | Max => {
      let want_min = stat is Min
      @numeric.fold_extremum(m, k => vals.unsafe_get(k), _ => false, (v, b) => {
        if want_min {
          v < b
        } else {
          v > b
        }
      })
    }
    Std | Var =>
      // The fewer-than-two rule takes precedence over `NaN` propagation —
      // a lone present `NaN` cell is `Null`, not `NaN` (the reduction
      // family's order). Over two-plus cells the statistic is Welford's —
      // the same `fold_welford_m2` the reduce family folds, saturation
      // rescue included, so a window of near-`Double`-max values whose
      // two-pass mean would overflow still yields its finite variance.
      if present_count < 2 {
        None
      } else if saw_nan {
        Some(@double.not_a_number)
      } else {
        let (m2, cnt, _) = @numeric.fold_welford_m2(
          m,
          k => vals.unsafe_get(k),
          _ => true,
        )
        let variance = m2 / (cnt - 1).to_double()
        Some(if stat is Std { variance.sqrt() } else { variance })
      }
    Median =>
      if saw_nan {
        Some(@double.not_a_number)
      } else {
        let sorted = Array::makei(m, k => vals.unsafe_get(k))
        sorted.sort()
        Some(
          if m % 2 == 1 {
            sorted[m / 2]
          } else {
            let lo = sorted[m / 2 - 1]
            let hi = sorted[m / 2]
            @numeric.midpoint(lo, hi)
          },
        )
      }
  }
}

///|
/// The lowercase statistic name for a `TypeMismatch` message.
fn roll_stat_label(stat : @ir.RollStat) -> String {
  match stat {
    Sum => "sum"
    Mean => "mean"
    Min => "min"
    Max => "max"
    Std => "std"
    Var => "variance"
    Median => "median"
  }
}

///|
/// The windowed extrema over one pass — a monotonic deque, O(n) where the
/// per-cell rescan the statistics keep is O(n·window): each cell enters
/// the deque at most once and leaves at most once (popped from the back
/// by a better latecomer, or from the front by the window sliding past
/// its index). `cell(j)` answers a present cell's candidate value —
/// `None` for a present-but-skipped one (a `Float` `NaN`; it still counts
/// toward `min_samples`, so the present count tracks validity itself,
/// separately from the candidates). The verdicts match the rescan's cell
/// for cell: the candidate that wins a window is the same value the fold
/// `v < b` / `v > b` would pick (a tie keeps either spelling — the values
/// are equal), and an all-skipped window with enough present cells is the
/// null the empty-candidate fold answers.
fn[T : Compare] rolling_extrema(
  n : Int32,
  valid : @buffer.Bitmap,
  back : Int32,
  forward : Int32,
  need : Int32,
  want_min : Bool,
  cell : (Int32) -> T?,
) -> Array[T?] {
  let out : Array[T?] = Array::make(n, None)
  // The deque of (value, index) candidates, monotone from front (best) to
  // back, in a reusable ring: leaving the front pops it, leaving the back
  // pops it, and cells enter in index order.
  let cap = if n <= 1 {
    1
  } else if back >= n || forward >= n - back {
    n
  } else {
    back + forward + 2
  }
  let deque : @ring.RingBuf[(T, Int32)] = @ring.RingBuf::RingBuf(cap)
  // The window's present-cell count and the leaving pointer that keeps
  // it; cells enter at `pushed`, one per label step, in index order.
  let mut present = 0
  let mut pushed = 0
  let mut leaving = 0
  for i in 0..<n {
    // Fill the window's new right edge: cells up to the shared bounds
    // decision's `hi`.
    let hi = window_bounds(i, back, forward, n).1
    while pushed <= hi {
      if @buffer.Bitmap::is_valid_total(valid, pushed) {
        present = present + 1
        match cell(pushed) {
          Some(v) => {
            // A better-or-equal latecomer retires every worse candidate
            // behind it — they can never win a window it belongs to.
            while (match deque.back() {
                    Some((old, _)) =>
                      if want_min {
                        !(old < v)
                      } else {
                        !(old > v)
                      }
                    None => false
                  }) {
              ignore(deque.pop_back())
            }
            ignore(deque.try_push_back((v, pushed)))
          }
          None => ()
        }
      }
      pushed = pushed + 1
    }
    // Retire the window's left edge: cells before `i - back` leave the
    // count and, if they still front the deque, the candidacy.
    while leaving < i - back {
      if leaving >= 0 &&
        leaving < n &&
        @buffer.Bitmap::is_valid_total(valid, leaving) {
        present = present - 1
      }
      leaving = leaving + 1
    }
    while (match deque.front() {
            Some((_, idx)) => idx < i - back
            None => false
          }) {
      ignore(deque.pop_front())
    }
    // The verdict: enough present cells first (the skipped ones count),
    // then the front candidate — or the null of an all-skipped window.
    if present >= need {
      match deque.front() {
        Some((v, _)) => out.unsafe_set(i, Some(v))
        None => ()
      }
    }
  }
  out
}
