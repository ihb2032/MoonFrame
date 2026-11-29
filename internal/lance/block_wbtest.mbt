// Whitebox tests over a buffer's block decoders: the two compressions,
// the variable-width headers, the run-length frame and the constant
// encoding.

///|
/// One little-endian 64-bit value.
fn word64(value : Int64) -> Bytes {
  let wide = value.reinterpret_as_uint64()
  let units : Array[Int32] = []
  for i = 0; i < 8; i = i + 1 {
    units.push(((wide >> (i * 8)) & 0xFFUL).to_int())
  }
  bytes_of(units)
}

///|
/// The text `inflate` refuses with.
fn inflate_text(scheme : Scheme, data : Bytes) -> String {
  let outcome : Result[Bytes, @types.DataError] = Ok(inflate(scheme, data)) catch {
    e => Err(e)
  }
  match outcome {
    Ok(_) => "read"
    Err(error) => error.message()
  }
}

///|
/// The text `decode_block` refuses with.
fn block_text(enc : Enc, data : Bytes, count : Int32, width : Int32) -> String {
  let outcome : Result[Block, @types.DataError] = Ok(
    decode_block(enc, data, count, width),
  ) catch {
    e => Err(e)
  }
  match outcome {
    Ok(_) => "read"
    Err(error) => error.message()
  }
}

///|
test "an LZ4 buffer of no length, of another length, or one that does not inflate, is refused" {
  @test.assert_eq(
    inflate_text(Lz4, Bytes::make(3, b'\x00')),
    "Parse error: lance: an LZ4 buffer of 3 bytes, shorter than its length",
  )
  @test.assert_eq(
    inflate_text(Lz4, bytes_of([0xFF, 0xFF, 0xFF, 0xFF])),
    "Parse error: lance: an LZ4 buffer declaring 4294967295 bytes",
  )
  // A declared length of four over two bytes of junk.
  @test.assert_eq(
    inflate_text(Lz4, bytes_of([4, 0, 0, 0, 9, 9])),
    "Parse error: lance: an LZ4 buffer that does not decompress",
  )
  let plain = bytes_of([1, 2, 3, 4])
  let compressed = @lz4.compress_block(plain.exact_view())
  let framed : Array[Int32] = [4, 0, 0, 0]
  for i = 0; i < compressed.length(); i = i + 1 {
    framed.push(compressed[i].to_int())
  }
  @test.assert_eq(inflate(Lz4, bytes_of(framed)), plain)
  framed[0] = 5
  @test.assert_eq(
    inflate_text(Lz4, bytes_of(framed)),
    "Parse error: lance: an LZ4 buffer inflating to 4 bytes for 5",
  )
}

///|
test "a zstd buffer under either frame shape, or of another length, is refused" {
  @test.assert_eq(
    inflate_text(Zstd, Bytes::make(7, b'\x00')),
    "Parse error: lance: a zstd buffer of 7 bytes, shorter than its length",
  )
  @test.assert_eq(
    inflate_text(Zstd, Bytes::make(9, b'\x00')),
    "Parse error: lance: a zstd buffer that does not decompress",
  )
  let plain = bytes_of([1, 2, 3, 4])
  let frame = @zstd.compress(plain.exact_view())
  @test.assert_eq(inflate(Zstd, frame), plain)
  let prefixed : Array[Int32] = []
  for unit in word64(4L) {
    prefixed.push(unit.to_int())
  }
  for i = 0; i < frame.length(); i = i + 1 {
    prefixed.push(frame[i].to_int())
  }
  @test.assert_eq(inflate(Zstd, bytes_of(prefixed)), plain)
  prefixed[0] = 5
  @test.assert_eq(
    inflate_text(Zstd, bytes_of(prefixed)),
    "Parse error: lance: a zstd buffer inflating to 4 bytes for 5",
  )
}

///|
test "an optional compression is the bytes themselves when absent" {
  let data = Bytes::makei(1, _ => b'x')
  @test.assert_eq(inflate_opt(None, data), data)
}

