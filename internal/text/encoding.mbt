// Byte-offset locators for malformed UTF-8 and UTF-16 input. Readers decode
// through `core/encoding/utf8` and `core/encoding/utf16` on the fast path,
// and call these on the error path to pinpoint the first malformed byte
// without matching the stdlib's `Malformed` error constructor.

///|
/// The byte offset of the first malformed UTF-8 sequence in `bytes`, or
/// `bytes.length()` when the whole view is well-formed UTF-8.
pub fn utf8_malformed_offset(bytes : BytesView) -> Int32 {
  for rest = bytes {
    match rest {
      [] => break bytes.length()
      [0x00..<=0x7F, .. tail] => continue tail
      [0xC2..<=0xDF, 0x80..<=0xBF, .. tail] => continue tail
      [0xE0, 0xA0..<=0xBF, 0x80..<=0xBF, .. tail]
      | [0xE1..<=0xEC, 0x80..<=0xBF, 0x80..<=0xBF, .. tail]
      | [0xED, 0x80..<=0x9F, 0x80..<=0xBF, .. tail]
      | [0xEE..<=0xEF, 0x80..<=0xBF, 0x80..<=0xBF, .. tail] => continue tail
      [0xF0, 0x90..<=0xBF, 0x80..<=0xBF, 0x80..<=0xBF, .. tail]
      | [0xF1..<=0xF3, 0x80..<=0xBF, 0x80..<=0xBF, 0x80..<=0xBF, .. tail]
      | [0xF4, 0x80..<=0x8F, 0x80..<=0xBF, 0x80..<=0xBF, .. tail] =>
        continue tail
      _ => break bytes.length() - rest.length()
    }
  }
}

///|
/// The byte offset of the first malformed UTF-16 sequence in `bytes` under the
/// given byte order, or `bytes.length()` when the whole view is well-formed
/// UTF-16.
pub fn utf16_malformed_offset(bytes : BytesView, big_endian~ : Bool) -> Int32 {
  let len = bytes.length()
  let mut i = 0
  while i < len {
    if i + 1 >= len {
      return i
    }
    let u = if big_endian {
      (bytes[i].to_int() << 8) | bytes[i + 1].to_int()
    } else {
      bytes[i].to_int() | (bytes[i + 1].to_int() << 8)
    }
    if u >= 0xD800 && u <= 0xDBFF {
      if i + 3 >= len {
        return i
      }
      let low = if big_endian {
        (bytes[i + 2].to_int() << 8) | bytes[i + 3].to_int()
      } else {
        bytes[i + 2].to_int() | (bytes[i + 3].to_int() << 8)
      }
      if low < 0xDC00 || low > 0xDFFF {
        return i
      }
      i = i + 4
    } else if u >= 0xDC00 && u <= 0xDFFF {
      return i
    } else {
      i = i + 2
    }
  }
  len
}
