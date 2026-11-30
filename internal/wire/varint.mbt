// The wire primitives every binary metadata parser shares: the 64-bit
// LEB128 varint and its zigzag reinterpretation. The formats differ in what
// they do with a refusal — a parquet page answers `None`, an ORC or Avro
// cursor raises with its location — not in the encoding or in the 64-bit
// bound, which live here once.

///|
/// Why a varint read failed: the bytes ended mid-value, or the encoding
/// asked for more than 64 bits.
pub enum VarintError {
  Truncated
  TooWide
}

///|
/// The unsigned LEB128 varint starting at `at` and ending before `end`,
/// with the position just past it. Seven payload bits a byte, least
/// significant first; at most ten bytes, the tenth carrying bit 63 alone.
pub fn varint(
  bytes : BytesView,
  at : Int32,
  end : Int32,
) -> Result[(UInt64, Int32), (VarintError, Int32)] {
  let mut value : UInt64 = 0UL
  let mut position = at
  for i in 0..<10 {
    if position >= end {
      return Err((Truncated, position))
    }
    let byte = bytes[position].to_uint64()
    position = position + 1
    let shift = i * 7
    if shift == 63 && byte > 1UL {
      return Err((TooWide, position))
    }
    value = value | ((byte & 0x7FUL) << shift)
    if (byte & 0x80UL) == 0UL {
      return Ok((value, position))
    }
  }
  Err((TooWide, position))
}

///|
/// The signed integer a zigzag varint names: the sign in the least
/// significant bit, the magnitude in the rest.
pub fn zigzag(value : UInt64) -> Int64 {
  let magnitude = (value >> 1).reinterpret_as_int64()
  if (value & 1UL) == 0UL {
    magnitude
  } else {
    magnitude ^ -1L
  }
}
