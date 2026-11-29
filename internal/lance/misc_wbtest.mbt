// Whitebox tests for the guards and shapes the per-file suites leave: the
// page budgets, the last encoding names, the schema dtypes of temporal
// types, and the protobuf budgets.

///|
/// The text a guarded call refuses with.
fn guard_text(make : () -> Unit raise @types.DataError) -> String {
  let outcome : Result[Unit, @types.DataError] = Ok(make()) catch {
    e => Err(e)
  }
  match outcome {
    Ok(_) => "read"
    Err(error) => error.message()
  }
}

///|
test "a guard past the reader's byte and page budgets is refused" {
  @test.assert_eq(
    guard_text(() => ignore(check_fsst_room(268435456, 1))),
    "Parse error: lance: an fsst stream expanding past 268435456 bytes",
  )
  @test.assert_eq(
    guard_text(() => ignore(check_page_count(1048577, "d"))),
    "Parse error: lance: the data file \"d\": more than 1048576 pages in one column",
  )
  check_page_count(1048576, "d")
}

///|
test "a chunk under a general compression is inflated and its inner encoding decoded" {
  let plain = Bytes::makei(1, _ => b'\x2A')
  let frame = @zstd.compress(plain.exact_view())
  match decode_chunk(EGeneral(Zstd, EFlat(8, None)), [frame], 1, 1) {
    BFixed(8, bytes) => @test.assert_eq(bytes[0].to_int(), 42)
    _ => fail("a general flat chunk read as another shape")
  }
}

///|
test "a byte-stream split whose inner block is not whole bytes is refused" {
  @test.assert_eq(
    guard_text(() => {
      ignore(
        decode_chunk(EBss(EFlat(1, None)), [Bytes::make(1, b'\x00')], 1, 1),
      )
    }),
    "Parse error: lance: a byte-stream-split chunk shorter than its values",
  )
}

///|
test "a chunk of a flat, a fixed-size list or a refused encoding is refused" {
  @test.assert_eq(
    guard_text(() => ignore(decode_chunk(EFlat(8, None), [], 1, 1))),
    "Parse error: lance: a flat chunk with 0 buffers",
  )
  @test.assert_eq(
    guard_text(() => {
      ignore(decode_chunk(EFsl(2, false, EConstant(None)), [], 1, 1))
    }),
    "Unsupported: lance: a fixed-size list nested in another fixed-size list",
  )
  @test.assert_eq(
    guard_text(() => {
      ignore(decode_chunk(ERefused("a dictionary compression"), [], 1, 1))
    }),
    "Unsupported: lance: a dictionary compression, which this reader does not decode",
  )
}

///|
test "an encoding's bits are its own or its inner encoding's" {
  @test.assert_eq(bits_of_enc(EFlat(8, None)), Some(8))
  @test.assert_eq(bits_of_enc(EInlineBitpack(4, None)), Some(4))
  @test.assert_eq(bits_of_enc(EOutOfLine(16, 8, None)), Some(16))
  @test.assert_eq(bits_of_enc(EGeneral(Lz4, EFlat(32, None))), Some(32))
  @test.assert_eq(
    bits_of_enc(EFsst(Bytes::make(0, b'\x00'), EFlat(8, None))),
    None,
  )
}

///|
test "a boolean block of bytes shorter than its values is refused" {
  @test.assert_eq(
    guard_text(() => {
      ignore(fixed_bytes(BFixed(8, Bytes::make(0, b'\x00')), 1, 1, "x"))
    }),
    "Parse error: lance: x: 0 bytes for 1 values",
  )
}

///|
test "a page of more layers than the depth budget is refused" {
  let units : Array[Int32] = [0x0A, 49]
  for i = 0; i < 49; i = i + 1 {
    units.push(2)
  }
  let layout = PbMsg::parse(bytes_of(units), 0)
  @test.assert_eq(
    guard_text(() => ignore(layers_of(layout, 1))),
    "Parse error: lance: a page of more than 48 layers",
  )
}

///|
test "a page of the full zip layout is dispatched to its decoder" {
  let encoding = bytes_of([0x1A, 0x00])
  let page = PageDef::{
    rows: 0L,
    first_row: 0L,
    buffers: [],
    encoding: PbMsg::parse(encoding, 0),
    url: "/lance.encodings21.PageLayout",
  }
  let outcome : Result[LeafPage, @types.DataError] = Ok(
    decode_page(page, LInt(4, true), 0, 0),
  ) catch {
    e => Err(e)
  }
  match outcome {
    Ok(_) => fail("an empty full zip page read")
    Err(_) => ()
  }
}

