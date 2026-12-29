///|
/// Test-side twin of the retired precomputed-hash probe: dispatched on the
/// same table shapes so the batched-hash probe paths stay covered.
fn RowTable::probe_with_hash(
  self : RowTable,
  keys : ArrayView[@series.Series],
  row : Int32,
  hash : UInt64,
) -> Int32 {
  if self.dict_direct.length() > 0 || self.dict_null_gid >= 0 {
    return self.probe_dict_direct(keys, row)
  }
  if self.direct.length() > 0 {
    return self.probe_direct(keys, row)
  }
  self.probe_swiss(keys, row, hash)
}

///|
test "RowTable::build uses the direct perfect-hash table for small I64 ranges" {
  let keys = @series.Series::from_ints("k", [5L, -2L, 5L, 7L, -2L])
  let t = RowTable::build([keys], 5)
  assert_eq(t.nrows(), 5)
  assert_eq(t.ngroups(), 3)
  assert_eq(t.group_of_rows().to_owned(), [0, 1, 0, 2, 1])
  assert_eq(t.representative(0), 0)
  assert_eq(t.representative(1), 1)
  assert_eq(t.representative(2), 3)
  assert_eq(t.representative(-1), -1)
  assert_eq(t.representative(3), -1)

  let probe = @series.Series::from_ints("k", [7L, 6L, -2L, 100L])
  assert_eq(t.probe([probe], 0), 2)
  assert_eq(t.probe([probe], 1), -1)
  assert_eq(t.probe([probe], 2), 1)
  assert_eq(t.probe([probe], 3), -1)
  // probe_with_hash ignores the hash on a direct table
  assert_eq(t.probe_with_hash([probe], 0, 0UL), 2)
  // null probe, wrong dtype/shape probe
  let nullable_probe = @series.Series::from_int_options("k", [None, Some(7L)])
  assert_eq(t.probe([nullable_probe], 0), -1)
  assert_eq(t.probe([nullable_probe], 1), 2)
  let float_probe = @series.Series::from_floats("k", [7.0])
  assert_eq(t.probe([float_probe], 0), -1)
  assert_eq(t.probe([keys, keys], 0), -1)
  assert_eq(t.probe([], 0), -1)

  let gi = t.group_index()
  assert_eq(gi.group_count(), 3)
  assert_eq(gi.group_head(0), 0)
  assert_eq(gi.next_row(0), 2)
  assert_eq(gi.next_row(2), -1)
  assert_eq(gi.group_head(1), 1)
  assert_eq(gi.next_row(1), 4)
  assert_eq(gi.group_head(2), 3)
  assert_eq(gi.group_head(-1), -1)
  assert_eq(gi.group_head(3), -1)
  assert_eq(gi.next_row(-1), -1)
  assert_eq(gi.next_row(5), -1)
}

///|
test "RowTable::build falls back to SwissTable when perfect hash declines" {
  // n <= 0
  let empty = @series.Series::from_ints("k", [])
  let t0 = RowTable::build([empty], 0)
  assert_eq(t0.nrows(), 0)
  assert_eq(t0.ngroups(), 0)
  assert_eq(t0.probe([empty], 0), -1)
  // keys length != 1 and empty keys
  let grand = RowTable::build([], 3)
  assert_eq(grand.nrows(), 3)
  assert_eq(grand.ngroups(), 1)
  assert_eq(grand.group_of_rows().to_owned(), [0, 0, 0])
  assert_eq(grand.probe([], 0), 0)
  let empty_grand = RowTable::build([], 0)
  assert_eq(empty_grand.ngroups(), 0)
  assert_eq(empty_grand.probe([], 0), -1)
  let ints = @series.Series::from_ints("k", [1L, 2L, 1L])
  let strs = @series.Series::from_strings("s", ["a", "b", "a"])
  let multi = RowTable::build([ints, strs], 3)
  assert_eq(multi.ngroups(), 2)
  assert_eq(multi.group_of_rows().to_owned(), [0, 1, 0])
  // non-I64 data
  let floats = @series.Series::from_floats("k", [1.5, 1.5, 2.5])
  let tf = RowTable::build([floats], 3)
  assert_eq(tf.ngroups(), 2)
  // nulls reject the all-valid perfect path
  let nulled = @series.Series::from_int_options("k", [
    Some(1L),
    None,
    Some(1L),
    None,
  ])
  let tn = RowTable::build([nulled], 4)
  assert_eq(tn.ngroups(), 2)
  assert_eq(tn.group_of_rows().to_owned(), [0, 1, 0, 1])
  // range above the perfect-hash bound
  let wide = @series.Series::from_ints("k", [0L, 70000L, 0L])
  let tw = RowTable::build([wide], 3)
  assert_eq(tw.ngroups(), 2)
  assert_eq(tw.group_of_rows().to_owned(), [0, 1, 0])
}

