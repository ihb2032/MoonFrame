///|
/// The comparison kernel (`eq` / `ne` / `lt` / `le` / `gt` / `ge`). `CmpVerb`
/// re-tags the six comparison `BinOp`s so the cell loop matches
/// exhaustively; `apply_cmp` derives every verdict from the dtype's `lt` / `eq`
/// primitives (so IEEE NaN falls out right — a comparison against NaN is
/// `false`, `ne` `true`), and `compare_cells` adds the null layer. Produces a
/// `Bool` column on the `Builtin` backend.

///|
/// Which comparison a `Binary` comparison tag asked for, carried into the
/// shared cell loop. A re-tag of the six `BinOp` comparison constructors
/// so `compare_cells` can match exhaustively without dead arms for the
/// non-comparison tags (`Add` / `And` / … never reach it); the binary tag
/// dispatch picks the verb when it routes a comparison member.
priv enum CmpVerb {
  Eq
  Ne
  Lt
  Le
  Gt
  Ge
}

///|
/// One comparison verdict from the dtype's `lt` / `eq` primitives, shared
/// by the nullable cell loop (`compare_cells`) and `eval_compare`'s
/// all-valid `Numeric` fast arms. Everything derives from `lt` / `eq` with
/// arguments in both orders — `Gt` is `lt(y, x)`, not `!(lt ∨ eq)` — so
/// IEEE NaN falls out right: `eq` / `lt` against NaN are `false`, hence
/// `Ne` is `true` and every ordering comparison is `false`.
fn[T] CmpVerb::apply_cmp(
  self : CmpVerb,
  lt : (T, T) -> Bool,
  eq : (T, T) -> Bool,
  x : T,
  y : T,
) -> Bool {
  match self {
    CmpVerb::Eq => eq(x, y)
    CmpVerb::Ne => !eq(x, y)
    CmpVerb::Lt => lt(x, y)
    CmpVerb::Le => lt(x, y) || eq(x, y)
    CmpVerb::Gt => lt(y, x)
    CmpVerb::Ge => lt(y, x) || eq(x, y)
  }
}

///|
/// Transpose a comparison verb so `a verb b` becomes `b transpose(verb) a`
/// (`Lt`↔`Gt`, `Le`↔`Ge`; `Eq` / `Ne` are symmetric). Lets the
/// `Float`-vs-`Int` arm reuse the `Int`-vs-`Float` verdict with the operands
/// swapped.
fn CmpVerb::transpose_verb(self : CmpVerb) -> CmpVerb {
  match self {
    CmpVerb::Eq => CmpVerb::Eq
    CmpVerb::Ne => CmpVerb::Ne
    CmpVerb::Lt => CmpVerb::Gt
    CmpVerb::Le => CmpVerb::Ge
    CmpVerb::Gt => CmpVerb::Lt
    CmpVerb::Ge => CmpVerb::Le
  }
}

///|
/// One comparison verdict between an `Int64` cell and a `Double` cell,
/// **exact** — no `Int`→`Double` promotion, so it mirrors `Scalar`'s
/// mixed-numeric arms and avoids the `2^53` collisions the Float64-supertype
/// widening would produce. NaN falls out right through the `@numeric`
/// primitives (every comparison with it is `false`).
fn CmpVerb::cmp_int_double(self : CmpVerb, a : Int64, b : Double) -> Bool {
  match self {
    CmpVerb::Eq => @numeric.int64_eq_double(a, b)
    CmpVerb::Ne => !@numeric.int64_eq_double(a, b)
    CmpVerb::Lt => @numeric.int64_lt_double(a, b)
    CmpVerb::Le =>
      @numeric.int64_lt_double(a, b) || @numeric.int64_eq_double(a, b)
    CmpVerb::Gt => @numeric.double_lt_int64(b, a)
    CmpVerb::Ge =>
      @numeric.double_lt_int64(b, a) || @numeric.int64_eq_double(a, b)
  }
}

///|
/// Direct `CmpVerb` verdict over two `Int64` cells — the scalar form the
/// target helpers and the nullable cell loop read, with the same `lt` / `eq`
/// derivation as `apply_cmp`.
fn cmp_i64(verb : CmpVerb, x : Int64, y : Int64) -> Bool {
  match verb {
    CmpVerb::Eq => x == y
    CmpVerb::Ne => x != y
    CmpVerb::Lt => x < y
    CmpVerb::Le => x < y || x == y
    CmpVerb::Gt => y < x
    CmpVerb::Ge => y < x || x == y
  }
}

///|
/// Direct `CmpVerb` verdict over two `Double` cells, IEEE `NaN` included
/// through `<` / `==` (every comparison against `NaN` is false, `Ne` true).
fn cmp_f64(verb : CmpVerb, x : Double, y : Double) -> Bool {
  match verb {
    CmpVerb::Eq => x == y
    CmpVerb::Ne => !(x == y)
    CmpVerb::Lt => x < y
    CmpVerb::Le => x < y || x == y
    CmpVerb::Gt => y < x
    CmpVerb::Ge => y < x || x == y
  }
}

