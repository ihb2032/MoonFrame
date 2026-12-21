///|
/// Test helper: build an all-valid `Int` column through the builder, the
/// replacement for the removed copying `Int` constructor.
fn test_ints(values : Array[Int64]) -> BuiltinColumn {
  let b = ColumnBuilder::new_i64(@types.DataType::Int, values.length())
  for v in values {
    b.push_i64(v, true)
  }
  b.finish()
}
