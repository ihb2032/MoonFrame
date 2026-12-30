///|
/// The membership / range predicate kernels behind `Expr::is_in` and
/// `Expr::is_between`. Both yield a nullable `Bool` column, and both reach
/// their semantics — exact `Int`/`Float` comparison, `String` / `Bool`
/// ordering, null propagation, and the `TypeMismatch` on an unorderable pair —
/// from the comparison (`eval_compare`) and Kleene (`eval_logic`) kernels, so
/// they cannot drift from `eq` / `ge` / `le` and the connectives. `is_in` has
/// one exception, `try_fast_is_in`: a hash-set pass for the dtypes where
/// membership is plain equality — `String`, `Bool`, `Int`, `Float`, the
/// same-dtype I64 riders (`Date` / `Timestamp`), and `Decimal` over its own
/// buffer, whose members share the column's dtype. On `Float` the set spells
/// IEEE `==` exactly (a NaN member matches nothing, a NaN cell answers
/// false, the two zeros fold); `Decimal` keys on the canonical value
/// spelling (cohorts equal, both zero signs folded). Nothing with a
/// cross-type subtlety leaves the shared path — the mixed `Int` vs `Float`
/// exactness and the `TypeMismatch` on an incomparable member stay on the
/// general kernel.

///|
/// `is_in`: `true` where the cell equals one of `members`. The general path
/// (below) is an OR of `eq`, seeding the accumulator to `false` where the cell
/// is present and `null` where it is null — so an empty set is "member of
/// nothing" for a present cell and a null cell propagates — then ORing each
/// member's `eq` mask under the Kleene table. A `Null` member has no value to
/// equal (and no column form), so it matches nothing and is skipped; a member
/// whose dtype cannot compare with the column raises `TypeMismatch` from
/// `eval_compare`, exactly as `col.eq(lit(member))` would.
///
/// A `String` / `Bool` / `Int` / `Float` / `Date` / `Timestamp` / `Decimal`
/// column whose members all carry the column's own dtype takes the O(n + m)
/// `try_fast_is_in` fast path instead (decimal members match by canonical
/// value through `dec_key_string`); cross-type comparisons (`Int` vs `Float`
/// members), `Duration`, and nested columns stay on the exact general path.
pub fn eval_is_in(
  operand : Series,
  members : ArrayView[@types.Scalar],
) -> Series raise @types.DataError {
  match try_fast_is_in(operand, members) {
    Some(result) => return result
    None => ()
  }
  let n = operand.len()
  let valid = operand.storage().validity()
  let builder = @column.ColumnBuilder::new_bool(n)
  for i in 0..<n {
    @column.ColumnBuilder::push_bool(
      builder,
      false,
      @buffer.Bitmap::is_valid_total(valid, i),
    )
  }
  let mut acc = Series::from_builder(operand.name(), builder)
  for m in members {
    if m.is_null() {
      continue
    }
    let (lhs, rhs) = broadcast_pair(operand, singleton_series(m))
    let mask = eval_compare(lhs, rhs, CmpVerb::Eq)
    // `acc` and `mask` are both `operand`-tall, so `eval_logic` (which assumes
    // equal-length operands) needs no further broadcast.
    acc = eval_logic(acc, mask, LogicOp::Or)
  }
  acc
}

///|
#coverage.skip
/// Dictionary-domain `is_in`: evaluate membership on the small value set
/// once (through the dense fast path over a temporary value series), then
/// map each row's code to its verdict. `None` defers to the existing dense
/// path (cross-type members stay on the exact general kernel).
fn try_fast_is_in_dictionary(
  operand : Series,
  d : @column.DictionaryColumn,
  members : ArrayView[@types.Scalar],
) -> Series? raise @types.DataError {
  let k = d.dictionary_len()
  let dtype = operand.dtype()
  let data = d.dictionary_data()
  let vals = Array::make(k, @types.Scalar::Null)
  for i in 0..<k {
    vals.unsafe_set(i, @column.scalar_of(dtype, data, i))
  }
  let vals_result : Result[Series, @types.DataError] = Ok(
    Series::from_scalars(operand.name(), vals, dtype~),
  ) catch {
    e => Err(e)
  }
  let vals_series = match vals_result {
    Ok(s) => s
    Err(_) => return None
  }
  let small = match try_fast_is_in(vals_series, members) {
    Some(s) => s
    None => return None
  }
  let small_data = match small.storage().data() {
    @column.ColumnData::Bool(a) => a
    @column.ColumnData::I64(_)
    | @column.ColumnData::F64(_)
    | @column.ColumnData::Utf8(_)
    | @column.ColumnData::Dec(_)
    | @column.ColumnData::List(_)
    | @column.ColumnData::Struct(_) => return None
  }
  let codes = d.codes()
  let valid = operand.storage().validity()
  let n = operand.len()
  let builder = @column.ColumnBuilder::new_bool(n)
  for i in 0..<n {
    if @buffer.Bitmap::is_valid_total(valid, i) {
      let verdict = small_data.unsafe_get(codes[i])
      @column.ColumnBuilder::push_bool(builder, verdict, true)
    } else {
      @column.ColumnBuilder::push_bool(builder, false, false)
    }
  }
  Some(Series::from_builder(operand.name(), builder))
}

