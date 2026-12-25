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
  assert_eq(s.validity_bools(), [true, false, true])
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
