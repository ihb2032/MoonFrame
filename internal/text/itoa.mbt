// Direct base-10 integer serialisation into a shared `StringBuilder` — a
// two-digit lookup table writes two digits per division, without allocating
// a temporary `String` per cell.

///|
const DIGIT_CHARS : String = "0123456789"

///|
const PAIR_DIGITS : String = "00010203040506070809101112131415161718192021222324252627282930313233343536373839404142434445464748495051525354555657585960616263646566676869707172737475767778798081828384858687888990919293949596979899"

///|
fn write_i64_pairs(buf : StringBuilder, n : Int64) -> Unit {
  let mut v = n
  let mut packed : UInt64 = 0UL
  let mut pairs = 0
  while v >= 100L {
    let r = (v % 100L).to_int()
    v = v / 100L
    packed = packed | (r.to_uint64() << (pairs * 7))
    pairs = pairs + 1
  }
  if v >= 10L {
    let r = v.to_int()
    buf.write_char(PAIR_DIGITS[r * 2].to_int().unsafe_to_char())
    buf.write_char(PAIR_DIGITS[r * 2 + 1].to_int().unsafe_to_char())
  } else {
    buf.write_char(DIGIT_CHARS[v.to_int()].to_int().unsafe_to_char())
  }
  while pairs > 0 {
    pairs = pairs - 1
    let r = ((packed >> (pairs * 7)) & 0x7FUL).to_int()
    buf.write_char(PAIR_DIGITS[r * 2].to_int().unsafe_to_char())
    buf.write_char(PAIR_DIGITS[r * 2 + 1].to_int().unsafe_to_char())
  }
}

///|
/// Append the decimal spelling of `value` to `buf` in one recursive pass
/// over two-digit chunks; `Int64::MIN` is handled without negating.
pub fn write_i64(buf : StringBuilder, value : Int64) -> Unit {
  if value < 0L {
    buf.write_char('-')
    if value == -9223372036854775808L {
      buf.write_string("9223372036854775808")
      return
    }
    write_i64_pairs(buf, -value)
  } else {
    write_i64_pairs(buf, value)
  }
}

///|
/// The decimal spelling of `value` through the shared LUT writer.
pub fn i64_string(value : Int64) -> String {
  let buf = StringBuilder()
  write_i64(buf, value)
  buf.to_string()
}
