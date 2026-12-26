// Whitebox pins for the Dictionary (LowCardinality) column backend: builder
// construction and refusals, code/value reads, dense materialisation of every
// flat physical kind, zero-copy slices and code-only gathers, cast fallback,
// and content equality against the dense twin.

///|
fn dict_build(
  dtype : @types.DataType,
  values : Array[@types.Scalar],
  slots : Array[(Int32, Bool)],
) -> DictionaryColumn raise {
  let dict = BuiltinColumn::from_scalars(dtype, values, name="d")
  let b = DictionaryBuilder::new(dict, slots.length())
  for slot in slots {
    let (code, valid) = slot
    b.push(code, valid)
  }
  b.finish()
}

///|
fn dict_storage(
  dtype : @types.DataType,
  values : Array[@types.Scalar],
  slots : Array[(Int32, Bool)],
) -> ColumnStorage raise {
  ColumnStorage::Dictionary(dict_build(dtype, values, slots))
}

///|
fn dict_list_dtype() -> @types.DataType {
  @types.DataType::List(@types.DataType::Int)
}

///|
test "dictionary columns read and materialise every flat physical kind" {
  // I64 riders: Int, Date, Timestamp, Duration share the I64 buffer.
  let ci = dict_build(
    @types.DataType::Int,
    [@types.Scalar::Int(10), @types.Scalar::Int(20)],
    [(0, true), (0, false), (1, true)],
  )
  assert_eq(ci.dtype(), @types.DataType::Int)
  assert_eq(ci.len(), 3)
  assert_false(ci.is_empty())
  assert_eq(ci.null_count(), 1)
  assert_eq(ci.get(0), @types.Scalar::Int(10))
  assert_eq(ci.get(1), @types.Scalar::Null)
  assert_eq(ci.get(2), @types.Scalar::Int(20))
  assert_true(ci.is_null(1))
  assert_false(ci.is_null(0))
  assert_true(ci.is_valid_total(0))
  assert_false(ci.is_valid_total(1))
  assert_false(ci.is_valid_total(3))
  assert_eq(ci.to_cells(), [
    Some(@types.Scalar::Int(10)),
    None,
    Some(@types.Scalar::Int(20)),
  ])
  assert_eq(ci.validity().to_bools(), [true, false, true])
  match ci.data() {
    ColumnData::I64(a) => assert_eq(a.to_owned(), [10L, 0L, 20L])
    _ => fail("Int dictionary must materialise I64")
  }
  let date = dict_build(
    @types.DataType::Date,
    [@types.Scalar::Date(1), @types.Scalar::Date(9)],
    [(1, true), (0, false)],
  )
  assert_eq(date.get(0), @types.Scalar::Date(9))
  assert_eq(date.to_cells(), [Some(@types.Scalar::Date(9)), None])
  let ts = dict_build(
    @types.DataType::Timestamp,
    [@types.Scalar::Timestamp(5)],
    [(0, true)],
  )
  assert_eq(ts.get(0), @types.Scalar::Timestamp(5))
  let dur = dict_build(
    @types.DataType::Duration,
    [@types.Scalar::Duration(-2)],
    [(0, true)],
  )
  assert_eq(dur.get(0), @types.Scalar::Duration(-2))

  let cf = dict_build(
    @types.DataType::Float,
    [@types.Scalar::Float(1.5), @types.Scalar::Float(-2.5)],
    [(1, true), (0, false), (0, true)],
  )
  assert_eq(cf.to_cells(), [
    Some(@types.Scalar::Float(-2.5)),
    None,
    Some(@types.Scalar::Float(1.5)),
  ])
  match cf.data() {
    ColumnData::F64(a) => assert_eq(a.to_owned(), [-2.5, 0.0, 1.5])
    _ => fail("Float dictionary must materialise F64")
  }

  let cb = dict_build(
    @types.DataType::Bool,
    [@types.Scalar::Bool(true), @types.Scalar::Bool(false)],
    [(0, true), (1, false), (1, true)],
  )
  assert_eq(cb.to_cells(), [
    Some(@types.Scalar::Bool(true)),
    None,
    Some(@types.Scalar::Bool(false)),
  ])
  match cb.data() {
    ColumnData::Bool(a) => assert_eq(a.to_owned(), [true, false, false])
    _ => fail("Bool dictionary must materialise Bool")
  }

  let long = "abcdefghijklmnopqrst"
  let cs = dict_build(
    @types.DataType::String,
    [@types.Scalar::String("ok"), @types.Scalar::String(long)],
    [(0, true), (1, false), (1, true)],
  )
  assert_eq(cs.to_cells(), [
    Some(@types.Scalar::String("ok")),
    None,
    Some(@types.Scalar::String(long)),
  ])
  match cs.data() {
    ColumnData::Utf8(a) => assert_eq(a.to_strings(), ["ok", "", long])
    _ => fail("String dictionary must materialise Utf8")
  }

  let dec_a = @types.Dec128::parse_opt("1.5").unwrap()
  let dec_b = @types.Dec128::parse_opt("-2.25").unwrap()
  let cd = dict_build(
    @types.DataType::Decimal,
    [@types.Scalar::Decimal(dec_a), @types.Scalar::Decimal(dec_b)],
    [(1, true), (0, false)],
  )
  assert_eq(cd.to_cells(), [Some(@types.Scalar::Decimal(dec_b)), None])
  match cd.data() {
    ColumnData::Dec(a) => {
      assert_eq(a.length(), 2)
      assert_true(a[0].equal(dec_b))
      assert_true(a[1].is_nan())
    }
    _ => fail("Decimal dictionary must materialise Dec")
  }

  // Out-of-bounds reads raise the shared diagnostic.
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
}

