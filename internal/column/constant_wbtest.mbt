// Whitebox pins for the Constant backend: construction validation, the
// typed accessors and materialisation for every flat dtype, the constant
// storage forwarding surface, and the equality / slice / take / cast paths.

///|
fn const_new(
  dtype : @types.DataType,
  value : @types.Scalar,
  len : Int32,
) -> ConstantColumn raise {
  match ConstantColumn::new(dtype, value, len) {
    Some(c) => c
    None => fail("expected a constant column for \{dtype}")
  }
}

///|
fn const_storage(
  dtype : @types.DataType,
  value : @types.Scalar,
  len : Int32,
) -> ColumnStorage raise {
  ColumnStorage::Constant(const_new(dtype, value, len))
}

///|
fn list_value(cells : Array[@types.Scalar]) -> @types.Scalar {
  @types.Scalar::List(@types.ListValue::ListValue(cells))
}

///|
fn struct_value(a : @types.Scalar) -> @types.Scalar {
  @types.Scalar::Struct(
    @types.StructValue::StructValue([@types.FieldValue::FieldValue("a", a)]),
  )
}

///|
test "ConstantColumn::new admits every flat dtype and rejects the rest" {
  // Non-flat dtypes have no physical buffer.
  assert_true(
    ConstantColumn::new(@types.DataType::Null, @types.Scalar::Null, 3) is None,
  )
  let list_dtype = @types.DataType::List(@types.DataType::Int)
  let lv = list_value([@types.Scalar::Int(1)])
  assert_true(ConstantColumn::new(list_dtype, lv, 2) is None)
  let struct_dtype = @types.DataType::Struct(
    @types.Schema::Schema([@types.Field::Field("a", @types.DataType::Int)]),
  )
  let sv = struct_value(@types.Scalar::Int(1))
  assert_true(ConstantColumn::new(struct_dtype, sv, 2) is None)
  // A nested scalar never fits a flat dtype.
  assert_true(ConstantColumn::new(@types.DataType::Int, lv, 2) is None)
  assert_true(ConstantColumn::new(@types.DataType::Int, sv, 2) is None)
  // Each flat dtype rejects a value of another dtype.
  for
    (dtype, wrong) in [
      (@types.DataType::Int, @types.Scalar::Float(1.0)),
      (@types.DataType::Float, @types.Scalar::Int(1)),
      (@types.DataType::Bool, @types.Scalar::Int(1)),
      (@types.DataType::String, @types.Scalar::Int(1)),
      (@types.DataType::Date, @types.Scalar::Int(1)),
      (@types.DataType::Timestamp, @types.Scalar::Int(1)),
      (@types.DataType::Duration, @types.Scalar::Int(1)),
      (@types.DataType::Decimal, @types.Scalar::Int(1)),
    ] {
    assert_true(ConstantColumn::new(dtype, wrong, 2) is None)
  }
  // The other scalar kinds are refused under an Int dtype too.
  let dec = @types.Dec128::parse_opt("1.5").unwrap()
  for
    wrong in [
      @types.Scalar::Bool(true),
      @types.Scalar::Date(1),
      @types.Scalar::Timestamp(1),
      @types.Scalar::Duration(1),
      @types.Scalar::Decimal(dec),
    ] {
    assert_true(ConstantColumn::new(@types.DataType::Int, wrong, 2) is None)
  }
  // Every flat dtype accepts its own value (the Decimal one too via value()).
  let cases : Array[(@types.DataType, @types.Scalar)] = [
    (@types.DataType::Int, @types.Scalar::Int(7)),
    (@types.DataType::Float, @types.Scalar::Float(1.5)),
    (@types.DataType::Bool, @types.Scalar::Bool(true)),
    (@types.DataType::String, @types.Scalar::String("ok")),
    (@types.DataType::Date, @types.Scalar::Date(19723)),
    (@types.DataType::Timestamp, @types.Scalar::Timestamp(10)),
    (@types.DataType::Duration, @types.Scalar::Duration(20)),
    (@types.DataType::Decimal, @types.Scalar::Decimal(dec)),
  ]
  for (dtype, value) in cases {
    let c = const_new(dtype, value, 4)
    assert_eq(c.len(), 4)
    assert_eq(c.dtype(), dtype)
    assert_eq(c.value(), value)
  }
  // A repeated long string past the payload bound is refused; a short or
  // fitting one is admitted.
  assert_true(
    ConstantColumn::new(
      @types.DataType::String,
      @types.Scalar::String("abcdefghijklmnopqrst"),
      120_000_000,
    )
    is None,
  )
  assert_true(
    ConstantColumn::new(
      @types.DataType::String,
      @types.Scalar::String("abcdefghijklmnopqrst"),
      100,
    )
    is Some(_),
  )
  // A negative length clamps to an empty column.
  let empty = const_new(@types.DataType::Int, @types.Scalar::Int(1), -5)
  assert_eq(empty.len(), 0)
  assert_true(empty.is_empty())
}