///|
/// FNV-1a over a cell's encoded bytes — the zero-copy hash of the Utf8
/// membership table. Members and cells hash their byte views with the same
/// walk, so a prefix/suffix mismatch is rejected by the hash before
/// `cell_eq` reads the payload.
fn string_view_hash(buf : @buffer.StringViewArray, i : Int32) -> UInt64 {
  let view = buf.cell_bytes(i)
  let mut h : UInt64 = 0xCBF29CE484222325UL
  for p in 0..<view.length() {
    h = (h ^ view.at(p).to_uint64()) * 0x100000001b3UL
  }
  h
}

///|
/// String membership over a Utf8 column: members are encoded once into a
/// small view array, then each present cell probes an open-addressed table
/// keyed by the byte hash and verified by `cell_eq` — no per-cell `String`
/// decode. A member whose dtype is not String abandons the fast path, and a
/// null member is skipped, matching `hash_set_is_in`.
fn string_is_in(
  name : String,
  buf : @buffer.StringViewArray,
  valid : @buffer.Bitmap,
  members : ArrayView[@types.Scalar],
) -> Series? raise @types.DataError {
  let member_strings : Array[String] = []
  for m in members {
    match m {
      @types.Scalar::Null => ()
      @types.Scalar::String(v) => member_strings.push(v)
      _ => return None
    }
  }
  let member_view = @buffer.StringViewArray::from_strings(member_strings)
  let m = member_view.len()
  let mut cap = 1
  while cap < m * 2 {
    cap = cap * 2
  }
  let slots : Array[Int32] = Array::make(cap, -1)
  let slot_hashes : Array[UInt64] = Array::make(cap, 0UL)
  let mask = cap - 1
  for j in 0..<m {
    let h = string_view_hash(member_view, j)
    let mut slot = h.to_int() & mask
    while slots[slot] >= 0 {
      slot = (slot + 1) & mask
    }
    slots[slot] = j
    slot_hashes[slot] = h
  }
  let n = buf.len()
  let builder = @column.ColumnBuilder::new_bool(n)
  for i in 0..<n {
    let present = @buffer.Bitmap::is_valid_total(valid, i)
    let mut found = false
    if present {
      let h = string_view_hash(buf, i)
      let mut slot = h.to_int() & mask
      while slots[slot] >= 0 {
        if slot_hashes[slot] == h && buf.cell_eq(i, member_view, slots[slot]) {
          found = true
          break
        }
        slot = (slot + 1) & mask
      }
    }
    @column.ColumnBuilder::push_bool(builder, found, present)
  }
  Some(Series::from_builder(name, builder))
}

