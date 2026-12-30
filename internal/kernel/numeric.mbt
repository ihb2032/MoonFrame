///|
/// Numeric-operand kernels for the expression evaluator — every `Expr` node
/// whose operands must be numbers: the binary arithmetic and its always-`Float`
/// siblings, the `Int`-preserving `//` / `%`, the unary shaping ops, and the
/// `NaN` probes. (Deliberately not enumerated one by one: the list grows with
/// the operator set.) The cell loops read the operands' packed validity
/// bitmaps directly and write results through `ColumnBuilder`; an all-valid
/// numeric result re-converges onto the `Numeric` backend through
/// `try_column_to_numeric`. The merged-validity helper and the
/// `binary_type_mismatch_error` builder are shared across the kernels in this
/// package.

///|
/// Which binary integer operation a fast pair loop applies to all-valid
/// `Numeric` operands. Wrapping `+` / `-` / `*` on `Int64` follow the plain
/// scalar operators on every target.
priv enum FastIntArith {
  Add
  Sub
  Mul
}

///|
/// Which binary floating-point operation a fast pair loop applies to
/// all-valid `Numeric` operands (`/` included, since it is always `Float`).
priv enum FastFloatArith {
  Add
  Sub
  Mul
  Div
}

///|
/// The all-valid `Numeric`×`Numeric` fast arm for a binary numeric kernel:
/// both operands carry no bitmap, so the result is all-valid by construction
/// and is written straight into a fresh buffer handed to the zero-copy raw
/// `Numeric` seam (no validity mask, no `ColumnBuilder`, no re-convergence).
/// `None` falls back to the nullable general path.
fn numeric_fast_pair(
  left : Series,
  right : Series,
  int_int : (ArrayView[Int64], ArrayView[Int64]) -> Series,
  float_op : (Double, Double) -> Double,
) -> Series? {
  match (left.storage(), right.storage()) {
    (@column.ColumnStorage::Numeric(x), @column.ColumnStorage::Numeric(y)) =>
      Some(
        match (x.numeric_data(), y.numeric_data()) {
          (@column.NumericData::Int(a), @column.NumericData::Int(b)) =>
            int_int(a, b)
          (@column.NumericData::Int(a), @column.NumericData::Float(b)) => {
            let n = a.length()
            let out = Array::make(n, 0.0)
            for i in 0..<n {
              out.unsafe_set(
                i,
                float_op(a.unsafe_get(i).to_double(), b.unsafe_get(i)),
              )
            }
            Series::from_raw_numeric_floats(left.name(), out.exact_view())
          }
          (@column.NumericData::Float(a), @column.NumericData::Int(b)) => {
            let n = a.length()
            let out = Array::make(n, 0.0)
            for i in 0..<n {
              out.unsafe_set(
                i,
                float_op(a.unsafe_get(i), b.unsafe_get(i).to_double()),
              )
            }
            Series::from_raw_numeric_floats(left.name(), out.exact_view())
          }
          (@column.NumericData::Float(a), @column.NumericData::Float(b)) => {
            let n = a.length()
            let out = Array::make(n, 0.0)
            for i in 0..<n {
              out.unsafe_set(i, float_op(a.unsafe_get(i), b.unsafe_get(i)))
            }
            Series::from_raw_numeric_floats(left.name(), out.exact_view())
          }
        },
      )
    (@column.ColumnStorage::Builtin(_), _)
    | (_, @column.ColumnStorage::Builtin(_))
    | (@column.ColumnStorage::Constant(_), _)
    | (_, @column.ColumnStorage::Constant(_))
    | (@column.ColumnStorage::Dictionary(_), _)
    | (_, @column.ColumnStorage::Dictionary(_)) => None
  }
}

///|
/// The target helper tag for the three `DecimalArith` operations.
fn fast_int_of_dec(dec : DecimalArith) -> FastIntArith {
  match dec {
    DecimalArith::Add => FastIntArith::Add
    DecimalArith::Sub => FastIntArith::Sub
    DecimalArith::Mul => FastIntArith::Mul
  }
}

///|
/// The target helper tag for the three `DecimalArith` operations on floats.
fn fast_float_of_dec(dec : DecimalArith) -> FastFloatArith {
  match dec {
    DecimalArith::Add => FastFloatArith::Add
    DecimalArith::Sub => FastFloatArith::Sub
    DecimalArith::Mul => FastFloatArith::Mul
  }
}

///|
/// Mixed all-valid `Int`×`Float` arithmetic: no target-specific vector form
/// (the `Int64` to `Double` conversion is scalar), one loop per op with the
/// op choice outside the cell loop.
fn int_float_arith_into(
  op : FastFloatArith,
  a : ArrayView[Int64],
  b : ArrayView[Double],
  out : Array[Double],
) -> Unit {
  let n = out.length()
  match op {
    FastFloatArith::Add =>
      for i in 0..<n {
        out.unsafe_set(i, a.unsafe_get(i).to_double() + b.unsafe_get(i))
      }
    FastFloatArith::Sub =>
      for i in 0..<n {
        out.unsafe_set(i, a.unsafe_get(i).to_double() - b.unsafe_get(i))
      }
    FastFloatArith::Mul =>
      for i in 0..<n {
        out.unsafe_set(i, a.unsafe_get(i).to_double() * b.unsafe_get(i))
      }
    FastFloatArith::Div =>
      for i in 0..<n {
        out.unsafe_set(i, a.unsafe_get(i).to_double() / b.unsafe_get(i))
      }
  }
}

///|
/// Mixed all-valid `Float`×`Int` arithmetic, the operand-swapped twin.
fn float_int_arith_into(
  op : FastFloatArith,
  a : ArrayView[Double],
  b : ArrayView[Int64],
  out : Array[Double],
) -> Unit {
  let n = out.length()
  match op {
    FastFloatArith::Add =>
      for i in 0..<n {
        out.unsafe_set(i, a.unsafe_get(i) + b.unsafe_get(i).to_double())
      }
    FastFloatArith::Sub =>
      for i in 0..<n {
        out.unsafe_set(i, a.unsafe_get(i) - b.unsafe_get(i).to_double())
      }
    FastFloatArith::Mul =>
      for i in 0..<n {
        out.unsafe_set(i, a.unsafe_get(i) * b.unsafe_get(i).to_double())
      }
    FastFloatArith::Div =>
      for i in 0..<n {
        out.unsafe_set(i, a.unsafe_get(i) / b.unsafe_get(i).to_double())
      }
  }
}

///|
/// The all-valid `Numeric`×`Numeric` arithmetic fast arm: no validity mask,
/// no builder, no per-cell callback — the target helper fills a fresh buffer
/// and the raw `Numeric` seam takes ownership. `None` falls back to the
/// nullable general path.
fn numeric_fast_arith(
  left : Series,
  right : Series,
  dec : DecimalArith,
) -> Series? {
  let int_op = fast_int_of_dec(dec)
  let float_op = fast_float_of_dec(dec)
  match (left.storage(), right.storage()) {
    (@column.ColumnStorage::Numeric(x), @column.ColumnStorage::Numeric(y)) =>
      Some(
        match (x.numeric_data(), y.numeric_data()) {
          (@column.NumericData::Int(a), @column.NumericData::Int(b)) => {
            let n = a.length()
            let out = Array::make(n, 0L)
            fast_int_pair_into(int_op, a, b, out)
            Series::from_raw_numeric_ints(left.name(), out.exact_view())
          }
          (@column.NumericData::Int(a), @column.NumericData::Float(b)) => {
            let n = a.length()
            let out = Array::make(n, 0.0)
            int_float_arith_into(float_op, a, b, out)
            Series::from_raw_numeric_floats(left.name(), out.exact_view())
          }
          (@column.NumericData::Float(a), @column.NumericData::Int(b)) => {
            let n = a.length()
            let out = Array::make(n, 0.0)
            float_int_arith_into(float_op, a, b, out)
            Series::from_raw_numeric_floats(left.name(), out.exact_view())
          }
          (@column.NumericData::Float(a), @column.NumericData::Float(b)) => {
            let n = a.length()
            let out = Array::make(n, 0.0)
            fast_float_pair_into(float_op, a, b, out)
            Series::from_raw_numeric_floats(left.name(), out.exact_view())
          }
        },
      )
    (@column.ColumnStorage::Builtin(_), _)
    | (_, @column.ColumnStorage::Builtin(_))
    | (@column.ColumnStorage::Constant(_), _)
    | (_, @column.ColumnStorage::Constant(_))
    | (@column.ColumnStorage::Dictionary(_), _)
    | (_, @column.ColumnStorage::Dictionary(_)) => None
  }
}

