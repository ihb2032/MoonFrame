// Cache-line blocked Bloom filter words for the row table's dynamic probe
// filter (`js` only): a 64-byte block holds sixteen 32-bit words, so all
// bit arithmetic stays on 32-bit integers without `UInt64` BigInt calls.

///|
type BloomWord = UInt32

///|
const BLOOM_WORD_SHIFT : Int32 = 5

///|
const BLOOM_WORD_MASK : Int32 = 31

///|
const BLOOM_WORDS_PER_BLOCK : Int32 = 16

///|
const BLOOM_ZERO : BloomWord = 0U

///|
const BLOOM_ONE : BloomWord = 1U

///|
const BLOOM_BIT_MASK : UInt32 = 0x1FFU

///|
fn bloom_words_new(n : Int32) -> FixedArray[BloomWord] {
  FixedArray::make(n, BLOOM_ZERO)
}

///|
/// Choose one cache-line block and three bit positions within its 512 bits
/// from the low 32 bits of a row hash, using only 32-bit operations.
fn bloom_positions(
  hash : UInt64,
  block_mask : Int32,
  block_shift : Int32,
) -> (Int32, Int32, Int32, Int32) {
  let h32 = hash.to_uint()
  let block = if block_shift == 0 {
    0
  } else {
    ((h32 >> (32 - block_shift)) & block_mask.reinterpret_as_uint()).reinterpret_as_int()
  }
  let x = h32 ^ (h32 >> 16)
  let p1 = (x & BLOOM_BIT_MASK).reinterpret_as_int()
  let p2 = ((x >> 9) & BLOOM_BIT_MASK).reinterpret_as_int()
  let p3 = ((x >> 18) & BLOOM_BIT_MASK).reinterpret_as_int()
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
