///|
/// Columnar row table: the row-key engine behind grouping and hash joins.
///
/// Rows of one or more key columns are partitioned into groups in first
/// appearance order without ever materialising an `Array[KeyCell]` per row:
/// the open-addressed SwissTable stores only 16-byte control-byte groups,
/// each slot's group id and a representative source row, while the row hashes
/// and equality checks read the key columns' typed buffers directly. A single
/// all-valid `I64` key column whose value range fits in 65536 takes a direct
/// perfect-hash table (`value - min` indexes straight to the group id),
/// skipping hashing and probing altogether.
///
/// `build` records every row's group id (`group_of_rows`), a representative
/// row per group (`representative`) and hands `group_index` the SoA member
/// chains. `probe` looks up one row of a probe frame with the same key schema,
/// returning its group id or `-1` when the key is absent.
pub struct RowTable {
  priv keys : Array[@series.Series]
  priv nrows : Int32
  priv ngroups : Int32
  priv group_of : FixedArray[Int32]
  priv group_rep : FixedArray[Int32]
  priv direct : FixedArray[Int32]
  priv direct_min : Int64
  priv ctrl : FixedArray[Byte]
  priv slot_gid : FixedArray[Int32]
  priv slot_rep : FixedArray[Int32]
  priv dict_direct : FixedArray[Int32]
  priv dict_null_gid : Int32
  /// Cache-line blocked Bloom filter over the table's combined row hashes
  /// (`bloom.length() == 0` on direct/dictionary tables, which skip it).
  priv bloom : FixedArray[BloomWord]
  priv bloom_block_mask : Int32
  priv bloom_block_shift : Int32
  priv has_i64_range : Bool
  priv min_i64 : Int64
  priv max_i64 : Int64
  /// Radix-partition metadata: `part_mask == 0` on an unpartitioned table.
  /// Otherwise `part_base[p]` is partition `p`'s slot offset in `ctrl` and
  /// `part_group_mask[p]` its group mask (`-1` when the partition is empty).
  priv part_mask : UInt64
  priv part_base : FixedArray[Int32]
  priv part_group_mask : FixedArray[Int32]
}

///|
/// Control-byte marker for an empty slot; a full slot carries its hash's
/// 7-bit `h2` tag (`0x00..0x7F`), whose high bit is clear.
const CTRL_EMPTY : Byte = b'\x80'

///|
/// The inclusive direct-table range bound: a single `I64` key whose span is at
/// most this many values is perfect-hashed.
const PERFECT_RANGE : UInt64 = 65536UL

///|
/// Smallest power-of-two slot count (at least 16) whose 7/8 maximum load still
/// holds `n` entries, so every probe is guaranteed an empty slot to stop at.
fn next_capacity(
  n : Int32,
) -> Int32 where {
  proof_ensure: res => next_capacity_ok(n, res),
} {
  let mut cap = 16
  while cap - cap / 8 < n {
    cap = cap * 2
  }
  cap
}

///|
/// The 7-bit `h2` tag of a row hash, carried in a full control byte.
#inline
fn h2_of(hash : UInt64) -> Byte {
  ((hash >> 57) & 0x7FUL).to_int().to_byte()
}

///|
/// Starting group index of a probe: the low bits of the hash masked to the
/// power-of-two group count.
#inline
fn start_group(hash : UInt64, group_mask : Int32) -> Int32 {
  (hash & group_mask.reinterpret_as_uint().to_uint64()).to_int()
}