///|
/// The all-valid `Numeric`×`Numeric` division fast arm: division is always
/// `Float`, so every pairing allocates a `Double` buffer (the `Float`×`Float`
/// form runs through the target helper, the mixed and `Int`×`Int` promotions
/// stay scalar).
fn numeric_fast_div(left : Series, right : Series) -> Series? {
  match (left.storage(), right.storage()) {
    (@column.ColumnStorage::Numeric(x), @column.ColumnStorage::Numeric(y)) =>
      Some(
        match (x.numeric_data(), y.numeric_data()) {
          (@column.NumericData::Int(a), @column.NumericData::Int(b)) => {
            let n = a.length()
            let out = Array::make(n, 0.0)
            for i in 0..<n {
              out.unsafe_set(
                i,
                a.unsafe_get(i).to_double() / b.unsafe_get(i).to_double(),
              )
            }
            Series::from_raw_numeric_floats(left.name(), out.exact_view())
          }
          (@column.NumericData::Int(a), @column.NumericData::Float(b)) => {
            let n = a.length()
            let out = Array::make(n, 0.0)
            int_float_arith_into(FastFloatArith::Div, a, b, out)
            Series::from_raw_numeric_floats(left.name(), out.exact_view())
          }
          (@column.NumericData::Float(a), @column.NumericData::Int(b)) => {
            let n = a.length()
            let out = Array::make(n, 0.0)
            float_int_arith_into(FastFloatArith::Div, a, b, out)
            Series::from_raw_numeric_floats(left.name(), out.exact_view())
          }
          (@column.NumericData::Float(a), @column.NumericData::Float(b)) => {
            let n = a.length()
            let out = Array::make(n, 0.0)
            fast_float_pair_into(FastFloatArith::Div, a, b, out)
            Series::from_raw_numeric_floats(left.name(), out.exact_view())
          }
        },
      )
    (@column.ColumnStorage::Builtin(_), _)
    | (_, @column.ColumnStorage::Builtin(_))
    | (@column.ColumnStorage::Constant(_), _)
    | (_, @column.ColumnStorage::Constant(_))
    | (@column.ColumnStorage::Dictionary(_), _)
    | (_, @column.ColumnStorage::Dictionary(_)) => None
  }
}

///|
/// The single home of the numeric-pairing contract every binary kernel
/// follows: how an `Int` and a `Float` operand pair up (any `Float` operand
/// promotes the cell pair to `Float`), the dtype gate that keeps an
/// I64-buffered rider (`Date`) out of the numeric arms, and the shared
/// `TypeMismatch` for a non-numeric pairing. Both operand validity bitmaps
/// merge word-by-word into one mask; outputs are written cell by cell through
/// `ColumnBuilder` (no `Option`-cell array and no dense boolean mask). The
/// binary kernels differ only in their `Int, Int` behaviour, supplied as the
/// `int_int` callback; the three `Float`-involving pairings are built here
/// once from `float_op`. A new `NumericData` variant fails every exhaustive
/// match here until it is classified, the same discipline the kernels' own
/// arms follow.
///
/// The arithmetic half of the three dtype-pair gates — see
/// `DataType::comparable_with` for the comparison gate and the review rule
/// that ties the three together.
fn numeric_general_pair(
  left : Series,
  right : Series,
  verb : String,
  int_int : (ArrayView[Int64], ArrayView[Int64], @buffer.Bitmap) -> Series,
  float_op : (Double, Double) -> Double,
) -> Series raise @types.DataError {
  let valid = combined_validity(left, right, min_len(left.len(), right.len()))
  match (left.storage().data(), right.storage().data()) {
    (@column.ColumnData::List(_), _)
    | (@column.ColumnData::Struct(_), _)
    | (_, @column.ColumnData::List(_))
    | (_, @column.ColumnData::Struct(_)) =>
      raise binary_type_mismatch_error(verb, left, right)
    (@column.ColumnData::I64(a), @column.ColumnData::I64(b)) if left
      .dtype()
      .is_numeric() &&
      right.dtype().is_numeric() => int_int(a, b, valid)
    (@column.ColumnData::I64(a), @column.ColumnData::F64(b)) if left
      .dtype()
      .is_numeric() &&
      right.dtype().is_numeric() => {
      let n = a.length()
      let builder = @column.ColumnBuilder::new_f64(n)
      for i in 0..<n {
        let present = @buffer.Bitmap::is_valid_total(valid, i)
        if present {
          @column.ColumnBuilder::push_f64(
            builder,
            float_op(a.unsafe_get(i).to_double(), b.unsafe_get(i)),
            true,
          )
        } else {
          @column.ColumnBuilder::push_f64(builder, 0.0, false)
        }
      }
      Series::from_builder(left.name(), builder)
    }
    (@column.ColumnData::F64(a), @column.ColumnData::I64(b)) if left
      .dtype()
      .is_numeric() &&
      right.dtype().is_numeric() => {
      let n = a.length()
      let builder = @column.ColumnBuilder::new_f64(n)
      for i in 0..<n {
        let present = @buffer.Bitmap::is_valid_total(valid, i)
        if present {
          @column.ColumnBuilder::push_f64(
            builder,
            float_op(a.unsafe_get(i), b.unsafe_get(i).to_double()),
            true,
          )
        } else {
          @column.ColumnBuilder::push_f64(builder, 0.0, false)
        }
      }
      Series::from_builder(left.name(), builder)
    }
    (@column.ColumnData::F64(a), @column.ColumnData::F64(b)) => {
      let n = a.length()
      let builder = @column.ColumnBuilder::new_f64(n)
      for i in 0..<n {
        let present = @buffer.Bitmap::is_valid_total(valid, i)
        if present {
          @column.ColumnBuilder::push_f64(
            builder,
            float_op(a.unsafe_get(i), b.unsafe_get(i)),
            true,
          )
        } else {
          @column.ColumnBuilder::push_f64(builder, 0.0, false)
        }
      }
      Series::from_builder(left.name(), builder)
    }
    (@column.ColumnData::I64(_), @column.ColumnData::I64(_))
    | (@column.ColumnData::I64(_), @column.ColumnData::F64(_))
    | (@column.ColumnData::F64(_), @column.ColumnData::I64(_))
    | (
      @column.ColumnData::Bool(_)
      | @column.ColumnData::Utf8(_)
      | @column.ColumnData::Dec(_),
      _,
    )
    | (
      _,
      @column.ColumnData::Bool(_)
      | @column.ColumnData::Utf8(_)
      | @column.ColumnData::Dec(_),
    ) => raise binary_type_mismatch_error(verb, left, right)
  }
}

///|
/// Which decimal value op an `eval_arith` call applies — the IEEE
/// engine's own `+` / `-` / `*` over `Dec128` cells: compute exactly,
/// round once to 34 digits, ties to even, keep the cohort's preferred
/// exponent. Overflow is ±∞ and underflow a signed zero — values, never
/// refusals (the fixed-point era's checked-magnitude refusals are gone
/// with the scale they were about).
priv enum DecimalArith {
  Add
  Sub
  Mul
}

