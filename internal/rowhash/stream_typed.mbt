// Typed-buffer views for the streaming accumulators: each helper reads a
// column's physical buffer straight off its storage, and the state's
// creation gate guarantees the shape, so the fallbacks are unreachable.

///|
#coverage.skip
/// The `I64` buffer of an integer-sum state's column; the creation gate
/// admits only `I64` buffers for that state, so the empty fallback is
/// unreachable.
fn stream_i64_data(storage : @column.ColumnStorage) -> ArrayView[Int64] {
  match storage.data() {
    @column.ColumnData::I64(raw) => raw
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
/// The `Double` buffer of a float-sum state's column; the creation gate
/// admits only `F64` buffers for that state, so the empty fallback is
/// unreachable.
fn stream_f64_data(storage : @column.ColumnStorage) -> ArrayView[Double] {
  match storage.data() {
    @column.ColumnData::F64(raw) => raw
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
/// The `Dec` buffer of a decimal-sum state's column; the creation gate
/// admits only `Dec` buffers for that state, so the empty fallback is
/// unreachable.
fn stream_dec_data(storage : @column.ColumnStorage) -> ArrayView[@types.Dec128] {
  match storage.data() {
    @column.ColumnData::Dec(raw) => raw
    @column.ColumnData::I64(_)
    | @column.ColumnData::F64(_)
    | @column.ColumnData::Bool(_)
    | @column.ColumnData::Utf8(_)
    | @column.ColumnData::List(_)
    | @column.ColumnData::Struct(_) => {
      let empty : Array[@types.Dec128] = []
      empty.exact_view()
    }
  }
}

///|
/// The numeric source of a mean / variance / order-statistic state's
/// column: an `I64` buffer of a numeric dtype widens to `Double`, an `F64`
/// buffer reads directly.
priv enum StreamNumeric {
  Ints(ArrayView[Int64])
  Floats(ArrayView[Double])
}

///|
#coverage.skip
/// The numeric source of a mean / variance / order-statistic state's
/// column; the creation gate admits only an `I64` numeric or an `F64`
/// buffer for those states, so the empty fallback is unreachable (and a
/// mismatched push reads no rows).
fn stream_numeric_source(storage : @column.ColumnStorage) -> StreamNumeric {
  match storage.data() {
    @column.ColumnData::I64(a) if storage.dtype().is_numeric() =>
      StreamNumeric::Ints(a)
    @column.ColumnData::F64(a) => StreamNumeric::Floats(a)
    @column.ColumnData::I64(_)
    | @column.ColumnData::Bool(_)
    | @column.ColumnData::Utf8(_)
    | @column.ColumnData::Dec(_)
    | @column.ColumnData::List(_)
    | @column.ColumnData::Struct(_) => {
      let empty : Array[Double] = []
      StreamNumeric::Floats(empty.exact_view())
    }
  }
}

///|
#coverage.skip
/// The `Int64` payload of a best cell stored by the `I64` extrema states;
/// the states store only the `Int` / `Date` / `Timestamp` / `Duration`
/// variants, so the other arms are unreachable.
fn i64_cell_payload(cell : @types.Scalar) -> Int64 {
  match cell {
    @types.Scalar::Int(v)
    | @types.Scalar::Date(v)
    | @types.Scalar::Timestamp(v)
    | @types.Scalar::Duration(v) => v
    @types.Scalar::Float(_)
    | @types.Scalar::Bool(_)
    | @types.Scalar::String(_)
    | @types.Scalar::Decimal(_)
    | @types.Scalar::List(_)
    | @types.Scalar::Struct(_)
    | @types.Scalar::Null => 0L
  }
}

///|
#coverage.skip
/// The `Double` payload of a best cell stored by the `Float` extrema
/// states; the states store only the `Float` variant.
fn f64_cell_payload(cell : @types.Scalar) -> Double {
  match cell {
    @types.Scalar::Float(v) => v
    @types.Scalar::Int(_)
    | @types.Scalar::Bool(_)
    | @types.Scalar::String(_)
    | @types.Scalar::Date(_)
    | @types.Scalar::Timestamp(_)
    | @types.Scalar::Duration(_)
    | @types.Scalar::Decimal(_)
    | @types.Scalar::List(_)
    | @types.Scalar::Struct(_)
    | @types.Scalar::Null => 0.0
  }
}

///|
#coverage.skip
/// The `Dec128` payload of a best cell stored by the `Decimal` extrema
/// states; the states store only the `Decimal` variant.
fn dec_cell_payload(cell : @types.Scalar) -> @types.Dec128 {
  match cell {
    @types.Scalar::Decimal(v) => v
    @types.Scalar::Int(_)
    | @types.Scalar::Float(_)
    | @types.Scalar::Bool(_)
    | @types.Scalar::String(_)
    | @types.Scalar::Date(_)
    | @types.Scalar::Timestamp(_)
    | @types.Scalar::Duration(_)
    | @types.Scalar::List(_)
    | @types.Scalar::Struct(_)
    | @types.Scalar::Null => @types.Dec128::zero()
  }
}

///|
#coverage.skip
/// The `Bool` payload of a best cell stored by the `Bool` extrema states;
/// the states store only the `Bool` variant.
fn bool_cell_payload(cell : @types.Scalar) -> Bool {
  match cell {
    @types.Scalar::Bool(v) => v
    @types.Scalar::Int(_)
    | @types.Scalar::Float(_)
    | @types.Scalar::String(_)
    | @types.Scalar::Date(_)
    | @types.Scalar::Timestamp(_)
    | @types.Scalar::Duration(_)
    | @types.Scalar::Decimal(_)
    | @types.Scalar::List(_)
    | @types.Scalar::Struct(_)
    | @types.Scalar::Null => false
  }
}

///|
/// Fold one batch into a `min` / `max` state: the flat physical buffers
/// compare straight off their typed values (only a new best materialises
/// a `Scalar`), while `String` and nested columns walk the generic scalar
/// comparison.
fn push_extrema(
  storage : @column.ColumnStorage,
  group_of : ArrayView[Int32],
  want_min : Bool,
  best : Array[@types.Scalar],
  seen : Array[Bool],
) -> Unit {
  let validity = storage.validity()
  match storage.data() {
    @column.ColumnData::I64(a) => {
      let dtype = storage.dtype()
      for i in 0..<a.length() {
        if @buffer.Bitmap::is_valid_total(validity, i) {
          let v = a[i]
          let g = group_of[i]
          if !seen[g] {
            seen[g] = true
            best[g] = lifted_i64_cell(dtype, v)
          } else {
            let cur = i64_cell_payload(best[g])
            if (want_min && v < cur) || (!want_min && v > cur) {
              best[g] = lifted_i64_cell(dtype, v)
            }
          }
        }
      }
    }
    @column.ColumnData::F64(a) =>
      for i in 0..<a.length() {
        let v = a[i]
        if @buffer.Bitmap::is_valid_total(validity, i) && !v.is_nan() {
          let g = group_of[i]
          if !seen[g] {
            seen[g] = true
            best[g] = @types.Scalar::Float(v)
          } else {
            let cur = f64_cell_payload(best[g])
            if (want_min && v < cur) || (!want_min && v > cur) {
              best[g] = @types.Scalar::Float(v)
            }
          }
        }
      }
    @column.ColumnData::Dec(a) =>
      for i in 0..<a.length() {
        let v = a[i]
        if @buffer.Bitmap::is_valid_total(validity, i) && !v.is_nan() {
          let g = group_of[i]
          if !seen[g] {
            seen[g] = true
            best[g] = @types.Scalar::Decimal(v)
          } else {
            let c = v.cmp_total(dec_cell_payload(best[g]))
            if (want_min && c < 0) || (!want_min && c > 0) {
              best[g] = @types.Scalar::Decimal(v)
            }
          }
        }
      }
    @column.ColumnData::Bool(a) =>
      for i in 0..<a.length() {
        if @buffer.Bitmap::is_valid_total(validity, i) {
          let v = a[i]
          let g = group_of[i]
          if !seen[g] {
            seen[g] = true
            best[g] = @types.Scalar::Bool(v)
          } else {
            let cur = bool_cell_payload(best[g])
            if (want_min && !v && cur) || (!want_min && v && !cur) {
              best[g] = @types.Scalar::Bool(v)
            }
          }
        }
      }
    @column.ColumnData::Utf8(_)
    | @column.ColumnData::List(_)
    | @column.ColumnData::Struct(_) =>
      for i in 0..<storage.len() {
        let cell = @column.storage_get_total(storage, i)
        if cell is @types.Scalar::Null {
          continue
        }
        let g = group_of[i]
        if !seen[g] {
          seen[g] = true
          best[g] = cell
        } else {
          let c = @series.cmp_scalar_total(cell, best[g])
          if (want_min && c < 0) || (!want_min && c > 0) {
            best[g] = cell
          }
        }
      }
  }
}

///|
/// Fold one batch into an `arg_min` / `arg_max` state: the flat physical
/// buffers compare straight off their typed values, while `String` and
/// nested columns walk the generic scalar comparison. Each row advances
/// its group's row counter first, so a skipped cell still counts toward
/// the group-local position.
fn push_arg_extrema(
  storage : @column.ColumnStorage,
  group_of : ArrayView[Int32],
  want_min : Bool,
  best : Array[@types.Scalar],
  best_ks : Array[Int64],
  row_counts : Array[Int64],
) -> Unit {
  let validity = storage.validity()
  match storage.data() {
    @column.ColumnData::I64(a) => {
      let dtype = storage.dtype()
      for i in 0..<a.length() {
        let g = group_of[i]
        let k = row_counts[g]
        row_counts[g] = k + 1
        if @buffer.Bitmap::is_valid_total(validity, i) {
          let v = a[i]
          if best_ks[g] < 0 {
            best[g] = lifted_i64_cell(dtype, v)
            best_ks[g] = k
          } else if (want_min && v < i64_cell_payload(best[g])) ||
            (!want_min && v > i64_cell_payload(best[g])) {
            best[g] = lifted_i64_cell(dtype, v)
            best_ks[g] = k
          }
        }
      }
    }
    @column.ColumnData::F64(a) =>
      for i in 0..<a.length() {
        let g = group_of[i]
        let k = row_counts[g]
        row_counts[g] = k + 1
        let v = a[i]
        if @buffer.Bitmap::is_valid_total(validity, i) && !v.is_nan() {
          if best_ks[g] < 0 {
            best[g] = @types.Scalar::Float(v)
            best_ks[g] = k
          } else {
            let cur = f64_cell_payload(best[g])
            if (want_min && v < cur) || (!want_min && v > cur) {
              best[g] = @types.Scalar::Float(v)
              best_ks[g] = k
            }
          }
        }
      }
    @column.ColumnData::Dec(a) =>
      for i in 0..<a.length() {
        let g = group_of[i]
        let k = row_counts[g]
        row_counts[g] = k + 1
        let v = a[i]
        if @buffer.Bitmap::is_valid_total(validity, i) && !v.is_nan() {
          if best_ks[g] < 0 {
            best[g] = @types.Scalar::Decimal(v)
            best_ks[g] = k
          } else {
            let c = v.cmp_total(dec_cell_payload(best[g]))
            if (want_min && c < 0) || (!want_min && c > 0) {
              best[g] = @types.Scalar::Decimal(v)
              best_ks[g] = k
            }
          }
        }
      }
    @column.ColumnData::Bool(a) =>
      for i in 0..<a.length() {
        let g = group_of[i]
        let k = row_counts[g]
        row_counts[g] = k + 1
        if @buffer.Bitmap::is_valid_total(validity, i) {
          let v = a[i]
          if best_ks[g] < 0 {
            best[g] = @types.Scalar::Bool(v)
            best_ks[g] = k
          } else {
            let cur = bool_cell_payload(best[g])
            if (want_min && !v && cur) || (!want_min && v && !cur) {
              best[g] = @types.Scalar::Bool(v)
              best_ks[g] = k
            }
          }
        }
      }
    @column.ColumnData::Utf8(_)
    | @column.ColumnData::List(_)
    | @column.ColumnData::Struct(_) =>
      for i in 0..<storage.len() {
        let g = group_of[i]
        let k = row_counts[g]
        row_counts[g] = k + 1
        let cell = @column.storage_get_total(storage, i)
        if cell is @types.Scalar::Null {
          continue
        }
        if best_ks[g] < 0 {
          best[g] = cell
          best_ks[g] = k
        } else {
          let c = @series.cmp_scalar_total(cell, best[g])
          if (want_min && c < 0) || (!want_min && c > 0) {
            best[g] = cell
            best_ks[g] = k
          }
        }
      }
  }
}

///|
/// The lifted `Scalar` of an `I64` extremum value: the rider variant for a
/// `Date` / `Timestamp` / `Duration` column, `Int` otherwise.
fn lifted_i64_cell(dtype : @types.DataType, v : Int64) -> @types.Scalar {
  match dtype.i64_rider_scalar(v) {
    Some(scalar) => scalar
    None => @types.Scalar::Int(v)
  }
}