///|
test "DictionaryBuilder refuses invalid value sets, codes and lengths" {
  // Nullable dictionary value set.
  let nullable = BuiltinColumn::from_int_options([Some(1), None])
  assert_true(
    (Ok(DictionaryBuilder::new(nullable, 1)) catch { e => Err(e) }) is Err(_),
  )
  // Non-flat dictionary value set has no physical expansion.
  let nested = BuiltinColumn::from_scalars(dict_list_dtype(), [], name="d")
  assert_true(
    (Ok(DictionaryBuilder::new(nested, 1)) catch { e => Err(e) }) is Err(_),
  )
  let dict = BuiltinColumn::from_int_options([Some(1), Some(2)])
  let empty = DictionaryBuilder::new(dict, -3)
  let empty_col = empty.finish()
  assert_true(empty_col.is_empty())
  // A valid push past the value set or past capacity refuses.
  let b = DictionaryBuilder::new(dict, 1)
  assert_eq(
    Ok(b.push(-1, true)) catch {
      e => Err(e)
    },
    Err(@types.DataError::IndexOutOfBounds(-1)),
  )
  assert_eq(
    Ok(b.push(2, true)) catch {
      e => Err(e)
    },
    Err(@types.DataError::IndexOutOfBounds(2)),
  )
  assert_true((Ok(b.push(0, true)) catch { e => Err(e) }) is Ok(_))
  assert_eq(
    Ok(b.push(0, false)) catch {
      e => Err(e)
    },
    Err(
      @types.DataError::InvalidOperation(
        "a dictionary builder push goes past its length",
      ),
    ),
  )
  // Finishing before filling every slot refuses.
  let short = DictionaryBuilder::new(dict, 2)
  ignore(short.push(0, true))
  assert_true(
    (Ok(short.finish()) catch {
      _ => Err(@types.DataError::IndexOutOfBounds(0))
    })
    is Err(_),
  )
  // A partial snapshot returns the pushed prefix and None after it.
  let partial = DictionaryBuilder::new(dict, 3)
  ignore(partial.push(1, true))
  ignore(partial.push(0, false))
  assert_eq(partial.to_cells(), [Some(@types.Scalar::Int(2)), None, None])
  // A dictionary whose expanded string payload passes the bound refuses to
  // finish rather than letting `data()` overflow.
  let long = "abcdefghij".repeat(800)
  let string_dict = BuiltinColumn::from_strings([long])
  let big = DictionaryBuilder::new(string_dict, 270_000)
  for _ in 0..<270_000 {
    ignore(big.push(0, true))
  }
  assert_true(
    (Ok(big.finish()) catch { _ => Err(@types.DataError::IndexOutOfBounds(0)) })
    is Err(_),
  )
}

