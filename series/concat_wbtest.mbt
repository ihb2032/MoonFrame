// Whitebox pins for `concat_series`: each flat dtype stacks typed buffers
// across plain, nullable, empty and Constant inputs into the same cells and
// backend the boxed builder produced, and nested columns keep the boxed
// fallback.

///|
fn concat_boxed(
  columns : Array[Series],
  name : String,
  dtype : @types.DataType,
) -> Series raise {
  let cells : Array[@types.Scalar] = []
  for c in columns {
    for cell in c.to_scalars() {
      cells.push(cell)
    }
  }
  scalars_to_series(dtype, name, cells)
}

///|
fn check_concat(
  columns : Array[Series],
  name : String,
  dtype : @types.DataType,
) -> Unit raise {
  let got = concat_series(columns, name, dtype)
  let expected = concat_boxed(columns, name, dtype)
  assert_eq(got.name(), name)
  assert_eq(got.dtype(), dtype)
  assert_eq(got.len(), expected.len())
  assert_eq(got.to_scalars(), expected.to_scalars())
  assert_eq(got.storage_kind(), expected.storage_kind())
}

///|
test "concat_series stacks every flat dtype across plain, nullable, empty and constant columns" {
  check_concat(
    [
      Series::from_ints("v", [1L, 2L, 3L]),
      Series::from_int_options("v", [None, Some(-4L)]),
      Series::from_int_options("v", []),
      const_series("v", @types.DataType::Int, @types.Scalar::Int(9L), 2),
    ],
    "v",
    @types.DataType::Int,
  )
  check_concat(
    [
      Series::from_floats("v", [1.5, -0.0]),
      Series::from_float_options("v", [None, Some(2.5)]),
      Series::from_float_options("v", []),
      const_series("v", @types.DataType::Float, @types.Scalar::Float(0.25), 1),
    ],
    "v",
    @types.DataType::Float,
  )
  check_concat(
    [
      Series::from_bools("v", [true]),
      Series::from_bool_options("v", [None, Some(false)]),
      Series::from_bool_options("v", []),
      const_series("v", @types.DataType::Bool, @types.Scalar::Bool(true), 1),
    ],
    "v",
    @types.DataType::Bool,
  )
  check_concat(
    [
      Series::from_strings("v", [
        "ab", "a-long-payload-string-over-twelve-bytes",
      ]),
      Series::from_string_options("v", [None, Some("x")]),
      Series::from_string_options("v", []),
      const_series("v", @types.DataType::String, @types.Scalar::String("zz"), 2),
    ],
    "v",
    @types.DataType::String,
  )
  check_concat(
    [
      Series::from_decimals("v", [
        Some(@types.Dec128::of_int64_scale(15L, scale=1)),
      ]),
      Series::from_decimals("v", [
        None,
        Some(@types.Dec128::of_int64_scale(25L, scale=2)),
      ]),
    ],
    "v",
    @types.DataType::Decimal,
  )
  check_concat(
    [
      Series::from_date_options("v", [Some(3L), None]),
      Series::from_date_options("v", [Some(7L)]),
    ],
    "v",
    @types.DataType::Date,
  )
  check_concat(
    [
      Series::from_timestamp_options("v", [Some(3L), None]),
      Series::from_timestamp_options("v", [Some(7L)]),
    ],
    "v",
    @types.DataType::Timestamp,
  )
  check_concat(
    [
      Series::from_duration_options("v", [Some(3L), None]),
      Series::from_duration_options("v", [Some(7L)]),
    ],
    "v",
    @types.DataType::Duration,
  )
}

///|
test "concat_series keeps nested columns on the boxed builder" {
  let list_dtype = @types.DataType::List(@types.DataType::Int)
  let first = Series::from_scalars(
    "v",
    [
      @types.Scalar::List(@types.ListValue::ListValue([@types.Scalar::Int(1)])),
      @types.Scalar::Null,
    ],
    dtype=list_dtype,
  )
  let second = Series::from_scalars(
    "v",
    [
      @types.Scalar::List(
        @types.ListValue::ListValue([@types.Scalar::Int(2), @types.Scalar::Null]),
      ),
    ],
    dtype=list_dtype,
  )
  check_concat([first, second], "v", list_dtype)
}
