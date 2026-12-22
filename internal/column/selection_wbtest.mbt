///|
fn fixed32(xs : Array[Int32]) -> FixedArray[Int32] {
  FixedArray::from_array(xs.exact_view())
}

///|
fn is_sel_all(sel : SelectionVector, want : Int32) -> Bool {
  match sel {
    All(n) => n == want
    _ => false
  }
}

///|
fn is_sel_slice(sel : SelectionVector, at : Int32, len : Int32) -> Bool {
  match sel {
    Slice(start, n) => start == at && n == len
    _ => false
  }
}

///|
test "SelectionVector::len / is_empty clamp negative counts" {
  assert_eq(SelectionVector::All(5).len(), 5)
  assert_false(SelectionVector::All(5).is_empty())
  assert_eq(SelectionVector::All(-2).len(), 0)
  assert_true(SelectionVector::All(-2).is_empty())
  assert_eq(SelectionVector::Slice(3, 4).len(), 4)
  assert_eq(SelectionVector::Slice(3, -1).len(), 0)
  assert_true(SelectionVector::Slice(3, -1).is_empty())
  assert_eq(SelectionVector::Indices(fixed32([7, 9])).len(), 2)
  assert_false(SelectionVector::Indices(fixed32([7, 9])).is_empty())
  assert_true(SelectionVector::Indices(fixed32([])).is_empty())
}

///|
test "SelectionVector::to_indices materialises every variant" {
  assert_eq(SelectionVector::All(4).to_indices().to_owned(), [0, 1, 2, 3])
  assert_eq(SelectionVector::All(-1).to_indices().to_owned(), [])
  assert_eq(SelectionVector::Slice(2, 3).to_indices().to_owned(), [2, 3, 4])
  assert_eq(SelectionVector::Slice(-2, 2).to_indices().to_owned(), [0, 1])
  assert_eq(SelectionVector::Slice(1, -1).to_indices().to_owned(), [])
  assert_eq(
    SelectionVector::Indices(fixed32([5, 1, 5])).to_indices().to_owned(),
    [5, 1, 5],
  )
}

///|
test "SelectionVector::narrow identity and contiguous runs" {
  assert_true(is_sel_all(SelectionVector::All(5).narrow([0, 1, 2, 3, 4]), 5))
  assert_true(is_sel_slice(SelectionVector::All(5).narrow([0, 1, 2]), 0, 3))
  assert_true(is_sel_slice(SelectionVector::All(5).narrow([1, 2]), 1, 2))
  assert_true(
    is_sel_slice(SelectionVector::Slice(10, 5).narrow([0, 1, 2, 3, 4]), 10, 5),
  )
  assert_true(is_sel_slice(SelectionVector::Slice(10, 5).narrow([0, 1]), 10, 2))
  assert_true(is_sel_slice(SelectionVector::Slice(10, 5).narrow([2, 3]), 12, 2))
  let ind = SelectionVector::Indices(fixed32([9, 7, 5, 3]))
  assert_eq(ind.narrow([0, 1, 2, 3]).to_indices().to_owned(), [9, 7, 5, 3])
  assert_eq(ind.narrow([0, 1]).to_indices().to_owned(), [9, 7])
  assert_eq(ind.narrow([1, 2]).to_indices().to_owned(), [7, 5])
}

///|
test "SelectionVector::narrow sparse, duplicate, out-of-range and empty" {
  assert_eq(SelectionVector::All(5).narrow([3, 1, 3]).to_indices().to_owned(), [
    3, 1, 3,
  ])
  assert_eq(
    SelectionVector::All(5).narrow([-1, 2, 9]).to_indices().to_owned(),
    [2],
  )
  assert_eq(SelectionVector::All(5).narrow([]).len(), 0)
  assert_eq(SelectionVector::All(5).narrow([-3, 7]).len(), 0)
  assert_eq(
    SelectionVector::Slice(10, 5).narrow([2, 4, 2]).to_indices().to_owned(),
    [12, 14, 12],
  )
  let ind = SelectionVector::Indices(fixed32([9, 7, 5, 3]))
  assert_eq(ind.narrow([3, 0, 3]).to_indices().to_owned(), [3, 9, 3])
  assert_eq(ind.narrow([-1, 9, 2]).to_indices().to_owned(), [5])
}

///|
test "ColumnStorage::gather_selection keeps the backend and gathers" {
  let nums : Array[Int64] = [10L, 20L, 30L, 40L, 50L]
  let numeric = ColumnStorage::Numeric(
    NumericColumn::from_ints(nums.exact_view()),
  )
  let all = ColumnStorage::gather_selection(numeric, SelectionVector::All(3))
  assert_eq(all.kind(), StorageKind::Numeric)
  assert_eq(all.len(), 3)
  assert_eq(storage_get_total(all, 2), @types.Scalar::Int(30L))
  let sliced = ColumnStorage::gather_selection(
    numeric,
    SelectionVector::Slice(1, 2),
  )
  assert_eq(sliced.kind(), StorageKind::Numeric)
  assert_eq(storage_get_total(sliced, 0), @types.Scalar::Int(20L))
  assert_eq(storage_get_total(sliced, 1), @types.Scalar::Int(30L))
  let gathered = ColumnStorage::gather_selection(
    numeric,
    SelectionVector::Indices(fixed32([4, 0])),
  )
  assert_eq(storage_get_total(gathered, 0), @types.Scalar::Int(50L))
  assert_eq(storage_get_total(gathered, 1), @types.Scalar::Int(10L))

  let builtin = ColumnStorage::Builtin(
    BuiltinColumn::from_int_options([Some(1L), None, Some(3L)]),
  )
  let b_all = ColumnStorage::gather_selection(builtin, SelectionVector::All(3))
  assert_eq(b_all.kind(), StorageKind::Builtin)
  assert_eq(storage_get_total(b_all, 1), @types.Scalar::Null)
  let b_slice = ColumnStorage::gather_selection(
    builtin,
    SelectionVector::Slice(1, 2),
  )
  assert_eq(storage_get_total(b_slice, 0), @types.Scalar::Null)
  assert_eq(storage_get_total(b_slice, 1), @types.Scalar::Int(3L))
  let b_gather = ColumnStorage::gather_selection(
    builtin,
    SelectionVector::Indices(fixed32([2, 0])),
  )
  assert_eq(storage_get_total(b_gather, 0), @types.Scalar::Int(3L))
  assert_eq(storage_get_total(b_gather, 1), @types.Scalar::Int(1L))

  let bad = Ok(
    ColumnStorage::gather_selection(
      numeric,
      SelectionVector::Indices(fixed32([5])),
    ),
  ) catch {
    e => Err(e)
  }
  assert_true(bad is Err(@types.DataError::IndexOutOfBounds(5)))
}