///|
/// Fast `is_in` for the dtypes where membership is plain equality:
/// a `String`, `Bool`, `Int`, `Float`, `Date`, `Timestamp`, or `Decimal`
/// column whose members are **all** of that same dtype. Builds an exact
/// membership structure over the (non-null)
/// members once, then tests every cell in a single pass — O(n + m) instead
/// of the general kernel's O(n·m) time and per-member column allocation.
/// `Some(result)` on that fast path; `None` — deferring to the exact
/// `eval_compare` kernel — for any member of a different dtype, so
/// cross-type numeric equality (`Int` vs `Float`, exact across 2^53) and
/// the `TypeMismatch` on an incomparable member stay on that one path. The
/// `Float` set hashes to IEEE `==` semantics: a NaN member is dropped
/// (it could equal nothing), a NaN cell answers false, and `-0.0` folds
/// onto `0.0` — each the same verdict the general path's `eq` gives. A
/// null cell yields null and a null member is skipped, matching the
/// general path.
fn try_fast_is_in(
  operand : Series,
  members : ArrayView[@types.Scalar],
) -> Series? raise @types.DataError {
  if operand.storage() is @column.ColumnStorage::Dictionary(d) {
    return try_fast_is_in_dictionary(operand, d, members)
  }
  let valid = operand.storage().validity()
  let name = operand.name()
  match operand.storage().data() {
    @column.ColumnData::List(_) | @column.ColumnData::Struct(_) =>
      // A nested column takes the general path, whose cell comparison
      // (`eval_compare`'s nested arms) is the membership test itself.
      None
    // Zero-copy: cells probe a hash table of encoded members straight off
    // their byte views, so no per-cell String is materialised.
    @column.ColumnData::Utf8(buf) => string_is_in(name, buf, valid, members)
    // Dtype-gated: a Date column is I64-typed, but its cells must not match
    // Int members through the fast path — the general path compares Scalars,
    // which keep the dtypes distinct.
    @column.ColumnData::I64(data) if operand.dtype() is @types.DataType::Int =>
      hash_set_is_in(name, data, valid, members, m => {
        if m is @types.Scalar::Int(v) {
          Some(v)
        } else {
          None
        }
      })
    @column.ColumnData::Bool(data) => {
      let mut has_true = false
      let mut has_false = false
      for m in members {
        match m {
          @types.Scalar::Bool(b) =>
            if b {
              has_true = true
            } else {
              has_false = true
            }
          @types.Scalar::Null => ()
          _ => return None
        }
      }
      let n = operand.len()
      let builder = @column.ColumnBuilder::new_bool(n)
      for i in 0..<n {
        let present = @buffer.Bitmap::is_valid_total(valid, i)
        let verdict = if present {
          if data.unsafe_get(i) {
            has_true
          } else {
            has_false
          }
        } else {
          false
        }
        @column.ColumnBuilder::push_bool(builder, verdict, present)
      }
      Some(Series::from_builder(name, builder))
    }
    // A `Float` column with all-`Float` members: the same hash-set reading
    // under the exact kernel's IEEE semantics — `-0.0` folds into `+0.0`
    // (they compare equal; the folded key makes the set agree), a `NaN`
    // member is dropped (nothing equals a `NaN`), and a `NaN` cell answers
    // `false` outright rather than probing the set. A cross-type member
    // (an `Int`, exact across 2^53) abandons the fast path as everywhere
    // else.
    @column.ColumnData::F64(data) => {
      let set : @flat_map.FlatHashSet[Double] = @flat_map.FlatHashSet::FlatHashSet([],
      )
      for m in members {
        match m {
          @types.Scalar::Float(v) =>
            if !v.is_nan() {
              ignore(set.insert(if v == 0.0 { 0.0 } else { v }))
            }
          @types.Scalar::Null => ()
          _ => return None
        }
      }
      let n = operand.len()
      let builder = @column.ColumnBuilder::new_bool(n)
      for i in 0..<n {
        let present = @buffer.Bitmap::is_valid_total(valid, i)
        let verdict = present &&
          !data.unsafe_get(i).is_nan() &&
          set.contains(
            if data.unsafe_get(i) == 0.0 {
              0.0
            } else {
              data.unsafe_get(i)
            },
          )
        @column.ColumnBuilder::push_bool(builder, verdict, present)
      }
      Some(Series::from_builder(name, builder))
    }
    // A `Date` / `Timestamp` column (the I64 riders): the cells hash on
    // their raw counts when every member carries the column's own rider
    // dtype. A `Decimal` column takes its own arm below, keyed on the
    // canonical value spelling. A member of any other dtype (an `Int`
    // against a `Date` column) abandons the fast path, which keeps the
    // dtypes distinct exactly as the general path's Scalar comparison does.
    @column.ColumnData::I64(data) => {
      let dtype = operand.dtype()
      hash_set_is_in(name, data, valid, members, m => {
        match (dtype, m) {
          (@types.DataType::Date, @types.Scalar::Date(v)) => Some(v)
          (@types.DataType::Timestamp, @types.Scalar::Timestamp(v)) => Some(v)
          (_, _) => None
        }
      })
    }
    // A Decimal column: the cells and the members both key on the
    // canonical cohort spelling (the `key_cells` fold's own rule), so
    // cohorts match (`1.0` against a set holding `1.00`), ±0 folds, and
    // a NaN member is dropped — nothing equals a NaN — while a NaN cell
    // answers false outright, the Float arm's stance.
    @column.ColumnData::Dec(data) => {
      let set : @flat_map.FlatHashSet[String] = @flat_map.FlatHashSet::FlatHashSet([],
      )
      for m in members {
        match m {
          @types.Scalar::Decimal(v) =>
            if !v.is_nan() {
              ignore(set.insert(@series.dec_key_string(v)))
            }
          @types.Scalar::Null => ()
          _ => return None
        }
      }
      let n = operand.len()
      let builder = @column.ColumnBuilder::new_bool(n)
      for i in 0..<n {
        let present = @buffer.Bitmap::is_valid_total(valid, i)
        let verdict = present &&
          !data.unsafe_get(i).is_nan() &&
          set.contains(@series.dec_key_string(data.unsafe_get(i)))
        @column.ColumnBuilder::push_bool(builder, verdict, present)
      }
      Some(Series::from_builder(name, builder))
    }
  }
}

