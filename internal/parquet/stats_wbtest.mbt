// Whitebox pins for parquet statistics: encoding / decoding one bound value,
// per-column group statistics for every supported dtype, the footer
// statistics writer round-trip, and the row-group statistics reader.

///|
fn bytes_i64_stats(v : Int64) -> Bytes {
  stat_le_bytes(v, 8)
}

///|
test "parquet statistics decode each physical bound shape" {
  let int_map = dtype_map(@types.DataType::Int).unwrap()
  let b8 = stat_le_bytes(123L, 8)
  assert_eq(decode_stat_scalar(int_map, b8), Some(@types.Scalar::Int(123L)))
  assert_true(decode_stat_scalar(int_map, Bytes::from_array([1])) is None)
  let date_map = dtype_map(@types.DataType::Date).unwrap()
  let b4 = stat_le_bytes(3L, 4)
  assert_eq(decode_stat_scalar(date_map, b4), Some(@types.Scalar::Date(3L)))
  assert_true(decode_stat_scalar(date_map, b8) is None)
  let timestamp_map = dtype_map(@types.DataType::Timestamp).unwrap()
  assert_eq(
    decode_stat_scalar(timestamp_map, stat_le_bytes(9L, 8)),
    Some(@types.Scalar::Timestamp(9L)),
  )
  let float_map = dtype_map(@types.DataType::Float).unwrap()
  let fbytes = stat_le_bytes(
    1.5.reinterpret_as_uint64().reinterpret_as_int64(),
    8,
  )
  assert_eq(
    decode_stat_scalar(float_map, fbytes),
    Some(@types.Scalar::Float(1.5)),
  )
  assert_true(decode_stat_scalar(float_map, b4) is None)
  let nan = 0.0 / 0.0
  let nan_bytes = stat_le_bytes(
    nan.reinterpret_as_uint64().reinterpret_as_int64(),
    8,
  )
  assert_true(decode_stat_scalar(float_map, nan_bytes) is None)
  let bool_map = dtype_map(@types.DataType::Bool).unwrap()
  assert_eq(
    decode_stat_scalar(bool_map, Bytes::from_array([b'\x01'])),
    Some(@types.Scalar::Bool(true)),
  )
  assert_true(
    decode_stat_scalar(bool_map, Bytes::from_array([b'\x00', b'\x01'])) is None,
  )
  let str_map = dtype_map(@types.DataType::String).unwrap()
  assert_true(decode_stat_scalar(str_map, Bytes::from_array([b'a'])) is None)
  let flba_map = dtype_map(@types.DataType::Decimal).unwrap()
  flba_map.physical = FlbaP
  assert_true(decode_stat_scalar(flba_map, b8) is None)
}

///|
test "decode_column_stats keeps usable bounds and null count" {
  let int_map = dtype_map(@types.DataType::Int).unwrap()
  assert_true(
    decode_column_stats(int_map, {
      min_value: None,
      max_value: None,
      null_count: None,
    })
    is None,
  )
  let decoded = decode_column_stats(int_map, {
    min_value: Some(stat_le_bytes(2L, 8)),
    max_value: Some(stat_le_bytes(9L, 8)),
    null_count: Some(1L),
  })
  assert_true(
    decoded is Some(s) &&
    s.min == Some(@types.Scalar::Int(2L)) &&
    s.max == Some(@types.Scalar::Int(9L)) &&
    s.null_count == Some(1L),
  )
  let partial = decode_column_stats(int_map, {
    min_value: Some(Bytes::from_array([1])),
    max_value: None,
    null_count: Some(4L),
  })
  assert_true(
    partial is Some(s) &&
    s.min is None &&
    s.max is None &&
    s.null_count == Some(4L),
  )
}

