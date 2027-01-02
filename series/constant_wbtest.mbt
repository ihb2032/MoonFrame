// Whitebox pins for the Constant backend through the Series layer: the
// construction seam, backend convergence / preservation, dense validity
// reads, gathers and sentinel gathers, filter masks, fill_null collapse, and
// reductions over a repeated cell.

///|
fn fixed32(xs : Array[Int32]) -> FixedArray[Int32] {
  FixedArray::from_array(xs.exact_view())
}

///|
fn const_series(
  name : String,
  dtype : @types.DataType,
  value : @types.Scalar,
  len : Int32,
) -> Series raise {
  match Series::from_constant(name, dtype, value, len) {
    Some(s) => s
    None => fail("expected a constant series for \{dtype}")
  }
}

///|
fn list_dtype() -> @types.DataType {
  @types.DataType::List(@types.DataType::Int)
}

///|
fn list_val(cells : Array[@types.Scalar]) -> @types.Scalar {
  @types.Scalar::List(@types.ListValue::ListValue(cells))
}

///|
test "from_constant and the backend seams" {
  let c = const_series("k", @types.DataType::Int, @types.Scalar::Int(7), 4)
  assert_eq(c.storage_kind(), @column.StorageKind::Constant)
  assert_eq(c.dtype(), @types.DataType::Int)
  assert_eq(c.len(), 4)
  assert_eq(c.null_count(), 0)
  assert_eq(c.get(0), @types.Scalar::Int(7))
  assert_eq(c.get(3), @types.Scalar::Int(7))
  assert_eq(c.to_scalars(), [
    @types.Scalar::Int(7),
    @types.Scalar::Int(7),
    @types.Scalar::Int(7),
    @types.Scalar::Int(7),
  ])
  assert_true(c.is_canonical())
  assert_eq(
    c.try_column_to_numeric().storage_kind(),
    @column.StorageKind::Constant,
  )
  assert_eq(
    c.preserve_backend(Series::from_ints("r", [1, 2])).storage_kind(),
    @column.StorageKind::Numeric,
  )
  assert_eq(c.storage.validity().to_bools(), [true, true, true, true])

  let n = const_series("k", @types.DataType::Int, @types.Scalar::Null, 3)
  assert_eq(n.storage_kind(), @column.StorageKind::Constant)
  assert_eq(n.null_count(), 3)
  assert_eq(n.get(1), @types.Scalar::Null)
  assert_true(n.is_canonical())
  assert_eq(n.storage.validity().to_bools(), [false, false, false])

  // Zero or negative lengths clamp to an empty constant.
  let empty = const_series("e", @types.DataType::Int, @types.Scalar::Int(1), -2)
  assert_eq(empty.len(), 0)
  assert_eq(empty.storage_kind(), @column.StorageKind::Constant)

  // No constant form: nested dtype, mismatched value, or an over-bound
  // repeated string.
  assert_true(
    Series::from_constant(
      "l",
      list_dtype(),
      list_val([@types.Scalar::Int(1)]),
      2,
    )
    is None,
  )
  assert_true(
    Series::from_constant(
      "k",
      @types.DataType::Int,
      @types.Scalar::Float(1.0),
      2,
    )
    is None,
  )
  assert_true(
    Series::from_constant(
      "s",
      @types.DataType::String,
      @types.Scalar::String("abcdefghijklmnopqrst"),
      120_000_000,
    )
    is None,
  )
}

///|
test "constant slice and gather keep the backend when every row is in bounds" {
  let c = const_series("k", @types.DataType::Int, @types.Scalar::Int(7), 4)
  let cut = c.slice_series(1, 2)
  assert_eq(cut.storage_kind(), @column.StorageKind::Constant)
  assert_eq(cut.len(), 2)
  assert_eq(cut.get(1), @types.Scalar::Int(7))

  let idx : Array[Int32] = [0, 3, 1]
  let g = c.gather_series(idx.exact_view())
  assert_eq(g.storage_kind(), @column.StorageKind::Constant)
  assert_eq(g.len(), 3)
  assert_eq(g.to_scalars(), [
    @types.Scalar::Int(7),
    @types.Scalar::Int(7),
    @types.Scalar::Int(7),
  ])

  // An out-of-range index hardens to a null cell, which leaves the constant
  // form and rebuilds through the dense row gather.
  let stray : Array[Int32] = [0, 9]
  let hardened = c.gather_series(stray.exact_view())
  assert_eq(hardened.storage_kind(), @column.StorageKind::Builtin)
  assert_eq(hardened.to_scalars(), [@types.Scalar::Int(7), @types.Scalar::Null])

  // The sentinel gather keeps a constant only when every row matched.
  let matched = c.gather_series_opt(fixed32([0, 1]), "m")
  assert_eq(matched.storage_kind(), @column.StorageKind::Constant)
  assert_eq(matched.len(), 2)
  assert_eq(matched.to_scalars(), [@types.Scalar::Int(7), @types.Scalar::Int(7)])
  let sentinel = c.gather_series_opt(fixed32([0, -1, 2]), "m")
  assert_eq(sentinel.storage_kind(), @column.StorageKind::Builtin)
  assert_eq(sentinel.to_scalars(), [
    @types.Scalar::Int(7),
    @types.Scalar::Null,
    @types.Scalar::Int(7),
  ])
}

