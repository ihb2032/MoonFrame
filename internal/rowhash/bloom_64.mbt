// Cache-line blocked Bloom filter words for the row table's dynamic probe
// filter (`wasm`, `wasm-gc`, `native`): a 64-byte block holds eight 64-bit
// words and one probe touches a single block.

///|
type BloomWord = UInt64

///|
const BLOOM_WORD_SHIFT : Int32 = 6

///|
const BLOOM_WORD_MASK : Int32 = 63

///|
const BLOOM_WORDS_PER_BLOCK : Int32 = 8

///|
const BLOOM_ZERO : BloomWord = 0UL

///|
const BLOOM_ONE : BloomWord = 1UL

///|
const BLOOM_BIT_MASK : UInt64 = 0x1FFUL

///|
fn bloom_words_new(n : Int32) -> FixedArray[BloomWord] {
  FixedArray::make(n, BLOOM_ZERO)
}

///|
/// Choose one cache-line block and three distinct-ish bit positions within
/// its 512 bits from a 64-bit row hash; the top bits pick the power-of-two
/// block, the scrambled low bits pick the positions.
fn bloom_positions(
  hash : UInt64,
  block_mask : Int32,
  block_shift : Int32,
) -> (Int32, Int32, Int32, Int32) {
  let block = if block_shift == 0 {
    0
  } else {
    ((hash >> (64 - block_shift)) & block_mask.reinterpret_as_uint().to_uint64()).to_int()
  }
  let x = hash ^ (hash >> 32)
  let p1 = (x & BLOOM_BIT_MASK).to_int()
  let p2 = ((x >> 9) & BLOOM_BIT_MASK).to_int()
  let p3 = ((x >> 18) & BLOOM_BIT_MASK).to_int()
  (block, p1, p2, p3)
}

///|
fn bloom_add(
  hash : UInt64,
  words : FixedArray[BloomWord],
  block_mask : Int32,
  block_shift : Int32,
) -> Unit {
  let (block, p1, p2, p3) = bloom_positions(hash, block_mask, block_shift)
  let base = block * BLOOM_WORDS_PER_BLOCK
  let w1 = base + (p1 >> BLOOM_WORD_SHIFT)
  words.unsafe_set(
    w1,
    words.unsafe_get(w1) | (BLOOM_ONE << (p1 & BLOOM_WORD_MASK)),
  )
  let w2 = base + (p2 >> BLOOM_WORD_SHIFT)
  words.unsafe_set(
    w2,
    words.unsafe_get(w2) | (BLOOM_ONE << (p2 & BLOOM_WORD_MASK)),
  )
  let w3 = base + (p3 >> BLOOM_WORD_SHIFT)
  words.unsafe_set(
    w3,
    words.unsafe_get(w3) | (BLOOM_ONE << (p3 & BLOOM_WORD_MASK)),
  )
}

///|
/// Whether all three bits for `hash` are set in its block; early-exits on
/// the first clear bit.
fn bloom_maybe_contains(
  hash : UInt64,
  words : FixedArray[BloomWord],
  block_mask : Int32,
  block_shift : Int32,
) -> Bool {
  let (block, p1, p2, p3) = bloom_positions(hash, block_mask, block_shift)
  let base = block * BLOOM_WORDS_PER_BLOCK
  if (
      (
        words.unsafe_get(base + (p1 >> BLOOM_WORD_SHIFT)) >>
        (p1 & BLOOM_WORD_MASK)
      ) &
      BLOOM_ONE
    ) ==
    BLOOM_ZERO {
    return false
  }
  if (
      (
        words.unsafe_get(base + (p2 >> BLOOM_WORD_SHIFT)) >>
        (p2 & BLOOM_WORD_MASK)
      ) &
      BLOOM_ONE
    ) ==
    BLOOM_ZERO {
    return false
  }
  (
    (
      words.unsafe_get(base + (p3 >> BLOOM_WORD_SHIFT)) >>
      (p3 & BLOOM_WORD_MASK)
    ) &
    BLOOM_ONE
  ) !=
  BLOOM_ZERO
}
