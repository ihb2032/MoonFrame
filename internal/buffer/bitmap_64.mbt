// 64-bit word layout for the validity bitmap (`wasm`, `wasm-gc`, `native`).
//
// The bitmap's backing array is `FixedArray[UInt64]`, so a slot read, mask
// join, or population count works on 64 slots at a time. `js` uses the
// 32-bit word layout instead so bit arithmetic stays on 32-bit integers.

///|
type Word = UInt64

///|
const WORD_ZERO : Word = 0

///|
const WORD_ONE : Word = 1

///|
const WORD_BITS : Int32 = 64

///|
/// A word with the lowest `bits` bits set. Callers pass a partial-word width
/// `1 <= bits < WORD_BITS` (the head/tail of a masked window).
fn low_mask(bits : Int32) -> Word {
  let one : Word = 1
  (one << bits) - one
}

///|
/// The 0/1 value of bit `bit` of `word`, as an `Int32`.
fn word_bit(word : Word, bit : Int32) -> Int32 {
  ((word >> bit) & WORD_ONE).to_int() & 1
}

///|
/// `⌈len / 64⌉`, clamped to 0 for non-positive `len`, without a
/// `len + 63` term so it never overflows `Int`.
fn words_needed(
  len : Int32,
) -> Int32 where {
  proof_ensure: res => words_needed64_ok(len, res),
} {
  if len <= 0 {
    0
  } else {
    len / WORD_BITS + (if len % WORD_BITS == 0 { 0 } else { 1 })
  }
}

///|
/// `(word index, bit offset)` of a non-negative bit position.
fn bit_position(
  pos : Int32,
) -> (Int32, Int32) where {
  proof_require: pos >= 0,
  proof_ensure: res => bit_position64_ok(pos, res),
} {
  (pos / WORD_BITS, pos % WORD_BITS)
}