///|
/// Try to build the direct perfect-hash table for a single all-valid `I64`
/// key column whose `max - min` spans at most `PERFECT_RANGE`. Returns `None`
/// when the shape does not qualify, leaving the SwissTable to handle it.
fn build_perfect(keys : ArrayView[@series.Series], n : Int32) -> RowTable? {
  if n <= 0 || keys.length() != 1 {
    return None
  }
  let storage = keys[0].storage()
  // A dictionary key stays unexpanded; the SwissTable hashes its value
  // set instead of reading a dense I64 buffer.
  if storage is @column.ColumnStorage::Dictionary(_) {
    return None
  }
  let data = match storage.data() {
    @column.ColumnData::I64(a) => a
    _ => return None
  }
  if !@buffer.Bitmap::is_all_valid(storage.validity()) {
    return None
  }
  let mut min = data[0]
  let mut max = data[0]
  for i in 1..<n {
    let v = data[i]
    if v < min {
      min = v
    }
    if v > max {
      max = v
    }
  }
  let base = min.reinterpret_as_uint64()
  let range = max.reinterpret_as_uint64() - base
  if range > PERFECT_RANGE {
    return None
  }
  let size = range.to_int() + 1
  let direct = FixedArray::make(size, -1)
  let group_of = FixedArray::make(n, 0)
  let group_rep = FixedArray::make(n, 0)
  let mut ng = 0
  for i in 0..<n {
    let idx = (data[i].reinterpret_as_uint64() - base).to_int()
    let existing = direct.unsafe_get(idx)
    if existing < 0 {
      direct.unsafe_set(idx, ng)
      group_of.unsafe_set(i, ng)
      group_rep.unsafe_set(ng, i)
      ng = ng + 1
    } else {
      group_of.unsafe_set(i, existing)
    }
  }
  Some({
    keys: keys.to_owned(),
    nrows: n,
    ngroups: ng,
    group_of,
    group_rep,
    direct,
    direct_min: min,
    ctrl: FixedArray::make(0, CTRL_EMPTY),
    slot_gid: FixedArray::make(0, 0),
    slot_rep: FixedArray::make(0, 0),
    dict_direct: FixedArray::make(0, -1),
    dict_null_gid: -1,
    bloom: bloom_words_new(0),
    bloom_block_mask: 0,
    bloom_block_shift: 0,
    has_i64_range: false,
    min_i64: 0L,
    max_i64: 0L,
    part_mask: 0UL,
    part_base: FixedArray::make(0, 0),
    part_group_mask: FixedArray::make(0, -1),
  })
}

///|
/// Build the open-addressed SwissTable over the rows' combined hashes.
fn build_swiss(keys : ArrayView[@series.Series], n : Int32) -> RowTable {
  let hashes = row_hashes(keys, n)
  if should_partition(n, hashes) {
    return build_partitioned(keys, n, hashes)
  }
  let capacity = next_capacity(n)
  let ctrl = FixedArray::make(capacity, CTRL_EMPTY)
  let slot_gid = FixedArray::make(capacity, -1)
  let slot_rep = FixedArray::make(capacity, -1)
  let group_of = FixedArray::make(n, 0)
  let group_rep = FixedArray::make(n, 0)
  let groups = capacity / 16
  let group_mask = groups - 1
  let (bloom, bloom_block_mask, bloom_block_shift) = bloom_build(hashes, n)
  let (has_i64_range, min_i64, max_i64) = i64_range_of(keys, n)
  let mut ng = 0
  for i in 0..<n {
    let h = hashes.unsafe_get(i)
    let h2 = h2_of(h)
    let mut g = start_group(h, group_mask)
    let mut done = false
    while !done {
      let offset = g * 16
      let mut m = match_h2_16(ctrl, offset, h2)
      while m != 0U {
        let bit = m.ctz()
        let slot = offset + bit
        if rows_equal(keys, slot_rep.unsafe_get(slot), keys, i) {
          group_of.unsafe_set(i, slot_gid.unsafe_get(slot))
          done = true
          break
        }
        m = m & (m - 1U)
      }
      if !done {
        let empty = match_empty_16(ctrl, offset)
        if empty != 0U {
          let bit = empty.ctz()
          let slot = offset + bit
          ctrl.unsafe_set(slot, h2)
          slot_gid.unsafe_set(slot, ng)
          slot_rep.unsafe_set(slot, i)
          group_of.unsafe_set(i, ng)
          group_rep.unsafe_set(ng, i)
          ng = ng + 1
          done = true
        } else {
          g = (g + 1) & group_mask
        }
      }
    }
  }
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
    part_mask: 0UL,
    part_base: FixedArray::make(0, 0),
    part_group_mask: FixedArray::make(0, -1),
  }
}

