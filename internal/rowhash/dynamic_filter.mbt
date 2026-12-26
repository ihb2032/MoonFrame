// The row table's dynamic probe filter: a cache-line blocked Bloom filter
// over every build row's combined hash plus the single-column `[min, max]`
// range of an `I64` rider key (`Int` / `Date` / `Timestamp` / `Duration`).
// A probe clears the filter before touching the SwissTable's ctrl bytes or
// representative rows, so a miss-heavy join rejects absent keys in one
// cache-line read. The filter never rejects a key the table holds: the
// Bloom filter is built from the same hashes `probe` uses, and the range is
// computed over the table's own valid key cells.

///|
/// Build the cache-line blocked Bloom filter from `n` combined row hashes:
/// 16 bits per key, blocks of 512 bits (64 bytes), one block per probe.
/// Blocks round up to a power of two so the block index is a masked shift.
fn bloom_build(
  hashes : FixedArray[UInt64],
  n : Int32,
) -> (FixedArray[BloomWord], Int32, Int32) {
  let needed = if n <= 0 {
    1
  } else {
    n / 32 + (if n % 32 == 0 { 0 } else { 1 })
  }
  let mut blocks = 1
  let mut shift = 0
  while blocks < needed {
    blocks = blocks * 2
    shift = shift + 1
  }
  let words = bloom_words_new(blocks * BLOOM_WORDS_PER_BLOCK)
  let mask = blocks - 1
  for i in 0..<n {
    bloom_add(hashes.unsafe_get(i), words, mask, shift)
  }
  (words, mask, shift)
}

///|
/// The `[min, max]` range of a single `I64` key column's valid cells, or
/// `(false, 0, 0)` when the keys are not exactly one dense `I64` column
/// (`Dictionary` keys skip the range; the Bloom filter still guards them)
/// or no cell is valid.
fn i64_range_of(
  keys : ArrayView[@series.Series],
  n : Int32,
) -> (Bool, Int64, Int64) {
  if n <= 0 || keys.length() != 1 {
    return (false, 0L, 0L)
  }
  let storage = keys[0].storage()
  if storage is @column.ColumnStorage::Dictionary(_) {
    return (false, 0L, 0L)
  }
  let data = match storage.data() {
    @column.ColumnData::I64(a) => a
    @column.ColumnData::F64(_)
    | @column.ColumnData::Bool(_)
    | @column.ColumnData::Utf8(_)
    | @column.ColumnData::Dec(_)
    | @column.ColumnData::List(_)
    | @column.ColumnData::Struct(_) => return (false, 0L, 0L)
  }
  let validity = storage.validity()
  let mut has = false
  let mut min = 0L
  let mut max = 0L
  for i in 0..<n {
    if @buffer.Bitmap::is_valid_total(validity, i) {
      let v = data.unsafe_get(i)
      if !has {
        min = v
        max = v
        has = true
      } else {
        if v < min {
          min = v
        }
        if v > max {
          max = v
        }
      }
    }
  }
  (has, min, max)
}
