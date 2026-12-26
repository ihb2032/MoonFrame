// Whitebox pins for Dictionary key columns through the row-hashing engine:
// code-hash lookups agree with dense cell hashes, rows_equal canonicalizes
// dictionary entries against dense/dictionary twins, and the grouping row
// table takes the direct code-indexed path.

///|
fn rowdict_series(
  name : String,
  dtype : @types.DataType,
  values : Array[@types.Scalar],
  slots : Array[(Int32, Bool)],
) -> @series.Series raise {
  let dict = @column.BuiltinColumn::from_scalars(dtype, values, name="d")
  let b = @column.DictionaryBuilder::new(dict, slots.length())
  for slot in slots {
    let (code, valid) = slot
    b.push(code, valid)
  }
  @series.Series::from_dictionary(name, b.finish())
}

///|
test "dictionary key hashes match dense cells across every flat dtype" {
  let di = rowdict_series(
    "d",
    @types.DataType::Int,
    [@types.Scalar::Int(10), @types.Scalar::Int(20)],
    [(0, true), (1, false), (1, true), (0, true)],
  )
  let dense_i = i64_keys([Some(10), None, Some(20), Some(10)])
  let hi = row_hashes([di], 4)
  let hd = row_hashes([dense_i], 4)
  for i in 0..<4 {
    assert_eq(hi.unsafe_get(i), hd.unsafe_get(i))
    assert_eq(row_hash([di], i), row_hash([dense_i], i))
  }
  assert_eq(row_hash([di], 9), HASH_NULL)

  let long = "a-dictionary-value-longer-than-twelve-bytes"
  let ds = rowdict_series(
    "s",
    @types.DataType::String,
    [@types.Scalar::String("alpha"), @types.Scalar::String(long)],
    [(1, true), (0, false), (0, true), (1, true)],
  )
  let dense_s = str_opt_keys([Some(long), None, Some("alpha"), Some(long)])
  let hs = row_hashes([ds], 4)
  let hds = row_hashes([dense_s], 4)
  for i in 0..<4 {
    assert_eq(hs.unsafe_get(i), hds.unsafe_get(i))
  }

  let nan = 0.0 / 0.0
  let df = rowdict_series(
    "f",
    @types.DataType::Float,
    [
      @types.Scalar::Float(1.5),
      @types.Scalar::Float(nan),
      @types.Scalar::Float(-0.0),
      @types.Scalar::Float(0.0),
    ],
    [(0, true), (1, true), (2, true), (3, true), (2, false)],
  )
  let dense_f = f64_keys([Some(1.5), Some(nan), Some(-0.0), Some(0.0), None])
  let hf = row_hashes([df], 5)
  let hdf = row_hashes([dense_f], 5)
  for i in 0..<5 {
    assert_eq(hf.unsafe_get(i), hdf.unsafe_get(i))
  }
  assert_eq(hf.unsafe_get(2), hf.unsafe_get(3))

  let db = rowdict_series(
    "b",
    @types.DataType::Bool,
    [@types.Scalar::Bool(true), @types.Scalar::Bool(false)],
    [(1, true), (0, true), (0, false)],
  )
  let dense_b = bool_keys([Some(false), Some(true), None])
  let hb = row_hashes([db], 3)
  let hdb = row_hashes([dense_b], 3)
  for i in 0..<3 {
    assert_eq(hb.unsafe_get(i), hdb.unsafe_get(i))
  }

  let ddec = rowdict_series(
    "dec",
    @types.DataType::Decimal,
    [
      @types.Scalar::Decimal(dec_of("1.0")),
      @types.Scalar::Decimal(dec_of("2.5")),
    ],
    [(0, true), (1, true), (0, false)],
  )
  let dense_dec = dec_keys([Some(dec_of("1.00")), Some(dec_of("2.5")), None])
  let hdec = row_hashes([ddec], 3)
  let hddec = row_hashes([dense_dec], 3)
  for i in 0..<3 {
    assert_eq(hdec.unsafe_get(i), hddec.unsafe_get(i))
  }

  // Multi-column combination agrees with dense keys.
  let combo_d : ReadOnlyArray[@series.Series] = [di, dense_s]
  let combo_n : ReadOnlyArray[@series.Series] = [dense_i, dense_s]
  let cmp = row_hashes(combo_d, 4)
  let cnp = row_hashes(combo_n, 4)
  for i in 0..<4 {
    assert_eq(cmp.unsafe_get(i), cnp.unsafe_get(i))
    assert_eq(row_hash(combo_d, i), row_hash(combo_n, i))
  }
}