///|
/// The decimal half of `+` / `-` / `*`: at least one side a `Decimal`
/// (two `Int` sides take the plain numeric path), the other an `Int`
/// lifting exactly — a `Float` side promotes the pair to `Float` instead
/// (the mixed gate below `eval_arith`). Nulls propagate cell-wise like
/// every arithmetic; the op itself is total.
fn decimal_arith(
  left : Series,
  right : Series,
  dec : DecimalArith,
) -> Series? raise @types.DataError {
  guard decimal_eligible(left.dtype()) &&
    decimal_eligible(right.dtype()) &&
    (
      left.dtype() is @types.DataType::Decimal ||
      right.dtype() is @types.DataType::Decimal
    ) else {
    return None
  }
  let n = min_len(left.len(), right.len())
  let valid = combined_validity(left, right, n)
  let builder = @column.ColumnBuilder::new_decimal(n)
  let op = match dec {
    Add => (x : @types.Dec128, y : @types.Dec128) => x.add(y)
    Sub => (x : @types.Dec128, y : @types.Dec128) => x.sub(y)
    Mul => (x : @types.Dec128, y : @types.Dec128) => x.mul(y)
  }
  decimal_arith_into(
    builder,
    left.storage().data(),
    right.storage().data(),
    valid,
    n,
    op,
  )
  Some(Series::from_builder(left.name(), builder))
}

///|
/// Which dtypes the decimal arithmetic takes: a `Decimal` operand or an
/// `Int` lifting exactly. `Float` is the promotion the mixed gate owns;
/// the riders' cells are not magnitudes.
fn decimal_eligible(d : @types.DataType) -> Bool {
  d is @types.DataType::Decimal || d is @types.DataType::Int
}

///|
#coverage.skip
/// Push `n` decimal arithmetic results into `builder`: each side is a
/// dense `Dec` buffer or an `I64` buffer lifted exactly through
/// `Dec128::of_int64`, valid slots through `op`, null slots as the NaN
/// placeholder. The eligibility gate guarantees a `Decimal` side, so the
/// pair is always one of the three arms; any other buffer pair is an
/// invariant the builder leaves at its padded slots.
fn decimal_arith_into(
  builder : @column.ColumnBuilder,
  left_data : @column.ColumnData,
  right_data : @column.ColumnData,
  valid : @buffer.Bitmap,
  n : Int32,
  op : (@types.Dec128, @types.Dec128) -> @types.Dec128,
) -> Unit {
  match (left_data, right_data) {
    (@column.ColumnData::Dec(a), @column.ColumnData::Dec(b)) =>
      for i in 0..<n {
        if @buffer.Bitmap::is_valid_total(valid, i) {
          @column.ColumnBuilder::push_decimal(
            builder,
            op(a.unsafe_get(i), b.unsafe_get(i)),
            true,
          )
        } else {
          @column.ColumnBuilder::push_decimal(
            builder,
            @types.Dec128::nan(),
            false,
          )
        }
      }
    (@column.ColumnData::Dec(a), @column.ColumnData::I64(b)) =>
      for i in 0..<n {
        if @buffer.Bitmap::is_valid_total(valid, i) {
          @column.ColumnBuilder::push_decimal(
            builder,
            op(a.unsafe_get(i), @types.Dec128::of_int64(b.unsafe_get(i))),
            true,
          )
        } else {
          @column.ColumnBuilder::push_decimal(
            builder,
            @types.Dec128::nan(),
            false,
          )
        }
      }
    (@column.ColumnData::I64(a), @column.ColumnData::Dec(b)) =>
      for i in 0..<n {
        if @buffer.Bitmap::is_valid_total(valid, i) {
          @column.ColumnBuilder::push_decimal(
            builder,
            op(@types.Dec128::of_int64(a.unsafe_get(i)), b.unsafe_get(i)),
            true,
          )
        } else {
          @column.ColumnBuilder::push_decimal(
            builder,
            @types.Dec128::nan(),
            false,
          )
        }
      }
    _ => ()
  }
}

///|
/// Shared kernel for `+` / `-` / `*` over two equal-length operands
/// (post-`broadcast_pair`); each operator supplies its `Int64` and `Double`
/// cell ops plus the verb its `TypeMismatch(Operation(...))` field uses.
/// Routes temporal `+` / `-` first (`temporal_arith`), then `Decimal` pairs
/// (`decimal_arith`) and mixed `Decimal` / `Float` pairs
/// (`mixed_decimal_float_pair`), then plain numeric pairs (`Int op Int → Int`,
/// any `Float` operand promotes to `Float`), raising `TypeMismatch` on any
/// other pairing. A null on either side nulls the output cell; `Int` wraps
/// on overflow; `Float` and `Decimal` follow IEEE 754; an all-valid numeric
/// result converges onto the `Numeric` backend.
fn eval_arith(
  left : Series,
  right : Series,
  verb : String,
  int_op : (Int64, Int64) -> Int64,
  float_op : (Double, Double) -> Double,
  dec : DecimalArith,
) -> Series raise @types.DataError {
  match temporal_arith(left, right, verb) {
    Some(s) => s
    None =>
      match decimal_arith(left, right, dec) {
        Some(s) => s
        None =>
          match mixed_decimal_float_pair(left, right, float_op) {
            Some(s) => s
            None =>
              match numeric_fast_arith(left, right, dec) {
                Some(fast) => fast
                None =>
                  match
                    constant_numeric_pair(
                      left,
                      right,
                      Some(int_op),
                      float_op,
                      false,
                      Some(
                        match dec {
                          DecimalArith::Add => FastIntOp::Add
                          DecimalArith::Sub => FastIntOp::Sub
                          DecimalArith::Mul => FastIntOp::Mul
                        },
                      ),
                      Some(
                        match dec {
                          DecimalArith::Add => FastFloatOp::Add
                          DecimalArith::Sub => FastFloatOp::Sub
                          DecimalArith::Mul => FastFloatOp::Mul
                        },
                      ),
                    ) {
                    Some(s) => s
                    None =>
                      numeric_general_pair(
                        left,
                        right,
                        verb,
                        (
                          a : ArrayView[Int64],
                          b : ArrayView[Int64],
                          valid : @buffer.Bitmap,
                        ) => {
                          let n = a.length()
                          let builder = @column.ColumnBuilder::new_i64(
                            @types.DataType::Int,
                            n,
                          )
                          for i in 0..<n {
                            let present = @buffer.Bitmap::is_valid_total(
                              valid, i,
                            )
                            if present {
                              @column.ColumnBuilder::push_i64(
                                builder,
                                int_op(a.unsafe_get(i), b.unsafe_get(i)),
                                true,
                              )
                            } else {
                              @column.ColumnBuilder::push_i64(
                                builder, 0L, false,
                              )
                            }
                          }
                          Series::from_builder(left.name(), builder)
                        },
                        float_op,
                      ).try_column_to_numeric()
                  }
              }
          }
      }
  }
}

///|
/// `+` — the `eval_arith` instance behind `Expr` addition.
fn eval_add(left : Series, right : Series) -> Series raise @types.DataError {
  eval_arith(left, right, "add", (a, b) => a + b, (a, b) => a + b, Add)
}

///|
/// `-` — the `eval_arith` instance behind `Expr` subtraction.
fn eval_sub(left : Series, right : Series) -> Series raise @types.DataError {
  eval_arith(left, right, "subtract", (a, b) => a - b, (a, b) => a - b, Sub)
}

///|
/// `*` — the `eval_arith` instance behind `Expr` multiplication.
fn eval_mul(left : Series, right : Series) -> Series raise @types.DataError {
  eval_arith(left, right, "multiply", (a, b) => a * b, (a, b) => a * b, Mul)
}