///|
test "column_group_stats computes bounds for each supported dtype" {
  let int_map = dtype_map(@types.DataType::Int).unwrap()
  let ints = @series.Series::from_int_options("i", [
    Some(5L),
    None,
    Some(2L),
    Some(9L),
  ])
  let istats = column_group_stats(ints, int_map).unwrap()
  assert_eq(istats.null_count, 1L)
  assert_eq(istats.min, Some(bytes_i64_stats(2L)))
  assert_eq(istats.max, Some(bytes_i64_stats(9L)))
  let all_null = @series.Series::from_int_options("i", [None, None])
  let nstats = column_group_stats(all_null, int_map).unwrap()
  assert_eq(nstats.null_count, 2L)
  assert_true(nstats.min is None && nstats.max is None)

  let date_map = dtype_map(@types.DataType::Date).unwrap()
  let dates = @series.Series::from_date_options("d", [Some(7L), Some(3L)])
  let dstats = column_group_stats(dates, date_map).unwrap()
  assert_eq(dstats.min, Some(stat_le_bytes(3L, 4)))
  assert_eq(dstats.max, Some(stat_le_bytes(7L, 4)))

  let ts_map = dtype_map(@types.DataType::Timestamp).unwrap()
  let times = @series.Series::from_timestamp_options("t", [Some(11L), Some(8L)])
  let tstats = column_group_stats(times, ts_map).unwrap()
  assert_eq(tstats.min, Some(stat_le_bytes(8L, 8)))
  assert_eq(tstats.max, Some(stat_le_bytes(11L, 8)))

  let float_map = dtype_map(@types.DataType::Float).unwrap()
  let floats = @series.Series::from_float_options("f", [
    Some(2.5),
    None,
    Some(-1.5),
  ])
  let fstats = column_group_stats(floats, float_map).unwrap()
  assert_eq(fstats.null_count, 1L)
  assert_eq(
    fstats.min,
    Some(
      stat_le_bytes((-1.5).reinterpret_as_uint64().reinterpret_as_int64(), 8),
    ),
  )
  assert_eq(
    fstats.max,
    Some(stat_le_bytes(2.5.reinterpret_as_uint64().reinterpret_as_int64(), 8)),
  )
  let nan_col = @series.Series::from_floats("f", [0.0 / 0.0, 1.0])
  let nan_stats = column_group_stats(nan_col, float_map).unwrap()
  assert_true(nan_stats.min is None && nan_stats.max is None)
  let zero_col = @series.Series::from_floats("f", [-0.0, 2.0])
  let zero_stats = column_group_stats(zero_col, float_map).unwrap()
  assert_true(zero_stats.min is None && zero_stats.max is None)
  let empty_floats = @series.Series::from_float_options("f", [None])
  let ef_stats = column_group_stats(empty_floats, float_map).unwrap()
  assert_true(ef_stats.min is None && ef_stats.max is None)

  let bool_map = dtype_map(@types.DataType::Bool).unwrap()
  let bools = @series.Series::from_bool_options("b", [
    Some(true),
    Some(false),
    None,
  ])
  let bstats = column_group_stats(bools, bool_map).unwrap()
  assert_eq(bstats.null_count, 1L)
  assert_eq(bstats.min, Some(Bytes::from_array([b'\x00'])))
  assert_eq(bstats.max, Some(Bytes::from_array([b'\x01'])))
  let empty_bools = @series.Series::from_bool_options("b", [None])
  let eb_stats = column_group_stats(empty_bools, bool_map).unwrap()
  assert_true(eb_stats.min is None && eb_stats.max is None)
}

///|
test "column_group_stats declines mismatched and unsupported scalars" {
  let int_map = dtype_map(@types.DataType::Int).unwrap()
  let float_map = dtype_map(@types.DataType::Float).unwrap()
  let bool_map = dtype_map(@types.DataType::Bool).unwrap()
  let str_map = dtype_map(@types.DataType::String).unwrap()
  assert_true(
    column_group_stats(@series.Series::from_ints("i", [1]), float_map) is None,
  )
  assert_true(
    column_group_stats(@series.Series::from_floats("f", [1.0]), int_map) is None,
  )
  assert_true(
    column_group_stats(
      @series.Series::from_bool_options("b", [Some(true)]),
      int_map,
    )
    is None,
  )
  assert_true(
    column_group_stats(@series.Series::from_strings("s", ["x"]), int_map)
    is None,
  )
  assert_true(
    column_group_stats(
      @series.Series::from_decimals("d", [Some(@types.Dec128::zero())]),
      int_map,
    )
    is None,
  )
  assert_true(
    column_group_stats(@series.Series::from_strings("s", ["x"]), str_map)
    is None,
  )
  // Empty / empty-flexible Bool arm is covered above; all-null bool has no
  // bounds, and a mismatched bool map still declines the float series.
  assert_true(
    column_group_stats(@series.Series::from_floats("f", [1.0]), bool_map)
    is None,
  )
}

///|
test "statistics_read rejects a truncated field" {
  let bytes = Bytes::from_array([b'\x36'])
  assert_true(statistics_read(thrift_reader(bytes)) is None)
}

///|
test "writer statistics round-trip through group_stats" {
  let ints = @series.Series::from_int_options("v", [
    Some(5L),
    None,
    Some(2L),
    Some(9L),
    Some(9L),
  ])
  let bytes = write_parquet_bytes(
    [ints],
    ["v"],
    Uncompressed,
    group_rows=2L,
    height=5,
  )
  let reader = ParquetGroupReader::group_reader(bytes, None)
  let g0 = reader.group_stats(0)
  assert_eq(g0.length(), 1)
  let (name, min, max, nulls) = g0[0]
  assert_eq(name, "v")
  assert_eq(min, Some(@types.Scalar::Int(5L)))
  assert_eq(max, Some(@types.Scalar::Int(5L)))
  assert_eq(nulls, Some(1L))
  let g1 = reader.group_stats(1)
  let (_, min1, max1, nulls1) = g1[0]
  assert_eq(min1, Some(@types.Scalar::Int(2L)))
  assert_eq(max1, Some(@types.Scalar::Int(9L)))
  assert_eq(nulls1, Some(0L))
  let g2 = reader.group_stats(2)
  let (_, min2, max2, nulls2) = g2[0]
  assert_eq(min2, Some(@types.Scalar::Int(9L)))
  assert_eq(max2, Some(@types.Scalar::Int(9L)))
  assert_eq(nulls2, Some(0L))
  let out_of_range = Ok(reader.group_stats(-1)) catch { e => Err(e) }
  assert_true(out_of_range is Err(_))
  let text = @series.Series::from_strings("s", ["a"])
  let text_file = write_parquet_bytes([text], ["s"], Uncompressed)
  let text_reader = ParquetGroupReader::group_reader(text_file, None)
  let ts = text_reader.group_stats(0)
  assert_true(
    match ts[0] {
      (_, min, max, nulls) => min is None && max is None && nulls is None
    },
  )
}