///|
test "the schema dtypes a temporal type and a refused type spell" {
  @test.assert_eq(
    dtype_of_type(LTimestamp(Seconds), "c"),
    @types.DataType::Timestamp,
  )
  @test.assert_eq(
    dtype_of_type(LDuration(Seconds), "c"),
    @types.DataType::Duration,
  )
  @test.assert_eq(
    guard_text(() => ignore(dtype_of_type(LRefused("a blob column"), "c"))),
    "Unsupported: lance: column \"c\": a blob column",
  )
  @test.assert_eq(reason_of(LBool), "type this reader does not carry")
  @test.assert_eq(
    reason_of(LList(0, LInt(4, true))),
    "list of a type this reader does not carry",
  )
  @test.assert_eq(reason_of(LStruct), "struct the schema spells no field for")
  @test.assert_eq(reason_of(LMap), "map the schema spells no field for")
  @test.assert_eq(
    reason_of(LDict(4, LInt(4, true))),
    "dictionary the schema spells no field for",
  )
}

///|
/// The protobuf varint of `value`, as code units.
fn units_varint(value : UInt64) -> Array[Int32] {
  let out : Array[Int32] = []
  let mut left = value
  let mut more = true
  while more {
    let byte = (left & 0x7FUL).to_int()
    left = left >> 7
    if left == 0UL {
      out.push(byte)
      more = false
    } else {
      out.push(byte | 0x80)
    }
  }
  out
}

///|
test "a protobuf field of more packed values than the budget is refused" {
  // Two length-delimited fields of zero bytes, their values one zero byte
  // each: 1,048,577 of them together.
  let units : Array[Int32] = [0x12]
  let first = 600000
  let second = 448577
  for unit in units_varint(first.to_uint64()) {
    units.push(unit)
  }
  for i = 0; i < first; i = i + 1 {
    units.push(0)
  }
  units.push(0x12)
  for unit in units_varint(second.to_uint64()) {
    units.push(unit)
  }
  for i = 0; i < second; i = i + 1 {
    units.push(0)
  }
  let message = PbMsg::parse(bytes_of(units), 0)
  let outcome : Result[Array[UInt64], @types.DataError] = Ok(message.varints(2)) catch {
    e => Err(e)
  }
  match outcome {
    Ok(_) => fail("a packed field past the budget answered")
    Err(error) =>
      @test.assert_eq(
        error.message(),
        "Parse error: lance: a protobuf field 2 with more than 1048576 values",
      )
  }
}

///|
test "a varint the buffer ends inside is refused" {
  let outcome : Result[PbMsg, @types.DataError] = Ok(
    PbMsg::parse(bytes_of([0x08, 0x80, 0x80]), 0),
  ) catch {
    e => Err(e)
  }
  match outcome {
    Ok(_) => fail("a truncated varint answered")
    Err(error) =>
      @test.assert_eq(
        error.message(),
        "Parse error: lance: a protobuf varint that ends before its last byte",
      )
  }
}

///|
test "the encoding names the reader counts past the ones it decodes" {
  @test.assert_eq(encoding_name(2), "variable")
  @test.assert_eq(encoding_name(3), "constant")
  @test.assert_eq(encoding_name(4), "out-of-line bitpacking")
  @test.assert_eq(encoding_name(5), "inline bitpacking")
  @test.assert_eq(encoding_name(6), "fsst")
  @test.assert_eq(encoding_name(7), "dictionary")
  @test.assert_eq(encoding_name(8), "run-length")
  @test.assert_eq(encoding_name(9), "byte stream split")
  @test.assert_eq(encoding_name(10), "general")
  @test.assert_eq(encoding_name(11), "fixed-size list")
}

