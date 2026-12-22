///|
/// The boolean-logic kernels: Kleene three-valued `&` / `|` (`eval_logic`) and
/// logical negation (`eval_not`). `Bool` operands only — any other dtype
/// raises `TypeMismatch` — and the output is nullable, on the `Builtin`
/// backend. The cell loops read each operand's packed validity bitmap
/// directly and write the result through `ColumnBuilder`, so no dense
/// validity array or `Option`-cell intermediate is materialised.

///|
/// Which boolean connective a `Binary` logic tag asked for. A re-tag of the
/// two logic `BinOp` constructors, the `CmpVerb` pattern: pairing the verb
/// and the cell combiner at the call site left the two halves free to drift
/// (`"and"` with `kleene_or` compiled fine), so the connective is one value
/// here and `eval_logic` derives both halves from it.
priv enum LogicOp {
  And
  Or
}

///|
/// Kleene logic kernel over two equal-length `Bool` operands
/// (post-`broadcast_pair`); `&` and `|` differ only in the nullable cell
/// truth table and the verb their `TypeMismatch` message names — both derived
/// from the one `LogicOp` value. Non-`Bool` operands raise. The output is
/// nullable by nature and lands on the `Builtin` backend.
fn eval_logic(
  left : Series,
  right : Series,
  op : LogicOp,
) -> Series raise @types.DataError {
  let verb = match op {
    LogicOp::And => "and"
    LogicOp::Or => "or"
  }
  match (left.storage().data(), right.storage().data()) {
    (@column.ColumnData::List(_), _)
    | (@column.ColumnData::Struct(_), _)
    | (_, @column.ColumnData::List(_))
    | (_, @column.ColumnData::Struct(_)) =>
      raise @types.DataError::TypeMismatch(
        @types.TypeMismatchDetail::Message(
          "logical '\{verb}' requires Bool operands, got \{left.dtype()} and \{right.dtype()}",
        ),
      )
    (@column.ColumnData::Bool(a), @column.ColumnData::Bool(b)) => {
      let n = a.length()
      let lv = left.storage().validity()
      let rv = right.storage().validity()
      let builder = @column.ColumnBuilder::new_bool(n)
      match op {
        LogicOp::And =>
          for i in 0..<n {
            let lvalid = @buffer.Bitmap::is_valid_total(lv, i)
            let rvalid = @buffer.Bitmap::is_valid_total(rv, i)
            if (lvalid && !a.unsafe_get(i)) || (rvalid && !b.unsafe_get(i)) {
              @column.ColumnBuilder::push_bool(builder, false, true)
            } else if lvalid && rvalid && a.unsafe_get(i) && b.unsafe_get(i) {
              @column.ColumnBuilder::push_bool(builder, true, true)
            } else {
              @column.ColumnBuilder::push_bool(builder, false, false)
            }
          }
        LogicOp::Or =>
          for i in 0..<n {
            let lvalid = @buffer.Bitmap::is_valid_total(lv, i)
            let rvalid = @buffer.Bitmap::is_valid_total(rv, i)
            if (lvalid && a.unsafe_get(i)) || (rvalid && b.unsafe_get(i)) {
              @column.ColumnBuilder::push_bool(builder, true, true)
            } else if lvalid && rvalid && !a.unsafe_get(i) && !b.unsafe_get(i) {
              @column.ColumnBuilder::push_bool(builder, false, true)
            } else {
              @column.ColumnBuilder::push_bool(builder, false, false)
            }
          }
      }
      Series::from_builder(left.name(), builder)
    }
    (
      @column.ColumnData::I64(_)
      | @column.ColumnData::F64(_)
      | @column.ColumnData::Utf8(_)
      | @column.ColumnData::Dec(_),
      _,
    )
    | (
      _,
      @column.ColumnData::I64(_)
      | @column.ColumnData::F64(_)
      | @column.ColumnData::Utf8(_)
      | @column.ColumnData::Dec(_),
    ) =>
      raise @types.DataError::TypeMismatch(
        @types.TypeMismatchDetail::Message(
          "logical '\{verb}' requires Bool operands, got \{left.dtype()} and \{right.dtype()}",
        ),
      )
  }
}

///|
/// Kleene logical negation kernel: `not(true) = false`, `not(false) =
/// true`, `not(null) = null`. Non-`Bool` operands raise. Null slots write the
/// boolean placeholder with a clear validity bit; present slots write the
/// complemented cell.
fn eval_not(operand : Series) -> Series raise @types.DataError {
  match operand.storage().data() {
    @column.ColumnData::List(_) | @column.ColumnData::Struct(_) =>
      raise @types.DataError::TypeMismatch(
        @types.TypeMismatchDetail::Message(
          "logical 'not' requires a Bool operand, got \{operand.dtype()}",
        ),
      )
    @column.ColumnData::Bool(a) => {
      let n = a.length()
      let valid = operand.storage().validity()
      let builder = @column.ColumnBuilder::new_bool(n)
      for i in 0..<n {
        let present = @buffer.Bitmap::is_valid_total(valid, i)
        @column.ColumnBuilder::push_bool(
          builder,
          if present {
            !a.unsafe_get(i)
          } else {
            false
          },
          present,
        )
      }
      Series::from_builder(operand.name(), builder)
    }
    @column.ColumnData::I64(_)
    | @column.ColumnData::F64(_)
    | @column.ColumnData::Utf8(_)
    | @column.ColumnData::Dec(_) =>
      raise @types.DataError::TypeMismatch(
        @types.TypeMismatchDetail::Message(
          "logical 'not' requires a Bool operand, got \{operand.dtype()}",
        ),
      )
  }
}
