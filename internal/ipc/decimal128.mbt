// The Decimal128 cell: sixteen bytes of an unscaled two's-complement
// integer, under the type's scale. The bytes' magnitude goes to the
// shared unscaled reader every interchange codec uses — exact digit for
// digit, refusing an integer needing more than 34 significant digits
// counted without its trailing zeros — and the same reader lifts the
// value back by the scale.

///|
/// The decimal a Decimal128 cell carries: `scale` fraction digits over
/// the two's-complement integer in the sixteen bytes at `at`.
fn decimal128_of(
  data : Buf,
  at : Int32,
  scale : Int32,
  big : Bool,
  column : String,
) -> @types.Dec128 raise @types.DataError {
  // Sixteen bytes in the body's endianness: the low half comes first in
  // a little-endian body, and the high half in a big-endian one.
  let (low, high) = if big {
    (data.uint(at + 8, 8, big), data.uint(at, 8, big))
  } else {
    (data.uint(at, 8, big), data.uint(at + 8, 8, big))
  }
  let negative = high >> 63 == 1UL
  // A negative integer's magnitude is its two's complement: the low half
  // inverted and raised by one, which carries into the high half when the
  // low half is zero.
  let (mag_low, mag_high) = if negative {
    let flipped = low ^ 0xFFFFFFFFFFFFFFFFUL
    if low == 0UL {
      (0UL, (high ^ 0xFFFFFFFFFFFFFFFFUL) + 1UL)
    } else {
      (flipped + 1UL, high ^ 0xFFFFFFFFFFFFFFFFUL)
    }
  } else {
    (low, high)
  }
  match @types.Dec128::of_unscaled(mag_low, mag_high, negative~, scale~) {
    Some(value) => value
    None =>
      raise cannot_carry(
        "column \"\{column}\" carries a decimal cell with more than 34 significant digits, past the 34 a decimal holds",
      )
  }
}