///|
test "ConstantColumn reads, types, and materialises each flat cell kind" {
  // Int / Date / Timestamp / Duration all carry an I64 cell.
  let ci = const_new(@types.DataType::Int, @types.Scalar::Int(7), 3)
  assert_eq(ci.as_i64(), Some(7))
  assert_eq(ci.as_f64(), None)
  assert_eq(ci.as_bool(), None)
  assert_eq(ci.as_string(), None)
  assert_eq(ci.get(0), @types.Scalar::Int(7))
  assert_eq(ci.get(2), @types.Scalar::Int(7))
  assert_false(ci.is_null(0))
  assert_true(ci.is_valid_total(0))
  assert_false(ci.is_valid_total(-1))
  assert_false(ci.is_valid_total(3))
  assert_eq(ci.null_count(), 0)
  assert_eq(
    Ok(ci.get(-1)) catch {
      e => Err(e)
    },
    Err(@types.DataError::IndexOutOfBounds(-1)),
  )
  assert_eq(
    Ok(ci.get(3)) catch {
      e => Err(e)
    },
    Err(@types.DataError::IndexOutOfBounds(3)),
  )
  assert_eq(
    Ok(ci.is_null(3)) catch {
      e => Err(e)
    },
    Err(@types.DataError::IndexOutOfBounds(3)),
  )
  match ci.data() {
    ColumnData::I64(a) => assert_eq(a.to_owned(), [7L, 7L, 7L])
    _ => fail("Int constant must materialise an I64 buffer")
  }
  assert_true(ci.validity().is_all_valid())

  let date = const_new(@types.DataType::Date, @types.Scalar::Date(19723), 2)
  assert_eq(date.value(), @types.Scalar::Date(19723))
  assert_eq(date.as_i64(), Some(19723))
  let ts = const_new(
    @types.DataType::Timestamp,
    @types.Scalar::Timestamp(1234),
    2,
  )
  assert_eq(ts.value(), @types.Scalar::Timestamp(1234))
  assert_eq(ts.as_i64(), Some(1234))
  let dur = const_new(@types.DataType::Duration, @types.Scalar::Duration(-9), 2)
  assert_eq(dur.value(), @types.Scalar::Duration(-9))
  assert_eq(dur.as_i64(), Some(-9))

  let cf = const_new(@types.DataType::Float, @types.Scalar::Float(2.5), 2)
  assert_eq(cf.as_f64(), Some(2.5))
  assert_eq(cf.as_i64(), None)
  assert_eq(cf.value(), @types.Scalar::Float(2.5))
  match cf.data() {
    ColumnData::F64(a) => assert_eq(a.to_owned(), [2.5, 2.5])
    _ => fail("Float constant must materialise an F64 buffer")
  }

  let cb = const_new(@types.DataType::Bool, @types.Scalar::Bool(true), 2)
  assert_eq(cb.as_bool(), Some(true))
  assert_eq(cb.as_i64(), None)
  assert_eq(cb.value(), @types.Scalar::Bool(true))
  match cb.data() {
    ColumnData::Bool(a) => assert_eq(a.to_owned(), [true, true])
    _ => fail("Bool constant must materialise a Bool buffer")
  }

  let cs = const_new(@types.DataType::String, @types.Scalar::String("abc"), 2)
  assert_eq(cs.as_string(), Some("abc"))
  assert_eq(cs.as_i64(), None)
  assert_eq(cs.value(), @types.Scalar::String("abc"))
  match cs.data() {
    ColumnData::Utf8(a) => assert_eq(a.to_strings(), ["abc", "abc"])
    _ => fail("String constant must materialise a Utf8 buffer")
  }
  // A payload-bearing long string materialises the same repeated cell.
  let long = "abcdefghijklmnopqrst"
  let cl = const_new(@types.DataType::String, @types.Scalar::String(long), 2)
  match cl.data() {
    ColumnData::Utf8(a) => assert_eq(a.to_strings(), [long, long])
    _ => fail("long String constant must materialise a Utf8 buffer")
  }

  let dec = @types.Dec128::parse_opt("1.5").unwrap()
  let cd = const_new(@types.DataType::Decimal, @types.Scalar::Decimal(dec), 2)
  assert_eq(cd.as_i64(), None)
  assert_eq(cd.as_string(), None)
  assert_eq(cd.value(), @types.Scalar::Decimal(dec))
  match cd.data() {
    ColumnData::Dec(a) => {
      assert_eq(a.length(), 2)
      assert_true(a[0].equal(dec))
      assert_true(a[1].equal(dec))
    }
    _ => fail("Decimal constant must materialise a Dec buffer")
  }
}

