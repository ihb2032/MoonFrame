///|
/// Constant-column fast paths for the binary expression kernels. A
/// `Constant` operand (a broadcast literal or aggregation, or an all-null
/// fill) is read once as a scalar and the kernel runs one tight loop over the
/// other operand's buffer, instead of materialising a dense constant buffer
/// and streaming it. Every helper returns `None` when neither (or both)
/// operand is constant, or when the dtype pair belongs to the general path,
/// so the existing kernel keeps every dtype error and edge case.

///|
/// The constant storage a series carries, if any.
fn constant_column(s : Series) -> @column.ConstantColumn? {
  match s.storage() {
    @column.ColumnStorage::Constant(c) => Some(c)
    @column.ColumnStorage::Builtin(_)
    | @column.ColumnStorage::Numeric(_)
    | @column.ColumnStorage::Dictionary(_) => None
  }
}

///|
#coverage.skip
/// The `I64` view of `s`'s data; a non-I64 body answers an empty view. Every
/// caller gates the dtype, so the fallback only completes the match (the
/// same invariant `temporal_i64_cells` documents).
fn as_i64_view(s : Series) -> ArrayView[Int64] {
  match s.storage().data() {
    @column.ColumnData::I64(a) => a
    @column.ColumnData::F64(_)
    | @column.ColumnData::Bool(_)
    | @column.ColumnData::Utf8(_)
    | @column.ColumnData::Dec(_)
    | @column.ColumnData::List(_)
    | @column.ColumnData::Struct(_) => {
      let empty : Array[Int64] = []
      empty.exact_view()
    }
  }
}

///|
#coverage.skip
/// The `Double` view of `s`'s data; a non-F64 body answers an empty view
/// (callers gate the dtype).
fn as_f64_view(s : Series) -> ArrayView[Double] {
  match s.storage().data() {
    @column.ColumnData::F64(a) => a
    @column.ColumnData::I64(_)
    | @column.ColumnData::Bool(_)
    | @column.ColumnData::Utf8(_)
    | @column.ColumnData::Dec(_)
    | @column.ColumnData::List(_)
    | @column.ColumnData::Struct(_) => {
      let empty : Array[Double] = []
      empty.exact_view()
    }
  }
}

///|
#coverage.skip
/// The `Bool` view of `s`'s data; a non-Bool body answers an empty view
/// (callers gate the dtype).
fn as_bool_view(s : Series) -> ArrayView[Bool] {
  match s.storage().data() {
    @column.ColumnData::Bool(a) => a
    @column.ColumnData::I64(_)
    | @column.ColumnData::F64(_)
    | @column.ColumnData::Utf8(_)
    | @column.ColumnData::Dec(_)
    | @column.ColumnData::List(_)
    | @column.ColumnData::Struct(_) => {
      let empty : Array[Bool] = []
      empty.exact_view()
    }
  }
}

///|
#coverage.skip
/// The `StringViewArray` of `s`'s data; a non-Utf8 body answers the empty
/// layout (callers gate the dtype).
fn as_utf8_view(s : Series) -> @buffer.StringViewArray {
  match s.storage().data() {
    @column.ColumnData::Utf8(a) => a
    @column.ColumnData::I64(_)
    | @column.ColumnData::F64(_)
    | @column.ColumnData::Bool(_)
    | @column.ColumnData::Dec(_)
    | @column.ColumnData::List(_)
    | @column.ColumnData::Struct(_) => @buffer.StringViewArray::empty()
  }
}

///|
/// The tight-loop operator tags for the constant fast path: arithmetic that
/// lowers to one language operator per cell (no per-cell closure call).
priv enum FastIntOp {
  Add
  Sub
  Mul
}

///|
priv enum FastFloatOp {
  Add
  Sub
  Mul
  Div
}

///|
/// Fill `out` with `v <op> a[i]` or `a[i] <op> v` for a constant `Int64`
/// operand — the operator switch sits outside the cell loop.
fn const_int_fast(
  op : FastIntOp,
  const_on_left : Bool,
  v : Int64,
  a : ArrayView[Int64],
  out : Array[Int64],
) -> Unit {
  let n = out.length()
  match op {
    FastIntOp::Add =>
      if const_on_left {
        for i in 0..<n {
          out.unsafe_set(i, v + a.unsafe_get(i))
        }
      } else {
        for i in 0..<n {
          out.unsafe_set(i, a.unsafe_get(i) + v)
        }
      }
    FastIntOp::Sub =>
      if const_on_left {
        for i in 0..<n {
          out.unsafe_set(i, v - a.unsafe_get(i))
        }
      } else {
        for i in 0..<n {
          out.unsafe_set(i, a.unsafe_get(i) - v)
        }
      }
    FastIntOp::Mul =>
      if const_on_left {
        for i in 0..<n {
          out.unsafe_set(i, v * a.unsafe_get(i))
        }
      } else {
        for i in 0..<n {
          out.unsafe_set(i, a.unsafe_get(i) * v)
        }
      }
  }
}

