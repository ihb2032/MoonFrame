// 32-bit quote-mask words for the JSON depth pre-scan and CSV quote scan
// (`js` only): shifts, masks, ctz and popcount stay on 32-bit integers with
// no `UInt64` BigInt calls.

///|
type QWord = UInt32

///|
const Q_BITS : Int32 = 32

///|
const Q_ONE : QWord = 1U

///|
const Q_ZERO : QWord = 0U

///|
const Q_ALL : QWord = 0xFFFF_FFFFU

///|
const Q_EVEN_BITS : QWord = 0x5555_5555U

///|
const Q_ODD_BITS : QWord = 0xAAAA_AAAAU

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
/// Prefix XOR of a 32-bit word: bit `i` is the parity of bits `0..=i`.
fn qword_prefix_xor(x : QWord) -> QWord {
  let mut y = x
  y = y ^ (y << 1)
  y = y ^ (y << 2)
  y = y ^ (y << 4)
  y = y ^ (y << 8)
  y = y ^ (y << 16)
  y
}