///|
/// Shared kernel for the **always-`Float`** binary operators (`/`, `**`,
/// `atan2`, and `hypot`): every numeric pairing — including `Int, Int` —
/// computes in `Double`, so all four arms land on `from_floats` /
/// `from_float_options`. The operator supplies
/// its `Double` cell op and the verb its `TypeMismatch(Operation(...))` field uses. Null
/// propagation and the `Numeric` fast arm / re-convergence match `eval_arith`.
fn eval_binary_float(
  left : Series,
  right : Series,
  verb : String,
  float_op : (Double, Double) -> Double,
  fast_float : FastFloatOp?,
) -> Series raise @types.DataError {
  match
    numeric_fast_pair(
      left,
      right,
      (a : ArrayView[Int64], b : ArrayView[Int64]) => {
        let n = a.length()
        let out = Array::make(n, 0.0)
        for i in 0..<n {
          out.unsafe_set(
            i,
            float_op(a.unsafe_get(i).to_double(), b.unsafe_get(i).to_double()),
          )
        }
        Series::from_raw_numeric_floats(left.name(), out.exact_view())
      },
      float_op,
    ) {
    Some(fast) => fast
    None =>
      match
        constant_numeric_pair(
          left,
          right,
          None,
          float_op,
          false,
          None,
          fast_float,
        ) {
        Some(s) => s
        None =>
          numeric_general_pair(
            left,
            right,
            verb,
            (a : ArrayView[Int64], b : ArrayView[Int64], valid : @buffer.Bitmap) => {
              let n = a.length()
              let builder = @column.ColumnBuilder::new_f64(n)
              for i in 0..<n {
                let present = @buffer.Bitmap::is_valid_total(valid, i)
                if present {
                  @column.ColumnBuilder::push_f64(
                    builder,
                    float_op(
                      a.unsafe_get(i).to_double(),
                      b.unsafe_get(i).to_double(),
                    ),
                    true,
                  )
                } else {
                  @column.ColumnBuilder::push_f64(builder, 0.0, false)
                }
              }
              Series::from_builder(left.name(), builder)
            },
            float_op,
          ).try_column_to_numeric()
      }
  }
}

///|
/// Shared kernel for the binary operators whose **`Int, Int` arm stays `Int`
/// but nulls on a zero divisor** (`//` and `%`): same-dtype `Int / Int → Int`
/// via `int_op` (a `0` divisor → null cell), any `Float` operand promotes to
/// `Float` via `float_op`. Because a zero divisor can null an otherwise-all-valid
/// `Int` pair, the `Int, Int` arms re-converge through `try_column_to_numeric`.
/// The operator supplies both cell ops and its verb.
fn eval_binary_nullzero(
  left : Series,
  right : Series,
  verb : String,
  int_op : (Int64, Int64) -> Int64,
  float_op : (Double, Double) -> Double,
) -> Series raise @types.DataError {
  match
    constant_numeric_pair(left, right, Some(int_op), float_op, true, None, None) {
    Some(s) => s
    None =>
      numeric_general_pair(
        left,
        right,
        verb,
        (a : ArrayView[Int64], b : ArrayView[Int64], valid : @buffer.Bitmap) => {
          let n = a.length()
          let builder = @column.ColumnBuilder::new_i64(@types.DataType::Int, n)
          for i in 0..<n {
            let present = @buffer.Bitmap::is_valid_total(valid, i)
            if present && b.unsafe_get(i) != 0L {
              @column.ColumnBuilder::push_i64(
                builder,
                int_op(a.unsafe_get(i), b.unsafe_get(i)),
                true,
              )
            } else {
              @column.ColumnBuilder::push_i64(builder, 0L, false)
            }
          }
          Series::from_builder(left.name(), builder)
        },
        float_op,
      ).try_column_to_numeric()
  }
}

///|
/// `Div` — division is **always** `Float`, so every numeric pair
/// divides in `Double` and division by zero follows IEEE 754 — `x/0 → ±inf`,
/// `0/0 → NaN` — on every backend rather than trapping (`Int` division by zero
/// is backend-divergent, so it is never emitted). A decimal pair (an `Int`
/// lifting exactly, the arithmetic's own lift) divides through the IEEE
/// engine and **stays `Decimal`** — 35 quotient digits, one rounding,
/// ties to even, the exact quotient keeping the preferred exponent
/// (dividend exponent minus divisor's); 0/0 and ∞/∞ are NaN, a nonzero
/// over a zero ±∞, an overflow ±∞ — values, like every IEEE result.
fn eval_div(left : Series, right : Series) -> Series raise @types.DataError {
  match decimal_arith_gate(left, right) {
    Some(s) => s
    None =>
      match mixed_decimal_float_pair(left, right, (a, b) => a / b) {
        Some(s) => s
        None =>
          match numeric_fast_div(left, right) {
            Some(s) => s
            None =>
              eval_binary_float(
                left,
                right,
                "divide",
                (a, b) => a / b,
                Some(FastFloatOp::Div),
              )
          }
      }
  }
}

///|
/// The decimal pair's arithmetic gate for an operator without an
/// `eval_arith` seat: the eligibility rule (`decimal_eligible`, at least
/// one side Decimal) decided by the IEEE divide.
fn decimal_arith_gate(
  left : Series,
  right : Series,
) -> Series? raise @types.DataError {
  guard decimal_eligible(left.dtype()) &&
    decimal_eligible(right.dtype()) &&
    (
      left.dtype() is @types.DataType::Decimal ||
      right.dtype() is @types.DataType::Decimal
    ) else {
    return None
  }
  let n = min_len(left.len(), right.len())
  let valid = combined_validity(left, right, n)
  let builder = @column.ColumnBuilder::new_decimal(n)
  decimal_arith_into(
    builder,
    left.storage().data(),
    right.storage().data(),
    valid,
    n,
    (x : @types.Dec128, y : @types.Dec128) => x.div(y),
  )
  Some(Series::from_builder(left.name(), builder))
}

///|
/// The mixed decimal / `Float` pair — a `Decimal` operand against a
/// `Float` one promotes to `Float` (the decimal side converts through the
/// correctly-rounded `to_double`, the exceptionals mapping across), shared by
/// `+` / `-` / `*` / `/` (`eval_arith` and `eval_div`). `None` when the pair is
/// not mixed (both decimal — the engine's own path — or no decimal side
/// at all).
fn mixed_decimal_float_pair(
  left : Series,
  right : Series,
  float_op : (Double, Double) -> Double,
) -> Series? raise @types.DataError {
  let dec_left = left.dtype() is @types.DataType::Decimal
  let dec_right = right.dtype() is @types.DataType::Decimal
  let float_left = left.dtype() is @types.DataType::Float
  let float_right = right.dtype() is @types.DataType::Float
  guard (dec_left && float_right) || (float_left && dec_right) else {
    return None
  }
  // The buffers read directly: the decimal side converts cell by cell
  // through the correctly-rounded `to_double`, the float side reads its own
  // buffer, and the result is written through `ColumnBuilder`.
  let valid = combined_validity(left, right, min_len(left.len(), right.len()))
  let ll = left.len()
  let rl = right.len()
  let n = if ll <= rl { ll } else { rl }
  let builder = @column.ColumnBuilder::new_f64(n)
  match (left.storage().data(), right.storage().data()) {
    (@column.ColumnData::Dec(a), @column.ColumnData::F64(b)) =>
      for i in 0..<n {
        if @buffer.Bitmap::is_valid_total(valid, i) {
          @column.ColumnBuilder::push_f64(
            builder,
            float_op(a.unsafe_get(i).to_double(), b.unsafe_get(i)),
            true,
          )
        } else {
          @column.ColumnBuilder::push_f64(builder, 0.0, false)
        }
      }
    (@column.ColumnData::F64(a), @column.ColumnData::Dec(b)) =>
      for i in 0..<n {
        if @buffer.Bitmap::is_valid_total(valid, i) {
          @column.ColumnBuilder::push_f64(
            builder,
            float_op(a.unsafe_get(i), b.unsafe_get(i).to_double()),
            true,
          )
        } else {
          @column.ColumnBuilder::push_f64(builder, 0.0, false)
        }
      }
    _ => ()
  }
  Some(Series::from_builder(left.name(), builder))
}