///|
/// One floating-point cell of the constant fast path for `other`, an
/// all-valid `Int` or `Float` column.
fn const_float_fast(
  op : FastFloatOp,
  const_on_left : Bool,
  v : Double,
  other_dtype : @types.DataType,
  other : Series,
  out : Array[Double],
) -> Unit {
  let n = out.length()
  if other_dtype is @types.DataType::Int {
    let a = as_i64_view(other)
    match op {
      FastFloatOp::Add =>
        if const_on_left {
          for i in 0..<n {
            out.unsafe_set(i, v + a.unsafe_get(i).to_double())
          }
        } else {
          for i in 0..<n {
            out.unsafe_set(i, a.unsafe_get(i).to_double() + v)
          }
        }
      FastFloatOp::Sub =>
        if const_on_left {
          for i in 0..<n {
            out.unsafe_set(i, v - a.unsafe_get(i).to_double())
          }
        } else {
          for i in 0..<n {
            out.unsafe_set(i, a.unsafe_get(i).to_double() - v)
          }
        }
      FastFloatOp::Mul =>
        if const_on_left {
          for i in 0..<n {
            out.unsafe_set(i, v * a.unsafe_get(i).to_double())
          }
        } else {
          for i in 0..<n {
            out.unsafe_set(i, a.unsafe_get(i).to_double() * v)
          }
        }
      FastFloatOp::Div =>
        if const_on_left {
          for i in 0..<n {
            out.unsafe_set(i, v / a.unsafe_get(i).to_double())
          }
        } else {
          for i in 0..<n {
            out.unsafe_set(i, a.unsafe_get(i).to_double() / v)
          }
        }
    }
  } else {
    let b = as_f64_view(other)
    match op {
      FastFloatOp::Add =>
        if const_on_left {
          for i in 0..<n {
            out.unsafe_set(i, v + b.unsafe_get(i))
          }
        } else {
          for i in 0..<n {
            out.unsafe_set(i, b.unsafe_get(i) + v)
          }
        }
      FastFloatOp::Sub =>
        if const_on_left {
          for i in 0..<n {
            out.unsafe_set(i, v - b.unsafe_get(i))
          }
        } else {
          for i in 0..<n {
            out.unsafe_set(i, b.unsafe_get(i) - v)
          }
        }
      FastFloatOp::Mul =>
        if const_on_left {
          for i in 0..<n {
            out.unsafe_set(i, v * b.unsafe_get(i))
          }
        } else {
          for i in 0..<n {
            out.unsafe_set(i, b.unsafe_get(i) * v)
          }
        }
      FastFloatOp::Div =>
        if const_on_left {
          for i in 0..<n {
            out.unsafe_set(i, v / b.unsafe_get(i))
          }
        } else {
          for i in 0..<n {
            out.unsafe_set(i, b.unsafe_get(i) / v)
          }
        }
    }
  }
}