///|
test "ConstantColumn null materialisation uses canonical placeholders" {
  for
    (dtype, tag) in [
      (@types.DataType::Int, "i64"),
      (@types.DataType::Float, "f64"),
      (@types.DataType::Bool, "bool"),
      (@types.DataType::String, "utf8"),
      (@types.DataType::Decimal, "dec"),
    ] {
    let c = const_new(dtype, @types.Scalar::Null, 3)
    assert_eq(c.null_count(), 3)
    assert_false(c.is_valid_total(0))
    assert_eq(c.value(), @types.Scalar::Null)
    assert_eq(c.get(1), @types.Scalar::Null)
    assert_true(c.is_null(0))
    let valid = c.validity()
    assert_eq(valid.to_bools(), [false, false, false])
    match (tag, c.data()) {
      ("i64", ColumnData::I64(a)) => assert_eq(a.to_owned(), [0L, 0L, 0L])
      ("f64", ColumnData::F64(a)) => assert_eq(a.to_owned(), [0.0, 0.0, 0.0])
      ("bool", ColumnData::Bool(a)) =>
        assert_eq(a.to_owned(), [false, false, false])
      ("utf8", ColumnData::Utf8(a)) => assert_eq(a.to_strings(), ["", "", ""])
      ("dec", ColumnData::Dec(a)) => {
        assert_eq(a.length(), 3)
        assert_true(a[0].is_nan())
      }
      _ => fail("null constant materialised the wrong buffer kind for \{tag}")
    }
  }
  // A zero-length all-null constant takes the zero-bitmap branch.
  let empty = const_new(@types.DataType::String, @types.Scalar::Null, 0)
  assert_true(empty.validity().is_all_valid())
}

///|
test "Constant storage forwards inspection, slices, takes, gathers and cast" {
  let st = const_storage(@types.DataType::Int, @types.Scalar::Int(7), 5)
  assert_eq(st.kind(), StorageKind::Constant)
  assert_eq(st.dtype(), @types.DataType::Int)
  assert_eq(st.len(), 5)
  assert_false(st.is_empty())
  assert_eq(st.null_count(), 0)
  assert_false(st.is_null(0))
  assert_eq(st.get(0), @types.Scalar::Int(7))
  assert_eq(storage_get_total(st, 0), @types.Scalar::Int(7))
  assert_eq(storage_get_total(st, 99), @types.Scalar::Null)
  assert_eq(storage_get_total(st, -1), @types.Scalar::Null)
  match st.data() {
    ColumnData::I64(a) => assert_eq(a.length(), 5)
    _ => fail("constant storage must materialise I64")
  }
  assert_true(st.validity().is_all_valid())
  assert_true(
    const_storage(@types.DataType::Int, @types.Scalar::Int(7), 0).is_empty(),
  )
  let null_st = const_storage(@types.DataType::Int, @types.Scalar::Null, 2)
  assert_eq(null_st.null_count(), 2)
  assert_true(null_st.is_null(0))
  assert_eq(storage_get_total(null_st, 0), @types.Scalar::Null)

  // Slice clamps and keeps the constant backend with the new length.
  let sliced = st.slice_total(1, 4)
  assert_eq(sliced.kind(), StorageKind::Constant)
  assert_eq(sliced.len(), 3)
  assert_eq(sliced.get(0), @types.Scalar::Int(7))
  assert_eq(st.slice_total(-3, 99).len(), 5)
  assert_eq(st.slice_total(3, 1).len(), 0)

  // Take validates indices and keeps the constant backend.
  let idx : Array[Int32] = [0, 4, 2]
  let taken = st.take(idx.exact_view())
  assert_eq(taken.kind(), StorageKind::Constant)
  assert_eq(taken.len(), 3)
  assert_eq(taken.get(1), @types.Scalar::Int(7))
  let bad_idx : Array[Int32] = [1, 9]
  assert_eq(
    Ok(st.take(bad_idx.exact_view())) catch {
      e => Err(e)
    },
    Err(@types.DataError::IndexOutOfBounds(9)),
  )

  // The selection vector paths route through slice / take.
  let all = st.gather_selection(SelectionVector::All(5))
  assert_eq(all.kind(), StorageKind::Constant)
  assert_eq(all.len(), 5)
  let sel = st.gather_selection(SelectionVector::Slice(1, 2))
  assert_eq(sel.kind(), StorageKind::Constant)
  assert_eq(sel.len(), 2)
  let fixed_idx : FixedArray[Int32] = FixedArray::from_array(idx.exact_view())
  let picked = st.gather_selection(SelectionVector::Indices(fixed_idx))
  assert_eq(picked.kind(), StorageKind::Constant)
  assert_eq(picked.len(), 3)

  // Cast materialises to Builtin and reuses the Builtin cast machine.
  let cast = st.cast(@types.DataType::Float)
  assert_eq(cast.kind(), StorageKind::Builtin)
  assert_eq(cast.dtype(), @types.DataType::Float)
  assert_eq(storage_get_total(cast, 0), @types.Scalar::Float(7.0))
  let str_st = const_storage(
    @types.DataType::String,
    @types.Scalar::String("x"),
    2,
  )
  match (Ok(str_st.cast(@types.DataType::Int)) catch { e => Err(e) }) {
    Err(_) => ()
    Ok(_) => fail("String constant cast to Int must refuse")
  }
}

