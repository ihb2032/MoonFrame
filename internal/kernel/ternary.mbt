///|
/// The conditional kernel (`when(cond).then(a).otherwise(b)`): align the three
/// operands, then select from typed buffers through their validities — a null
/// condition cell nulls the output (Kleene), and the branches must share a
/// dtype except that `Int` meets `Float` by promotion. An all-valid numeric
/// result converges onto the `Numeric` backend.

///|
/// `when(cond).then(a).otherwise(b)` kernel. The three operands evaluate
/// under one scope, so lengths are drawn from `{1, |scope|}`; two
/// `broadcast_pair` passes plus one stretch of the `then` branch align
/// them (the stretch only fires when the condition and `then` are both
/// length-1 literals against a column-length `otherwise`). The condition
/// must be `Bool`; a null condition cell nulls the output. The branches
/// must share a dtype, except that `Int` meets `Float` by promoting to
/// `Float` — the arithmetic promotion rule applied to selection. An
/// all-valid numeric result converges onto the `Numeric` backend.
///
/// The selection half of the three dtype-pair gates — see
/// `DataType::comparable_with` for the comparison gate and the review rule
/// that ties the three together.
pub fn eval_ternary(
  cond : Series,
  then_v : Series,
  else_v : Series,
) -> Series raise @types.DataError {
  let (c1, t1) = broadcast_pair(cond, then_v)
  let (c2, e2) = broadcast_pair(c1, else_v)
  let t2 = if t1.len() == c2.len() {
    t1
  } else {
    t1.gather_series(Array::make(c2.len(), 0))
  }
  let cond_cells = match c2.storage().data() {
    @column.ColumnData::List(_)
    | @column.ColumnData::Struct(_)
    | @column.ColumnData::I64(_)
    | @column.ColumnData::F64(_)
    | @column.ColumnData::Utf8(_)
    | @column.ColumnData::Dec(_) =>
      raise @types.DataError::TypeMismatch(
        @types.TypeMismatchDetail::Message(
          "when condition must be Bool, got \{c2.dtype()}",
        ),
      )
    @column.ColumnData::Bool(a) => a
  }
  let cv = c2.storage().validity()
  let tv = t2.storage().validity()
  let ev = e2.storage().validity()
  let n = c2.len()
  let name = t2.name()
  let out = match (t2.storage().data(), e2.storage().data()) {
    // Two nested branches of one dtype select cell by cell through the
    // per-cell scalar reader — whole cells, since a nested body has no
    // typed array to read one out of. Branches of different nested dtypes
    // fall through to the refusal below, as does a nested branch beside
    // a scalar one.
    (@column.ColumnData::List(_), @column.ColumnData::List(_))
    | (@column.ColumnData::Struct(_), @column.ColumnData::Struct(_)) if t2.dtype() ==
      e2.dtype() => {
      let dtype = t2.dtype()
      let tdata = t2.storage().data()
      let edata = e2.storage().data()
      let cells : Array[@types.Scalar] = Array::make(n, @types.Scalar::Null)
      for i in 0..<n {
        if @buffer.Bitmap::is_valid_total(cv, i) {
          if cond_cells.unsafe_get(i) {
            if @buffer.Bitmap::is_valid_total(tv, i) {
              cells.unsafe_set(i, @column.scalar_of(dtype, tdata, i))
            }
          } else if @buffer.Bitmap::is_valid_total(ev, i) {
            cells.unsafe_set(i, @column.scalar_of(dtype, edata, i))
          }
        }
      }
      Series::from_scalars(name, cells, dtype~)
    }
    (@column.ColumnData::List(_), _)
    | (@column.ColumnData::Struct(_), _)
    | (_, @column.ColumnData::List(_))
    | (_, @column.ColumnData::Struct(_)) =>
      raise @types.DataError::TypeMismatch(
        @types.TypeMismatchDetail::Message(
          "when/then/otherwise branches do not unify: \{t2.dtype()} and \{e2.dtype()}",
        ),
      )
    (@column.ColumnData::I64(a), @column.ColumnData::I64(b)) if t2.dtype() ==
      e2.dtype() => {
      // Rebuilt through the dtype, not the variant: the branches may hold
      // the same dtype on an I64 rider other than Int (a Date), and an Int
      // rebuild would silently retype every selected cell.
      let builder = @column.ColumnBuilder::new_i64(t2.dtype(), n)
      for i in 0..<n {
        if @buffer.Bitmap::is_valid_total(cv, i) {
          if cond_cells.unsafe_get(i) {
            if @buffer.Bitmap::is_valid_total(tv, i) {
              @column.ColumnBuilder::push_i64(builder, a.unsafe_get(i), true)
            } else {
              @column.ColumnBuilder::push_i64(builder, 0L, false)
            }
          } else if @buffer.Bitmap::is_valid_total(ev, i) {
            @column.ColumnBuilder::push_i64(builder, b.unsafe_get(i), true)
          } else {
            @column.ColumnBuilder::push_i64(builder, 0L, false)
          }
        } else {
          @column.ColumnBuilder::push_i64(builder, 0L, false)
        }
      }
      Series::from_builder(name, builder)
    }
    (@column.ColumnData::I64(a), @column.ColumnData::F64(b)) if t2
      .dtype()
      .is_numeric() => {
      let builder = @column.ColumnBuilder::new_f64(n)
      for i in 0..<n {
        if @buffer.Bitmap::is_valid_total(cv, i) {
          if cond_cells.unsafe_get(i) {
            if @buffer.Bitmap::is_valid_total(tv, i) {
              @column.ColumnBuilder::push_f64(
                builder,
                a.unsafe_get(i).to_double(),
                true,
              )
            } else {
              @column.ColumnBuilder::push_f64(builder, 0.0, false)
            }
          } else if @buffer.Bitmap::is_valid_total(ev, i) {
            @column.ColumnBuilder::push_f64(builder, b.unsafe_get(i), true)
          } else {
            @column.ColumnBuilder::push_f64(builder, 0.0, false)
          }
        } else {
          @column.ColumnBuilder::push_f64(builder, 0.0, false)
        }
      }
      Series::from_builder(name, builder)
    }
    (@column.ColumnData::F64(a), @column.ColumnData::I64(b)) if e2
      .dtype()
      .is_numeric() => {
      let builder = @column.ColumnBuilder::new_f64(n)
      for i in 0..<n {
        if @buffer.Bitmap::is_valid_total(cv, i) {
          if cond_cells.unsafe_get(i) {
            if @buffer.Bitmap::is_valid_total(tv, i) {
              @column.ColumnBuilder::push_f64(builder, a.unsafe_get(i), true)
            } else {
              @column.ColumnBuilder::push_f64(builder, 0.0, false)
            }
          } else if @buffer.Bitmap::is_valid_total(ev, i) {
            @column.ColumnBuilder::push_f64(
              builder,
              b.unsafe_get(i).to_double(),
              true,
            )
          } else {
            @column.ColumnBuilder::push_f64(builder, 0.0, false)
          }
        } else {
          @column.ColumnBuilder::push_f64(builder, 0.0, false)
        }
      }
      Series::from_builder(name, builder)
    }
    (@column.ColumnData::F64(a), @column.ColumnData::F64(b)) => {
      let builder = @column.ColumnBuilder::new_f64(n)
      for i in 0..<n {
        if @buffer.Bitmap::is_valid_total(cv, i) {
          if cond_cells.unsafe_get(i) {
            if @buffer.Bitmap::is_valid_total(tv, i) {
              @column.ColumnBuilder::push_f64(builder, a.unsafe_get(i), true)
            } else {
              @column.ColumnBuilder::push_f64(builder, 0.0, false)
            }
          } else if @buffer.Bitmap::is_valid_total(ev, i) {
            @column.ColumnBuilder::push_f64(builder, b.unsafe_get(i), true)
          } else {
            @column.ColumnBuilder::push_f64(builder, 0.0, false)
          }
        } else {
          @column.ColumnBuilder::push_f64(builder, 0.0, false)
        }
      }
      Series::from_builder(name, builder)
    }
    (@column.ColumnData::Bool(a), @column.ColumnData::Bool(b)) => {
      let builder = @column.ColumnBuilder::new_bool(n)
      for i in 0..<n {
        if @buffer.Bitmap::is_valid_total(cv, i) {
          if cond_cells.unsafe_get(i) {
            if @buffer.Bitmap::is_valid_total(tv, i) {
              @column.ColumnBuilder::push_bool(builder, a.unsafe_get(i), true)
            } else {
              @column.ColumnBuilder::push_bool(builder, false, false)
            }
          } else if @buffer.Bitmap::is_valid_total(ev, i) {
            @column.ColumnBuilder::push_bool(builder, b.unsafe_get(i), true)
          } else {
            @column.ColumnBuilder::push_bool(builder, false, false)
          }
        } else {
          @column.ColumnBuilder::push_bool(builder, false, false)
        }
      }
      Series::from_builder(name, builder)
    }
    (@column.ColumnData::Utf8(a), @column.ColumnData::Utf8(b)) => {
      // Decoded per selected cell: selection copies materialised Strings
      // only for the branch it picks.
      let cells : Array[String?] = Array::make(n, None)
      for i in 0..<n {
        if @buffer.Bitmap::is_valid_total(cv, i) {
          if cond_cells.unsafe_get(i) {
            if @buffer.Bitmap::is_valid_total(tv, i) {
              cells.unsafe_set(i, Some(a.get(i)))
            }
          } else if @buffer.Bitmap::is_valid_total(ev, i) {
            cells.unsafe_set(i, Some(b.get(i)))
          }
        }
      }
      Series::from_string_options(name, cells)
    }
    (@column.ColumnData::Dec(a), @column.ColumnData::Dec(b)) => {
      // The two branches hold the same dtype, so the selection is a
      // cell-for-cell pick of the decimal buffer (a null branch cell
      // stays null).
      let builder = @column.ColumnBuilder::new_decimal(n)
      for i in 0..<n {
        if @buffer.Bitmap::is_valid_total(cv, i) {
          if cond_cells.unsafe_get(i) {
            if @buffer.Bitmap::is_valid_total(tv, i) {
              @column.ColumnBuilder::push_decimal(
                builder,
                a.unsafe_get(i),
                true,
              )
            } else {
              @column.ColumnBuilder::push_decimal(
                builder,
                @types.Dec128::nan(),
                false,
              )
            }
          } else if @buffer.Bitmap::is_valid_total(ev, i) {
            @column.ColumnBuilder::push_decimal(builder, b.unsafe_get(i), true)
          } else {
            @column.ColumnBuilder::push_decimal(
              builder,
              @types.Dec128::nan(),
              false,
            )
          }
        } else {
          @column.ColumnBuilder::push_decimal(
            builder,
            @types.Dec128::nan(),
            false,
          )
        }
      }
      Series::from_builder(name, builder)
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
    ) =>
      raise @types.DataError::TypeMismatch(
        @types.TypeMismatchDetail::Message(
          "when/then/otherwise branches do not unify: \{t2.dtype()} and \{e2.dtype()}",
        ),
      )
  }
  out.try_column_to_numeric()
}