///|
/// Binary numeric arithmetic when exactly one operand is a constant: the
/// constant is read once and the loop walks only the other operand's buffer
/// plus its validity bitmap. The dtype/output rules mirror
/// `numeric_general_pair`: both `Int` stay `Int` when `int_op` is supplied
/// (an always-`Float` op passes `None` and promotes both `Int` sides through
/// `float_op`), any `Float` promotes to `Float`, `Int` arithmetic wraps,
/// `div_zero_nulls` nulls an `Int` division by zero, and a null constant
/// nulls every result cell. The result re-converges through
/// `try_column_to_numeric` like the general pair.
fn constant_numeric_pair(
  left : Series,
  right : Series,
  int_op : ((Int64, Int64) -> Int64)?,
  float_op : (Double, Double) -> Double,
  div_zero_nulls : Bool,
  fast_int : FastIntOp?,
  fast_float : FastFloatOp?,
) -> Series? {
  let left_const = constant_column(left)
  let right_const = constant_column(right)
  let (const_on_left, c, other) = match (left_const, right_const) {
    (Some(c), None) => (true, c, right)
    (None, Some(c)) => (false, c, left)
    _ => return None
  }
  let ld = left.dtype()
  let rd = right.dtype()
  let l_numeric = ld is @types.DataType::Int || ld is @types.DataType::Float
  let r_numeric = rd is @types.DataType::Int || rd is @types.DataType::Float
  if !(l_numeric && r_numeric) {
    return None
  }
  let n = min_len(left.len(), right.len())
  let other_valid = other.storage().validity()
  let other_all_valid = @buffer.Bitmap::is_all_valid(other_valid)
  let int_op_opt : ((Int64, Int64) -> Int64)? = if ld is @types.DataType::Int &&
    rd is @types.DataType::Int {
    int_op
  } else {
    None
  }
  if int_op_opt is Some(op) {
    let a = as_i64_view(other)
    match c.as_i64() {
      None => {
        let builder = @column.ColumnBuilder::new_i64(@types.DataType::Int, n)
        for _ in 0..<n {
          @column.ColumnBuilder::push_i64(builder, 0L, false)
        }
        return Some(Series::from_builder(left.name(), builder))
      }
      Some(v) =>
        if !div_zero_nulls && other_all_valid && fast_int is Some(fop) {
          let out = Array::make(n, 0L)
          const_int_fast(fop, const_on_left, v, a, out)
          return Some(
            Series::from_raw_numeric_ints(left.name(), out.exact_view()),
          )
        } else {
          let builder = @column.ColumnBuilder::new_i64(@types.DataType::Int, n)
          if const_on_left {
            for i in 0..<n {
              if @buffer.Bitmap::is_valid_total(other_valid, i) &&
                !(div_zero_nulls && a.unsafe_get(i) == 0L) {
                @column.ColumnBuilder::push_i64(
                  builder,
                  op(v, a.unsafe_get(i)),
                  true,
                )
              } else {
                @column.ColumnBuilder::push_i64(builder, 0L, false)
              }
            }
          } else {
            for i in 0..<n {
              if @buffer.Bitmap::is_valid_total(other_valid, i) &&
                !(div_zero_nulls && v == 0L) {
                @column.ColumnBuilder::push_i64(
                  builder,
                  op(a.unsafe_get(i), v),
                  true,
                )
              } else {
                @column.ColumnBuilder::push_i64(builder, 0L, false)
              }
            }
          }
          return Some(
            Series::from_builder(left.name(), builder).try_column_to_numeric(),
          )
        }
    }
  }
  let const_dtype = if const_on_left { ld } else { rd }
  let other_dtype = if const_on_left { rd } else { ld }
  let const_f : Double? = if const_dtype is @types.DataType::Int {
    match c.as_i64() {
      Some(v) => Some(v.to_double())
      None => None
    }
  } else {
    c.as_f64()
  }
  match const_f {
    None => {
      let builder = @column.ColumnBuilder::new_f64(n)
      for _ in 0..<n {
        @column.ColumnBuilder::push_f64(builder, 0.0, false)
      }
      Some(Series::from_builder(left.name(), builder))
    }
    Some(v) =>
      if other_all_valid && fast_float is Some(fop) {
        let out = Array::make(n, 0.0)
        const_float_fast(fop, const_on_left, v, other_dtype, other, out)
        Some(Series::from_raw_numeric_floats(left.name(), out.exact_view()))
      } else {
        let builder = @column.ColumnBuilder::new_f64(n)
        if other_dtype is @types.DataType::Int {
          let a = as_i64_view(other)
          if const_on_left {
            for i in 0..<n {
              if @buffer.Bitmap::is_valid_total(other_valid, i) {
                @column.ColumnBuilder::push_f64(
                  builder,
                  float_op(v, a.unsafe_get(i).to_double()),
                  true,
                )
              } else {
                @column.ColumnBuilder::push_f64(builder, 0.0, false)
              }
            }
          } else {
            for i in 0..<n {
              if @buffer.Bitmap::is_valid_total(other_valid, i) {
                @column.ColumnBuilder::push_f64(
                  builder,
                  float_op(a.unsafe_get(i).to_double(), v),
                  true,
                )
              } else {
                @column.ColumnBuilder::push_f64(builder, 0.0, false)
              }
            }
          }
        } else {
          let b = as_f64_view(other)
          if const_on_left {
            for i in 0..<n {
              if @buffer.Bitmap::is_valid_total(other_valid, i) {
                @column.ColumnBuilder::push_f64(
                  builder,
                  float_op(v, b.unsafe_get(i)),
                  true,
                )
              } else {
                @column.ColumnBuilder::push_f64(builder, 0.0, false)
              }
            }
          } else {
            for i in 0..<n {
              if @buffer.Bitmap::is_valid_total(other_valid, i) {
                @column.ColumnBuilder::push_f64(
                  builder,
                  float_op(b.unsafe_get(i), v),
                  true,
                )
              } else {
                @column.ColumnBuilder::push_f64(builder, 0.0, false)
              }
            }
          }
        }
        Some(Series::from_builder(left.name(), builder).try_column_to_numeric())
      }
  }
}