///|
test "RowTable SwissTable groups every key type and probes matches" {
  let nan = 0.0 / 0.0
  let floats = @series.Series::from_float_options("k", [
    Some(nan),
    None,
    Some(-0.0),
    Some(0.0),
    Some(nan),
    Some(1.5),
  ])
  let tf = RowTable::build([floats], 6)
  assert_eq(tf.ngroups(), 4)
  assert_eq(tf.group_of_rows().to_owned(), [0, 1, 2, 2, 0, 3])
  assert_eq(tf.probe([floats], 4), 0)
  assert_eq(tf.probe([floats], 5), 3)
  assert_eq(tf.probe_with_hash([floats], 5, row_hash([floats], 5)), 3)

  let bools = @series.Series::from_bool_options("k", [
    Some(true),
    Some(false),
    Some(true),
    None,
  ])
  let tb = RowTable::build([bools], 4)
  assert_eq(tb.group_of_rows().to_owned(), [0, 1, 0, 2])
  assert_eq(tb.probe([bools], 2), 0)

  let strs = @series.Series::from_string_options("k", [
    Some("a"),
    None,
    Some("a"),
    Some("b"),
  ])
  let ts = RowTable::build([strs], 4)
  assert_eq(ts.group_of_rows().to_owned(), [0, 1, 0, 2])
  assert_eq(ts.probe([strs], 3), 2)

  let decs = @series.Series::from_decimals("k", [
    Some(dec_of("1.0")),
    Some(dec_of("1.00")),
    Some(@types.Dec128::nan()),
    Some(@types.Dec128::nan().neg()),
    None,
    Some(dec_of("2")),
  ])
  let td = RowTable::build([decs], 6)
  assert_eq(td.group_of_rows().to_owned(), [0, 0, 1, 1, 2, 3])
  assert_eq(td.probe([decs], 5), 3)

  let lists = list_keys()
  let tl = RowTable::build([lists], 4)
  assert_eq(tl.group_of_rows().to_owned(), [0, 1, 2, 0])
  assert_eq(tl.probe([lists], 2), 2)
  let structs = struct_keys()
  let tst = RowTable::build([structs], 4)
  assert_eq(tst.group_of_rows().to_owned(), [0, 1, 2, 0])
  assert_eq(tst.probe([structs], 1), 1)
  // probe key-count mismatch
  let ints = @series.Series::from_ints("k", [1L])
  assert_eq(tst.probe([ints, ints], 0), -1)
  assert_eq(tst.probe([structs, structs], 0), -1)
}

///|
test "RowTable probes survive same-tag collisions and full groups" {
  // Scan spaced values so any pair spans past the perfect-hash bound.
  let scan = @series.Series::from_ints(
    "k",
    Array::makei(400, i => i.to_int64() * 70000L),
  )
  let hs = row_hashes([scan], 400)
  let counts : Array[Int32] = Array::make(128, 0)
  for i in 0..<400 {
    let b = h2_of(hs.unsafe_get(i)).to_int()
    counts[b] = counts[b] + 1
  }
  let mut bucket = -1
  for b in 0..<128 {
    if counts[b] >= 3 && bucket < 0 {
      bucket = b
    }
  }
  assert_true(bucket >= 0)
  let picked : Array[Int64] = []
  for i in 0..<400 {
    if h2_of(hs.unsafe_get(i)).to_int() == bucket && picked.length() < 3 {
      picked.push(i.to_int64() * 70000L)
    }
  }
  let pair = @series.Series::from_ints("k", [picked[0], picked[1]])
  let t = RowTable::build([pair], 2)
  assert_eq(t.ngroups(), 2)
  assert_eq(t.group_of_rows().to_owned(), [0, 1])
  assert_eq(t.probe([pair], 0), 0)
  assert_eq(t.probe([pair], 1), 1)
  let third = @series.Series::from_ints("k", [picked[2]])
  assert_eq(t.probe([third], 0), -1)

  // Fill one 16-slot group, forcing the 17th insert and an absent probe to
  // wrap to the next group.
  let candidates : Array[Int64] = []
  let mut v = 0L
  while candidates.length() < 18 {
    if (@hash.hash_int64(v) & 1UL) == 0UL {
      candidates.push(v)
    }
    v = v + 70000L
  }
  let full_values = candidates[:17].to_owned()
  let full = @series.Series::from_ints("k", full_values)
  let tf = RowTable::build([full], 17)
  assert_eq(tf.ngroups(), 17)
  for i in 0..<17 {
    assert_eq(tf.probe([full], i), i)
  }
  let absent = @series.Series::from_ints("k", [candidates[17]])
  assert_eq(tf.probe([absent], 0), -1)
}

///|
test "GroupIndex::build handles empty, invalid and out-of-range gids" {
  let group_of : Array[Int32] = [0, -1, 2, 0, 5, 2]
  let gi = GroupIndex::build(group_of.exact_view(), 4)
  assert_eq(gi.group_count(), 4)
  assert_eq(gi.group_head(0), 0)
  assert_eq(gi.next_row(0), 3)
  assert_eq(gi.next_row(3), -1)
  assert_eq(gi.group_head(1), -1)
  assert_eq(gi.group_head(2), 2)
  assert_eq(gi.next_row(2), 5)
  assert_eq(gi.group_head(3), -1)
  assert_eq(gi.group_head(-1), -1)
  assert_eq(gi.group_head(4), -1)
  assert_eq(gi.next_row(-1), -1)
  assert_eq(gi.next_row(6), -1)
  let clamped = GroupIndex::build(group_of.exact_view(), -2)
  assert_eq(clamped.group_count(), 0)
  assert_eq(clamped.group_head(0), -1)
}