///|
/// Clamp each cell into `[lower?, upper?]`: a null bound cell means "no
/// bound on that side" — the operand cell passes through untouched, present
/// or not, the bound's null never propagating into the clipped value —
/// while a present operand cell
/// below `lower?` lifts to it and one above `upper?` presses down to it, a
/// null operand cell stays null, and a `NaN` stays put (no comparison holds
/// against it). Both bounds may be omitted (the identity) or given, in which
/// case the lower clamp runs first — a degenerate pair clamps every cell to
/// `upper?`. A bound is evaluated once, as a whole column or a length-1
/// literal, and the length contract is each composed kernel's own. Built by
/// composing the probe / compare / logic / selection kernels cell-for-cell:
/// `not_null(bound) & (x < bound)` selects the bound, and the Kleene reading
/// of that chain is the null rule above.
pub fn eval_clip(
  operand : Series,
  lower? : Series,
  upper? : Series,
) -> Series raise @types.DataError {
  // The same-dtype numeric shapes take one pass over the buffers — no
  // per-bound chain of probe / compare / logic / selection columns, each
  // of which allocates a full intermediate. Every other shape (an `Int`
  // column against a `Float` bound, a rider, a string, a length that is
  // neither the operand's own nor 1) falls through to the composed
  // kernels below, where the general comparison semantics live.
  match try_clip_buffers(operand, lower, upper) {
    Some(out) => return out
    None => ()
  }
  fn bound_select(
    x : Series,
    bound : Series,
    crossed : @ir.BinOp,
  ) -> Series raise @types.DataError {
    // `false & null = false`: a null bound cell makes the whole condition
    // false (not null), so the selection keeps `x` — the null-bound rule.
    // Each step rides the dispatch entry (not the raw kernels) so a
    // length-1 literal bound broadcasts exactly as a hand-written
    // comparison tree's would.
    let present = eval_unary(@ir.UnOp::IsNotNull, bound)
    eval_ternary(
      eval_binary(@ir.BinOp::And, present, eval_binary(crossed, x, bound)),
      bound,
      x,
    )
  }
  let mut out = operand
  if lower is Some(lo) {
    out = bound_select(out, lo, @ir.BinOp::Lt)
  }
  if upper is Some(hi) {
    out = bound_select(out, hi, @ir.BinOp::Gt)
  }
  out
}