///|
fn cmp_bool(verb : CmpVerb, x : Bool, y : Bool) -> Bool {
  match verb {
    CmpVerb::Eq => x == y
    CmpVerb::Ne => x != y
    CmpVerb::Lt => !x && y
    CmpVerb::Le => !x || y
    CmpVerb::Gt => x && !y
    CmpVerb::Ge => x || !y
  }
}

///|
fn cmp_order(verb : CmpVerb, d : Int32) -> Bool {
  match verb {
    CmpVerb::Eq => d == 0
    CmpVerb::Ne => d != 0
    CmpVerb::Lt => d < 0
    CmpVerb::Le => d <= 0
    CmpVerb::Gt => d > 0
    CmpVerb::Ge => d >= 0
  }
}

///|
#coverage.skip
/// Dictionary-domain comparison pushdown: evaluate the constant-against-value
/// comparison once over the small value set (through the dense constant
/// kernel on a temporary value series), then map each row's rank verdict by
/// its code. Null rows stay null; a temporary-series construction that does
/// not fit (an amplified string bound) returns `None` so the caller's dense
/// path keeps its own refusal.
fn dictionary_constant_compare(
  left : Series,
  right : Series,
  const_on_left : Bool,
  c : @column.ConstantColumn,
  other : Series,
  d : @column.DictionaryColumn,
  verb : CmpVerb,
  n : Int32,
) -> Series? raise @types.DataError {
  let k = d.dictionary_len()
  let odtype = other.dtype()
  let cdtype = if const_on_left { left.dtype() } else { right.dtype() }
  let vals = Array::make(k, @types.Scalar::Null)
  let ddata = d.dictionary_data()
  for i in 0..<k {
    vals.unsafe_set(i, @column.scalar_of(odtype, ddata, i))
  }
  let vals_result : Result[Series, @types.DataError] = Ok(
    Series::from_scalars(other.name(), vals, dtype=odtype),
  ) catch {
    e => Err(e)
  }
  let vals_series = match vals_result {
    Ok(s) => s
    Err(_) => return None
  }
  let const_series = match
    Series::from_constant(
      if const_on_left {
        left.name()
      } else {
        right.name()
      },
      cdtype,
      c.value(),
      k,
    ) {
    Some(s) => s
    None => return None
  }
  let small = match
    (if const_on_left {
      constant_compare(const_series, vals_series, verb)
    } else {
      constant_compare(vals_series, const_series, verb)
    }) {
    Some(s) => s
    None => return None
  }
  let valid = other.storage().validity()
  let codes = d.codes()
  let builder = @column.ColumnBuilder::new_bool(n)
  for i in 0..<n {
    if @buffer.Bitmap::is_valid_total(valid, i) {
      let verdict = if small.get(codes[i]) is @types.Scalar::Bool(b) {
        b
      } else {
        false
      }
      @column.ColumnBuilder::push_bool(builder, verdict, true)
    } else {
      @column.ColumnBuilder::push_bool(builder, false, false)
    }
  }
  Some(Series::from_builder(left.name(), builder))
}

