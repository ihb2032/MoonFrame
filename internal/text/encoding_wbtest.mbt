///|
test "utf8_malformed_offset locates every UTF-8 validity boundary" {
  // Valid ASCII, 2-byte, 3-byte (E0, E1..EC, ED, EE..EF), 4-byte (F0, F1..F3, F4).
  let valid = b"a\xC2\x80\xE0\xA0\x80\xE1\x80\x80\xED\x9F\xBF\xEE\x80\x80\xF0\x90\x80\x80\xF1\x80\x80\x80\xF4\x8F\xBF\xBF"
  assert_eq(utf8_malformed_offset(valid), valid.length())
  assert_eq(utf8_malformed_offset(b""), 0)
  // Overlong 2-byte, lone continuation, surrogate, above U+10FFFF, truncated.
  assert_eq(utf8_malformed_offset(b"ab\xC0\xAF"), 2)
  assert_eq(utf8_malformed_offset(b"a\x80"), 1)
  assert_eq(utf8_malformed_offset(b"ab\xED\xA0\x80"), 2)
  assert_eq(utf8_malformed_offset(b"ab\xF4\x90\x80\x80"), 2)
  assert_eq(utf8_malformed_offset(b"abc\xE2\x82"), 3)
}

///|
test "utf16_malformed_offset locates lone surrogates and odd tails in both orders" {
  // Valid BMP + surrogate pair (U+1F600 = D83D DE00).
  let valid_le = b"\x41\x00\x3D\xD8\x00\xDE"
  let valid_be = b"\x00\x41\xD8\x3D\xDE\x00"
  assert_eq(utf16_malformed_offset(valid_le, big_endian=false), 6)
  assert_eq(utf16_malformed_offset(valid_be, big_endian=true), 6)
  // Odd trailing byte.
  assert_eq(utf16_malformed_offset(b"\x41\x00\x42", big_endian=false), 2)
  assert_eq(utf16_malformed_offset(b"\x00\x41\x42", big_endian=true), 2)
  // Lone high surrogate at end.
  assert_eq(utf16_malformed_offset(b"\x41\x00\x00\xD8", big_endian=false), 2)
  assert_eq(utf16_malformed_offset(b"\x00\x41\xD8\x00", big_endian=true), 2)
  // High surrogate followed by non-low surrogate.
  assert_eq(
    utf16_malformed_offset(b"\x41\x00\x00\xD8\x41\x00", big_endian=false),
    2,
  )
  assert_eq(
    utf16_malformed_offset(b"\x00\x41\xD8\x00\x00\x41", big_endian=true),
    2,
  )
  // Lone low surrogate.
  assert_eq(utf16_malformed_offset(b"\x41\x00\x00\xDC", big_endian=false), 2)
  assert_eq(utf16_malformed_offset(b"\x00\x41\xDC\x00", big_endian=true), 2)
}
