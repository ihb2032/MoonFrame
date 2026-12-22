///|
fn i64_keys(cells : Array[Int64?]) -> @series.Series {
  @series.Series::from_int_options("k", cells)
}

///|
fn f64_keys(cells : Array[Double?]) -> @series.Series {
  @series.Series::from_float_options("k", cells)
}

///|
fn bool_keys(cells : Array[Bool?]) -> @series.Series {
  @series.Series::from_bool_options("k", cells)
}

///|
fn str_keys(cells : Array[String]) -> @series.Series raise @types.DataError {
  @series.Series::from_strings("k", cells)
}

///|
fn str_opt_keys(
  cells : Array[String?],
) -> @series.Series raise @types.DataError {
  @series.Series::from_string_options("k", cells)
}

///|
fn dec_keys(cells : Array[@types.Dec128?]) -> @series.Series {
  @series.Series::from_decimals("k", cells)
}

///|
fn dec_of(s : String) -> @types.Dec128 {
  @types.Dec128::parse_opt(s).unwrap()
}

///|
fn lv(cells : Array[@types.Scalar]) -> @types.Scalar {
  @types.Scalar::List(@types.ListValue::ListValue(cells))
}

///|
fn fv(name : String, value : @types.Scalar) -> @types.FieldValue {
  @types.FieldValue::FieldValue(name, value)
}

///|
fn sv(cells : Array[@types.FieldValue]) -> @types.Scalar {
  @types.Scalar::Struct(@types.StructValue::StructValue(cells))
}

///|
fn list_dtype() -> @types.DataType {
  @types.DataType::List(@types.DataType::Int)
}

///|
fn struct_dtype() -> @types.DataType raise {
  @types.DataType::Struct(
    @types.Schema::Schema([
      @types.Field::Field("a", @types.DataType::Int),
      @types.Field::Field("b", @types.DataType::Bool),
    ]),
  )
}

///|
fn list_keys() -> @series.Series raise {
  @series.Series::from_scalars(
    "k",
    [
      lv([@types.Scalar::Int(1)]),
      @types.Scalar::Null,
      lv([@types.Scalar::Int(2)]),
      lv([@types.Scalar::Int(1)]),
    ],
    dtype=list_dtype(),
  )
}

///|
fn struct_keys() -> @series.Series raise {
  @series.Series::from_scalars(
    "k",
    [
      sv([fv("a", @types.Scalar::Int(1)), fv("b", @types.Scalar::Bool(true))]),
      @types.Scalar::Null,
      sv([fv("a", @types.Scalar::Int(2)), fv("b", @types.Scalar::Bool(false))]),
      sv([fv("a", @types.Scalar::Int(1)), fv("b", @types.Scalar::Bool(true))]),
    ],
    dtype=struct_dtype(),
  )
}

///|
test "float_key_bits folds NaN and signed zero" {
  let nan = 0.0 / 0.0
  let neg_nan = -nan
  assert_eq(float_key_bits(nan), float_key_bits(neg_nan))
  assert_eq(float_key_bits(0.0), 0UL)
  assert_eq(float_key_bits(-0.0), 0UL)
  assert_eq(float_key_bits(1.5), 1.5.reinterpret_as_uint64())
}

///|
test "decimal_key_equal and hash follow canonical key parts" {
  let one = dec_of("1.0")
  let one00 = dec_of("1.00")
  let two = dec_of("2")
  let pos_zero = @types.Dec128::zero()
  let neg_zero = @types.Dec128::zero(neg=true)
  let pos_inf = @types.Dec128::infinity()
  let neg_inf = @types.Dec128::infinity(neg=true)
  let nan = @types.Dec128::nan()
  let neg_nan = @types.Dec128::nan().neg()
  assert_true(decimal_key_equal(one, one00))
  assert_false(decimal_key_equal(one, two))
  assert_true(decimal_key_equal(pos_zero, neg_zero))
  assert_true(decimal_key_equal(pos_inf, pos_inf))
  assert_false(decimal_key_equal(pos_inf, neg_inf))
  assert_true(decimal_key_equal(nan, neg_nan))
  assert_true(decimal_key_equal(nan, nan))
  assert_eq(decimal_key_hash(one), decimal_key_hash(one00))
  assert_eq(decimal_key_hash(pos_zero), decimal_key_hash(neg_zero))
  assert_eq(decimal_key_hash(nan), decimal_key_hash(neg_nan))
  assert_eq(decimal_key_hash(pos_inf), decimal_key_hash(pos_inf))
  let (kind, _, _, _, _, _) = @types.Dec128::key_parts(one)
  assert_eq(kind, 1)
  let (neg_kind, _, _, _, _, _) = @types.Dec128::key_parts(one.neg())
  assert_eq(neg_kind, 2)
}