///|
test "Dictionary storage forwards inspection, sub-views, cast and equality" {
  let col = dict_build(
    @types.DataType::Int,
    [@types.Scalar::Int(10), @types.Scalar::Int(20)],
    [(0, true), (1, false), (1, true), (0, true), (1, true)],
  )
  let st = ColumnStorage::Dictionary(col)
  assert_eq(st.kind(), StorageKind::Dictionary)
  assert_eq(st.dtype(), @types.DataType::Int)
  assert_eq(st.len(), 5)
  assert_false(st.is_empty())
  assert_eq(st.null_count(), 1)
  assert_true(st.is_null(1))
  assert_false(st.is_null(0))
  assert_eq(st.get(0), @types.Scalar::Int(10))
  assert_eq(st.get(1), @types.Scalar::Null)
  assert_eq(st.get(4), @types.Scalar::Int(20))
  assert_eq(storage_get_total(st, 2), @types.Scalar::Int(20))
  assert_eq(storage_get_total(st, 1), @types.Scalar::Null)
  assert_eq(storage_get_total(st, 9), @types.Scalar::Null)
  assert_eq(storage_get_total(st, -1), @types.Scalar::Null)
  assert_eq(
    dict_storage(@types.DataType::Int, [@types.Scalar::Int(1)], []).is_empty(),
    true,
  )

  // Slice is a zero-copy window over codes and validity.
  let sliced = st.slice_total(1, 4)
  assert_eq(sliced.kind(), StorageKind::Dictionary)
  assert_eq(sliced.len(), 3)
  assert_eq(sliced.get(0), @types.Scalar::Null)
  assert_eq(sliced.get(1), @types.Scalar::Int(20))
  assert_eq(sliced.get(2), @types.Scalar::Int(10))
  assert_eq(st.slice_total(-3, 99).len(), 5)
  assert_eq(st.slice_total(4, 1).len(), 0)

  // Take gathers codes and validity; out-of-range indices refuse.
  let idx : Array[Int32] = [4, 1, 0]
  let taken = st.take(idx.exact_view())
  assert_eq(taken.kind(), StorageKind::Dictionary)
  assert_eq(taken.len(), 3)
  assert_eq(taken.get(0), @types.Scalar::Int(20))
  assert_eq(taken.get(1), @types.Scalar::Null)
  assert_eq(taken.get(2), @types.Scalar::Int(10))
  let bad : Array[Int32] = [0, 7]
  assert_eq(
    Ok(st.take(bad.exact_view())) catch {
      e => Err(e)
    },
    Err(@types.DataError::IndexOutOfBounds(7)),
  )
  let fixed : FixedArray[Int32] = FixedArray::from_array(idx.exact_view())
  let gathered = st.gather_selection(SelectionVector::Indices(fixed))
  assert_eq(gathered.kind(), StorageKind::Dictionary)
  assert_eq(gathered.len(), 3)
  let all = st.gather_selection(SelectionVector::All(5))
  assert_eq(all.len(), 5)
  let window = st.gather_selection(SelectionVector::Slice(1, 2))
  assert_eq(window.len(), 2)
  assert_eq(window.get(0), @types.Scalar::Null)

  // Cast evaluates the small value set once and keeps every row's code.
  let cast = st.cast(@types.DataType::Float)
  assert_eq(cast.kind(), StorageKind::Dictionary)
  assert_eq(cast.dtype(), @types.DataType::Float)
  assert_eq(storage_get_total(cast, 0), @types.Scalar::Float(10.0))
  assert_eq(storage_get_total(cast, 1), @types.Scalar::Null)
  assert_eq(storage_get_total(cast, 4), @types.Scalar::Float(20.0))
  let dense = ColumnStorage::Builtin(
    BuiltinColumn::from_int_options([
      Some(10),
      None,
      Some(20),
      Some(10),
      Some(20),
    ]),
  )
  assert_true(st == dense)
  assert_true(dense == st)
  assert_eq(col.to_builtin().null_count(), 1)
  // Bool dictionary materialisation path through equality too.
  let bd = dict_storage(
    @types.DataType::Bool,
    [@types.Scalar::Bool(true), @types.Scalar::Bool(false)],
    [(0, true), (1, true)],
  )
  assert_true(
    bd ==
    ColumnStorage::Builtin(
      BuiltinColumn::from_bool_options([Some(true), Some(false)]),
    ),
  )
}

///|
test "a nested child normalisation accepts a Dictionary child" {
  assert_true(
    child_normalized(
      dict_storage(@types.DataType::Int, [@types.Scalar::Int(0)], [(0, true)]),
    ),
  )
}

///|
test "dictionary cast maps values once and falls back dense on refused entries" {
  // Every entry parses: the casted value set stays a Dictionary column.
  let ok = dict_storage(
    @types.DataType::String,
    [@types.Scalar::String("2"), @types.Scalar::String("3")],
    [(1, true), (0, false), (0, true)],
  )
  let cast = ok.cast(@types.DataType::Int)
  assert_eq(cast.kind(), StorageKind::Dictionary)
  assert_eq(cast.dtype(), @types.DataType::Int)
  assert_eq(storage_get_total(cast, 0), @types.Scalar::Int(3))
  assert_eq(storage_get_total(cast, 1), @types.Scalar::Null)
  assert_eq(storage_get_total(cast, 2), @types.Scalar::Int(2))

  // An unused dictionary entry that refuses to parse falls back to the dense
  // cast, which only sees live rows and succeeds.
  let unused = dict_storage(
    @types.DataType::String,
    [@types.Scalar::String("10"), @types.Scalar::String("oops")],
    [(0, true), (0, false)],
  )
  let dense_cast = unused.cast(@types.DataType::Int)
  assert_eq(dense_cast.kind(), StorageKind::Builtin)
  assert_eq(storage_get_total(dense_cast, 0), @types.Scalar::Int(10))
  assert_eq(storage_get_total(dense_cast, 1), @types.Scalar::Null)

  // A live entry that refuses raises from the dense fallback the same way.
  let bad = dict_storage(
    @types.DataType::String,
    [@types.Scalar::String("oops")],
    [(0, true)],
  )
  assert_true(
    (Ok(bad.cast(@types.DataType::Int)) catch {
      _ => Err(@types.DataError::IndexOutOfBounds(0))
    })
    is Err(_),
  )
}