///|
/// The hash-set membership the three hash-keyed arms of `try_fast_is_in`
/// (`Utf8`, `Int`, and `Date` / `Timestamp`) run:
/// build the set over the members — a null member is skipped, a member whose
/// dtype is not the column's own abandons the fast path (`None`, deferring to
/// the exact kernel where cross-type semantics live) — then answer every
/// valid cell with one set lookup, a null cell with null.
fn[T : Eq + Hash] hash_set_is_in(
  name : String,
  data : ArrayView[T],
  valid : @buffer.Bitmap,
  members : ArrayView[@types.Scalar],
  key_of : (@types.Scalar) -> T?,
) -> Series? {
  let set : @flat_map.FlatHashSet[T] = @flat_map.FlatHashSet::FlatHashSet([])
  for m in members {
    match m {
      @types.Scalar::Null => ()
      _ =>
        match key_of(m) {
          Some(k) => ignore(set.insert(k))
          None => return None
        }
    }
  }
  let n = data.length()
  let builder = @column.ColumnBuilder::new_bool(n)
  for i in 0..<n {
    let present = @buffer.Bitmap::is_valid_total(valid, i)
    @column.ColumnBuilder::push_bool(
      builder,
      present && set.contains(data.unsafe_get(i)),
      present,
    )
  }
  Some(Series::from_builder(name, builder))
}

///|
/// `is_between`: the range test `lo <= x <= hi`, with each endpoint included or
/// excluded per `closed` — `Both` evaluates as `x.ge(lo) & x.le(hi)`, and
/// `Left` / `Right` / `None` swap the corresponding side to a strict `gt` / `lt`
/// — through the shared comparison and Kleene-AND kernels.
/// `x` arrives already evaluated (once) and is shared by both comparisons — the
/// whole reason `IsBetween` is a dedicated node rather than a lowering that
/// would embed the operand's subtree twice.
pub fn eval_is_between(
  x : Series,
  lo : Series,
  hi : Series,
  closed : @types.ClosedInterval,
) -> Series raise @types.DataError {
  // Each end picks its verb from `closed`: an included endpoint compares with
  // `Ge` / `Le`, an excluded one with `Gt` / `Lt`. Both sides then join under
  // the same Kleene `and` the two-comparison lowering would have used.
  let (lower, upper) = match closed {
    @types.ClosedInterval::Both => (CmpVerb::Ge, CmpVerb::Le)
    @types.ClosedInterval::Left => (CmpVerb::Ge, CmpVerb::Lt)
    @types.ClosedInterval::Right => (CmpVerb::Gt, CmpVerb::Le)
    @types.ClosedInterval::None => (CmpVerb::Gt, CmpVerb::Lt)
  }
  let (xl, lol) = broadcast_pair(x, lo)
  let ge = eval_compare(xl, lol, lower)
  let (xh, hil) = broadcast_pair(x, hi)
  let le = eval_compare(xh, hil, upper)
  let (g, l) = broadcast_pair(ge, le)
  eval_logic(g, l, LogicOp::And)
}