///|
test "rows_equal canonicalizes dictionary entries against dense and dictionary twins" {
  let da = rowdict_series(
    "a",
    @types.DataType::Int,
    [@types.Scalar::Int(10), @types.Scalar::Int(20)],
    [(0, true), (1, true), (0, false)],
  )
  let db = rowdict_series(
    "b",
    @types.DataType::Int,
    [@types.Scalar::Int(20), @types.Scalar::Int(10)],
    [(0, true), (1, true), (0, false)],
  )
  let dense = i64_keys([Some(10), Some(20), None, Some(99)])
  assert_true(rows_equal([da], 0, [db], 1))
  assert_false(rows_equal([da], 0, [db], 0))
  assert_true(rows_equal([da], 2, [db], 2))
  assert_true(rows_equal([da], 0, [dense], 0))
  assert_false(rows_equal([da], 0, [dense], 3))
  assert_true(rows_equal([dense], 1, [da], 1))
  assert_true(rows_equal([dense], 2, [da], 2))

  let nan = 0.0 / 0.0
  let df = rowdict_series(
    "f",
    @types.DataType::Float,
    [@types.Scalar::Float(nan), @types.Scalar::Float(-0.0)],
    [(0, true), (1, true)],
  )
  let dense_f = f64_keys([Some(0.0 / 0.0), Some(0.0)])
  assert_true(rows_equal([df], 0, [dense_f], 0))
  assert_true(rows_equal([df], 1, [dense_f], 1))

  let dd = rowdict_series(
    "d",
    @types.DataType::Decimal,
    [@types.Scalar::Decimal(dec_of("1.0"))],
    [(0, true)],
  )
  let dense_d = dec_keys([Some(dec_of("1.00"))])
  assert_true(rows_equal([dd], 0, [dense_d], 0))
}

///|
test "build_for_grouping takes the direct code-indexed path for dictionary keys" {
  let d = rowdict_series(
    "k",
    @types.DataType::Int,
    [@types.Scalar::Int(10), @types.Scalar::Int(20), @types.Scalar::Int(30)],
    [(1, true), (0, true), (1, false), (1, true), (0, true)],
  )
  let t = RowTable::build_for_grouping([d], 5)
  assert_eq(t.nrows(), 5)
  assert_eq(t.ngroups(), 3)
  assert_eq(t.group_of_rows().to_owned(), [0, 1, 2, 0, 1])
  assert_eq(t.representative(0), 0)
  assert_eq(t.representative(1), 1)
  assert_eq(t.representative(2), 2)
  // Same dictionary probe, dense probe, and missing probes.
  assert_eq(t.probe([d], 0), 0)
  assert_eq(t.probe([d], 1), 1)
  assert_eq(t.probe([d], 2), 2)
  let dense = i64_keys([Some(20), Some(10), None, Some(99), Some(30)])
  assert_eq(t.probe([dense], 0), 0)
  assert_eq(t.probe([dense], 1), 1)
  assert_eq(t.probe([dense], 2), 2)
  assert_eq(t.probe([dense], 3), -1)
  assert_eq(t.probe([dense], 4), -1)
  assert_eq(t.probe_with_hash([dense], 0, 0UL), 0)
  assert_eq(t.probe([d, d], 0), -1)
  assert_eq(t.probe([], 0), -1)
  // The direct path still gives the row table's group index chains.
  let gi = t.group_index()
  assert_eq(gi.group_count(), 3)
  assert_eq(gi.group_head(0), 0)
  assert_eq(gi.next_row(0), 3)
  assert_eq(gi.group_head(1), 1)
  assert_eq(gi.next_row(1), 4)

  // Grouping fallbacks: non-dictionary single, multi-key, zero rows.
  let ints = @series.Series::from_ints("i", [10L, 20L, 10L])
  let tf = RowTable::build_for_grouping([ints], 3)
  assert_eq(tf.group_of_rows().to_owned(), [0, 1, 0])
  let tm = RowTable::build_for_grouping([d, ints], 3)
  assert_eq(tm.group_of_rows().to_owned(), [0, 1, 2])
  let empty = RowTable::build_for_grouping([d], 0)
  assert_eq(empty.ngroups(), 0)

  // No null group: a null probe misses; a table with only nulls probes null.
  let plain = rowdict_series(
    "p",
    @types.DataType::Int,
    [@types.Scalar::Int(7)],
    [(0, true), (0, true)],
  )
  let tp = RowTable::build_for_grouping([plain], 2)
  assert_eq(tp.ngroups(), 1)
  let with_null = i64_keys([None])
  assert_eq(tp.probe([with_null], 0), -1)
  // A dictionary with an empty value set still groups its null rows directly.
  let empty_dict = rowdict_series("e", @types.DataType::Int, [], [
    (0, false),
    (0, false),
  ])
  let te = RowTable::build_for_grouping([empty_dict], 2)
  assert_eq(te.ngroups(), 1)
  assert_eq(te.group_of_rows().to_owned(), [0, 0])
  assert_eq(te.probe([empty_dict], 0), 0)
  let valid_probe = i64_keys([Some(1)])
  assert_eq(te.probe([valid_probe], 0), -1)
}

///|
test "SwissTable build over a dictionary key probes both representations" {
  let d = rowdict_series(
    "k",
    @types.DataType::String,
    [@types.Scalar::String("a"), @types.Scalar::String("bbbbbbbbbbbbbbbbbbbb")],
    [(0, true), (1, true), (0, true), (0, false), (1, true)],
  )
  let t = RowTable::build([d], 5)
  assert_eq(t.ngroups(), 3)
  assert_eq(t.group_of_rows().to_owned(), [0, 1, 0, 2, 1])
  let dense = str_opt_keys([
    Some("a"),
    Some("bbbbbbbbbbbbbbbbbbbb"),
    Some("a"),
    None,
    Some("zzz"),
  ])
  assert_eq(t.probe([d], 1), 1)
  assert_eq(t.probe([dense], 2), 0)
  assert_eq(t.probe([dense], 4), -1)
  let h = row_hash([dense], 1)
  assert_eq(t.probe_with_hash([dense], 1, h), 1)
}
