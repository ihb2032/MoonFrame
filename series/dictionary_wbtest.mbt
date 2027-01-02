// Whitebox pins for the Dictionary backend through the Series layer: the
// construction seam, backend seams, dense validity, row-gather fallbacks,
// reductions, fill_null and filter masks on a dictionary-backed column.

///|
fn dict_series(
  name : String,
  dtype : @types.DataType,
  values : Array[@types.Scalar],
  slots : Array[(Int32, Bool)],
) -> Series raise {
  let dict = @column.BuiltinColumn::from_scalars(dtype, values, name="d")
  let b = @column.DictionaryBuilder::new(dict, slots.length())
  for slot in slots {
    let (code, valid) = slot
    b.push(code, valid)
  }
  Series::from_dictionary(name, b.finish())
}

///|
fn dict_fixed32(xs : Array[Int32]) -> FixedArray[Int32] {
  FixedArray::from_array(xs.exact_view())
}

///|
test "from_dictionary and the backend seams" {
  let s = dict_series(
    "d",
    @types.DataType::Int,
    [@types.Scalar::Int(10), @types.Scalar::Int(20)],
    [(0, true), (1, false), (1, true)],
  )
  assert_eq(s.name(), "d")
  assert_eq(s.storage_kind(), @column.StorageKind::Dictionary)
  assert_eq(s.dtype(), @types.DataType::Int)
  assert_eq(s.len(), 3)
  assert_eq(s.null_count(), 1)
  assert_eq(s.get(0), @types.Scalar::Int(10))
  assert_eq(s.get(1), @types.Scalar::Null)
  assert_eq(s.get(2), @types.Scalar::Int(20))
  assert_eq(s.to_scalars(), [
    @types.Scalar::Int(10),
    @types.Scalar::Null,
    @types.Scalar::Int(20),
  ])
  assert_true(s.is_canonical())
  assert_eq(
    s.try_column_to_numeric().storage_kind(),
    @column.StorageKind::Dictionary,
  )
  assert_eq(
    s.preserve_backend(Series::from_ints("r", [1, 2])).storage_kind(),
    @column.StorageKind::Numeric,
  )
  assert_eq(s.storage.validity().to_bools(), [true, false, true])
}

///|
test "dictionary slices, gathers, reductions and fill_null agree with dense" {
  let s = dict_series(
    "d",
    @types.DataType::Int,
    [@types.Scalar::Int(10), @types.Scalar::Int(20)],
    [(0, true), (1, false), (1, true), (0, true), (1, true)],
  )
  let cut = s.slice_series(1, 3)
  assert_eq(cut.storage_kind(), @column.StorageKind::Dictionary)
  assert_eq(cut.to_scalars(), [
    @types.Scalar::Null,
    @types.Scalar::Int(20),
    @types.Scalar::Int(10),
  ])
  // The generic row gather hardens stray indices to null cells.
  let idx : Array[Int32] = [4, 9, 1]
  let gathered = s.gather_series(idx.exact_view())
  assert_eq(gathered.to_scalars(), [
    @types.Scalar::Int(20),
    @types.Scalar::Null,
    @types.Scalar::Null,
  ])
  let sentinel = s.gather_series_opt(dict_fixed32([2, -1, 0]), "m")
  assert_eq(sentinel.to_scalars(), [
    @types.Scalar::Int(20),
    @types.Scalar::Null,
    @types.Scalar::Int(10),
  ])
  // Reductions read the dictionary's presence fold and dense cells.
  let dense = Series::from_int_options("x", [
    Some(10),
    None,
    Some(20),
    Some(10),
    Some(20),
  ])
  assert_eq(s.sum(), dense.sum())
  assert_eq(s.mean(), dense.mean())
  assert_eq(s.count(), dense.count())
  assert_eq(s.min(), dense.min())
  assert_eq(s.max(), dense.max())
  // fill_null rebuilds a dense Builtin column with the same values.
  let filled = s.fill_null(@types.Scalar::Int(0))
  assert_eq(filled.to_scalars(), [
    @types.Scalar::Int(10),
    @types.Scalar::Int(0),
    @types.Scalar::Int(20),
    @types.Scalar::Int(10),
    @types.Scalar::Int(20),
  ])
}

///|
test "a dictionary Bool filter mask yields its true row indices" {
  let s = dict_series(
    "b",
    @types.DataType::Bool,
    [@types.Scalar::Bool(true), @types.Scalar::Bool(false)],
    [(0, true), (0, false), (0, true), (1, true)],
  )
  let mask : Array[Int32] = [0, 2]
  assert_eq(s.mask_true_indices(), Some(mask))
  let strings = dict_series(
    "s",
    @types.DataType::String,
    [@types.Scalar::String("a"), @types.Scalar::String("bbbbbbbbbbbbbbbbbbbb")],
    [(1, true), (0, false), (1, true)],
  )
  assert_eq(strings.to_scalars(), [
    @types.Scalar::String("bbbbbbbbbbbbbbbbbbbb"),
    @types.Scalar::Null,
    @types.Scalar::String("bbbbbbbbbbbbbbbbbbbb"),
  ])
}