///|
/// `Mod` — remainder, the kernel behind `Expr::modulo`. Same-dtype
/// `Int / Int → Int`
/// carrying the dividend's sign; any `Float` operand promotes to `Float`
/// (`fmod` — the remainder of truncating division, dividend's sign — not
/// the IEEE 754 remainder, whose quotient rounds to nearest). `Int`
/// modulo by zero produces a **null** cell (as for
/// `floor_div`), so an all-valid `Int / Int` pair can still yield nulls;
/// `Float` modulo by zero is `NaN`.
fn eval_mod(left : Series, right : Series) -> Series raise @types.DataError {
  eval_binary_nullzero(
    left,
    right,
    "take the remainder of",
    (
      a,
      b,
      // `-1` is special-cased for the same reason `floor_div_i64` special-cases
      // it: `Int64::MIN % -1` is part of a division whose quotient (`2^63`)
      // does not fit, and wasm's `i64.rem_s` defines the result as `0` while a
      // native `%` faults like a divide by zero. The remainder of a division
      // by `-1` is `0` for every dividend, and the caller has already
      // excluded a zero divisor.
    ) => if b == -1L { 0L } else { a % b },
    (a, b) => a % b,
  )
}

///|
/// `Pow` — exponentiation, **always `Float`**, the kernel behind `Expr::pow`.
/// Every numeric pair raises in `Double` (the `pow` primitive), total under
/// IEEE 754.
fn eval_pow(left : Series, right : Series) -> Series raise @types.DataError {
  eval_binary_float(
    left,
    right,
    "exponentiate",
    (a, b) => @math.pow(a, b),
    None,
  )
}

///|
/// `Atan2` — the two-argument arctangent, **always `Float`**, the kernel
/// behind `Expr::atan2`; total under IEEE 754.
fn eval_atan2(left : Series, right : Series) -> Series raise @types.DataError {
  eval_binary_float(
    left,
    right,
    "take atan2 of",
    (a, b) => @math.atan2(a, b),
    None,
  )
}

///|
/// `Hypot` — the Euclidean norm, **always `Float`**, the kernel behind
/// `Expr::hypot`; computed without intermediate overflow, total under
/// IEEE 754.
fn eval_hypot(left : Series, right : Series) -> Series raise @types.DataError {
  eval_binary_float(
    left,
    right,
    "take the hypotenuse with",
    (a, b) => @math.hypot(a, b),
    None,
  )
}

///|
/// `a // b` for two `Int64`s, rounding toward −∞ rather than the truncation
/// `Int64::/` gives. The caller has already excluded a zero divisor.
///
/// `-1` is special-cased because it is the one divisor whose quotient can
/// leave `Int64`: `Int64::MIN // -1` is `2^63`. `Int64::/` does not wrap there
/// the way `+` / `-` / `*` / `neg` do — **every backend faults**: wasm's
/// `i64.div_s` traps on that pair by specification, and a native build lowers
/// `/` to a hardware divide that raises the same fault as a divide by zero. So
/// the general path below would abort rather than return. Division by `-1` is
/// exact for every dividend (the remainder is always `0`, so the floor
/// adjustment never fires) and equals negation, which *does* wrap. Routing it
/// through `-a` therefore returns the same value as the general path wherever
/// that path is defined, and the wrapped `Int64::MIN` where it is not —
/// matching `neg` / `abs` / `*` on the same overflow, and numpy's `//`.
fn floor_div_i64(a : Int64, b : Int64) -> Int64 {
  if b == -1L {
    return -a
  }
  let q = a / b
  // `/` truncates toward zero and `%` carries the dividend's sign, so a
  // negative, non-integral true quotient truncates one above its floor.
  if a % b != 0L && (a < 0L) != (b < 0L) {
    q - 1L
  } else {
    q
  }
}

///|
/// `FloorDiv` — same-dtype `Int / Int → Int` (floor toward −∞); any `Float`
/// operand promotes to `Float` (`(a / b).floor()`). `Int` division by zero
/// produces a **null** cell (no integer infinity, and a backend integer divide
/// by zero traps), so even an all-valid `Int / Int` pair can yield nulls;
/// `Float` division by zero follows IEEE 754 (`±inf` / `nan`) and stays a value.
fn eval_floor_div(
  left : Series,
  right : Series,
) -> Series raise @types.DataError {
  eval_binary_nullzero(
    left,
    right,
    "floor-divide",
    (a, b) => floor_div_i64(a, b),
    (a, b) => (a / b).floor(),
  )
}

///|
/// Numeric negation kernel. `Int` negation wraps on `Int64` minimum
/// (MoonBit semantics — total, never aborts); `Float` follows IEEE 754,
/// so `-NaN` is still NaN and `-0.0` is the negative zero. A null cell
/// stays null; non-numeric operands raise. An all-valid result converges
/// onto the `Numeric` backend, as for binary arithmetic. A `Decimal`
/// operand takes the exact unary face of its arithmetic instead — see
/// `decimal_unary`.
fn eval_neg(operand : Series) -> Series raise @types.DataError {
  // Spelled variant-by-variant so a dtype added later fails compilation
  // here until its unary verdict is written.
  match operand.dtype() {
    @types.DataType::Decimal => decimal_unary(operand, v => v.neg())
    @types.DataType::Int
    | @types.DataType::Float
    | @types.DataType::Bool
    | @types.DataType::String
    | @types.DataType::Date
    | @types.DataType::Timestamp
    | @types.DataType::Duration
    | @types.DataType::Null
    | @types.DataType::List(_)
    | @types.DataType::Struct(_) =>
      eval_unary_num(operand, "negate", a => -a, a => -a)
  }
}

///|
/// `abs` — the `eval_unary_num` instance behind `Expr::abs`, with the
/// `Decimal` operand on the exact unary face (see `decimal_unary`).
fn eval_abs(operand : Series) -> Series raise @types.DataError {
  // The same variant-by-variant spelling as `eval_neg`.
  match operand.dtype() {
    @types.DataType::Decimal => decimal_unary(operand, v => v.abs())
    @types.DataType::Int
    | @types.DataType::Float
    | @types.DataType::Bool
    | @types.DataType::String
    | @types.DataType::Date
    | @types.DataType::Timestamp
    | @types.DataType::Duration
    | @types.DataType::Null
    | @types.DataType::List(_)
    | @types.DataType::Struct(_) =>
      eval_unary_num(operand, "take the absolute value of", a => a.abs(), a => {
        a.abs()
      })
  }
}

///|
#coverage.skip
/// The decimal unary arithmetic — negation, absolute value, and `round` over
/// the `Dec128` cells, the three unary verbs the dtype's IEEE arithmetic
/// covers (the approximate statistics stay behind the registry's
/// `numeric` gate, and the other unary verbs with them). A null cell
/// stays null; the ops are total (NaN passes, −0 negates to +0 and
/// back — signs are values).
fn decimal_unary(
  operand : Series,
  op : (@types.Dec128) -> @types.Dec128,
) -> Series {
  let storage = operand.storage()
  let n = operand.len()
  let valid = storage.validity()
  let builder = @column.ColumnBuilder::new_decimal(n)
  match storage.data() {
    @column.ColumnData::Dec(a) =>
      for i in 0..<n {
        // A null cell stays null — the buffer's NaN placeholder is the
        // placeholder, never a value the op reads.
        let present = @buffer.Bitmap::is_valid_total(valid, i)
        @column.ColumnBuilder::push_decimal(
          builder,
          if present {
            op(a.unsafe_get(i))
          } else {
            @types.Dec128::nan()
          },
          present,
        )
      }
    _ => ()
  }
  Series::from_builder(operand.name(), builder)
}

