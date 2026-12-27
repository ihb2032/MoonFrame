// Whitebox pins for the radix-partitioned row table: the cardinality
// heuristic, first-appearance equivalence with the monolithic SwissTable
// across key shapes, full-group wraparound, empty partitions, and the batch
// filtered probe.

///|
fn assert_partitioned_matches(
  keys : Array[@series.Series],
  n : Int32,
) -> Unit raise {
  let kv = keys.exact_view()
  let hashes = row_hashes(kv, n)
  let part = build_partitioned(kv, n, hashes)
  let reference = build_swiss(kv, n)
  assert_true(part.part_mask != 0UL)
  assert_eq(part.nrows(), reference.nrows())
  assert_eq(part.ngroups(), reference.ngroups())
  for i in 0..<n {
    assert_eq(part.group_of_rows()[i], reference.group_of_rows()[i])
  }
  for g in 0..<reference.ngroups() {
    assert_eq(part.representative(g), reference.representative(g))
  }
  let pi = part.group_index()
  let ri = reference.group_index()
  assert_eq(pi.group_count(), ri.group_count())
  for g in 0..<reference.ngroups() {
    let mut a = pi.group_head(g)
    let mut b = ri.group_head(g)
    assert_eq(a, b)
    while a >= 0 && b >= 0 {
      assert_eq(a, b)
      a = pi.next_row(a)
      b = ri.next_row(b)
    }
    assert_eq(a, b)
  }
  for i in 0..<n {
    assert_eq(part.probe(kv, i), reference.probe(kv, i))
    let h = hashes.unsafe_get(i)
    assert_eq(
      part.probe_with_hash(kv, i, h),
      reference.probe_with_hash(kv, i, h),
    )
  }
  assert_eq(part.probe([], 0), -1)
}

///|
test "radix partition helpers size buckets and sample cardinality" {
  let mask = 7UL
  let hash = (5UL << PARTITION_SHIFT) | 0xDEADUL
  assert_eq(partition_of(hash, mask), 5)
  assert_eq(partition_count(0), 2)
  assert_eq(partition_count(3000), 4)
  assert_eq(partition_count(1_048_576), 1024)
  assert_eq(partition_count(1 << 30), PARTITION_MAX)
  let tiny = FixedArray::make(8, 1UL)
  assert_false(should_partition(PARTITION_MIN_ROWS - 1, tiny))
  let same = FixedArray::make(PARTITION_MIN_ROWS, @hash.hash_int64(0L))
  assert_false(should_partition(PARTITION_MIN_ROWS, same))
  let count = PARTITION_MIN_ROWS
  let unique = FixedArray::make(count, 0UL)
  for i in 0..<count {
    unique.unsafe_set(i, @hash.hash_int64(i.to_int64() * 70000L))
  }
  assert_true(should_partition(count, unique))
}

///|
test "partitioned table agrees with the SwissTable across key shapes" {
  let n = 3000
  let ints = i64_keys(
    Array::makei(n, i => {
      if i % 11 == 0 {
        None
      } else {
        Some((i * 37 % 211).to_int64())
      }
    }),
  )
  assert_partitioned_matches([ints], n)

  let nan = 0.0 / 0.0
  let floats = f64_keys(
    Array::makei(n, i => {
      let m = i % 13
      if m == 0 {
        None
      } else if m == 1 {
        Some(nan)
      } else if m == 2 {
        Some(-0.0)
      } else if m == 3 {
        Some(0.0)
      } else {
        Some((i * 17 % 97).to_double())
      }
    }),
  )
  assert_partitioned_matches([floats], n)

  let strs = str_opt_keys(
    Array::makei(n, i => {
      if i % 9 == 0 {
        None
      } else {
        Some("key-prefix-\{i % 53}-with-a-long-tail")
      }
    }),
  )
  let mixed_int = i64_keys(
    Array::makei(n, i => {
      if i % 7 == 0 {
        None
      } else {
        Some((i % 31).to_int64())
      }
    }),
  )
  assert_partitioned_matches([mixed_int, strs], n)

  let slots : Array[(Int32, Bool)] = []
  for i in 0..<n {
    let code : Int32 = if i % 5 == 0 {
      0
    } else if i % 5 == 1 {
      1
    } else {
      i % 3
    }
    slots.push((code, i % 17 != 0))
  }
  let dict = rowdict_series(
    "d",
    @types.DataType::String,
    [
      @types.Scalar::String("alpha"),
      @types.Scalar::String("a-dictionary-value-longer-than-twelve-bytes"),
      @types.Scalar::String("gamma"),
    ],
    slots,
  )
  assert_partitioned_matches([dict], n)
}

