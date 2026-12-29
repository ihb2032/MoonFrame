// The exponentially-weighted kernel — `ewm_mean` / `ewm_std` /
// `ewm_variance`'s shared recurrence over one numeric column. Each cell
// blends the running weighted moments with the incoming value by `alpha`;
// null cells null the output and either skip the recurrence entirely
// (`ignore_nulls`) or let the running weights decay as if a value had been
// seen (the default, matching the weight-sum semantics of a window whose
// cells pass by unobserved). The deviation / variance read the standard
// biased relation over the running first and second moments. Always
// `Float`.

///|
/// The typed numeric reader the EWM recurrence folds: `Int` widens to
/// `Double`, `Float` reads directly. The caller's numeric-dtype gate makes
/// those the buffers reached; any other buffer reads zero (an unreachable
/// arm kept total for the reader's signature).
fn ewm_reader(data : @column.ColumnData) -> (Int32) -> Double {
  if data is @column.ColumnData::I64(a) {
    i => a.unsafe_get(i).to_double()
  } else if data is @column.ColumnData::F64(a) {
    i => a.unsafe_get(i)
  } else {
    _ => 0.0
  }
}

///|
/// Evaluate one exponentially-weighted statistic over an operand column,
/// keeping the operand's name (the naming verb renames through
/// `output_name`). `alpha` must sit in `(0, 1]` and `min_samples` at or
/// above `1` — the builder's span/alpha handshake decodes into an `alpha`
/// here, so the envelope check lives with the recurrence it guards.
/// Numeric operand only; the output is `Float`, a cell staying null until
/// `min_samples` non-null values have occurred.
fn eval_ewm(
  stat : @ir.EwmStat,
  alpha : Double,
  adjust : Bool,
  min_samples : Int32,
  ignore_nulls : Bool,
  operand : Series,
) -> Series raise @types.DataError {
  if !(alpha > 0.0 && alpha <= 1.0) {
    raise @types.DataError::InvalidOperation(
      "ewm requires alpha in (0, 1], or exactly one of span (> 1) / alpha; got \{alpha}",
    )
  }
  if min_samples < 1 {
    raise @types.DataError::InvalidOperation(
      "ewm min_samples must be at least 1, got \{min_samples}",
    )
  }
  let dtype = operand.dtype()
  if !dtype.is_numeric() {
    raise @types.DataError::TypeMismatch(
      @types.TypeMismatchDetail::Message(
        "ewm statistic requires a numeric operand, got \{dtype}",
      ),
    )
  }
  let name = operand.name()
  // The running state: the weight sum `w`, the weighted first moment `m1`,
  // and the weighted second raw moment `m2` — each decayed by `(1 - alpha)`
  // before the incoming value joins. `adjust` keeps the denominator (the
  // weighted mean divides by `w`); without it the plain recursive blend
  // `y = (1 - alpha) * y + alpha * x` answers, which weights the first
  // sample fully regardless of `w`. The variance follows the same split:
  // adjusted, it is `m2 / w - mean^2`; non-adjusted, it is the recursive
  // second raw moment `q = (1 - alpha) * q + alpha * x^2` minus `y^2`.
  let decay = 1.0 - alpha
  let mut w = 0.0
  let mut m1 = 0.0
  let mut m2 = 0.0
  let mut y_prev = 0.0
  let mut q_prev = 0.0
  let mut seen = 0
  let out : Array[Double?] = []
  let storage = operand.storage()
  let validity = storage.validity()
  let read = ewm_reader(storage.data())
  let n = operand.len()
  for i in 0..<n {
    let x : Double? = if @buffer.Bitmap::is_valid_total(validity, i) {
      Some(read(i))
    } else {
      None
    }
    match x {
      None =>
        // A null cell: the output nulls; the recurrence either skips it
        // entirely or decays in place, per `ignore_nulls`.
        if ignore_nulls {
          out.push(None)
        } else {
          w = w * decay
          m1 = m1 * decay
          m2 = m2 * decay
          y_prev = y_prev * decay
          q_prev = q_prev * decay
          out.push(None)
        }
      Some(v) => {
        seen = seen + 1
        w = w * decay + 1.0
        m1 = m1 * decay + v
        m2 = m2 * decay + v * v
        let mean = m1 / w
        // The first observed value seeds the recursive blend at its full
        // weight (`adjust` needs no seed — the quotient handles it), so a
        // one-value column answers that value under either policy.
        if adjust {
          y_prev = mean
        } else if seen == 1 {
          y_prev = v
          q_prev = v * v
        } else {
          y_prev = decay * y_prev + alpha * v
          q_prev = decay * q_prev + alpha * v * v
        }
        if seen >= min_samples {
          // The variance is the difference of two raw moments, a
          // cancellation whose rounding error grows with the square of
          // the magnitude — a constant column past ~1e5 lands a hair
          // below zero, a value no true variance takes. Saturate to
          // zero the way the Welford core saturates its own `m2` (a
          // NaN passes the comparison untouched, keeping the
          // NaN-as-a-value family rule).
          let variance = {
            let v = if adjust {
              m2 / w - mean * mean
            } else {
              q_prev - y_prev * y_prev
            }
            if v < 0.0 {
              0.0
            } else {
              v
            }
          }
          match stat {
            EwmMean => out.push(Some(y_prev))
            EwmVariance => out.push(Some(variance))
            EwmStd => out.push(Some(variance.sqrt()))
          }
        } else {
          out.push(None)
        }
      }
    }
  }
  @series.Series::from_float_options(name, out)
}