///|
/// `floor` — the `eval_unary_num` instance behind `Expr::floor`.
fn eval_floor(operand : Series) -> Series raise @types.DataError {
  eval_unary_num(operand, "take the floor of", a => a, a => a.floor())
}

///|
/// `ceil` — the `eval_unary_num` instance behind `Expr::ceil`.
fn eval_ceil(operand : Series) -> Series raise @types.DataError {
  eval_unary_num(operand, "take the ceiling of", a => a, a => a.ceil())
}

///|
/// `sign` — the `eval_unary_num` instance behind `Expr::sign`.
fn eval_sign(operand : Series) -> Series raise @types.DataError {
  eval_unary_num(operand, "take the sign of", sign_i64, sign_f64)
}

///|
/// `round` — the `eval_unary_num` instance behind `Expr::round`, rounding
/// each `Float` cell to `decimals` places (`round_places`); `Int` cells pass
/// through. A `Decimal` operand takes the exact face below: a rescale,
/// not an approximation.
fn eval_round(
  operand : Series,
  decimals : Int32,
) -> Series raise @types.DataError {
  match operand.dtype() {
    Decimal => decimal_round(operand, decimals)
    Int
    | Float
    | Bool
    | String
    | Date
    | Timestamp
    | Duration
    | Null
    | List(_)
    | Struct(_) =>
      eval_unary_num(operand, "round", a => a, v => round_places(v, decimals))
  }
}

///|
/// The decimal `round` — the engine's own `quantize` to `decimals`
/// places: exact-then-round, ties to even, NaN and ±∞ passing through as
/// values. A target the format cannot hold (past the subnormal floor, a
/// width 34 digits cannot span) is the quantize-invalid shape, a NaN —
/// the round verb's total contract keeps its refusal as a value.
fn decimal_round(operand : Series, decimals : Int32) -> Series {
  decimal_unary(operand, v => v.quantize(places=decimals))
}

///|
/// `Sin` — the `eval_unary_float` instance behind `Expr::sin`.
fn eval_sin(operand : Series) -> Series raise @types.DataError {
  eval_unary_float(operand, "take the sine of", a => @math.sin(a))
}

///|
/// `Cos` — the `eval_unary_float` instance behind `Expr::cos`.
fn eval_cos(operand : Series) -> Series raise @types.DataError {
  eval_unary_float(operand, "take the cosine of", a => @math.cos(a))
}

///|
/// `Tan` — the `eval_unary_float` instance behind `Expr::tan`.
fn eval_tan(operand : Series) -> Series raise @types.DataError {
  eval_unary_float(operand, "take the tangent of", a => @math.tan(a))
}

///|
/// `Asin` — the `eval_unary_float` instance behind `Expr::asin`.
fn eval_asin(operand : Series) -> Series raise @types.DataError {
  eval_unary_float(operand, "take the arcsine of", a => @math.asin(a))
}

///|
/// `Acos` — the `eval_unary_float` instance behind `Expr::acos`.
fn eval_acos(operand : Series) -> Series raise @types.DataError {
  eval_unary_float(operand, "take the arccosine of", a => @math.acos(a))
}

///|
/// `Atan` — the `eval_unary_float` instance behind `Expr::atan`.
fn eval_atan(operand : Series) -> Series raise @types.DataError {
  eval_unary_float(operand, "take the arctangent of", a => @math.atan(a))
}

///|
/// `Sinh` — the `eval_unary_float` instance behind `Expr::sinh`.
fn eval_sinh(operand : Series) -> Series raise @types.DataError {
  eval_unary_float(operand, "take the hyperbolic sine of", a => @math.sinh(a))
}

///|
/// `Cosh` — the `eval_unary_float` instance behind `Expr::cosh`.
fn eval_cosh(operand : Series) -> Series raise @types.DataError {
  eval_unary_float(operand, "take the hyperbolic cosine of", a => @math.cosh(a))
}

///|
/// `Tanh` — the `eval_unary_float` instance behind `Expr::tanh`.
fn eval_tanh(operand : Series) -> Series raise @types.DataError {
  eval_unary_float(operand, "take the hyperbolic tangent of", a => @math.tanh(a))
}

///|
/// `Asinh` — the `eval_unary_float` instance behind `Expr::asinh`.
fn eval_asinh(operand : Series) -> Series raise @types.DataError {
  eval_unary_float(operand, "take the inverse hyperbolic sine of", a => {
    @math.asinh(a)
  })
}

///|
/// `Acosh` — the `eval_unary_float` instance behind `Expr::acosh`.
fn eval_acosh(operand : Series) -> Series raise @types.DataError {
  eval_unary_float(operand, "take the inverse hyperbolic cosine of", a => {
    @math.acosh(a)
  })
}

///|
/// `Atanh` — the `eval_unary_float` instance behind `Expr::atanh`.
fn eval_atanh(operand : Series) -> Series raise @types.DataError {
  eval_unary_float(operand, "take the inverse hyperbolic tangent of", a => {
    @math.atanh(a)
  })
}

///|
/// `Ln` — the `eval_unary_float` instance behind `Expr::ln`.
fn eval_ln(operand : Series) -> Series raise @types.DataError {
  eval_unary_float(operand, "take the natural logarithm of", a => @math.ln(a))
}

///|
/// `Log2` — the `eval_unary_float` instance behind `Expr::log2`.
fn eval_log2(operand : Series) -> Series raise @types.DataError {
  eval_unary_float(operand, "take the base-2 logarithm of", a => @math.log2(a))
}

///|
/// `Log10` — the `eval_unary_float` instance behind `Expr::log10`.
fn eval_log10(operand : Series) -> Series raise @types.DataError {
  eval_unary_float(operand, "take the base-10 logarithm of", a => @math.log10(a))
}

///|
/// `Exp` — the `eval_unary_float` instance behind `Expr::exp`.
fn eval_exp(operand : Series) -> Series raise @types.DataError {
  eval_unary_float(operand, "exponentiate", a => @math.exp(a))
}

///|
/// `Cbrt` — the `eval_unary_float` instance behind `Expr::cbrt`.
fn eval_cbrt(operand : Series) -> Series raise @types.DataError {
  eval_unary_float(operand, "take the cube root of", a => @math.cbrt(a))
}

///|
/// `Sqrt` — the `eval_unary_float` instance behind `Expr::sqrt`
/// (`Double::sqrt`, the builtin).
fn eval_sqrt(operand : Series) -> Series raise @types.DataError {
  eval_unary_float(operand, "take the square root of", a => a.sqrt())
}