///|
test "a refused or whole-buffer-only encoding is refused by name" {
  @test.assert_eq(
    block_text(
      ERefused("a dictionary compression"),
      Bytes::make(0, b'\x00'),
      1,
      1,
    ),
    "Unsupported: lance: a dictionary compression, which this reader does not decode",
  )
  @test.assert_eq(
    block_text(EFsl(2, false, EConstant(None)), Bytes::make(0, b'\x00'), 1, 1),
    "Unsupported: lance: fixed-size list in a whole buffer, which this reader does not decode",
  )
  @test.assert_eq(
    block_text(EBss(EFlat(8, None)), Bytes::make(0, b'\x00'), 1, 1),
    "Unsupported: lance: byte stream split in a whole buffer, which this reader does not decode",
  )
}

///|
test "a constant block of no value and no width, of another width, or of no byte is refused" {
  @test.assert_eq(
    block_text(EConstant(None), Bytes::make(0, b'\x00'), 1, 0),
    "Unsupported: lance: a constant encoding of no value where the width of a value is unknown",
  )
  let zeros = decode_block(EConstant(None), Bytes::make(0, b'\x00'), 2, 2)
  match zeros {
    BFixed(16, bytes) => @test.assert_eq(bytes.length(), 4)
    _ => fail("a constant of no value read as another shape")
  }
  @test.assert_eq(
    block_text(
      EConstant(Some(Bytes::make(3, b'\x00'))),
      Bytes::make(0, b'\x00'),
      1,
      2,
    ),
    "Parse error: lance: a constant of 3 bytes for a value of 2",
  )
  @test.assert_eq(
    block_text(
      EConstant(Some(Bytes::make(0, b'\x00'))),
      Bytes::make(0, b'\x00'),
      1,
      0,
    ),
    "Parse error: lance: a constant encoding with an empty value",
  )
}

///|
test "a variable-width block's header, old or new, is checked" {
  @test.assert_eq(
    block_text(EVariable(EFlat(32, None), None), Bytes::make(3, b'\x00'), 1, 0),
    "Parse error: lance: a variable-width block of 3 bytes",
  )
  // An old header: the width in one byte, then the start.
  @test.assert_eq(
    block_text(
      EVariable(EFlat(32, None), None),
      bytes_of([32, 1, 0, 0, 0]),
      1,
      0,
    ),
    "Parse error: lance: a variable-width block shorter than its header",
  )
  @test.assert_eq(
    block_text(
      EVariable(EFlat(64, None), None),
      bytes_of([64, 1, 0, 0, 0]),
      1,
      0,
    ),
    "Parse error: lance: a variable-width block shorter than its header",
  )
  @test.assert_eq(
    block_text(
      EVariable(EFlat(32, None), None),
      bytes_of([16, 1, 0, 0, 0]),
      1,
      0,
    ),
    "Unsupported: lance: a variable-width block of 16-bit offsets in the older header",
  )
  // A new header: the width in four bytes.
  @test.assert_eq(
    block_text(EVariable(EFlat(32, None), None), bytes_of([32, 0, 0, 0]), 1, 0),
    "Parse error: lance: a variable-width block shorter than its header",
  )
  @test.assert_eq(
    block_text(EVariable(EFlat(64, None), None), bytes_of([64, 0, 0, 0]), 1, 0),
    "Parse error: lance: a variable-width block shorter than its header",
  )
  @test.assert_eq(
    block_text(EVariable(EFlat(32, None), None), bytes_of([16, 0, 0, 0]), 1, 0),
    "Unsupported: lance: a variable-width block of 16-bit offsets",
  )
}

///|
test "a variable-width block's offsets must match, end where its values start, and open at zero" {
  let bad_bits = bytes_of([32, 0, 0, 0, 16, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 97])
  @test.assert_eq(
    block_text(EVariable(EFlat(64, None), None), bad_bits, 1, 0),
    "Unsupported: lance: a variable-width block of 32-bit offsets spelled as 64-bit ones",
  )
  @test.assert_eq(
    block_text(EVariable(EConstant(None), None), bad_bits, 1, 0),
    "Unsupported: lance: a variable-width block whose offsets are constant",
  )
  let early = bytes_of([32, 0, 0, 0, 8, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 97])
  @test.assert_eq(
    block_text(EVariable(EFlat(32, None), None), early, 1, 0),
    "Parse error: lance: a variable-width block whose 8 bytes of offsets do not end where its values start",
  )
  let not_zero = bytes_of([32, 0, 0, 0, 16, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 97])
  @test.assert_eq(
    block_text(EVariable(EFlat(32, None), None), not_zero, 1, 0),
    "Parse error: lance: a variable-width block whose first offset is not zero",
  )
}