///|
/// One clip bound's extracted reading: the typed buffer, the validity the
/// null-bound rule reads, and whether the bound is a length-1 literal
/// (every row reads cell 0) or a column of the operand's own height.
priv struct ClipBound[T] {
  buf : ArrayView[T]
  valid : @buffer.Bitmap
  literal : Bool
}

///|
/// Clamp one present operand cell against the optional bounds — a null
/// bound cell leaves the cell untouched, a present bound lifts / presses it.
fn[T : Compare] clip_one(
  value : T,
  lo : ClipBound[T]?,
  hi : ClipBound[T]?,
  i : Int32,
) -> T {
  let mut v = value
  match lo {
    Some(b) => {
      let idx = if b.literal { 0 } else { i }
      if @buffer.Bitmap::is_valid_total(b.valid, idx) {
        let lv = b.buf.unsafe_get(idx)
        if v < lv {
          v = lv
        }
      }
    }
    None => ()
  }
  match hi {
    Some(b) => {
      let idx = if b.literal { 0 } else { i }
      if @buffer.Bitmap::is_valid_total(b.valid, idx) {
        let hv = b.buf.unsafe_get(idx)
        if v > hv {
          v = hv
        }
      }
    }
    None => ()
  }
  v
}

///|
/// The single-pass clip over same-dtype numeric buffers, `None` for every
/// shape it does not own. One cell decision per row: a null operand stays
/// null, a null bound cell means no bound on that side (the operand passes
/// through), a `NaN` operand fails both comparisons and keeps its cell,
/// and a bound that holds lifts / presses the cell to it — the same
/// cell-for-cell semantics the composed kernels spell, one buffer read
/// instead of eight intermediate columns.
fn try_clip_buffers(
  operand : Series,
  lower : Series?,
  upper : Series?,
) -> Series? {
  let n = operand.len()
  let op_valid = operand.storage().validity()
  // Guard-arm style, like `try_fast_is_in`: the dtype the buffer must
  // carry rides the arm guard, and every other shape — a rider on the I64
  // buffer, a mixed pair, a non-numeric bound — falls to an explicit
  // `None` arm the composed kernels then serve, so no reachable shape is
  // silently clamped on raw day-counts or magnitudes.
  fn i64_bound(b : Series) -> ClipBound[Int64]? {
    match b.storage().data() {
      @column.ColumnData::List(_) | @column.ColumnData::Struct(_) => None
      @column.ColumnData::I64(buf) if b.dtype() == @types.DataType::Int &&
        (b.len() == n || b.len() == 1) =>
        Some({ buf, valid: b.storage().validity(), literal: b.len() == 1, })
      @column.ColumnData::I64(_)
      | @column.ColumnData::F64(_)
      | @column.ColumnData::Bool(_)
      | @column.ColumnData::Utf8(_)
      | @column.ColumnData::Dec(_) => None
    }
  }
  fn f64_bound(b : Series) -> ClipBound[Double]? {
    match b.storage().data() {
      @column.ColumnData::List(_) | @column.ColumnData::Struct(_) => None
      @column.ColumnData::F64(buf) if b.dtype() == @types.DataType::Float &&
        (b.len() == n || b.len() == 1) =>
        Some({ buf, valid: b.storage().validity(), literal: b.len() == 1, })
      @column.ColumnData::I64(_)
      | @column.ColumnData::F64(_)
      | @column.ColumnData::Bool(_)
      | @column.ColumnData::Utf8(_)
      | @column.ColumnData::Dec(_) => None
    }
  }
  match operand.storage().data() {
    @column.ColumnData::List(_) | @column.ColumnData::Struct(_) => None
    @column.ColumnData::I64(a) if operand.dtype() == @types.DataType::Int => {
      let lo : ClipBound[Int64]? = match lower {
        Some(b) =>
          match i64_bound(b) {
            Some(bound) => Some(bound)
            None => return None
          }
        None => None
      }
      let hi : ClipBound[Int64]? = match upper {
        Some(b) =>
          match i64_bound(b) {
            Some(bound) => Some(bound)
            None => return None
          }
        None => None
      }
      let builder = @column.ColumnBuilder::new_i64(@types.DataType::Int, n)
      for i in 0..<n {
        if @buffer.Bitmap::is_valid_total(op_valid, i) {
          @column.ColumnBuilder::push_i64(
            builder,
            clip_one(a.unsafe_get(i), lo, hi, i),
            true,
          )
        } else {
          @column.ColumnBuilder::push_i64(builder, 0L, false)
        }
      }
      Some(
        Series::from_builder(operand.name(), builder).try_column_to_numeric(),
      )
    }
    @column.ColumnData::F64(a) => {
      let lo : ClipBound[Double]? = match lower {
        Some(b) =>
          match f64_bound(b) {
            Some(bound) => Some(bound)
            None => return None
          }
        None => None
      }
      let hi : ClipBound[Double]? = match upper {
        Some(b) =>
          match f64_bound(b) {
            Some(bound) => Some(bound)
            None => return None
          }
        None => None
      }
      let builder = @column.ColumnBuilder::new_f64(n)
      for i in 0..<n {
        if @buffer.Bitmap::is_valid_total(op_valid, i) {
          @column.ColumnBuilder::push_f64(
            builder,
            clip_one(a.unsafe_get(i), lo, hi, i),
            true,
          )
        } else {
          @column.ColumnBuilder::push_f64(builder, 0.0, false)
        }
      }
      Some(
        Series::from_builder(operand.name(), builder).try_column_to_numeric(),
      )
    }
    // A rider on the I64 buffer (a `Date` clipping against an `Int` bound
    // would clamp raw day-counts) and every non-numeric operand decline
    // the fast pass; the composed kernels raise on those pairs exactly as
    // they did before this pass existed.
    @column.ColumnData::I64(_)
    | @column.ColumnData::Bool(_)
    | @column.ColumnData::Utf8(_)
    | @column.ColumnData::Dec(_) => None
  }
}