///|
/// Direct code-indexed grouping for a single `Dictionary` key column: each
/// valid row's code indexes straight to its group id (no per-row hash or
/// probe), and a null row shares one null group. Returns `None` for any
/// other key shape.
fn build_dictionary_grouping(
  keys : ArrayView[@series.Series],
  n : Int32,
) -> RowTable? {
  if n <= 0 || keys.length() != 1 {
    return None
  }
  let d = match keys[0].storage() {
    @column.ColumnStorage::Dictionary(d) => d
    @column.ColumnStorage::Builtin(_)
    | @column.ColumnStorage::Numeric(_)
    | @column.ColumnStorage::Constant(_) => return None
  }
  let codes = d.codes()
  let validity = keys[0].storage().validity()
  let direct = FixedArray::make(d.dictionary_len(), -1)
  let group_of = FixedArray::make(n, 0)
  let group_rep = FixedArray::make(n, 0)
  let mut ng = 0
  let mut null_gid = -1
  for i in 0..<n {
    if @buffer.Bitmap::is_valid_total(validity, i) {
      let code = codes.unsafe_get(i)
      let existing = direct.unsafe_get(code)
      if existing < 0 {
        direct.unsafe_set(code, ng)
        group_of.unsafe_set(i, ng)
        group_rep.unsafe_set(ng, i)
        ng = ng + 1
      } else {
        group_of.unsafe_set(i, existing)
      }
    } else if null_gid < 0 {
      null_gid = ng
      group_of.unsafe_set(i, ng)
      group_rep.unsafe_set(ng, i)
      ng = ng + 1
    } else {
      group_of.unsafe_set(i, null_gid)
    }
  }
  Some({
    keys: keys.to_owned(),
    nrows: n,
    ngroups: ng,
    group_of,
    group_rep,
    direct: FixedArray::make(0, -1),
    direct_min: 0L,
    ctrl: FixedArray::make(0, CTRL_EMPTY),
    slot_gid: FixedArray::make(0, 0),
    slot_rep: FixedArray::make(0, 0),
    dict_direct: direct,
    dict_null_gid: null_gid,
    bloom: bloom_words_new(0),
    bloom_block_mask: 0,
    bloom_block_shift: 0,
    has_i64_range: false,
    min_i64: 0L,
    max_i64: 0L,
    part_mask: 0UL,
    part_base: FixedArray::make(0, 0),
    part_group_mask: FixedArray::make(0, -1),
  })
}

///|
/// Partition `nrows` rows of `keys` into groups in first-appearance order.
/// `keys` is a column of `nrows` rows; an empty key list groups every row
/// together (the grand-total group, zero groups for zero rows).
pub fn RowTable::build(
  keys : ArrayView[@series.Series],
  nrows : Int32,
) -> RowTable {
  let n = if nrows < 0 { 0 } else { nrows }
  match build_perfect(keys, n) {
    Some(table) => table
    None => build_swiss(keys, n)
  }
}

///|
/// Partition rows for grouping / deduplication, taking the direct
/// code-indexed path for a single `Dictionary` key column (the grouping
/// callers never probe) and the general row table for every other shape.
pub fn RowTable::build_for_grouping(
  keys : ArrayView[@series.Series],
  nrows : Int32,
) -> RowTable {
  let n = if nrows < 0 { 0 } else { nrows }
  match build_dictionary_grouping(keys, n) {
    Some(table) => table
    None => RowTable::build(keys, n)
  }
}

///|
/// Rows covered by the table.
fn RowTable::nrows(self : RowTable) -> Int32 {
  self.nrows
}

///|
/// Number of groups (first-appearance order).
pub fn RowTable::ngroups(self : RowTable) -> Int32 {
  self.ngroups
}

///|
/// Every build row's group id, in row order (read-only view).
pub fn RowTable::group_of_rows(self : RowTable) -> ArrayView[Int32] {
  self.group_of.exact_view()
}