///|
/// Comparison kernel over two equal-length operands (post-`broadcast_pair`),
/// producing a nullable `Bool` column through `ColumnBuilder`. The null layer
/// is the word-level conjunction of the two operand validity bitmaps (no dense
/// boolean masks); each present cell runs the shared `CmpVerb` verdict, so
/// Null and IEEE `NaN` behaviour are `apply_cmp`'s. This kernel is the one
/// home of the cell comparison matrix: `Int ↔ Float` compare **exactly** (no
/// `Int`→`Double` promotion), `String` compares by UTF-8 byte order (prefix-first over the string-view cells, equal to code-point order)
/// (dictionary order), `Bool` orders `false < true`, and same-dtype `Date` /
/// `Timestamp` / `Duration` / `Decimal` / `List` / `Struct` compare by their
/// own order. Any other pairing raises `TypeMismatch`.
fn eval_compare(
  left : Series,
  right : Series,
  verb : CmpVerb,
) -> Series raise @types.DataError {
  match (left.storage(), right.storage()) {
    (@column.ColumnStorage::Numeric(x), @column.ColumnStorage::Numeric(y)) =>
      return match (x.numeric_data(), y.numeric_data()) {
        (@column.NumericData::Int(a), @column.NumericData::Int(b)) => {
          let n = a.length()
          let out = Array::make(n, false)
          fast_i64_cmp_into(verb, a, b, out)
          Series::from_raw_all_valid_bools(left.name(), out.exact_view())
        }
        (@column.NumericData::Int(a), @column.NumericData::Float(b)) => {
          let n = a.length()
          let out = Array::make(n, false)
          for i in 0..<n {
            out.unsafe_set(
              i,
              verb.cmp_int_double(a.unsafe_get(i), b.unsafe_get(i)),
            )
          }
          Series::from_raw_all_valid_bools(left.name(), out.exact_view())
        }
        (@column.NumericData::Float(a), @column.NumericData::Int(b)) => {
          let n = a.length()
          let out = Array::make(n, false)
          let transposed = verb.transpose_verb()
          for i in 0..<n {
            out.unsafe_set(
              i,
              transposed.cmp_int_double(b.unsafe_get(i), a.unsafe_get(i)),
            )
          }
          Series::from_raw_all_valid_bools(left.name(), out.exact_view())
        }
        (@column.NumericData::Float(a), @column.NumericData::Float(b)) => {
          let n = a.length()
          let out = Array::make(n, false)
          fast_f64_cmp_into(verb, a, b, out)
          Series::from_raw_all_valid_bools(left.name(), out.exact_view())
        }
      }
    (@column.ColumnStorage::Builtin(_), _)
    | (_, @column.ColumnStorage::Builtin(_))
    | (@column.ColumnStorage::Constant(_), _)
    | (_, @column.ColumnStorage::Constant(_))
    | (@column.ColumnStorage::Dictionary(_), _)
    | (_, @column.ColumnStorage::Dictionary(_)) => ()
  }
  match constant_compare(left, right, verb) {
    Some(s) => return s
    None => ()
  }
  let valid = combined_validity(left, right, min_len(left.len(), right.len()))
  match (left.storage().data(), right.storage().data()) {
    // Two nested columns of one dtype compare cell by cell: equal through
    // `Scalar`'s own structural equality, ordered through the total order the
    // sort key and the extremum reducers read.
    (@column.ColumnData::List(_), @column.ColumnData::List(_))
    | (@column.ColumnData::Struct(_), @column.ColumnData::Struct(_)) if left
      .dtype()
      .comparable_with(right.dtype()) => {
      let a = left.to_scalars()
      let b = right.to_scalars()
      let n = a.length()
      let builder = @column.ColumnBuilder::new_bool(n)
      for i in 0..<n {
        if @buffer.Bitmap::is_valid_total(valid, i) {
          @column.ColumnBuilder::push_bool(
            builder,
            verb.apply_cmp(
              (x : @types.Scalar, y : @types.Scalar) => {
                @series.cmp_scalar_total(x, y) < 0
              },
              (x : @types.Scalar, y : @types.Scalar) => x == y,
              a.unsafe_get(i),
              b.unsafe_get(i),
            ),
            true,
          )
        } else {
          @column.ColumnBuilder::push_bool(builder, false, false)
        }
      }
      Series::from_builder(left.name(), builder)
    }
    (@column.ColumnData::I64(a), @column.ColumnData::I64(b)) if left
      .dtype()
      .comparable_with(right.dtype()) => {
      let n = a.length()
      let builder = @column.ColumnBuilder::new_bool(n)
      for i in 0..<n {
        if @buffer.Bitmap::is_valid_total(valid, i) {
          @column.ColumnBuilder::push_bool(
            builder,
            cmp_i64(verb, a.unsafe_get(i), b.unsafe_get(i)),
            true,
          )
        } else {
          @column.ColumnBuilder::push_bool(builder, false, false)
        }
      }
      Series::from_builder(left.name(), builder)
    }
    (@column.ColumnData::I64(a), @column.ColumnData::F64(b)) if left
      .dtype()
      .comparable_with(right.dtype()) => {
      let n = a.length()
      let builder = @column.ColumnBuilder::new_bool(n)
      for i in 0..<n {
        if @buffer.Bitmap::is_valid_total(valid, i) {
          @column.ColumnBuilder::push_bool(
            builder,
            verb.cmp_int_double(a.unsafe_get(i), b.unsafe_get(i)),
            true,
          )
        } else {
          @column.ColumnBuilder::push_bool(builder, false, false)
        }
      }
      Series::from_builder(left.name(), builder)
    }
    (@column.ColumnData::F64(a), @column.ColumnData::I64(b)) if left
      .dtype()
      .comparable_with(right.dtype()) => {
      let n = a.length()
      let transposed = verb.transpose_verb()
      let builder = @column.ColumnBuilder::new_bool(n)
      for i in 0..<n {
        if @buffer.Bitmap::is_valid_total(valid, i) {
          @column.ColumnBuilder::push_bool(
            builder,
            transposed.cmp_int_double(b.unsafe_get(i), a.unsafe_get(i)),
            true,
          )
        } else {
          @column.ColumnBuilder::push_bool(builder, false, false)
        }
      }
      Series::from_builder(left.name(), builder)
    }
    (@column.ColumnData::F64(a), @column.ColumnData::F64(b)) => {
      let n = a.length()
      let builder = @column.ColumnBuilder::new_bool(n)
      for i in 0..<n {
        if @buffer.Bitmap::is_valid_total(valid, i) {
          @column.ColumnBuilder::push_bool(
            builder,
            cmp_f64(verb, a.unsafe_get(i), b.unsafe_get(i)),
            true,
          )
        } else {
          @column.ColumnBuilder::push_bool(builder, false, false)
        }
      }
      Series::from_builder(left.name(), builder)
    }
    (@column.ColumnData::Bool(a), @column.ColumnData::Bool(b)) => {
      let n = a.length()
      let builder = @column.ColumnBuilder::new_bool(n)
      for i in 0..<n {
        if @buffer.Bitmap::is_valid_total(valid, i) {
          @column.ColumnBuilder::push_bool(
            builder,
            verb.apply_cmp(
              (x : Bool, y : Bool) => !x && y,
              (x : Bool, y : Bool) => x == y,
              a.unsafe_get(i),
              b.unsafe_get(i),
            ),
            true,
          )
        } else {
          @column.ColumnBuilder::push_bool(builder, false, false)
        }
      }
      Series::from_builder(left.name(), builder)
    }
    (@column.ColumnData::Utf8(a), @column.ColumnData::Utf8(b)) => {
      // Prefix-first cell comparison over the string-view buffers: no
      // decode, and cells whose first four bytes differ never touch the
      // payload. Byte order equals code-point order, so the verdict matches
      // the decoded string order cell for cell.
      let n = a.len()
      let builder = @column.ColumnBuilder::new_bool(n)
      for i in 0..<n {
        if @buffer.Bitmap::is_valid_total(valid, i) {
          let c = a.cell_cmp(i, b, i)
          @column.ColumnBuilder::push_bool(
            builder,
            verb.apply_cmp(
              (x : Int32, y : Int32) => x < y,
              (x : Int32, y : Int32) => x == y,
              c,
              0,
            ),
            true,
          )
        } else {
          @column.ColumnBuilder::push_bool(builder, false, false)
        }
      }
      Series::from_builder(left.name(), builder)
    }
    (@column.ColumnData::Dec(a), @column.ColumnData::Dec(b)) => {
      let n = a.length()
      let builder = @column.ColumnBuilder::new_bool(n)
      for i in 0..<n {
        if @buffer.Bitmap::is_valid_total(valid, i) {
          @column.ColumnBuilder::push_bool(
            builder,
            verb.apply_cmp(
              (x : @types.Dec128, y : @types.Dec128) => x.lt(y),
              (x : @types.Dec128, y : @types.Dec128) => x.equal(y),
              a.unsafe_get(i),
              b.unsafe_get(i),
            ),
            true,
          )
        } else {
          @column.ColumnBuilder::push_bool(builder, false, false)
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
      | @column.ColumnData::Dec(_)
      | @column.ColumnData::List(_)
      | @column.ColumnData::Struct(_),
      _,
    )
    | (
      _,
      @column.ColumnData::Bool(_)
      | @column.ColumnData::Utf8(_)
      | @column.ColumnData::Dec(_)
      | @column.ColumnData::List(_)
      | @column.ColumnData::Struct(_),
    ) => raise binary_type_mismatch_error("compare", left, right)
  }
}