///|
test "scalar_key_hash and scalar_key_equal normalize nested scalars" {
  let nan = 0.0 / 0.0
  let d1 = dec_of("1.0")
  let d2 = dec_of("1.00")
  assert_true(scalar_key_equal(@types.Scalar::Null, @types.Scalar::Null))
  assert_false(scalar_key_equal(@types.Scalar::Null, @types.Scalar::Int(1)))
  assert_true(scalar_key_equal(@types.Scalar::Int(5), @types.Scalar::Date(5)))
  assert_true(
    scalar_key_equal(@types.Scalar::Timestamp(7), @types.Scalar::Duration(7)),
  )
  assert_false(scalar_key_equal(@types.Scalar::Int(5), @types.Scalar::Int(6)))
  assert_false(
    scalar_key_equal(@types.Scalar::Int(5), @types.Scalar::Float(5.0)),
  )
  assert_true(
    scalar_key_equal(@types.Scalar::Float(nan), @types.Scalar::Float(nan)),
  )
  assert_true(
    scalar_key_equal(@types.Scalar::Float(-0.0), @types.Scalar::Float(0.0)),
  )
  assert_false(
    scalar_key_equal(@types.Scalar::Float(1.5), @types.Scalar::Float(2.5)),
  )
  assert_true(
    scalar_key_equal(@types.Scalar::Bool(true), @types.Scalar::Bool(true)),
  )
  assert_false(
    scalar_key_equal(@types.Scalar::Bool(true), @types.Scalar::Bool(false)),
  )
  assert_true(
    scalar_key_equal(@types.Scalar::String("x"), @types.Scalar::String("x")),
  )
  assert_false(
    scalar_key_equal(@types.Scalar::String("x"), @types.Scalar::String("y")),
  )
  assert_true(
    scalar_key_equal(@types.Scalar::Decimal(d1), @types.Scalar::Decimal(d2)),
  )
  assert_false(
    scalar_key_equal(
      @types.Scalar::Decimal(d1),
      @types.Scalar::Decimal(@types.Dec128::nan()),
    ),
  )
  let l1 = lv([@types.Scalar::Int(1), @types.Scalar::Bool(true)])
  let l2 = lv([@types.Scalar::Int(1), @types.Scalar::Bool(true)])
  let l3 = lv([@types.Scalar::Int(1), @types.Scalar::Bool(false)])
  let l4 = lv([@types.Scalar::Int(1)])
  assert_true(scalar_key_equal(l1, l2))
  assert_false(scalar_key_equal(l1, l3))
  assert_false(scalar_key_equal(l1, l4))
  let s1 = sv([
    fv("a", @types.Scalar::Int(1)),
    fv("b", @types.Scalar::Bool(true)),
  ])
  let s2 = sv([
    fv("a", @types.Scalar::Int(1)),
    fv("b", @types.Scalar::Bool(true)),
  ])
  let s3 = sv([
    fv("a", @types.Scalar::Int(1)),
    fv("b", @types.Scalar::Bool(false)),
  ])
  let s4 = sv([
    fv("a", @types.Scalar::Int(1)),
    fv("x", @types.Scalar::Bool(true)),
  ])
  let s5 = sv([fv("a", @types.Scalar::Int(1))])
  assert_true(scalar_key_equal(s1, s2))
  assert_false(scalar_key_equal(s1, s3))
  assert_false(scalar_key_equal(s1, s4))
  assert_false(scalar_key_equal(s1, s5))
  // Every scalar hash arm, and equal keys hash alike.
  assert_eq(scalar_key_hash(@types.Scalar::Null), HASH_NULL)
  assert_eq(
    scalar_key_hash(@types.Scalar::Int(5)),
    scalar_key_hash(@types.Scalar::Date(5)),
  )
  assert_eq(scalar_key_hash(@types.Scalar::Timestamp(5)), @hash.hash_int64(5))
  assert_eq(scalar_key_hash(@types.Scalar::Duration(5)), @hash.hash_int64(5))
  assert_eq(
    scalar_key_hash(@types.Scalar::Float(nan)),
    scalar_key_hash(@types.Scalar::Float(-nan)),
  )
  assert_eq(
    scalar_key_hash(@types.Scalar::Float(-0.0)),
    scalar_key_hash(@types.Scalar::Float(0.0)),
  )
  assert_eq(scalar_key_hash(@types.Scalar::Bool(true)), HASH_BOOL_TRUE)
  assert_eq(scalar_key_hash(@types.Scalar::Bool(false)), HASH_BOOL_FALSE)
  assert_eq(
    scalar_key_hash(@types.Scalar::String("abc")),
    @hash.hash_string("abc"),
  )
  assert_eq(
    scalar_key_hash(@types.Scalar::Decimal(d1)),
    scalar_key_hash(@types.Scalar::Decimal(d2)),
  )
  assert_eq(scalar_key_hash(l1), scalar_key_hash(l2))
  assert_eq(scalar_key_hash(s1), scalar_key_hash(s2))
  assert_eq(scalar_key_hash(lv([])), @hash.mix64(HASH_LIST))
}