///|
test "an fsst encoding with a symbol table and an inner encoding is read" {
  let table = fsst_table(b'A', 1, true)
  let inner = bytes_of([0x0A, 0x02, 0x08, 0x08])
  let body_units : Array[Int32] = [0x0A]
  for unit in units_varint(table.length().to_uint64()) {
    body_units.push(unit)
  }
  for i = 0; i < table.length(); i = i + 1 {
    body_units.push(table[i].to_int())
  }
  body_units.push(0x12)
  for unit in units_varint(inner.length().to_uint64()) {
    body_units.push(unit)
  }
  for i = 0; i < inner.length(); i = i + 1 {
    body_units.push(inner[i].to_int())
  }
  let body = bytes_of(body_units)
  let outer_units : Array[Int32] = [0x32]
  for unit in units_varint(body.length().to_uint64()) {
    outer_units.push(unit)
  }
  for i = 0; i < body.length(); i = i + 1 {
    outer_units.push(body[i].to_int())
  }
  match read_enc(Some(PbMsg::parse(bytes_of(outer_units), 0)), 0) {
    EFsst(held, inner_enc) => {
      @test.assert_eq(held.length(), 2312)
      match inner_enc {
        EFlat(bits, _) => @test.assert_eq(bits, 8)
        _ => fail("an fsst table's inner encoding read as another shape")
      }
    }
    _ => fail("an fsst encoding read as another shape")
  }
}

///|
test "the first encoding name and the two compressions' bad buffers" {
  @test.assert_eq(encoding_name(1), "flat")
  // A zstd frame's magic over junk.
  let marked = bytes_of([0x28, 0xB5, 0x2F, 0xFD, 0, 0, 0, 0, 9, 9])
  @test.assert_eq(
    inflate_text(Zstd, marked),
    "Parse error: lance: a zstd buffer that does not decompress",
  )
  let declared = word64(268435457L)
  @test.assert_eq(
    inflate_text(Zstd, declared),
    "Parse error: lance: a zstd buffer declaring 268435457 bytes",
  )
  @test.assert_eq(
    guard_text(() => ignore(inflate_opt(Some(Lz4), Bytes::make(1, b'\x00')))),
    "Parse error: lance: an LZ4 buffer of 1 bytes, shorter than its length",
  )
}

///|
test "a variable-width block's older and 64-bit headers are read" {
  let old32 = bytes_of([32, 1, 0, 0, 0, 9, 0, 0, 0])
  @test.assert_eq(
    block_text(EVariable(EFlat(32, None), None), old32, 1, 0),
    "Parse error: lance: a variable-width block whose 9 bytes of offsets do not end where its values start",
  )
  let old64 : Array[Int32] = [
    64, 1, 0, 0, 0, 0, 0, 0, 0, 17, 0, 0, 0, 0, 0, 0, 0,
  ]
  @test.assert_eq(
    block_text(EVariable(EFlat(64, None), None), bytes_of(old64), 1, 0),
    "Parse error: lance: a variable-width block whose 17 bytes of offsets do not end where its values start",
  )
  let new64 : Array[Int32] = [64, 0, 0, 0, 0, 0, 0, 0, 16, 0, 0, 0, 0, 0, 0, 0]
  @test.assert_eq(
    block_text(EVariable(EFlat(64, None), None), bytes_of(new64), 1, 0),
    "Parse error: lance: a variable-width block whose 16 bytes of offsets do not end where its values start",
  )
}

///|
test "a one-bit flat block's count is its bytes' bits" {
  match infer_count(EFlat(1, None), Bytes::make(1, b'\x00')) {
    Some(count) => @test.assert_eq(count, 8)
    None => fail("a one-bit flat block named no count")
  }
}

///|
test "a flat chunk under a general compression keeps its other buffers" {
  let plain = Bytes::makei(1, _ => b'\x2A')
  let zframe = @zstd.compress(plain.exact_view())
  match
    decode_chunk(
      EGeneral(Zstd, ERle(EFlat(8, None), EFlat(8, None))),
      [zframe, bytes_of([2])],
      2,
      1,
    ) {
    BFixed(8, bytes) => {
      @test.assert_eq(bytes.length(), 2)
      @test.assert_eq(bytes[0].to_int(), 42)
    }
    _ => fail("a general run-length chunk read as another shape")
  }
}

///|
test "a page of the constant layout decodes through the page entry" {
  let layout = mk_bytes([(6, 2, 0UL, Bytes::make(4, b'\x00'))])
  let encoding = mk_bytes([(2, 2, 0UL, layout)])
  let page = PageDef::{
    rows: 1L,
    first_row: 0L,
    buffers: [],
    encoding: PbMsg::parse(encoding, 0),
    url: "/lance.encodings21.PageLayout",
  }
  let decoded = decode_page(page, LInt(4, true), 0, 0)
  @test.assert_eq(decoded.def.length(), 1)
}
