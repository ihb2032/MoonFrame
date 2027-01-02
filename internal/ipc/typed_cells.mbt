// The reader's counterpart for the writer: the flat columns a record batch
// encodes straight off their typed buffers instead of through `Scalar`
// cells. `Decimal` and the nested dtypes keep the cell walk (a decimal's
// window is read off its cells; a list or struct recurses through them).

///|
/// One column as the batch encoder reads it: a typed buffer with its
/// validity bitmap for the flat dtypes the writer encodes directly, or
/// the column's cells for `Decimal`, `List`, `Struct`, and the refused
/// `Null`.
priv enum IpcCells {
  Int64s(ArrayView[Int64], @buffer.Bitmap)
  Float64s(ArrayView[Double], @buffer.Bitmap)
  Bools(ArrayView[Bool], @buffer.Bitmap)
  Utf8s(@buffer.StringViewArray, @buffer.Bitmap)
  Dates(ArrayView[Int64], @buffer.Bitmap)
  Scalars(Array[@types.Scalar])
}

///|
#coverage.skip
/// The `I64` buffer of an `Int` / `Timestamp` / `Duration` column; the
/// dtype gate makes the empty fallback unreachable.
fn ipc_i64_data(column : @series.Series) -> ArrayView[Int64] {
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
fn ipc_f64_data(column : @series.Series) -> ArrayView[Double] {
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
fn ipc_bool_data(column : @series.Series) -> ArrayView[Bool] {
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
fn ipc_utf8_data(column : @series.Series) -> @buffer.StringViewArray {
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
/// Decide how a column encodes. `storage().data()` materialises a
/// `Dictionary` / `Constant` column densely (null slots carrying the
/// placeholder) and `storage().validity()` normalises every backend to one
/// bitmap, so each arm reads the same dense typed layout.
fn ipc_cells(column : @series.Series) -> IpcCells {
  let valid = column.storage().validity()
  match column.dtype() {
    @types.DataType::Int => IpcCells::Int64s(ipc_i64_data(column), valid)
    @types.DataType::Float => IpcCells::Float64s(ipc_f64_data(column), valid)
    @types.DataType::Bool => IpcCells::Bools(ipc_bool_data(column), valid)
    @types.DataType::String => IpcCells::Utf8s(ipc_utf8_data(column), valid)
    @types.DataType::Date => IpcCells::Dates(ipc_i64_data(column), valid)
    @types.DataType::Timestamp | @types.DataType::Duration =>
      IpcCells::Int64s(ipc_i64_data(column), valid)
    @types.DataType::Decimal
    | @types.DataType::Null
    | @types.DataType::List(_)
    | @types.DataType::Struct(_) => IpcCells::Scalars(column.to_scalars())
  }
}

///|
/// The cells a `Scalars` plan carries, or the empty array for a typed plan
/// — the schema planner inspects cells only for the `Scalars` shapes.
fn ipc_plan_cells(plan : IpcCells) -> Array[@types.Scalar] {
  match plan {
    IpcCells::Scalars(cells) => cells
    IpcCells::Int64s(_, _)
    | IpcCells::Float64s(_, _)
    | IpcCells::Bools(_, _)
    | IpcCells::Utf8s(_, _)
    | IpcCells::Dates(_, _) => []
  }
}

///|
/// The row count a plan carries.
fn ipc_plan_len(plan : IpcCells) -> Int32 {
  match plan {
    IpcCells::Int64s(data, _) => data.length()
    IpcCells::Float64s(data, _) => data.length()
    IpcCells::Bools(data, _) => data.length()
    IpcCells::Utf8s(views, _) => views.len()
    IpcCells::Dates(data, _) => data.length()
    IpcCells::Scalars(cells) => cells.length()
  }
}

///|
/// The validity buffer of a typed column: empty when nothing is null, as
/// every Arrow writer lays out an all-valid column, otherwise the packed
/// bitmap read off the column's validity.
fn ipc_validity_buffer(valid : @buffer.Bitmap, len : Int32) -> Bytes {
  if valid.null_count() == 0 {
    Bytes::from_array([])
  } else {
    bitmap_of(len, i => @buffer.Bitmap::is_valid_total(valid, i))
  }
}

///|
/// One column of a record batch: its node, its validity, the buffers its
/// values need, and its children's — a parent ahead of its children.
/// A typed plan writes its flat buffer straight off the buffer and
/// validity bitmap; a `Scalars` plan walks the cells.
fn encode_planned_column(
  w : BodyWriter,
  arrow : ArrowType,
  plan : IpcCells,
  column : String,
) -> Unit raise @types.DataError {
  match plan {
    IpcCells::Scalars(cells) => encode_column(w, arrow, cells, column)
    IpcCells::Int64s(data, valid) => {
      let len = data.length()
      w.node(len, valid.null_count())
      w.buffer(ipc_validity_buffer(valid, len))
      let out = FixedArray::make(len * 8, (0 : Byte))
      for i in 0..<len {
        if @buffer.Bitmap::is_valid_total(valid, i) {
          put_le(out, i * 8, data[i].reinterpret_as_uint64(), 8)
        }
      }
      w.buffer(out.unsafe_reinterpret_as_bytes())
    }
    IpcCells::Float64s(data, valid) => {
      let len = data.length()
      w.node(len, valid.null_count())
      w.buffer(ipc_validity_buffer(valid, len))
      let out = FixedArray::make(len * 8, (0 : Byte))
      for i in 0..<len {
        if @buffer.Bitmap::is_valid_total(valid, i) {
          put_le(out, i * 8, data[i].reinterpret_as_uint64(), 8)
        }
      }
      w.buffer(out.unsafe_reinterpret_as_bytes())
    }
    IpcCells::Bools(data, valid) => {
      let len = data.length()
      w.node(len, valid.null_count())
      w.buffer(ipc_validity_buffer(valid, len))
      w.buffer(
        bitmap_of(len, i => @buffer.Bitmap::is_valid_total(valid, i) && data[i]),
      )
    }
    IpcCells::Utf8s(views, valid) => {
      let len = views.len()
      w.node(len, valid.null_count())
      w.buffer(ipc_validity_buffer(valid, len))
      let offsets : Array[Byte] = []
      let data : Array[Byte] = []
      let mut so_far = 0
      push_i32(offsets, 0)
      for i in 0..<len {
        if @buffer.Bitmap::is_valid_total(valid, i) {
          let text = views.get(i)
          check_utf16(text, "a string cell of column \"\{column}\"")
          let bytes = @utf8.encode(text)
          so_far += bytes.length()
          for byte in bytes.iter() {
            data.push(byte)
          }
        }
        push_i32(offsets, so_far)
      }
      w.buffer(Bytes::from_array(offsets))
      w.buffer(Bytes::from_array(data))
    }
    IpcCells::Dates(data, valid) => {
      let len = data.length()
      w.node(len, valid.null_count())
      w.buffer(ipc_validity_buffer(valid, len))
      let out : Array[Byte] = []
      for i in 0..<len {
        if @buffer.Bitmap::is_valid_total(valid, i) {
          let v = data[i]
          // The interchange's date32 is a 32-bit day count; a wider day
          // would silently wrap through the truncating conversion.
          if v < -2147483648L || v > 2147483647L {
            raise cannot_write(
              "column \"\{column}\" holds a day count \{v}, outside the int a date32 rides",
            )
          }
          push_i32(out, v.to_int())
        } else {
          push_i32(out, 0)
        }
      }
      w.buffer(Bytes::from_array(out))
    }
  }
}