///|
/// The first row (representative) of group `gid`, or `-1` outside
/// `[0, ngroups)`.
pub fn RowTable::representative(self : RowTable, gid : Int32) -> Int32 {
  if gid >= 0 && gid < self.ngroups {
    self.group_rep.unsafe_get(gid)
  } else {
    -1
  }
}

///|
/// The SoA member chains of the built groups: each group lists its rows in
/// ascending order, groups stay in first-appearance order.
pub fn RowTable::group_index(self : RowTable) -> GroupIndex {
  GroupIndex::build(self.group_of.exact_view(), self.ngroups)
}

///|
/// Look up one probe row in the direct perfect-hash table: only a single
/// `I64` key column of the table's own dtype and a valid probe cell can
/// match.
fn RowTable::probe_direct(
  self : RowTable,
  keys : ArrayView[@series.Series],
  row : Int32,
) -> Int32 {
  if keys.length() != 1 {
    return -1
  }
  let storage = keys[0].storage()
  if !@buffer.Bitmap::is_valid_total(storage.validity(), row) {
    return -1
  }
  match storage.data() {
    @column.ColumnData::I64(a) => {
      let offset = a[row].reinterpret_as_uint64() -
        self.direct_min.reinterpret_as_uint64()
      let size = self.direct.length().to_int64().reinterpret_as_uint64()
      if offset < size {
        self.direct.unsafe_get(offset.to_int())
      } else {
        -1
      }
    }
    _ => -1
  }
}

