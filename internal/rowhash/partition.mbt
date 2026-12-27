// Cache-aware radix partitioning for the general row table: when a table has
// many rows and a sample of its combined row hashes is almost all distinct,
// the rows are stably split into cache-sized buckets by high hash bits. Each
// bucket builds and probes its own small SwissTable segment, then the local
// group ids are renumbered into first-appearance order. Partitioning never
// changes grouping or probe results — only the memory locality of the build
// and probe passes.

///|
/// Fewest rows a table may hold before partitioning is considered.
const PARTITION_MIN_ROWS : Int32 = 262144

///|
/// Number of row hashes sampled to decide whether the table is large-cardinality.
const PARTITION_SAMPLE : Int32 = 4096

///|
/// Distinct sampled hashes needed per `PARTITION_SAMPLE_UNIQUE_DEN` sampled
/// rows to trigger partitioning (`63/64`, about 131k independent keys at the
/// full sample size).
const PARTITION_SAMPLE_UNIQUE_NUM : Int32 = 63

///|
/// Denominator of the sampled-distinct trigger ratio.
const PARTITION_SAMPLE_UNIQUE_DEN : Int32 = 64

///|
/// Rows targeted per partition: a bucket of about this many rows fits a
/// 2048-slot SwissTable segment, whose control bytes and slot arrays stay
/// cache-resident while the bucket is processed.
const PARTITION_TARGET_ROWS : Int32 = 1024

///|
/// Largest partition count (a power of two).
const PARTITION_MAX : Int32 = 4096

///|
/// Hash bit where the partition index starts: above the low bits a segment's
/// start group uses and below the 7-bit `h2` tag.
const PARTITION_SHIFT : Int32 = 44

///|
/// The partition index of a row hash under the `part_mask` power-of-two mask.
#inline
fn partition_of(hash : UInt64, part_mask : UInt64) -> Int32 {
  ((hash >> PARTITION_SHIFT) & part_mask).to_int()
}

///|
/// Partition count for `n` rows: a power of two in `[2, PARTITION_MAX]`
/// targeting about `PARTITION_TARGET_ROWS` rows per partition.
fn partition_count(n : Int32) -> Int32 {
  let mut p = 2
  while p < PARTITION_MAX && p * PARTITION_TARGET_ROWS < n {
    p = p * 2
  }
  p
}

///|
/// Whether a table of `n` rows with `hashes` should use radix partitioning:
/// at least `PARTITION_MIN_ROWS` rows, and `PARTITION_SAMPLE` sampled row
/// hashes distinct at the `63/64` ratio. The sample positions come from a
/// mixed index, so periodic row keys cannot alias to a low-distinct sample.
fn should_partition(n : Int32, hashes : FixedArray[UInt64]) -> Bool {
  if n < PARTITION_MIN_ROWS {
    return false
  }
  let cap = 8192
  let seen = FixedArray::make(cap, 0UL)
  let used = FixedArray::make(cap, false)
  let mut distinct = 0
  let n_u = n.reinterpret_as_uint().to_uint64()
  for k in 0..<PARTITION_SAMPLE {
    let pick = @hash.mix64(
      (k + 1).to_int64().reinterpret_as_uint64() * 0x9E3779B97F4A7C15UL,
    )
    let pos = (pick % n_u).to_int()
    let h = hashes.unsafe_get(pos)
    let mut idx = (h & 8191UL).to_int()
    let mut found = false
    while used.unsafe_get(idx) {
      if seen.unsafe_get(idx) == h {
        found = true
        break
      }
      idx = (idx + 1) & (cap - 1)
    }
    if !found {
      used.unsafe_set(idx, true)
      seen.unsafe_set(idx, h)
      distinct = distinct + 1
    }
  }
  distinct * PARTITION_SAMPLE_UNIQUE_DEN >=
  PARTITION_SAMPLE * PARTITION_SAMPLE_UNIQUE_NUM
}