///|
/// Comparison when exactly one operand is a constant: the constant scalar is
/// compared against every cell of the other operand's buffer, keeping the
/// general matrix's exact verdicts (exact `Int`↔`Float`, UTF-8 order for
/// strings, total order for dates and decimals, Kleene null output). The
/// result is the same nullable `Bool` `Builtin` column `eval_compare` builds.
fn constant_compare(
  left : Series,
  right : Series,
  verb : CmpVerb,
) -> Series? raise @types.DataError {
  let left_const = constant_column(left)
  let right_const = constant_column(right)
  let (const_on_left, c, other) = match (left_const, right_const) {
    (Some(c), None) => (true, c, right)
    (None, Some(c)) => (false, c, left)
    _ => return None
  }
  let ld = left.dtype()
  let rd = right.dtype()
  if !ld.comparable_with(rd) {
    return None
  }
  let n = min_len(left.len(), right.len())
  let other_valid = other.storage().validity()
  if c.value().is_null() {
    let builder = @column.ColumnBuilder::new_bool(n)
    for _ in 0..<n {
      @column.ColumnBuilder::push_bool(builder, false, false)
    }
    return Some(Series::from_builder(left.name(), builder))
  }
  if other.storage() is @column.ColumnStorage::Dictionary(d) {
    if dictionary_constant_compare(
        left, right, const_on_left, c, other, d, verb, n,
      )
      is Some(result) {
      return Some(result)
    }
  }
  let out = Array::make(n, false)
  if ld is @types.DataType::Int && rd is @types.DataType::Int {
    let v = c.as_i64().unwrap_or(0L)
    let a = as_i64_view(other)
    if const_on_left {
      for i in 0..<n {
        out.unsafe_set(i, cmp_i64(verb, v, a.unsafe_get(i)))
      }
    } else {
      for i in 0..<n {
        out.unsafe_set(i, cmp_i64(verb, a.unsafe_get(i), v))
      }
    }
  } else if ld is @types.DataType::Float && rd is @types.DataType::Float {
    let v = c.as_f64().unwrap_or(0.0)
    let a = as_f64_view(other)
    if const_on_left {
      for i in 0..<n {
        out.unsafe_set(i, cmp_f64(verb, v, a.unsafe_get(i)))
      }
    } else {
      for i in 0..<n {
        out.unsafe_set(i, cmp_f64(verb, a.unsafe_get(i), v))
      }
    }
  } else if ld is @types.DataType::Int && rd is @types.DataType::Float {
    if const_on_left {
      let v = c.as_i64().unwrap_or(0L)
      let b = as_f64_view(other)
      for i in 0..<n {
        out.unsafe_set(i, verb.cmp_int_double(v, b.unsafe_get(i)))
      }
    } else {
      let v = c.as_f64().unwrap_or(0.0)
      let a = as_i64_view(other)
      for i in 0..<n {
        out.unsafe_set(i, verb.cmp_int_double(a.unsafe_get(i), v))
      }
    }
  } else if ld is @types.DataType::Float && rd is @types.DataType::Int {
    let transposed = verb.transpose_verb()
    if const_on_left {
      let v = c.as_f64().unwrap_or(0.0)
      let a = as_i64_view(other)
      for i in 0..<n {
        out.unsafe_set(i, transposed.cmp_int_double(a.unsafe_get(i), v))
      }
    } else {
      let v = c.as_i64().unwrap_or(0L)
      let a = as_f64_view(other)
      for i in 0..<n {
        out.unsafe_set(i, transposed.cmp_int_double(v, a.unsafe_get(i)))
      }
    }
  } else if ld is @types.DataType::Bool && rd is @types.DataType::Bool {
    let v = c.as_bool().unwrap_or(false)
    let a = as_bool_view(other)
    if const_on_left {
      for i in 0..<n {
        out.unsafe_set(i, cmp_bool(verb, v, a.unsafe_get(i)))
      }
    } else {
      for i in 0..<n {
        out.unsafe_set(i, cmp_bool(verb, a.unsafe_get(i), v))
      }
    }
  } else if ld is @types.DataType::String && rd is @types.DataType::String {
    let s = c.as_string().unwrap_or("")
    let cv : @buffer.StringViewArray = @buffer.StringViewArray::from_strings([s])
    let a = as_utf8_view(other)
    if const_on_left {
      for i in 0..<n {
        let d = cv.cell_cmp(0, a, i)
        out.unsafe_set(i, cmp_order(verb, d))
      }
    } else {
      for i in 0..<n {
        let d = a.cell_cmp(i, cv, 0)
        out.unsafe_set(i, cmp_order(verb, d))
      }
    }
  } else if (ld is @types.DataType::Date && rd is @types.DataType::Date) ||
    (ld is @types.DataType::Timestamp && rd is @types.DataType::Timestamp) ||
    (ld is @types.DataType::Duration && rd is @types.DataType::Duration) {
    let v = c.as_i64().unwrap_or(0L)
    let a = as_i64_view(other)
    if const_on_left {
      for i in 0..<n {
        out.unsafe_set(i, cmp_i64(verb, v, a.unsafe_get(i)))
      }
    } else {
      for i in 0..<n {
        out.unsafe_set(i, cmp_i64(verb, a.unsafe_get(i), v))
      }
    }
  } else {
    return None
  }
  if !@buffer.Bitmap::is_all_valid(other_valid) {
    let builder = @column.ColumnBuilder::new_bool(n)
    for i in 0..<n {
      if @buffer.Bitmap::is_valid_total(other_valid, i) {
        @column.ColumnBuilder::push_bool(builder, out.unsafe_get(i), true)
      } else {
        @column.ColumnBuilder::push_bool(builder, false, false)
      }
    }
    return Some(Series::from_builder(left.name(), builder))
  }
  Some(Series::from_raw_all_valid_bools(left.name(), out.exact_view()))
}