///|
test "partitioned probes wrap full groups and skip empty partitions" {
  // Pick qualified values that all land in partition 0 with start group 0
  // (`h & 1 == 0`) for a 2-partition table; a 32-slot segment has two groups,
  // and 17 rows fill the first group completely.
  let pool : Array[Int64] = []
  let tags = FixedArray::make(128, 0)
  let mut v = 0L
  while pool.length() < 1000 {
    let h = @hash.hash_int64(v)
    if partition_of(h, 1UL) == 0 && (h & 1UL) == 0UL {
      pool.push(v)
      let tag = h2_of(h).to_int()
      tags.unsafe_set(tag, tags.unsafe_get(tag) + 1)
    }
    v = v + 70000L
  }
  let mut dup_tag = -1
  for t in 0..<128 {
    if tags.unsafe_get(t) >= 3 && dup_tag < 0 {
      dup_tag = t
    }
  }
  assert_true(dup_tag >= 0)
  let same : Array[Int64] = []
  let others : Array[Int64] = []
  for val in pool {
    let tag = h2_of(@hash.hash_int64(val)).to_int()
    if tag == dup_tag && same.length() < 3 {
      same.push(val)
    } else if others.length() < 15 {
      others.push(val)
    }
  }
  assert_eq(same.length(), 3)
  assert_eq(others.length(), 15)
  let rows : Array[Int64] = [same[0], same[1]]
  for x in others {
    rows.push(x)
  }
  let keys = @series.Series::from_ints("k", rows)
  let hashes = row_hashes([keys], 17)
  let table = build_partitioned([keys], 17, hashes)
  assert_eq(table.ngroups(), 17)
  for i in 0..<17 {
    assert_eq(table.probe([keys], i), i)
    assert_eq(table.probe_with_hash([keys], i, hashes.unsafe_get(i)), i)
  }
  let absent = @series.Series::from_ints("k", [same[2]])
  let absent_hash = row_hash([absent], 0)
  assert_eq(table.probe([absent], 0), -1)
  assert_eq(table.probe_with_hash([absent], 0, absent_hash), -1)

  // A probe row landing in the empty partition answers -1.
  let mut empty_val = 1L
  while partition_of(@hash.hash_int64(empty_val), 1UL) == 0 {
    empty_val = empty_val + 70000L
  }
  let empty_probe = @series.Series::from_ints("k", [empty_val])
  assert_eq(table.probe([empty_probe], 0), -1)

  // Batch filtered probe: only allowed rows are looked up.
  let allowed = FixedArray::make(17, true)
  for i in 0..<17 {
    if i % 2 == 0 {
      allowed.unsafe_set(i, false)
    }
  }
  let gids = table.probe_filtered_rows([keys], 17, hashes, allowed)
  for i in 0..<17 {
    if i % 2 == 0 {
      assert_eq(gids.unsafe_get(i), -1)
    } else {
      assert_eq(gids.unsafe_get(i), i)
    }
  }
  let none = table.probe_filtered_rows(
    [keys],
    17,
    hashes,
    FixedArray::make(17, false),
  )
  for i in 0..<17 {
    assert_eq(none.unsafe_get(i), -1)
  }
  let mismatch = table.probe_filtered_rows([keys, keys], 1, hashes, allowed)
  assert_eq(mismatch.unsafe_get(0), -1)
  let negative = table.probe_filtered_rows([keys], -3, hashes, allowed)
  assert_eq(negative.length(), 0)
}

///|
test "batch filtered probe matches per-row SwissTable probes" {
  let keys = @series.Series::from_floats("k", [1.5, 2.5, 1.5, 3.5, 2.5])
  let table = build_swiss([keys], 5)
  let probe = @series.Series::from_floats("k", [2.5, 9.5, 1.5, 3.5])
  let hashes = row_hashes([probe], 4)
  let allowed = FixedArray::make(4, true)
  allowed.unsafe_set(2, false)
  let gids = table.probe_filtered_rows([probe], 4, hashes, allowed)
  assert_eq(gids.unsafe_get(0), 1)
  assert_eq(gids.unsafe_get(1), -1)
  assert_eq(gids.unsafe_get(2), -1)
  assert_eq(gids.unsafe_get(3), 2)
  let bad_count = table.probe_filtered_rows([probe, probe], 4, hashes, allowed)
  for i in 0..<4 {
    assert_eq(bad_count.unsafe_get(i), -1)
  }
}

///|
test "RowTable::build switches large unique tables to radix partitioning" {
  let n = PARTITION_MIN_ROWS
  let keys = @series.Series::from_ints(
    "k",
    Array::makei(n, i => i.to_int64() * 70000L),
  )
  let table = RowTable::build([keys], n)
  assert_true(table.part_mask != 0UL)
  assert_eq(table.ngroups(), n)
  assert_eq(table.group_of_rows()[0], 0)
  assert_eq(table.group_of_rows()[n - 1], n - 1)
  assert_eq(table.representative(n / 2), n / 2)
  let probe = @series.Series::from_ints("k", [
    0L,
    (n / 2).to_int64() * 70000L,
    (n - 1).to_int64() * 70000L,
    3L,
  ])
  assert_eq(table.probe([probe], 0), 0)
  assert_eq(table.probe([probe], 1), n / 2)
  assert_eq(table.probe([probe], 2), n - 1)
  assert_eq(table.probe([probe], 3), -1)
}
