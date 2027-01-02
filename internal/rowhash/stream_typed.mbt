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
