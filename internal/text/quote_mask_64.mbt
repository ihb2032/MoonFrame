// 64-bit quote-mask words for the JSON depth pre-scan and CSV quote scan
// (`wasm`, `wasm-gc`, `native`).

///|
type QWord = UInt64

///|
const Q_BITS : Int32 = 64

///|
const Q_ONE : QWord = 1UL

///|
const Q_ZERO : QWord = 0UL

///|
const Q_ALL : QWord = 0xFFFF_FFFF_FFFF_FFFFUL

///|
const Q_EVEN_BITS : QWord = 0x5555_5555_5555_5555UL

///|
const Q_ODD_BITS : QWord = 0xAAAA_AAAA_AAAA_AAAAUL

///|
/// The lowest `bits` bits set, total over every `bits` (clamped at 0 and
/// `Q_BITS`).
fn qword_low_mask(bits : Int32) -> QWord {
  if bits <= 0 {
    Q_ZERO
  } else if bits >= Q_BITS {
    Q_ALL
  } else {
    (Q_ONE << bits) - Q_ONE
  }
}

///|
/// Prefix XOR of a 64-bit word: bit `i` is the parity of bits `0..=i`.
fn qword_prefix_xor(x : QWord) -> QWord {
  let mut y = x
  y = y ^ (y << 1)
  y = y ^ (y << 2)
  y = y ^ (y << 4)
  y = y ^ (y << 8)
  y = y ^ (y << 16)
  y = y ^ (y << 32)
  y
}