///|
test "dictionary sort ranks codes and matches dense permutations" {
  let d = dict_series(
    "d",
    @types.DataType::Int,
    [@types.Scalar::Int(30), @types.Scalar::Int(10), @types.Scalar::Int(20)],
    [(0, true), (1, true), (2, true), (1, true), (0, false), (0, true)],
  )
  // Values: 30, 10, 20, 10, null, 30.
  assert_eq(sort_keys_permutation([d.build_sort_key(false, false)], 6), [
    4, 1, 3, 2, 0, 5,
  ])
  assert_eq(sort_keys_permutation([d.build_sort_key(false, true)], 6), [
    1, 3, 2, 0, 5, 4,
  ])
  assert_eq(sort_keys_permutation([d.build_sort_key(true, true)], 6), [
    0, 5, 2, 1, 3, 4,
  ])
  // The public sort returns the same order as its dense twin.
  let dense_i = Series::from_int_options("d", [
    Some(30),
    Some(10),
    Some(20),
    Some(10),
    None,
    Some(30),
  ])
  assert_eq(d.sort().to_scalars(), dense_i.sort().to_scalars())
  assert_eq(
    d.sort(nulls_last=true, descending=true).to_scalars(),
    dense_i.sort(nulls_last=true, descending=true).to_scalars(),
  )
  // Top-k over one dictionary key falls through to `compare_one_key`.
  assert_eq(sort_keys_top_k([d.build_sort_key(false, true)], 6, 3), [1, 3, 2])

  // Float: ±0 share a rank and NaN sorts past infinity.
  let nan = 0.0 / 0.0
  let f = dict_series(
    "f",
    @types.DataType::Float,
    [
      @types.Scalar::Float(0.0),
      @types.Scalar::Float(-0.0),
      @types.Scalar::Float(nan),
      @types.Scalar::Float(-1.0),
    ],
    [(0, true), (1, true), (2, true), (3, true)],
  )
  let dense_f = Series::from_float_options("f", [
    Some(0.0),
    Some(-0.0),
    Some(nan),
    Some(-1.0),
  ])
  assert_eq(
    sort_keys_permutation([f.build_sort_key(false, true)], 4),
    sort_keys_permutation([dense_f.build_sort_key(false, true)], 4),
  )
  assert_eq(
    sort_keys_permutation([f.build_sort_key(true, false)], 4),
    sort_keys_permutation([dense_f.build_sort_key(true, false)], 4),
  )

  // Bool, String and Decimal order through the dictionary value set.
  let b = dict_series(
    "b",
    @types.DataType::Bool,
    [@types.Scalar::Bool(true), @types.Scalar::Bool(false)],
    [(0, true), (0, false), (1, true)],
  )
  let dense_b = Series::from_bool_options("b", [Some(true), None, Some(false)])
  assert_eq(
    sort_keys_permutation([b.build_sort_key(false, true)], 3),
    sort_keys_permutation([dense_b.build_sort_key(false, true)], 3),
  )
  let long = "region-name-7-with-a-long-padding-suffix"
  let s = dict_series(
    "s",
    @types.DataType::String,
    [
      @types.Scalar::String("b"),
      @types.Scalar::String(long),
      @types.Scalar::String("aa"),
    ],
    [(0, true), (1, true), (2, true), (1, true), (0, false)],
  )
  let dense_s = Series::from_string_options("s", [
    Some("b"),
    Some(long),
    Some("aa"),
    Some(long),
    None,
  ])
  assert_eq(
    sort_keys_permutation([s.build_sort_key(false, true)], 5),
    sort_keys_permutation([dense_s.build_sort_key(false, true)], 5),
  )
  let dec_a = @types.Dec128::parse_opt("2").unwrap()
  let dec_b = @types.Dec128::parse_opt("1.0").unwrap()
  let dec_c = @types.Dec128::parse_opt("1.00").unwrap()
  let dec = dict_series(
    "dec",
    @types.DataType::Decimal,
    [
      @types.Scalar::Decimal(dec_a),
      @types.Scalar::Decimal(dec_b),
      @types.Scalar::Decimal(dec_c),
    ],
    [(0, true), (1, true), (2, true), (0, false)],
  )
  let dense_dec = Series::from_decimals("dec", [
    Some(dec_a),
    Some(dec_b),
    Some(dec_c),
    None,
  ])
  assert_eq(
    sort_keys_permutation([dec.build_sort_key(false, true)], 4),
    sort_keys_permutation([dense_dec.build_sort_key(false, true)], 4),
  )

  // An empty dictionary (all-null rows) has no value ranks.
  let empty = dict_series("e", @types.DataType::Int, [], [
    (0, false),
    (0, false),
  ])
  assert_eq(sort_keys_permutation([empty.build_sort_key(false, true)], 2), [
    0, 1,
  ])

  // Multi-key sorting compares dictionary ranks through `compare_one_key`.
  let all_same = dict_series(
    "d",
    @types.DataType::Int,
    [@types.Scalar::Int(10)],
    [(0, true), (0, true), (0, true)],
  )
  let second_dict = dict_series(
    "s",
    @types.DataType::Int,
    [@types.Scalar::Int(20), @types.Scalar::Int(10)],
    [(0, true), (1, true), (0, true)],
  )
  let second_dense = Series::from_int_options("s", [
    Some(20),
    Some(10),
    Some(20),
  ])
  assert_eq(
    sort_keys_permutation(
      [
        all_same.build_sort_key(false, true),
        second_dict.build_sort_key(false, true),
      ],
      3,
    ),
    sort_keys_permutation(
      [
        all_same.build_sort_key(false, true),
        second_dense.build_sort_key(false, true),
      ],
      3,
    ),
  )
}