///|
test "gathering an amplified string constant refuses past the payload bound" {
  // 2000-byte cells repeated past 2^31 - 1 payload bytes: the constant
  // gather cannot keep the O(1) form and the dense fallback raises the
  // layout's own InvalidOperation.
  let long = "abcdefghij".repeat(200)
  let c = const_series(
    "s",
    @types.DataType::String,
    @types.Scalar::String(long),
    1,
  )
  let m = 1_100_000
  let idx : Array[Int32] = Array::make(m, 0)
  match (Ok(c.gather_series(idx.exact_view())) catch { e => Err(e) }) {
    Err(@types.DataError::InvalidOperation(_)) => ()
    _ => fail("an amplified string constant gather must refuse")
  }
}

///|
test "mask_true_indices answers constant Bool masks without materialising" {
  let t = const_series("b", @types.DataType::Bool, @types.Scalar::Bool(true), 4)
  assert_eq(t.mask_true_indices(), Some([0, 1, 2, 3]))
  let f = const_series(
    "b",
    @types.DataType::Bool,
    @types.Scalar::Bool(false),
    4,
  )
  let none : Array[Int32] = []
  assert_eq(f.mask_true_indices(), Some(none))
  let n = const_series("b", @types.DataType::Bool, @types.Scalar::Null, 4)
  assert_eq(n.mask_true_indices(), Some(none))
  let i = const_series("i", @types.DataType::Int, @types.Scalar::Int(1), 4)
  assert_eq(i.mask_true_indices(), None)
}

///|
test "fill_null on an all-null column collapses to a Constant" {
  let all_null = Series::from_int_options("x", [None, None, None])
  let filled = all_null.fill_null(@types.Scalar::Int(5))
  assert_eq(filled.storage_kind(), @column.StorageKind::Constant)
  assert_eq(filled.to_scalars(), [
    @types.Scalar::Int(5),
    @types.Scalar::Int(5),
    @types.Scalar::Int(5),
  ])
  let null_floats = Series::from_float_options("f", [None, None])
  let filled_f = null_floats.fill_null(@types.Scalar::Float(1.5))
  assert_eq(filled_f.storage_kind(), @column.StorageKind::Constant)
  assert_eq(filled_f.to_scalars(), [
    @types.Scalar::Float(1.5),
    @types.Scalar::Float(1.5),
  ])
  let null_bools = Series::from_bool_options("b", [None, None])
  assert_eq(
    null_bools.fill_null(@types.Scalar::Bool(true)).storage_kind(),
    @column.StorageKind::Constant,
  )
  let strings = Series::from_string_options("s", [None, None])
  let filled_s = strings.fill_null(@types.Scalar::String("v"))
  assert_eq(filled_s.storage_kind(), @column.StorageKind::Constant)
  assert_eq(filled_s.to_scalars(), [
    @types.Scalar::String("v"),
    @types.Scalar::String("v"),
  ])
  let dates = Series::from_date_options("d", [None, None])
  assert_eq(
    dates.fill_null(@types.Scalar::Date(1)).storage_kind(),
    @column.StorageKind::Constant,
  )
  let decs = Series::from_decimals("dec", [None, None])
  let dec_fill = decs.fill_null(
    @types.Scalar::Decimal(@types.Dec128::parse_opt("1.5").unwrap()),
  )
  assert_eq(dec_fill.storage_kind(), @column.StorageKind::Constant)

  // A nested all-null column has no constant form and takes the dense
  // rebuild instead.
  let nested_null = Series::from_scalars(
    "l",
    [@types.Scalar::Null, @types.Scalar::Null],
    dtype=list_dtype(),
  )
  let fill = list_val([@types.Scalar::Int(9)])
  let filled_nested = nested_null.fill_null(fill)
  assert_eq(filled_nested.storage_kind(), @column.StorageKind::Builtin)
  assert_eq(filled_nested.to_scalars(), [fill, fill])
}

///|
test "reductions read a Constant column through the sparse presence fold" {
  let c = const_series("k", @types.DataType::Int, @types.Scalar::Int(7), 3)
  let dense = Series::from_int_options("d", [Some(7), Some(7), Some(7)])
  assert_eq(c.sum(), dense.sum())
  assert_eq(c.mean(), dense.mean())
  assert_eq(c.count(), dense.count())
  assert_eq(c.min(), dense.min())
  assert_eq(c.max(), dense.max())

  let n = const_series("k", @types.DataType::Int, @types.Scalar::Null, 3)
  let dense_n = Series::from_int_options("d", [None, None, None])
  assert_eq(n.sum(), dense_n.sum())
  assert_eq(n.count(), dense_n.count())
  assert_eq(
    Ok(ignore(n.mean())) catch {
      e => Err(e)
    },
    Ok(ignore(dense_n.mean())) catch {
      e => Err(e)
    },
  )
}
