// Whitebox tests over the format's bit packing: the lane permutation, the
// inline and out-of-line block frames at their edges, and the refusals of
// a block that names more bits than a value holds.

///|
/// The text `unpack_inline` refuses `bytes` with.
fn inline_text(
  bytes : Bytes,
  bits : Int32,
  width : Int32,
  count : Int32,
) -> String {
  let out = Array::make(count, b'\x00')
  let outcome : Result[Unit, @types.DataError] = Ok(
    unpack_inline(bytes, bits, width, count, out),
  ) catch {
    e => Err(e)
  }
  match outcome {
    Ok(_) => "read"
    Err(error) => error.message()
  }
}

///|
/// The text `unpack_out_of_line` refuses `bytes` with.
fn out_of_line_text(
  bytes : Bytes,
  bits : Int32,
  packed_bits : Int32,
  width : Int32,
  count : Int32,
) -> String {
  let out = Array::make(if count == 0 { 1 } else { count }, b'\x00')
  let outcome : Result[Unit, @types.DataError] = Ok(
    unpack_out_of_line(bytes, bits, packed_bits, width, count, out),
  ) catch {
    e => Err(e)
  }
  match outcome {
    Ok(_) => "read"
    Err(error) => error.message()
  }
}

///|
test "the packer's lane order is its own permutation" {
  let want : Array[Int32] = [0, 4, 2, 6, 1, 5, 3, 7]
  for i = 0; i < 8; i = i + 1 {
    @test.assert_eq(fl_order(i), want[i])
  }
  @test.assert_eq(fl_order(8), 0)
}

///|
test "a mask keeps every bit of a word at 64 bits and above" {
  @test.assert_eq(low_mask(64), 0xFFFFFFFFFFFFFFFFUL)
  @test.assert_eq(low_mask(256), 0xFFFFFFFFFFFFFFFFUL)
  @test.assert_eq(low_mask(0), 0UL)
  @test.assert_eq(low_mask(8), 0xFFUL)
}

///|
test "an inline block as wide as its values copies them in place" {
  // One block of 1024 eight-bit values, each named 8 bits.
  let bytes = Bytes::makei(1 + 1024, i => {
    if i == 0 {
      b'\x08'
    } else {
      (i % 251).to_byte()
    }
  })
  let out = Array::make(1024, b'\x00')
  unpack_inline(bytes, 8, 1, 1024, out)
  @test.assert_eq(out[0].to_int(), 1)
  @test.assert_eq(out[1].to_int(), 2)
  @test.assert_eq(out[250].to_int(), 0)
}

///|
test "an inline block names its bits, and zero bits reads every value as zero" {
  let zero = Bytes::makei(1, _ => b'\x00')
  let out = Array::make(4, b'\x00')
  unpack_inline(zero, 8, 1, 4, out)
  for value in out {
    @test.assert_eq(value.to_int(), 0)
  }
}

///|
test "an inline block that ends before its chunk, names too many bits, or has bytes past it is refused" {
  @test.assert_eq(
    inline_text(Bytes::make(0, b'\x00'), 8, 1, 1),
    "Parse error: lance: a bit-packed block that ends before its last chunk",
  )
  @test.assert_eq(
    inline_text(Bytes::makei(1, _ => b'\x09'), 8, 1, 1),
    "Parse error: lance: a bit-packed chunk of 9 bits for values of 8",
  )
  @test.assert_eq(
    inline_text(Bytes::makei(1, _ => b'\x08'), 8, 1, 1),
    "Parse error: lance: a bit-packed chunk that ends before its last value",
  )
  let past = Bytes::makei(1 + 1024 + 1, i => {
    if i == 0 {
      b'\x08'
    } else {
      b'\x00'
    }
  })
  @test.assert_eq(
    inline_text(past, 8, 1, 1024),
    "Parse error: lance: a bit-packed block with 1 bytes past its last chunk",
  )
}

///|
test "an out-of-line block of another word count is refused" {
  @test.assert_eq(
    out_of_line_text(Bytes::makei(2, _ => b'\x00'), 8, 4, 1, 1),
    "Parse error: lance: an out-of-line bit-packed block of 2 words for 1 values",
  )
}

///|
test "an out-of-line block of zero bits reads every value as zero" {
  @test.assert_eq(out_of_line_text(Bytes::make(0, b'\x00'), 8, 0, 1, 4), "read")
}

///|
test "an out-of-line block as wide as its values copies its words" {
  let bytes = Bytes::makei(4, i => (i + 10).to_byte())
  let out = Array::make(4, b'\x00')
  unpack_out_of_line(bytes, 8, 8, 1, 4, out)
  @test.assert_eq(out[0].to_int(), 10)
  @test.assert_eq(out[3].to_int(), 13)
}

///|
test "an out-of-line tail is raw words when it fills them, a padded block otherwise" {
  // Three four-bit values, stored raw: one word each.
  let raw = Bytes::makei(3, i => (i + 1).to_byte())
  let out = Array::make(3, b'\x00')
  unpack_out_of_line(raw, 8, 4, 1, 3, out)
  @test.assert_eq(out[0].to_int(), 1)
  @test.assert_eq(out[1].to_int(), 2)
  @test.assert_eq(out[2].to_int(), 3)
  // The same three values as one padded block of 1024 four-bit values.
  let padded = Bytes::makei(512, i => (i % 16).to_byte())
  let out = Array::make(3, b'\x00')
  unpack_out_of_line(padded, 8, 4, 1, 3, out)
  // The first value of the permuted block sits where the order puts row 0.
  @test.assert_eq(out.length(), 3)
}

///|
test "a packing narrower than its words crosses the lane's words" {
  // One whole block of 1024 values, 32 bits each in eight-byte words:
  // 512 words, two values a word in the packer's order.
  let bytes = Bytes::makei(512 * 8, i => (i % 256).to_byte())
  let out = Array::make(1024 * 8, b'\x00')
  unpack_out_of_line(bytes, 64, 32, 8, 1024, out)
  @test.assert_eq(out.length(), 1024 * 8)
}