///|
/// Build the radix-partitioned row table from precomputed `hashes`: stably
/// scatter rows (and their hashes) into `partition_count(n)` buckets by
/// `partition_of`, build one small SwissTable segment per non-empty bucket,
/// then renumber groups in first-appearance order and rewrite the segment
/// slots and per-row group ids to those global group ids.
fn build_partitioned(
  keys : ArrayView[@series.Series],
  n : Int32,
  hashes : FixedArray[UInt64],
) -> RowTable {
  let p_count = partition_count(n)
  let part_mask = (p_count - 1).reinterpret_as_uint().to_uint64()
  let starts = FixedArray::make(p_count + 1, 0)
  for i in 0..<n {
    let p = partition_of(hashes.unsafe_get(i), part_mask)
    starts.unsafe_set(p + 1, starts.unsafe_get(p + 1) + 1)
  }
  for p in 0..<p_count {
    starts.unsafe_set(p + 1, starts.unsafe_get(p + 1) + starts.unsafe_get(p))
  }
  let order = FixedArray::make(n, 0)
  let part_hashes = FixedArray::make(n, 0UL)
  let cursor = FixedArray::make(p_count, 0)
  for p in 0..<p_count {
    cursor.unsafe_set(p, starts.unsafe_get(p))
  }
  for i in 0..<n {
    let h = hashes.unsafe_get(i)
    let p = partition_of(h, part_mask)
    let pos = cursor.unsafe_get(p)
    order.unsafe_set(pos, i)
    part_hashes.unsafe_set(pos, h)
    cursor.unsafe_set(p, pos + 1)
  }
  let part_base = FixedArray::make(p_count, 0)
  let part_group_mask = FixedArray::make(p_count, -1)
  let mut total_cap = 0
  for p in 0..<p_count {
    let m = starts.unsafe_get(p + 1) - starts.unsafe_get(p)
    part_base.unsafe_set(p, total_cap)
    if m > 0 {
      let cap = next_capacity(m)
      part_group_mask.unsafe_set(p, cap / 16 - 1)
      total_cap = total_cap + cap
    }
  }
  let ctrl = FixedArray::make(total_cap, CTRL_EMPTY)
  let slot_gid = FixedArray::make(total_cap, -1)
  let slot_rep = FixedArray::make(total_cap, -1)
  let group_of = FixedArray::make(n, 0)
  let group_rep = FixedArray::make(n, 0)
  let rep_to_lgi = FixedArray::make(n, -1)
  let mut ng_local = 0
  for p in 0..<p_count {
    let group_mask = part_group_mask.unsafe_get(p)
    if group_mask >= 0 {
      let base = part_base.unsafe_get(p)
      for pos in starts.unsafe_get(p)..<starts.unsafe_get(p + 1) {
        let r = order.unsafe_get(pos)
        let h = part_hashes.unsafe_get(pos)
        let h2 = h2_of(h)
        let mut g = start_group(h, group_mask)
        let mut done = false
        while !done {
          let offset = base + g * 16
          let mut m = match_h2_16(ctrl, offset, h2)
          while m != 0U {
            let bit = m.ctz()
            let slot = offset + bit
            if rows_equal(keys, slot_rep.unsafe_get(slot), keys, r) {
              group_of.unsafe_set(r, slot_gid.unsafe_get(slot))
              done = true
              break
            }
            m = m & (m - 1U)
          }
          if !done {
            let empty = match_empty_16(ctrl, offset)
            if empty != 0U {
              let slot = offset + empty.ctz()
              ctrl.unsafe_set(slot, h2)
              slot_gid.unsafe_set(slot, ng_local)
              slot_rep.unsafe_set(slot, r)
              group_of.unsafe_set(r, ng_local)
              rep_to_lgi.unsafe_set(r, ng_local)
              ng_local = ng_local + 1
              done = true
            } else {
              g = (g + 1) & group_mask
            }
          }
        }
      }
    }
  }
  // Reuse the partition order buffer as the local-to-global group map:
  // scanning rows in order visits each group at its representative row, so
  // global ids come out in first-appearance order.
  let local_to_global = order
  let mut ng = 0
  for r in 0..<n {
    let lgi = rep_to_lgi.unsafe_get(r)
    if lgi >= 0 {
      local_to_global.unsafe_set(lgi, ng)
      group_rep.unsafe_set(ng, r)
      ng = ng + 1
    }
  }
  for s in 0..<total_cap {
    let lgi = slot_gid.unsafe_get(s)
    if lgi >= 0 {
      slot_gid.unsafe_set(s, local_to_global.unsafe_get(lgi))
    }
  }
  for i in 0..<n {
    group_of.unsafe_set(i, local_to_global.unsafe_get(group_of.unsafe_get(i)))
  }
  let (bloom, bloom_block_mask, bloom_block_shift) = bloom_build(hashes, n)
  let (has_i64_range, min_i64, max_i64) = i64_range_of(keys, n)
  {
    keys: keys.to_owned(),
    nrows: n,
    ngroups: ng,
    group_of,
    group_rep,
    direct: FixedArray::make(0, -1),
    direct_min: 0L,
    ctrl,
    slot_gid,
    slot_rep,
    dict_direct: FixedArray::make(0, -1),
    dict_null_gid: -1,
    bloom,
    bloom_block_mask,
    bloom_block_shift,
    has_i64_range,
    min_i64,
    max_i64,
    part_mask,
    part_base,
    part_group_mask,
  }
}