///|
test "a block of a negative count is refused" {
  @test.assert_eq(
    block_text(EFlat(8, None), Bytes::make(1, b'\x00'), -1, 1),
    "Parse error: lance: a block of -1 values",
  )
}

///|
test "an out-of-line bitpacking of a partial byte, or of a partial word, is refused" {
  @test.assert_eq(
    block_text(EOutOfLine(4, 4, None), Bytes::make(0, b'\x00'), 1, 1),
    "Unsupported: lance: an out-of-line bitpacking of 4-bit values",
  )
  @test.assert_eq(
    block_text(EOutOfLine(16, 8, None), Bytes::make(1, b'\x00'), 1, 2),
    "Parse error: lance: an out-of-line bit-packed block of 1 bytes",
  )
}

///|
test "an out-of-line bitpacking of a non-word width, or a packed width past its values, is refused" {
  @test.assert_eq(
    block_text(EOutOfLine(24, 8, None), Bytes::make(0, b'\x00'), 1, 3),
    "Unsupported: lance: an out-of-line bitpacking of 24-bit values",
  )
  @test.assert_eq(
    block_text(EOutOfLine(128, 8, None), Bytes::make(0, b'\x00'), 1, 16),
    "Unsupported: lance: an out-of-line bitpacking of 128-bit values",
  )
  @test.assert_eq(
    block_text(EOutOfLine(64, 128, None), Bytes::make(0, b'\x00'), 1, 8),
    "Parse error: lance: an out-of-line bit-packed block of 128 bits for values of 64",
  )
}

///|
test "a run-length block of no frame, of values past it, or of lengths the bytes do not count, is refused" {
  @test.assert_eq(
    block_text(
      ERle(EFlat(8, None), EFlat(8, None)),
      Bytes::make(7, b'\x00'),
      1,
      0,
    ),
    "Parse error: lance: a run-length block of 7 bytes",
  )
  let past = word64(100L)
  @test.assert_eq(
    block_text(ERle(EFlat(8, None), EFlat(8, None)), past, 1, 0),
    "Parse error: lance: a run-length block whose values run past its bytes",
  )
  let frame : Array[Int32] = []
  for unit in word64(1L) {
    frame.push(unit.to_int())
  }
  frame.push(10)
  frame.push(2)
  @test.assert_eq(
    block_text(ERle(EFlat(8, None), ERefused("x")), bytes_of(frame), 2, 0),
    "Unsupported: lance: a run-length block whose run lengths are x, a spelling whose count the bytes do not tell",
  )
  match
    decode_block(ERle(EFlat(8, None), EFlat(8, None)), bytes_of(frame), 2, 0) {
    BFixed(8, bytes) => {
      @test.assert_eq(bytes.length(), 2)
      @test.assert_eq(bytes[0].to_int(), 10)
      @test.assert_eq(bytes[1].to_int(), 10)
    }
    _ => fail("a run-length block read as another shape")
  }
}