///|
/// Probe the SwissTable with an already computed row hash.
fn RowTable::probe_swiss(
  self : RowTable,
  keys : ArrayView[@series.Series],
  row : Int32,
  hash : UInt64,
) -> Int32 {
  if keys.length() != self.keys.length() {
    return -1
  }
  if self.part_mask != 0UL {
    let p = partition_of(hash, self.part_mask)
    return self.probe_partition_segment(keys, row, hash, p)
  }
  let capacity = self.ctrl.length()
  let groups = capacity / 16
  let group_mask = groups - 1
  let h2 = h2_of(hash)
  let mut g = start_group(hash, group_mask)
  let mut result = -1
  let mut done = false
  while !done {
    let offset = g * 16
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
/// Look up one probe row in a dictionary grouping table: a null probe row
/// answers the null group; a valid probe row scans the present codes and
/// compares canonical values (a grouping table is never a join probe hot
/// path, so this keeps the direct builder's probe contract without a value
/// map). A probe of another key count/type answers `-1`.
fn RowTable::probe_dict_direct(
  self : RowTable,
  keys : ArrayView[@series.Series],
  row : Int32,
) -> Int32 {
  if keys.length() != 1 {
    return -1
  }
  if !@buffer.Bitmap::is_valid_total(keys[0].storage().validity(), row) {
    return self.dict_null_gid
  }
  let mut gid = -1
  for code in 0..<self.dict_direct.length() {
    let candidate = self.dict_direct.unsafe_get(code)
    if candidate >= 0 &&
      rows_equal(
        self.keys.exact_view(),
        self.group_rep.unsafe_get(candidate),
        keys,
        row,
      ) {
      gid = candidate
      break
    }
  }
  gid
}

///|
/// Dynamic probe filter check: reject a probe row before the SwissTable
/// probe when the table's `I64` range excludes its key value, or when the
/// cache-line blocked Bloom filter finds the row hash absent. Direct and
/// dictionary tables carry no filter (`bloom.length() == 0`) and allow
/// every probe. A filter rejection is final: the Bloom is built from the
/// same hashes `probe` uses and the range covers every valid build cell.
fn RowTable::dynamic_filter_allows(
  self : RowTable,
  keys : ArrayView[@series.Series],
  row : Int32,
  hash : UInt64,
) -> Bool {
  if self.bloom.length() == 0 {
    return true
  }
  if self.has_i64_range && keys.length() == 1 {
    let storage = keys[0].storage()
    if @buffer.Bitmap::is_valid_total(storage.validity(), row) {
      match storage.data() {
        @column.ColumnData::I64(a) => {
          let v = a.unsafe_get(row)
          if v < self.min_i64 || v > self.max_i64 {
            return false
          }
        }
        @column.ColumnData::F64(_)
        | @column.ColumnData::Bool(_)
        | @column.ColumnData::Utf8(_)
        | @column.ColumnData::Dec(_)
        | @column.ColumnData::List(_)
        | @column.ColumnData::Struct(_) => ()
      }
    }
  }
  bloom_maybe_contains(
    hash,
    self.bloom,
    self.bloom_block_mask,
    self.bloom_block_shift,
  )
}

///|
/// Look up one row of a probe frame with the table's key schema, returning
/// its group id or `-1` when absent. The probe row's hash is computed here;
/// `probe_with_hash` takes a batched hash for join probes.
pub fn RowTable::probe(
  self : RowTable,
  keys : ArrayView[@series.Series],
  row : Int32,
) -> Int32 {
  if self.dict_direct.length() > 0 || self.dict_null_gid >= 0 {
    return self.probe_dict_direct(keys, row)
  }
  if self.direct.length() > 0 {
    return self.probe_direct(keys, row)
  }
  self.probe_swiss(keys, row, row_hash(keys, row))
}

///|
/// Look up one probe row using a precomputed combined row hash (the batched
/// `row_hashes` value); a direct perfect-hash table ignores the hash and looks
/// the raw key value up.
pub fn RowTable::probe_with_hash(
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
/// Whether the table carries the dynamic probe filter (the cache-line
/// blocked Bloom filter built on the general SwissTable path). Direct
/// perfect-hash and dictionary grouping tables answer `false`.
pub fn RowTable::has_dynamic_filter(self : RowTable) -> Bool {
  self.bloom.length() > 0
}

///|
/// Filter a whole probe side against the table's dynamic filter in one
/// columnar pass: `allowed[i]` is true when probe row `i` has no null key
/// cell and passes the table's `[min, max]` range and Bloom filter, using
/// the caller's precomputed `hashes` (`row_hashes` of the probe keys). The
/// join then probes the table only for allowed rows with the same hash —
/// a row rejected here could not match under the join's null rule or the
/// table's stored keys. When the table carries no filter every non-null
/// probe row is allowed.
pub fn RowTable::filter_probe_rows(
  self : RowTable,
  keys : ArrayView[@series.Series],
  nrows : Int32,
  hashes : FixedArray[UInt64],
) -> FixedArray[Bool] {
  let n = if nrows < 0 { 0 } else { nrows }
  let allowed = FixedArray::make(n, false)
  if self.bloom.length() == 0 {
    for i in 0..<n {
      if !row_has_null(keys, i) {
        allowed.unsafe_set(i, true)
      }
    }
    return allowed
  }
  if self.has_i64_range && keys.length() == 1 {
    let storage = keys[0].storage()
    if !(storage is @column.ColumnStorage::Dictionary(_)) {
      match storage.data() {
        @column.ColumnData::I64(a) => {
          let validity = storage.validity()
          for i in 0..<n {
            if @buffer.Bitmap::is_valid_total(validity, i) {
              let v = a.unsafe_get(i)
              if v >= self.min_i64 &&
                v <= self.max_i64 &&
                bloom_maybe_contains(
                  hashes.unsafe_get(i),
                  self.bloom,
                  self.bloom_block_mask,
                  self.bloom_block_shift,
                ) {
                allowed.unsafe_set(i, true)
              }
            }
          }
          return allowed
        }
        @column.ColumnData::F64(_)
        | @column.ColumnData::Bool(_)
        | @column.ColumnData::Utf8(_)
        | @column.ColumnData::Dec(_)
        | @column.ColumnData::List(_)
        | @column.ColumnData::Struct(_) => ()
      }
    }
  }
  for i in 0..<n {
    if !row_has_null(keys, i) &&
      self.dynamic_filter_allows(keys, i, hashes.unsafe_get(i)) {
      allowed.unsafe_set(i, true)
    }
  }
  allowed
}
