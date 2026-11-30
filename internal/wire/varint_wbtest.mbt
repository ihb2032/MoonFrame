///|
test "the varint reads 64 bits and refuses what passes them" {
  assert_true(varint(b"\x00", 0, 1) is Ok((0UL, 1)))
  assert_true(varint(b"\xAC\x02", 0, 2) is Ok((300UL, 2)))
  assert_true(varint(b"\xAC\x02", 1, 2) is Ok((2UL, 2)))
  let full : Bytes = b"\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\x01"
  assert_true(varint(full, 0, 10) is Ok((0xFFFFFFFFFFFFFFFFUL, 10)))
  assert_true(varint(b"\x80", 0, 1) is Err((Truncated, _)))
  assert_true(varint(b"\x00", 0, 0) is Err((Truncated, 0)))
  let wide : Bytes = b"\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\x02"
  assert_true(varint(wide, 0, 10) is Err((TooWide, 10)))
}

///|
test "the zigzag reinterprets the low bit as the sign" {
  assert_eq(zigzag(0UL), 0L)
  assert_eq(zigzag(1UL), -1L)
  assert_eq(zigzag(2UL), 1L)
  assert_eq(zigzag(0xFFFFFFFFFFFFFFFFUL), -9223372036854775808L)
}
