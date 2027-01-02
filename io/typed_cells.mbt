// Typed-buffer views shared by the io writers that spell their cell text
// themselves: each helper reads one physical buffer straight off a column's
// storage, and its caller has already gated on the column's dtype.

///|
#coverage.skip
/// The `I64` buffer of an `Int` column; the dtype gate makes the empty
/// fallback unreachable.
fn typed_i64_data(column : @series.Series) -> ArrayView[Int64] {
  match column.storage().data() {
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
/// The `Double` buffer of a `Float` column; the dtype gate makes the empty
/// fallback unreachable.
fn typed_f64_data(column : @series.Series) -> ArrayView[Double] {
  match column.storage().data() {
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
/// The `Bool` buffer of a `Bool` column; the dtype gate makes the empty
/// fallback unreachable.
fn typed_bool_data(column : @series.Series) -> ArrayView[Bool] {
  match column.storage().data() {
    @column.ColumnData::Bool(raw) => raw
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
/// The encoded string views of a `String` column; the dtype gate makes the
/// empty fallback unreachable.
fn typed_utf8_data(column : @series.Series) -> @buffer.StringViewArray {
  match column.storage().data() {
    @column.ColumnData::Utf8(raw) => raw
    @column.ColumnData::I64(_)
    | @column.ColumnData::F64(_)
    | @column.ColumnData::Bool(_)
    | @column.ColumnData::Dec(_)
    | @column.ColumnData::List(_)
    | @column.ColumnData::Struct(_) => @buffer.StringViewArray::empty()
  }
}

///|
#coverage.skip
/// The `Dec` buffer of a `Decimal` column; the dtype gate makes the empty
/// fallback unreachable.
fn typed_dec_data(column : @series.Series) -> ArrayView[@types.Dec128] {
  match column.storage().data() {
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