///|
/// Shared kernel for a numeric unary op (`neg` / `abs` / `floor` / `ceil` /
/// `sign` / `round`): each supplies its `Int64` and `Double` cell op plus the verb its
/// `TypeMismatch` message uses. `Int op → Int`, `Float op → Float`; a null cell
/// stays null; a non-numeric operand raises. An all-valid result converges onto
/// the `Numeric` backend, as for binary arithmetic.
fn eval_unary_num(
  operand : Series,
  verb : String,
  int_op : (Int64) -> Int64,
  float_op : (Double) -> Double,
) -> Series raise @types.DataError {
  match operand.storage() {
    @column.ColumnStorage::Numeric(x) =>
      return match x.numeric_data() {
        @column.NumericData::Int(a) => {
          let n = a.length()
          let out = Array::make(n, 0L)
          for i in 0..<n {
            out.unsafe_set(i, int_op(a.unsafe_get(i)))
          }
          Series::from_raw_numeric_ints(operand.name(), out.exact_view())
        }
        @column.NumericData::Float(a) => {
          let n = a.length()
          let out = Array::make(n, 0.0)
          for i in 0..<n {
            out.unsafe_set(i, float_op(a.unsafe_get(i)))
          }
          Series::from_raw_numeric_floats(operand.name(), out.exact_view())
        }
      }
    @column.ColumnStorage::Builtin(_)
    | @column.ColumnStorage::Constant(_)
    | @column.ColumnStorage::Dictionary(_) => ()
  }
  let n = operand.len()
  let valid = operand.storage().validity()
  let out = match operand.storage().data() {
    @column.ColumnData::List(_) | @column.ColumnData::Struct(_) =>
      raise @types.DataError::TypeMismatch(
        @types.TypeMismatchDetail::Message("cannot \{verb} \{operand.dtype()}"),
      )
    // Dtype-gated: a Date column is I64-typed but is not a number.
    @column.ColumnData::I64(a) if operand.dtype().is_numeric() => {
      let builder = @column.ColumnBuilder::new_i64(@types.DataType::Int, n)
      for i in 0..<n {
        let present = @buffer.Bitmap::is_valid_total(valid, i)
        if present {
          @column.ColumnBuilder::push_i64(
            builder,
            int_op(a.unsafe_get(i)),
            true,
          )
        } else {
          @column.ColumnBuilder::push_i64(builder, 0L, false)
        }
      }
      Series::from_builder(operand.name(), builder)
    }
    @column.ColumnData::F64(a) => {
      let builder = @column.ColumnBuilder::new_f64(n)
      for i in 0..<n {
        let present = @buffer.Bitmap::is_valid_total(valid, i)
        if present {
          @column.ColumnBuilder::push_f64(
            builder,
            float_op(a.unsafe_get(i)),
            true,
          )
        } else {
          @column.ColumnBuilder::push_f64(builder, 0.0, false)
        }
      }
      Series::from_builder(operand.name(), builder)
    }
    @column.ColumnData::I64(_)
    | @column.ColumnData::Bool(_)
    | @column.ColumnData::Utf8(_)
    | @column.ColumnData::Dec(_) =>
      raise @types.DataError::TypeMismatch(
        @types.TypeMismatchDetail::Message("cannot \{verb} \{operand.dtype()}"),
      )
  }
  out.try_column_to_numeric()
}

///|
/// Shared kernel for the **always-`Float`** unary math functions (`sin` …
/// `sqrt`, the `Sin` .. `Sqrt` tags): each supplies its `Double` cell op plus
/// the verb its `TypeMismatch` message uses. `Int` cells promote to `Double`
/// and `Float` cells stay, so every arm lands on `from_floats` /
/// `from_float_options`; a null cell stays null; a non-numeric operand raises.
/// The `Numeric` fast arm and the re-convergence mirror `eval_unary_num`, of
/// which this is the promoting twin.
fn eval_unary_float(
  operand : Series,
  verb : String,
  float_op : (Double) -> Double,
) -> Series raise @types.DataError {
  match operand.storage() {
    @column.ColumnStorage::Numeric(x) =>
      return match x.numeric_data() {
        @column.NumericData::Int(a) => {
          let n = a.length()
          let out = Array::make(n, 0.0)
          for i in 0..<n {
            out.unsafe_set(i, float_op(a.unsafe_get(i).to_double()))
          }
          Series::from_raw_numeric_floats(operand.name(), out.exact_view())
        }
        @column.NumericData::Float(a) => {
          let n = a.length()
          let out = Array::make(n, 0.0)
          for i in 0..<n {
            out.unsafe_set(i, float_op(a.unsafe_get(i)))
          }
          Series::from_raw_numeric_floats(operand.name(), out.exact_view())
        }
      }
    @column.ColumnStorage::Builtin(_)
    | @column.ColumnStorage::Constant(_)
    | @column.ColumnStorage::Dictionary(_) => ()
  }
  let n = operand.len()
  let valid = operand.storage().validity()
  let out = match operand.storage().data() {
    @column.ColumnData::List(_) | @column.ColumnData::Struct(_) =>
      raise @types.DataError::TypeMismatch(
        @types.TypeMismatchDetail::Message("cannot \{verb} \{operand.dtype()}"),
      )
    // Dtype-gated: a Date column is I64-typed but is not a number.
    @column.ColumnData::I64(a) if operand.dtype().is_numeric() => {
      let builder = @column.ColumnBuilder::new_f64(n)
      for i in 0..<n {
        let present = @buffer.Bitmap::is_valid_total(valid, i)
        if present {
          @column.ColumnBuilder::push_f64(
            builder,
            float_op(a.unsafe_get(i).to_double()),
            true,
          )
        } else {
          @column.ColumnBuilder::push_f64(builder, 0.0, false)
        }
      }
      Series::from_builder(operand.name(), builder)
    }
    @column.ColumnData::F64(a) => {
      let builder = @column.ColumnBuilder::new_f64(n)
      for i in 0..<n {
        let present = @buffer.Bitmap::is_valid_total(valid, i)
        if present {
          @column.ColumnBuilder::push_f64(
            builder,
            float_op(a.unsafe_get(i)),
            true,
          )
        } else {
          @column.ColumnBuilder::push_f64(builder, 0.0, false)
        }
      }
      Series::from_builder(operand.name(), builder)
    }
    @column.ColumnData::I64(_)
    | @column.ColumnData::Bool(_)
    | @column.ColumnData::Utf8(_)
    | @column.ColumnData::Dec(_) =>
      raise @types.DataError::TypeMismatch(
        @types.TypeMismatchDetail::Message("cannot \{verb} \{operand.dtype()}"),
      )
  }
  out.try_column_to_numeric()
}

///|
/// Sign of an `Int64` — `-1` / `0` / `1`.
fn sign_i64(a : Int64) -> Int64 {
  if a > 0L {
    1L
  } else if a < 0L {
    -1L
  } else {
    0L
  }
}

///|
/// Sign of a `Double` — `-1.0` / `0.0` / `1.0`; `NaN` stays `NaN` and `±0.0`
/// gives `0.0`.
fn sign_f64(a : Double) -> Double {
  if a.is_nan() {
    a
  } else if a > 0.0 {
    1.0
  } else if a < 0.0 {
    -1.0
  } else {
    0.0
  }
}

///|
/// Round to `decimals` places, ties to even — the general form behind
/// `Expr::round`. `decimals <= 0` is `round_half_even` itself; otherwise the
/// value is scaled by `10^decimals`, rounded, and unscaled, so the result
/// carries the usual binary-floating-point caveat (`1.005` at two places is
/// whatever the nearest `Double` says it is).
///
/// Total at every input, including every `Int` a caller can pass: a non-finite
/// value passes through, and a place finer than the value's own resolution
/// leaves it untouched rather than perturbing it (`DOUBLE_INTEGRAL_FLOOR` is
/// the cutoff).
///
/// A **negative** `decimals` folds into that first arm rather than being
/// rejected or trusted away. `Expr::round` clamps one to `0` when it builds the
/// node, so the production path never sends one here — but this function is
/// reachable from anywhere in the module, and a negative place underflows
/// `10^decimals` to `0.0`, whose unscaling division would hand back `NaN`.
/// Treating `decimals <= 0` as "round to an integer" is the same answer the
/// clamp gives, established where it cannot be bypassed instead of argued from a
/// caller's behaviour. Past that arm the scale is therefore at least `10`: it can
/// still overflow upward (handled below), but it cannot underflow to `0`.
fn round_places(a : Double, decimals : Int32) -> Double {
  if decimals <= 0 {
    return round_half_even(a)
  }
  if a - a != 0.0 {
    return a
  }
  let scale = @math.pow(10.0, decimals.to_double())
  if scale - scale != 0.0 {
    return a
  }
  let scaled = a * scale
  // At or past `2^52` the scaled value is already an integer, so rounding it
  // is a no-op and `a` itself is the exact answer. Returning it is not just a
  // shortcut: scaling up and dividing back rounds twice through a `10^decimals`
  // that is itself inexact above `10^22`, which moves the value by an ulp
  // (`123456.789` at 20 places came back as `123456.78900000002`). Asking for
  // more places than the value can resolve must be the identity. An overflow to
  // infinity lands here too, so it is likewise left alone rather than divided
  // back through infinity.
  if scaled >= DOUBLE_INTEGRAL_FLOOR || scaled <= -DOUBLE_INTEGRAL_FLOOR {
    return a
  }
  round_half_even(scaled) / scale
}