///|
test "Constant storage equality matches its materialised Builtin twin" {
  let dec = @types.Dec128::parse_opt("1.5").unwrap()
  let pairs : Array[(ColumnStorage, ColumnStorage)] = [
    (
      const_storage(@types.DataType::Int, @types.Scalar::Int(7), 2),
      const_storage(@types.DataType::Int, @types.Scalar::Int(7), 2),
    ),
    (
      const_storage(@types.DataType::Float, @types.Scalar::Float(1.5), 2),
      const_storage(@types.DataType::Float, @types.Scalar::Float(1.5), 2),
    ),
    (
      const_storage(@types.DataType::Bool, @types.Scalar::Bool(true), 2),
      const_storage(@types.DataType::Bool, @types.Scalar::Bool(true), 2),
    ),
    (
      const_storage(@types.DataType::String, @types.Scalar::String("ab"), 2),
      const_storage(@types.DataType::String, @types.Scalar::String("ab"), 2),
    ),
    (
      const_storage(@types.DataType::Date, @types.Scalar::Date(5), 2),
      const_storage(@types.DataType::Date, @types.Scalar::Date(5), 2),
    ),
    (
      const_storage(@types.DataType::Decimal, @types.Scalar::Decimal(dec), 2),
      const_storage(@types.DataType::Decimal, @types.Scalar::Decimal(dec), 2),
    ),
  ]
  for (a, b) in pairs {
    assert_true(a == b)
  }
  // Content equality across backends: constant vs Builtin / Numeric.
  let s7 = const_storage(@types.DataType::Int, @types.Scalar::Int(7), 3)
  assert_true(s7 == ColumnStorage::Builtin(test_ints([7, 7, 7])))
  assert_true(
    s7 != const_storage(@types.DataType::Int, @types.Scalar::Int(8), 3),
  )
  assert_true(
    s7 != const_storage(@types.DataType::Int, @types.Scalar::Int(7), 2),
  )
  let nulls = const_storage(@types.DataType::Int, @types.Scalar::Null, 2)
  assert_true(
    nulls ==
    ColumnStorage::Builtin(BuiltinColumn::from_int_options([None, None])),
  )
  let nan = const_storage(
    @types.DataType::Float,
    @types.Scalar::Float(0.0 / 0.0),
    2,
  )
  assert_true(nan != nan)
}

///|
test "nested child normalisation accepts a Constant child" {
  // A nested column's children are only checked for null-slot placeholders
  // on dense backends; a Constant child carries no stored buffer to check.
  assert_true(
    child_normalized(
      const_storage(@types.DataType::Int, @types.Scalar::Int(1), 2),
    ),
  )
}
