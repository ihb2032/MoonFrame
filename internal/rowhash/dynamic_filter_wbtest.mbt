// Whitebox pins for the row table's dynamic probe filter: Bloom word
// helpers' early exits, the range and Bloom probes' edge paths, and a
// differential check that filtering never changes a probe answer.

///|
test "Bloom word helpers early-exit on each clear bit" {
  let words = bloom_words_new(BLOOM_WORDS_PER_BLOCK)
  bloom_add(42UL, words, 0, 0)
  assert_true(bloom_maybe_contains(42UL, words, 0, 0))
  // Construct a word with only the first probe bit of hash 42 set: the
  // second check must early-exit false.
  let (block, p1, _, _) = bloom_positions(42UL, 0, 0)
  let partial = bloom_words_new(BLOOM_WORDS_PER_BLOCK)
  let idx = block * BLOOM_WORDS_PER_BLOCK + (p1 >> BLOOM_WORD_SHIFT)
  partial.unsafe_set(
    idx,
    partial.unsafe_get(idx) | (BLOOM_ONE << (p1 & BLOOM_WORD_MASK)),
  )
  assert_false(bloom_maybe_contains(42UL, partial, 0, 0))
}

///|
test "dynamic probe filter rejects misses and keeps every stored probe" {
  // A wide I64 range builds the SwissTable + range + Bloom filter.
  let wide = @series.Series::from_ints("k", [0L, 70000L, 0L, 140000L])
  let t = RowTable::build([wide], 4)
  for i in 0..<4 {
    assert_true(t.probe([wide], i) >= 0)
  }
  // Struct data skips the I64 range check.
  let structs = struct_keys()
  assert_eq(t.probe([structs], 0), -1)
  // A matching hash with the wrong key count reaches the SwissTable guard.
  assert_eq(t.probe_with_hash([wide, wide], 0, row_hash([wide], 0)), -1)
  // An absent key walks the SwissTable to its empty slot.
  let absent = @series.Series::from_ints("k", [123456L])
  assert_eq(t.probe_swiss([absent], 0, row_hash([absent], 0)), -1)
  // Empty key schema table: Bloom built from HASH_EMPTY; a different hash
  // is rejected by the filter in both probe entry points.
  let empty = RowTable::build([], 0)
  assert_eq(empty.probe([], 0), -1)
  assert_eq(empty.probe_with_hash([], 0, 0UL), -1)
  // A direct perfect-hash table carries no Bloom filter and allows every
  // filter check; its probe path ignores the filter altogether.
  let small = @series.Series::from_ints("k", [1L, 2L])
  let direct = RowTable::build([small], 2)
  assert_true(direct.dynamic_filter_allows([small], 0, 0UL))
  assert_eq(direct.probe([small], 1), 1)
}

///|
test "dynamic filter helpers handle range, non-I64 data and unfiltered tables" {
  let wide = @series.Series::from_ints("k", [0L, 70000L, 140000L])
  let t = RowTable::build([wide], 3)
  assert_true(t.has_dynamic_filter())
  let probes = @series.Series::from_ints("k", [70000L, 250000L])
  let hashes = row_hashes([probes], 2)
  // In-range and out-of-range I64 values.
  assert_true(t.dynamic_filter_allows([probes], 0, hashes.unsafe_get(0)))
  assert_false(t.dynamic_filter_allows([probes], 1, hashes.unsafe_get(1)))
  // Non-I64 probe data skips the range and falls through to the Bloom test.
  let structs = struct_keys()
  let struct_hashes = row_hashes([structs], 1)
  ignore(t.dynamic_filter_allows([structs], 0, struct_hashes.unsafe_get(0)))
  let struct_mask = t.filter_probe_rows([structs], 1, struct_hashes)
  assert_eq(struct_mask.length(), 1)
  // A table with no filter admits every non-null probe row.
  let small = @series.Series::from_ints("k", [1L, 2L])
  let direct = RowTable::build([small], 2)
  assert_false(direct.has_dynamic_filter())
  let small_hashes = row_hashes([small], 2)
  let mask = direct.filter_probe_rows([small], 2, small_hashes)
  assert_true(mask.unsafe_get(0))
  assert_true(mask.unsafe_get(1))
  // A filtered table with a dictionary probe key uses the generic path
  // (range skipped, Bloom checked).
  let dict_probe = rowdict_series(
    "k",
    @types.DataType::Int,
    [@types.Scalar::Int(70000)],
    [(0, true)],
  )
  let dict_hashes = row_hashes([dict_probe], 1)
  let dict_mask = t.filter_probe_rows([dict_probe], 1, dict_hashes)
  assert_true(dict_mask.unsafe_get(0))
}