///|
/// `2^52`, the magnitude past which consecutive `Double`s are at least `1.0`
/// apart — so every value at or above it is an integer, with no fractional
/// part left for a decimal place to round.
const DOUBLE_INTEGRAL_FLOOR : Double = 4503599627370496.0

///|
/// Round a `Double` to the nearest integer value, ties to even (banker's
/// rounding). MoonBit's `Double::round` rounds ties toward
/// +inf instead, so the even rule is spelled out here. `±inf` / `NaN` pass
/// through unchanged and `±0.0` keeps its sign; the tie is resolved only on the
/// exactly-half case — the floor when it is already even, else the ceil.
fn round_half_even(a : Double) -> Double {
  // Non-finite passes through: `a - a` is `0.0` only for a finite `a` (both
  // `NaN` and `±inf` yield `NaN`) — the finiteness probe `format_scalar`
  // also uses.
  if a - a != 0.0 {
    return a
  }
  let lo = a.floor()
  let frac = a - lo
  if frac < 0.5 {
    lo
  } else if frac > 0.5 {
    lo + 1.0
  } else if lo % 2.0 == 0.0 {
    lo
  } else {
    // The ceil, spelled as the operation itself: `lo + 1.0` is the same
    // value everywhere except the one tie that lands on zero — `-0.5`,
    // whose even neighbour is `-0.0`, and IEEE addition `-1.0 + 1.0`
    // would return `+0.0`, losing the sign a division can observe.
    a.ceil()
  }
}

///|
/// Build the nullable `Bool` cells of `is_nan` over a numeric or `Decimal`
/// operand. `NaN` is a *value*, so a null cell stays null — the probe
/// propagates nulls, unlike `is_null`. A present `Float` or `Decimal` cell is
/// tested by IEEE `is_nan`; a present `Int` cell is never `NaN` (constant
/// `false`); any other dtype raises `TypeMismatch`. Lands on the nullable
/// `Builtin` backend.
fn eval_is_nan(operand : Series) -> Series raise @types.DataError {
  num_probe(operand, "is_nan", v => v.is_nan(), false, v => v.is_nan())
}

///|
/// Build the nullable `Bool` cells of `is_not_nan` — the complement of
/// `eval_is_nan` cell by cell, so a null cell stays null rather than counting
/// as "not NaN". A present `Int` cell is always not-NaN; `Float` and `Decimal`
/// test `!v.is_nan()`; any other dtype raises `TypeMismatch`. Lands on the
/// nullable `Builtin` backend.
fn eval_is_not_nan(operand : Series) -> Series raise @types.DataError {
  num_probe(operand, "is_not_nan", v => !v.is_nan(), true, v => !v.is_nan())
}

///|
/// The shared probe core behind all four value probes — `eval_is_nan` /
/// `eval_is_not_nan` / `eval_is_finite` / `eval_is_infinite`: `cell` names
/// what a present `Float` cell must satisfy, `int_const` the verdict for a
/// present `Int` cell (never NaN, always finite — each probe's polarity
/// fixes it), `dec_cell` the same test over a present decimal cell (the
/// second floating dtype, which carries the same exceptional shapes), and
/// `probe` the name the non-numeric raise carries. The two polarities of
/// each probe are two argument pairs over this one body.
fn num_probe(
  operand : Series,
  probe : String,
  cell : (Double) -> Bool,
  int_const : Bool,
  dec_cell : (@types.Dec128) -> Bool,
) -> Series raise @types.DataError {
  match operand.storage() {
    @column.ColumnStorage::Numeric(x) =>
      return match x.numeric_data() {
        @column.NumericData::Int(a) => {
          let out = Array::make(a.length(), int_const)
          Series::from_raw_all_valid_bools(operand.name(), out.exact_view())
        }
        @column.NumericData::Float(a) => {
          let n = a.length()
          let out = Array::make(n, false)
          for i in 0..<n {
            out.unsafe_set(i, cell(a.unsafe_get(i)))
          }
          Series::from_raw_all_valid_bools(operand.name(), out.exact_view())
        }
      }
    @column.ColumnStorage::Builtin(_)
    | @column.ColumnStorage::Constant(_)
    | @column.ColumnStorage::Dictionary(_) => ()
  }
  let n = operand.len()
  let valid = operand.storage().validity()
  match operand.storage().data() {
    @column.ColumnData::List(_) | @column.ColumnData::Struct(_) =>
      raise @types.DataError::TypeMismatch(
        @types.TypeMismatchDetail::Message(
          "\{probe} requires a numeric operand, got \{operand.dtype()}",
        ),
      )
    @column.ColumnData::F64(a) => {
      let builder = @column.ColumnBuilder::new_bool(n)
      for i in 0..<n {
        let present = @buffer.Bitmap::is_valid_total(valid, i)
        @column.ColumnBuilder::push_bool(
          builder,
          present && cell(a.unsafe_get(i)),
          present,
        )
      }
      Series::from_builder(operand.name(), builder)
    }
    @column.ColumnData::I64(_) if operand.dtype().is_numeric() => {
      let builder = @column.ColumnBuilder::new_bool(n)
      for i in 0..<n {
        let present = @buffer.Bitmap::is_valid_total(valid, i)
        @column.ColumnBuilder::push_bool(builder, present && int_const, present)
      }
      Series::from_builder(operand.name(), builder)
    }
    @column.ColumnData::Dec(a) => {
      let builder = @column.ColumnBuilder::new_bool(n)
      for i in 0..<n {
        let present = @buffer.Bitmap::is_valid_total(valid, i)
        @column.ColumnBuilder::push_bool(
          builder,
          present && dec_cell(a.unsafe_get(i)),
          present,
        )
      }
      Series::from_builder(operand.name(), builder)
    }
    @column.ColumnData::I64(_)
    | @column.ColumnData::Bool(_)
    | @column.ColumnData::Utf8(_) =>
      raise @types.DataError::TypeMismatch(
        @types.TypeMismatchDetail::Message(
          "\{probe} requires a numeric operand, got \{operand.dtype()}",
        ),
      )
  }
}

///|
/// Build the nullable `Bool` cells of `is_finite` — a present `Float` or
/// `Decimal` cell is finite unless it is `NaN` or an infinity; a present `Int`
/// cell always is; null cells stay null; any other dtype `raise`s
/// `TypeMismatch`. Lands on the nullable `Builtin` backend (the
/// `eval_is_nan` shape).
fn eval_is_finite(operand : Series) -> Series raise @types.DataError {
  num_probe(operand, "is_finite", v => !v.is_nan() && !v.is_inf(), true, v => {
    v.is_finite()
  })
}

///|
/// Build the nullable `Bool` cells of `is_infinite` — `eval_is_finite`'s
/// polarity flipped on the infinity test alone (`NaN` is a value, neither
/// infinite nor not-infinite-by-sign: it lands `false` here and `false`
/// there, null stays null).
fn eval_is_infinite(operand : Series) -> Series raise @types.DataError {
  num_probe(operand, "is_infinite", v => v.is_inf(), false, v => v.is_infinite())
}