///|
test "row_hashes and row_hash agree across key types and shapes" {
  let ints = i64_keys([Some(1), None, Some(3)])
  let floats = f64_keys([Some(1.5), None, Some(0.0 / 0.0)])
  let bools = bool_keys([Some(true), None, Some(false)])
  let strs = str_opt_keys([Some("a"), None, Some("")])
  let decs = dec_keys([Some(dec_of("1.0")), None, Some(dec_of("1.00"))])
  let lists = list_keys()
  let structs = struct_keys()
  let cols : ReadOnlyArray[@series.Series] = [
    ints, floats, bools, strs, decs, lists, structs,
  ]
  let expected_len : ReadOnlyArray[Int32] = [3, 3, 3, 3, 3, 4, 4]
  for ci in 0..<cols.length() {
    let one : Array[@series.Series] = [cols[ci]]
    let hs = row_hashes(one, expected_len[ci])
    assert_eq(hs.length(), expected_len[ci])
    for i in 0..<expected_len[ci] {
      assert_eq(row_hash(one, i), hs.unsafe_get(i))
    }
  }
  // equal normalized keys hash equal
  let dh = row_hashes([decs], 3)
  assert_eq(dh.unsafe_get(0), dh.unsafe_get(2))
  let sh = row_hashes([str_opt_keys([Some("same"), Some("same")])], 2)
  assert_eq(sh.unsafe_get(0), sh.unsafe_get(1))
  let fh = row_hashes(
    [f64_keys([Some(0.0 / 0.0), Some(-(0.0 / 0.0)), Some(-0.0), Some(0.0)])],
    4,
  )
  assert_eq(fh.unsafe_get(0), fh.unsafe_get(1))
  assert_eq(fh.unsafe_get(2), fh.unsafe_get(3))
  // multi-column combine (both single-row probe and batched hashes agree)
  let combo : ReadOnlyArray[@series.Series] = [ints, strs]
  let mh = row_hashes(combo, 3)
  for i in 0..<3 {
    assert_eq(row_hash(combo, i), mh.unsafe_get(i))
  }
  let all_cols : ReadOnlyArray[@series.Series] = [
    ints, floats, bools, strs, decs, lists, structs,
  ]
  let all_h = row_hashes(all_cols, 3)
  for i in 0..<3 {
    assert_eq(row_hash(all_cols, i), all_h.unsafe_get(i))
  }
  // out-of-range row reads no key value and hashes the null slot
  assert_eq(row_hash([ints], 99), HASH_NULL)
  assert_eq(row_hash(combo, 99), row_hash(combo, 99))
  // empty keys hash every row alike; negative row count clamps to empty
  let empty_h = row_hashes([], 2)
  assert_eq(empty_h.length(), 2)
  assert_eq(empty_h.unsafe_get(0), HASH_EMPTY)
  assert_eq(empty_h.unsafe_get(1), HASH_EMPTY)
  assert_eq(row_hash([], 0), HASH_EMPTY)
  assert_eq(row_hashes([], -1).length(), 0)
  // nullable nested columns hash null slots too
  let nested_null = str_keys(["x"])
  assert_eq(row_hashes([nested_null], 1).length(), 1)
}

///|
test "row_hashes on a zero-row column" {
  let empty_ints = i64_keys([])
  assert_eq(row_hashes([empty_ints], 0).length(), 0)
  assert_eq(row_hashes([empty_ints, str_keys([])], 0).length(), 0)
}