///|
test "a run-length block of variable values, of too many runs, of a huge run or of too few runs is refused" {
  @test.assert_eq(
    block_text(
      EGeneral(Lz4, ERle(EFlat(8, None), EFlat(8, None))),
      bytes_of([4, 0, 0, 0]),
      0,
      0,
    ),
    "Parse error: lance: an LZ4 buffer that does not decompress",
  )
  // A general compression's count is its inner encoding's: a 32-bit flat
  // block of four bytes holds one value.
  let plain = bytes_of([1, 2, 3, 4])
  let compressed = @lz4.compress_block(plain.exact_view())
  let framed : Array[Int32] = [4, 0, 0, 0]
  for i = 0; i < compressed.length(); i = i + 1 {
    framed.push(compressed[i].to_int())
  }
  match infer_count(EGeneral(Lz4, EFlat(32, None)), bytes_of(framed)) {
    Some(count) => @test.assert_eq(count, 1)
    None => fail("a general flat block named no count")
  }
  match infer_count(EFlat(4, None), Bytes::make(1, b'\x00')) {
    Some(_) => fail("a four-bit flat block named a count")
    None => ()
  }
  @test.assert_eq(
    page_count_text(() => {
      ignore(
        rle_expand(
          BVar(Bytes::make(0, b'\x00'), [0L]),
          BFixed(8, Bytes::make(0, b'\x00')),
          1,
        ),
      )
    }),
    "Unsupported: lance: a run-length block of variable-width values",
  )
  @test.assert_eq(
    page_count_text(() => {
      ignore(
        rle_expand(
          BFixed(8, Bytes::make(0, b'\x00')),
          BVar(Bytes::make(0, b'\x00'), [0L]),
          1,
        ),
      )
    }),
    "Parse error: lance: a run-length block whose run lengths are variable-width",
  )
  @test.assert_eq(
    page_count_text(() => {
      ignore(
        rle_expand(
          BFixed(8, Bytes::make(1, b'\x00')),
          BFixed(72, Bytes::make(9, b'\x00')),
          1,
        ),
      )
    }),
    "Unsupported: lance: a run-length block of 8-bit values in 72-bit runs",
  )
  @test.assert_eq(
    page_count_text(() => {
      ignore(
        rle_expand(
          BFixed(8, Bytes::make(1, b'\x00')),
          BFixed(8, Bytes::make(2, b'\x00')),
          2,
        ),
      )
    }),
    "Parse error: lance: a run-length block with fewer values than runs",
  )
  @test.assert_eq(
    page_count_text(() => {
      ignore(
        rle_expand(
          BFixed(8, Bytes::make(1, b'\x00')),
          BFixed(64, word64(2147483648L)),
          0,
        ),
      )
    }),
    "Parse error: lance: a run of 2147483648 values",
  )
  @test.assert_eq(
    page_count_text(() => {
      ignore(
        rle_expand(
          BFixed(8, Bytes::make(1, b'\x00')),
          BFixed(8, Bytes::makei(1, _ => b'\x01')),
          2,
        ),
      )
    }),
    "Parse error: lance: a run-length block whose runs cover 1 of 2 values",
  )
}

///|
/// The text a block function raises over a closure.
fn page_count_text(make : () -> Unit raise @types.DataError) -> String {
  let outcome : Result[Unit, @types.DataError] = Ok(make()) catch {
    e => Err(e)
  }
  match outcome {
    Ok(_) => "read"
    Err(error) => error.message()
  }
}

///|
test "a fixed cell table must fit its bytes and its signed 64 bits" {
  @test.assert_eq(
    page_count_text(() => {
      ignore(fixed_cells(Bytes::make(0, b'\x00'), 8, 1, "x"))
    }),
    "Parse error: lance: x: 0 bytes for 1 values of 8 bits",
  )
  let too_wide = bytes_of([0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF])
  @test.assert_eq(
    page_count_text(() => ignore(fixed_cells(too_wide, 64, 1, "x"))),
    "Parse error: lance: x: an offset of 18446744073709551615",
  )
  @test.assert_eq(fixed_cells(bytes_of([1, 0]), 16, 1, "x")[0], 1L)
}

///|
test "a variable table refuses an offset below its predecessor or past its bytes" {
  @test.assert_eq(
    page_count_text(() => {
      ignore(variable_of(Bytes::make(2, b'\x00'), [0L, 5L], "x"))
    }),
    "Parse error: lance: x: an offset 5 below the one before it, or past the buffer's 2 bytes",
  )
  let block = variable_of(
    Bytes::makei(4, i => if i < 2 { b'a' } else { b'b' }),
    [2L, 3L, 4L],
    "x",
  )
  match block {
    BVar(data, offsets) => {
      @test.assert_eq(data.length(), 2)
      @test.assert_eq(offsets[0], 0L)
      @test.assert_eq(offsets[2], 2L)
    }
    _ => fail("a variable table read as fixed width")
  }
}
