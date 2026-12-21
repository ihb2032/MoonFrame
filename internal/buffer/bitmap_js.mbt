// 32-bit word layout for the validity bitmap (`js` only).
//
// On `js`, MoonBit's `UInt64` operations lower to heap-allocated `BigInt`
// calls, so the bitmap backs its bits with `FixedArray[UInt32]` instead:
// shifts, masks, popcount, and ctz stay on 32-bit integer registers while
// preserving the same logical bit order as the 64-bit layout.

///|
type Word = UInt32

///|
const WORD_ZERO : Word = 0

///|
const WORD_ONE : Word = 1

///|
const WORD_BITS : Int32 = 32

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
  ((word >> bit) & WORD_ONE).reinterpret_as_int() & 1
}

///|
/// `⌈len / 32⌉`, clamped to 0 for non-positive `len`, without a
/// `len + 31` term so it never overflows `Int`.
fn words_needed(len : Int32) -> Int32 {
  if len <= 0 {
    0
  } else {
    len / WORD_BITS + (if len % WORD_BITS == 0 { 0 } else { 1 })
  }
}

///|
/// `(word index, bit offset)` of a non-negative bit position.
fn bit_position(pos : Int32) -> (Int32, Int32) {
  (pos / WORD_BITS, pos % WORD_BITS)
}