///|
/// Probe one row with a precomputed `hash` inside partition `p`'s segment.
fn RowTable::probe_partition_segment(
  self : RowTable,
  keys : ArrayView[@series.Series],
  row : Int32,
  hash : UInt64,
  p : Int32,
) -> Int32 {
  let group_mask = self.part_group_mask.unsafe_get(p)
  if group_mask < 0 {
    return -1
  }
  let base = self.part_base.unsafe_get(p)
  let h2 = h2_of(hash)
  let mut g = start_group(hash, group_mask)
  let mut result = -1
  let mut done = false
  while !done {
    let offset = base + g * 16
    let mut m = match_h2_16(self.ctrl, offset, h2)
    while m != 0U {
      let bit = m.ctz()
      let slot = offset + bit
      if rows_equal(
          self.keys.exact_view(),
          self.slot_rep.unsafe_get(slot),
          keys,
          row,
        ) {
        result = self.slot_gid.unsafe_get(slot)
        done = true
        break
      }
      m = m & (m - 1U)
    }
    if !done {
      if match_empty_16(self.ctrl, offset) != 0U {
        done = true
      } else {
        g = (g + 1) & group_mask
      }
    }
  }
  result
}

///|
/// Probe a batch of rows against the table with precomputed row `hashes` and
/// a per-row `allowed` mask, returning each row's group id or `-1` when the
/// row is disallowed, its key is absent, or the key count differs. An
/// unpartitioned table probes each allowed row directly; a partitioned table
/// stably scatters allowed rows into its partition buckets and probes each
/// cache-resident segment in turn, writing results back by row index.
pub fn RowTable::probe_filtered_rows(
  self : RowTable,
  keys : ArrayView[@series.Series],
  nrows : Int32,
  hashes : FixedArray[UInt64],
  allowed : FixedArray[Bool],
) -> FixedArray[Int32] {
  let n = if nrows < 0 { 0 } else { nrows }
  let gids = FixedArray::make(n, -1)
  if keys.length() != self.keys.length() {
    return gids
  }
  if self.part_mask == 0UL {
    for i in 0..<n {
      if allowed.unsafe_get(i) {
        gids.unsafe_set(i, self.probe_swiss(keys, i, hashes.unsafe_get(i)))
      }
    }
    return gids
  }
  let p_count = self.part_mask.to_int() + 1
  let starts = FixedArray::make(p_count + 1, 0)
  for i in 0..<n {
    if allowed.unsafe_get(i) {
      let p = partition_of(hashes.unsafe_get(i), self.part_mask)
      starts.unsafe_set(p + 1, starts.unsafe_get(p + 1) + 1)
    }
  }
  for p in 0..<p_count {
    starts.unsafe_set(p + 1, starts.unsafe_get(p + 1) + starts.unsafe_get(p))
  }
  let total = starts.unsafe_get(p_count)
  let order = FixedArray::make(total, 0)
  let cursor = FixedArray::make(p_count, 0)
  for p in 0..<p_count {
    cursor.unsafe_set(p, starts.unsafe_get(p))
  }
  for i in 0..<n {
    if allowed.unsafe_get(i) {
      let p = partition_of(hashes.unsafe_get(i), self.part_mask)
      let pos = cursor.unsafe_get(p)
      order.unsafe_set(pos, i)
      cursor.unsafe_set(p, pos + 1)
    }
  }
  for p in 0..<p_count {
    for pos in starts.unsafe_get(p)..<starts.unsafe_get(p + 1) {
      let i = order.unsafe_get(pos)
      let gid = self.probe_partition_segment(keys, i, hashes.unsafe_get(i), p)
      gids.unsafe_set(i, gid)
    }
  }
  gids
}
