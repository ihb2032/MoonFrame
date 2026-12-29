// Vertical column concatenation: the typed stacking kernel behind
// `DataFrame::vstack` and the engine's batch assembly. Each flat dtype
// copies its dense buffer and validity slot by slot through the shared
// column builders (strings through the view-array concat), so stacking
// never materialises boxed `Scalar` cells; nested and `Null` dtypes keep
// the shared boxed cell builder, the only builder for the shapes that have
// no single flat buffer.

///|
/// Concatenate same-dtype columns into one `Series` named `name`. The
/// caller guarantees every column carries `dtype` (the stack verb checks
/// the frames agree before calling). The result takes the gather-style
/// backend canonicalisation: an all-valid numeric stack lands on `Numeric`,
/// as the boxed path did.
#doc(hidden)
#internal(engine, "MoonFrame execution engine API")
pub fn concat_series(
  columns : ArrayView[Series],
  name : String,
  dtype : @types.DataType,
) -> Series raise @types.DataError {
  let mut total = 0
  for column in columns {
    total = total + column.len()
  }
  match dtype {
    @types.DataType::Int
    | @types.DataType::Date
    | @types.DataType::Timestamp
    | @types.DataType::Duration => {
      let builder = @column.ColumnBuilder::new_i64(dtype, total)
      for column in columns {
        let storage = column.storage()
        let validity = storage.validity()
        let data = storage.data()
        if data is @column.ColumnData::I64(values) {
          for i in 0..<column.len() {
            let valid = @buffer.Bitmap::is_valid_total(validity, i)
            builder.push_i64(if valid { values[i] } else { 0L }, valid)
          }
        }
      }
      Series::from_builder(name, builder).try_column_to_numeric()
    }
    @types.DataType::Float => {
      let builder = @column.ColumnBuilder::new_f64(total)
      for column in columns {
        let storage = column.storage()
        let validity = storage.validity()
        let data = storage.data()
        if data is @column.ColumnData::F64(values) {
          for i in 0..<column.len() {
            let valid = @buffer.Bitmap::is_valid_total(validity, i)
            builder.push_f64(if valid { values[i] } else { 0.0 }, valid)
          }
        }
      }
      Series::from_builder(name, builder).try_column_to_numeric()
    }
    @types.DataType::Bool => {
      let builder = @column.ColumnBuilder::new_bool(total)
      for column in columns {
        let storage = column.storage()
        let validity = storage.validity()
        let data = storage.data()
        if data is @column.ColumnData::Bool(values) {
          for i in 0..<column.len() {
            let valid = @buffer.Bitmap::is_valid_total(validity, i)
            builder.push_bool(if valid { values[i] } else { false }, valid)
          }
        }
      }
      Series::from_builder(name, builder).try_column_to_numeric()
    }
    @types.DataType::Decimal => {
      let builder = @column.ColumnBuilder::new_decimal(total)
      for column in columns {
        let storage = column.storage()
        let validity = storage.validity()
        let data = storage.data()
        if data is @column.ColumnData::Dec(values) {
          for i in 0..<column.len() {
            let valid = @buffer.Bitmap::is_valid_total(validity, i)
            builder.push_decimal(
              if valid {
                values[i]
              } else {
                @types.Dec128::nan()
              },
              valid,
            )
          }
        }
      }
      Series::from_builder(name, builder).try_column_to_numeric()
    }
    @types.DataType::String => {
      let validity = @buffer.BitmapBuilder::new(total)
      let parts : Array[@buffer.StringViewArray] = []
      for column in columns {
        let storage = column.storage()
        let bits = storage.validity()
        let data = storage.data()
        if data is @column.ColumnData::Utf8(values) {
          parts.push(values)
          for i in 0..<column.len() {
            @buffer.BitmapBuilder::push(
              validity,
              @buffer.Bitmap::is_valid_total(bits, i),
            )
          }
        }
      }
      let views = @buffer.StringViewArray::concat(parts)
      let built = @column.BuiltinColumn::from_raw_utf8(
        views,
        @buffer.BitmapBuilder::finish(validity),
      )
      Series::from_builtin(name, built).try_column_to_numeric()
    }
    @types.DataType::Null
    | @types.DataType::List(_)
    | @types.DataType::Struct(_) => {
      let cells : Array[@types.Scalar] = []
      for column in columns {
        for cell in column.to_scalars() {
          cells.push(cell)
        }
      }
      scalars_to_series(dtype, name, cells)
    }
  }
}
