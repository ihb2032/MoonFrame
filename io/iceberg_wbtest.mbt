// Whitebox tests for the Iceberg entry's column matching: a file column
// the table names but does not identify must be refused, while an id-less
// extra column the table does not name is ignored.

///|
test "a parquet column without a field id is refused when the table names it" {
  let schema = @types.Schema::Schema([
    @types.Field::Field("b", @types.DataType::Int),
  ])
  let file_ids : Array[(String, Int64)] = [("a", 1L), ("b", -1L)]
  assert_eq(unowned_file_column(file_ids, schema), Some("b"))
  let outcome : Result[Unit, @types.DataError] = Ok(
    refuse_unowned_file_column(file_ids, schema, "f.parquet"),
  ) catch {
    e => Err(e)
  }
  assert_true(
    outcome is Err(@types.DataError::Unsupported(m)) &&
    m.contains("\"b\" without a field id"),
  )
  // An id-less column the table does not name is an extra column, not a
  // lost one.
  assert_eq(unowned_file_column([("x", -1L)], schema), None)
  // Every column the table names has an id.
  assert_eq(unowned_file_column([("a", 1L), ("b", 2L)], schema), None)
  refuse_unowned_file_column([("a", 1L)], schema, "f.parquet")
}
