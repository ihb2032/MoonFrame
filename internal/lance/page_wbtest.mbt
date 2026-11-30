// Whitebox tests over a page's values: the chunk encodings, the level
// streams, the fixed-size list and the value builder at their edges.

///|
/// The text a page function refuses with.
fn page_text(make : () -> Unit raise @types.DataError) -> String {
  let outcome : Result[Unit, @types.DataError] = Ok(make()) catch {
    e => Err(e)
  }
  match outcome {
    Ok(_) => "read"
    Err(error) => error.message()
  }
}

///|
/// A page whose layout message is `encoding`.
fn page_with(
  url : String,
  encoding : Bytes,
  rows : Int64,
) -> PageDef raise @types.DataError {
  PageDef::{
    rows,
    first_row: 0L,
    buffers: [],
    encoding: PbMsg::parse(encoding, 0),
    url,
  }
}

///|
test "values say whether they are fixed or variable width" {
  match vals_of(BVar(Bytes::make(0, b'\x00'), [0L])) {
    VVar(_, _) => ()
    _ => fail("a variable block read as fixed width")
  }
  match vals_of(BFixed(8, Bytes::make(0, b'\x00'))) {
    VFixed(8, _) => ()
    _ => fail("a fixed block read as variable width")
  }
}

///|
test "a chunk under a general compression, or a run-length chunk of another shape, is refused" {
  @test.assert_eq(
    page_text(() => {
      ignore(decode_chunk(EGeneral(Lz4, EConstant(None)), [], 1, 1))
    }),
    "Parse error: lance: a chunk under a general compression with no buffer",
  )
  @test.assert_eq(
    page_text(() => {
      ignore(
        decode_chunk(
          ERle(EConstant(None), EConstant(None)),
          [Bytes::make(2, b'\x00')],
          1,
          1,
        ),
      )
    }),
    "Parse error: lance: a run-length chunk with 1 buffers",
  )
  @test.assert_eq(
    page_text(() => {
      ignore(
        decode_chunk(
          ERle(EConstant(None), ERefused("x")),
          [Bytes::make(2, b'\x00'), Bytes::make(2, b'\x00')],
          1,
          1,
        ),
      )
    }),
    "Unsupported: lance: a run-length chunk whose run lengths are x, a spelling whose count the bytes do not tell",
  )
}

///|
test "a byte-stream-split chunk of another shape is refused" {
  @test.assert_eq(
    page_text(() => ignore(decode_chunk(EBss(EFlat(8, None)), [], 1, 1))),
    "Parse error: lance: a byte-stream-split chunk with 0 buffers",
  )
  @test.assert_eq(
    page_text(() => {
      ignore(
        decode_chunk(
          EBss(EFsst(Bytes::make(0, b'\x00'), EConstant(None))),
          [Bytes::make(2, b'\x00')],
          1,
          1,
        ),
      )
    }),
    "Unsupported: lance: a byte-stream split of fsst values",
  )
  @test.assert_eq(
    page_text(() => {
      ignore(
        decode_chunk(EBss(EFlat(3, None)), [Bytes::make(2, b'\x00')], 1, 1),
      )
    }),
    "Parse error: lance: a byte-stream-split chunk of 1 values of 1 bytes",
  )
  // 268,435,456 values of 32 bytes are 2^36 bits: past a block's length
  // even though the product wraps 32 bits to zero.
  @test.assert_eq(
    page_text(() => {
      ignore(
        decode_chunk(
          EBss(EFlat(8, None)),
          [Bytes::make(1, b'\x00')],
          268435456,
          32,
        ),
      )
    }),
    "Parse error: lance: a byte-stream-split chunk of 268435456 values of 32 bytes, past the 2^31 bits of a block",
  )
}

///|
/// One little-endian 32-bit value.
fn u32(value : Int32) -> Bytes {
  bytes_of([
    value & 0xFF,
    (value >> 8) & 0xFF,
    (value >> 16) & 0xFF,
    (value >> 24) & 0xFF,
  ])
}

///|
test "a variable-width chunk of another shape is refused" {
  @test.assert_eq(
    page_text(() => {
      ignore(decode_chunk(EVariable(EFlat(32, None), None), [], 1, 0))
    }),
    "Parse error: lance: a variable-width chunk with 0 buffers",
  )
  @test.assert_eq(
    page_text(() => {
      ignore(
        decode_chunk(
          EVariable(EFlat(24, None), None),
          [Bytes::make(8, b'\x00')],
          1,
          0,
        ),
      )
    }),
    "Unsupported: lance: a variable-width chunk of 24-bit offsets",
  )
  @test.assert_eq(
    page_text(() => {
      ignore(
        decode_chunk(
          EVariable(EConstant(None), None),
          [Bytes::make(8, b'\x00')],
          1,
          0,
        ),
      )
    }),
    "Unsupported: lance: a variable-width chunk whose offsets are constant",
  )
  @test.assert_eq(
    page_text(() => {
      ignore(
        decode_chunk(
          EVariable(EFlat(32, None), None),
          [Bytes::make(4, b'\x00')],
          1,
          0,
        ),
      )
    }),
    "Parse error: lance: a variable-width chunk of 4 bytes, shorter than its offsets",
  )
  let inside = u32(4)
  let eight = u32(8)
  let table : Array[Int32] = []
  for i = 0; i < 4; i = i + 1 {
    table.push(inside[i].to_int())
  }
  for i = 0; i < 4; i = i + 1 {
    table.push(eight[i].to_int())
  }
  let bytes = bytes_of(table)
  @test.assert_eq(
    page_text(() => {
      ignore(decode_chunk(EVariable(EFlat(32, None), None), [bytes], 1, 0))
    }),
    "Parse error: lance: a variable-width chunk whose values start inside its offsets",
  )
}

///|
test "a variable-width chunk reads its offsets and values" {
  let table : Array[Int32] = []
  let start = u32(8)
  let end = u32(10)
  for i = 0; i < 4; i = i + 1 {
    table.push(start[i].to_int())
  }
  for i = 0; i < 4; i = i + 1 {
    table.push(end[i].to_int())
  }
  table.push(97)
  table.push(98)
  let block = decode_chunk(
    EVariable(EFlat(32, None), None),
    [bytes_of(table)],
    1,
    0,
  )
  match block {
    BVar(data, offsets) => {
      @test.assert_eq(data.length(), 2)
      @test.assert_eq(offsets[0], 0L)
      @test.assert_eq(offsets[1], 2L)
    }
    _ => fail("a variable-width chunk read as fixed width")
  }
}

///|
/// A 2,312-byte fsst table of one symbol `symbol`.
fn fsst_table(symbol : Byte, length : Byte, switch_on : Bool) -> Bytes {
  let units : Array[Int32] = []
  let header = (0x46535354UL << 32) |
    (if switch_on { 0x1000000UL } else { 0UL }) |
    1UL
  for i = 0; i < 8; i = i + 1 {
    units.push(((header >> (i * 8)) & 0xFFUL).to_int())
  }
  for i = 0; i < 8; i = i + 1 {
    units.push(symbol.to_int())
  }
  units.push(length.to_int())
  while units.length() < 2312 {
    units.push(0)
  }
  bytes_of(units)
}

///|
test "an fsst chunk of another shape is refused" {
  @test.assert_eq(
    page_text(() => {
      ignore(
        decode_chunk(EFsst(Bytes::make(0, b'\x00'), EConstant(None)), [], 1, 0),
      )
    }),
    "Parse error: lance: an fsst chunk with 0 buffers",
  )
  let fixed = EFlat(8, None)
  @test.assert_eq(
    page_text(() => {
      ignore(
        decode_chunk(
          EFsst(Bytes::make(0, b'\x00'), fixed),
          [Bytes::make(2, b'\x00')],
          1,
          1,
        ),
      )
    }),
    "Parse error: lance: an fsst encoding of fixed-width values",
  )
}

///|
test "an fsst chunk expands its codes" {
  let table = fsst_table(b'A', 1, true)
  // One value of one code 0, under a variable-width chunk of one value.
  let table_units : Array[Int32] = []
  let start = u32(8)
  let end = u32(9)
  for i = 0; i < 4; i = i + 1 {
    table_units.push(start[i].to_int())
  }
  for i = 0; i < 4; i = i + 1 {
    table_units.push(end[i].to_int())
  }
  table_units.push(0)
  let block = decode_chunk(
    EFsst(table, EVariable(EFlat(32, None), None)),
    [bytes_of(table_units)],
    1,
    0,
  )
  match block {
    BVar(data, offsets) => {
      @test.assert_eq(data.length(), 1)
      @test.assert_eq(data[0].to_int(), 65)
      @test.assert_eq(offsets[1], 1L)
    }
    _ => fail("an fsst chunk read as fixed width")
  }
}

///|
test "an fsst table without its size, its mark, or a symbol is refused" {
  @test.assert_eq(
    page_text(() => {
      ignore(
        fsst_expand(Bytes::make(0, b'\x00'), Bytes::make(0, b'\x00'), [0L]),
      )
    }),
    "Parse error: lance: an fsst symbol table of 0 bytes",
  )
  let unmarked = Bytes::make(2312, b'\x00')
  @test.assert_eq(
    page_text(() => ignore(fsst_expand(unmarked, Bytes::make(0, b'\x00'), [0L]))),
    "Parse error: lance: an fsst symbol table without its mark",
  )
  let off = fsst_table(b'A', 1, false)
  match fsst_expand(off, Bytes::make(2, b'\x00'), [0L, 2L]) {
    BVar(data, _) => @test.assert_eq(data.length(), 2)
    _ => fail("a switched-off table expanded its values")
  }
  let no_symbol = fsst_table(b'A', 1, true)
  // The table's count is one; ask for the switched-on table with no symbol
  // by zeroing its low byte.
  let units : Array[Int32] = []
  for i = 0; i < 2312; i = i + 1 {
    units.push(no_symbol[i].to_int())
  }
  units[0] = 0
  let zeroed = bytes_of(units)
  @test.assert_eq(
    page_text(() => ignore(fsst_expand(zeroed, Bytes::make(0, b'\x00'), [0L]))),
    "Parse error: lance: an fsst symbol table switched on with no symbol",
  )
  let short_symbol = fsst_table(b'A', 0, true)
  @test.assert_eq(
    page_text(() => {
      ignore(fsst_expand(short_symbol, Bytes::make(0, b'\x00'), [0L]))
    }),
    "Parse error: lance: an fsst symbol of 0 bytes",
  )
}

///|
test "an fsst code past the table, or an escape without its literal, is refused" {
  let table = fsst_table(b'A', 1, true)
  @test.assert_eq(
    page_text(() => {
      ignore(fsst_expand(table, Bytes::makei(1, _ => b'\x05'), [0L, 1L]))
    }),
    "Parse error: lance: an fsst code 5 past the symbol table",
  )
  @test.assert_eq(
    page_text(() => {
      ignore(fsst_expand(table, Bytes::makei(1, _ => b'\xFF'), [0L, 1L]))
    }),
    "Parse error: lance: an fsst escape whose literal lies outside its value",
  )
  match
    fsst_expand(
      table,
      Bytes::makei(2, i => if i == 0 { b'\xFF' } else { b'B' }),
      [0L, 2L],
    ) {
    BVar(data, _) => @test.assert_eq(data[0].to_int(), 66)
    _ => fail("an escape read as another shape")
  }
}

///|
test "a page's layout is the one type name this reader reads" {
  let encoding = bytes_of([0x0A, 0x00])
  let wrong = page_with("x", encoding, 0L)
  @test.assert_eq(
    page_text(() => ignore(layout_message(wrong))),
    "Unsupported: lance: a page of the type \"x\"",
  )
  let blob = page_with(
    "/lance.encodings21.PageLayout",
    bytes_of([0x22, 0x00]),
    0L,
  )
  @test.assert_eq(
    page_text(() => ignore(layout_message(blob))),
    "Unsupported: lance: a page of blob values",
  )
  let two = page_with(
    "/lance.encodings21.PageLayout",
    bytes_of([0x0A, 0x00, 0x12, 0x00]),
    0L,
  )
  @test.assert_eq(
    page_text(() => ignore(layout_message(two))),
    "Parse error: lance: a page naming two layouts",
  )
  let none = page_with("/lance.encodings21.PageLayout", bytes_of([]), 0L)
  @test.assert_eq(
    page_text(() => ignore(layout_message(none))),
    "Parse error: lance: a page naming no layout",
  )
}

///|
test "a page past the item budget, or naming no layout, is refused" {
  let over = page_with(
    "/lance.encodings21.PageLayout",
    bytes_of([0x0A, 0x00]),
    8388609L,
  )
  @test.assert_eq(
    page_text(() => ignore(decode_page(over, LInt(4, true), 0, 0))),
    "Parse error: lance: the page at row 0: 8388609 rows of 0 items, past the reader's budget of 8388608",
  )
  let none = page_with("/lance.encodings21.PageLayout", bytes_of([]), 0L)
  @test.assert_eq(
    page_text(() => ignore(decode_page(none, LInt(4, true), 0, 0))),
    "Parse error: lance: a page naming no layout",
  )
}

///|
test "a fixed-size list's buffers are its validity bitmap and its values" {
  let constant = EConstant(Some(Bytes::makei(8, _ => b'\x00')))
  @test.assert_eq(
    page_text(() => ignore(decode_fsl(EFlat(8, None), [], 1, LInt(4, true)))),
    "Unsupported: lance: flat where a fixed-size list was due",
  )
  @test.assert_eq(
    page_text(() => {
      ignore(decode_fsl(EFsl(0, false, constant), [], 1, LInt(4, true)))
    }),
    "Parse error: lance: a fixed-size list of 0 items times 1 values",
  )
  @test.assert_eq(
    page_text(() => ignore(decode_fsl(EFsl(2, false, constant), [], 1, LText))),
    "Parse error: lance: a fixed-size list of 2 items times 1 values",
  )
  @test.assert_eq(
    page_text(() => {
      ignore(
        decode_fsl(
          EFsl(2, true, constant),
          [Bytes::make(0, b'\x00')],
          1,
          LInt(4, true),
        ),
      )
    }),
    "Parse error: lance: a fixed-size list with 1 buffers, or a validity bitmap shorter than its items",
  )
  @test.assert_eq(
    page_text(() => {
      ignore(decode_fsl(EFsl(2, false, constant), [], 1, LInt(4, true)))
    }),
    "Parse error: lance: a fixed-size list with no buffer",
  )
}

///|
test "a fixed-width block of another width, or of too few bytes, is refused" {
  @test.assert_eq(
    page_text(() => {
      ignore(fixed_bytes(BFixed(8, Bytes::make(0, b'\x00')), 8, 1, "x"))
    }),
    "Parse error: lance: x: 0 bytes for 1 values",
  )
  @test.assert_eq(
    page_text(() => {
      ignore(fixed_bytes(BFixed(4, Bytes::make(1, b'\x00')), 8, 1, "x"))
    }),
    "Parse error: lance: x: a block of 4-bit values where the type spells 8",
  )
  @test.assert_eq(
    page_text(() => {
      ignore(fixed_bytes(BVar(Bytes::make(0, b'\x00'), [0L]), 8, 1, "x"))
    }),
    "Unsupported: lance: x of variable-width items",
  )
  let bits = Bytes::makei(2, i => if i == 0 { b'\x01' } else { b'\x00' })
  @test.assert_eq(fixed_bytes(BFixed(8, bits), 1, 2, "x").length(), 2)
  @test.assert_eq(
    page_text(() => {
      ignore(fixed_bytes(BFixed(8, Bytes::makei(1, _ => b'\x02')), 1, 1, "x"))
    }),
    "Parse error: lance: x: a boolean byte of 2",
  )
}

///|
test "a boolean block of bits or bytes, and its refusals" {
  let bits = Bytes::makei(1, _ => b'\x01')
  @test.assert_eq(bool_bytes(BFixed(1, bits), 0, 1, "x")[0].to_int(), 1)
  @test.assert_eq(
    page_text(() => ignore(bool_bytes(BFixed(1, bits), 8, 1, "x"))),
    "Parse error: lance: x: 1 bytes for 1 values",
  )
  let bytes = Bytes::makei(2, i => if i == 0 { b'\x01' } else { b'\x00' })
  @test.assert_eq(bool_bytes(BFixed(8, bytes), 0, 2, "x").length(), 2)
  @test.assert_eq(
    page_text(() => ignore(bool_bytes(BFixed(8, bytes), 1, 2, "x"))),
    "Parse error: lance: x: 2 bytes for 2 values",
  )
  @test.assert_eq(
    page_text(() => {
      ignore(bool_bytes(BFixed(8, Bytes::makei(1, _ => b'\x02')), 0, 1, "x"))
    }),
    "Parse error: lance: x: a boolean byte of 2",
  )
  @test.assert_eq(
    page_text(() => ignore(bool_bytes(BFixed(4, bits), 0, 1, "x"))),
    "Parse error: lance: x: a block of 4-bit values for booleans",
  )
  @test.assert_eq(
    page_text(() => {
      ignore(bool_bytes(BVar(Bytes::make(0, b'\x00'), [0L]), 0, 1, "x"))
    }),
    "Unsupported: lance: x of variable-width values",
  )
  @test.assert_eq(
    Block::BVar(Bytes::make(0, b'\x00'), [0L]).bytes().length(),
    0,
  )
}

///|
test "a page's layers are one to six, at most the depth budget, and a level stream is 16-bit" {
  let two = PbMsg::parse(bytes_of([0x08, 0x02]), 0)
  @test.assert_eq(layers_of(two, 1), [2])
  let zero = PbMsg::parse(bytes_of([0x08, 0x00]), 0)
  @test.assert_eq(
    page_text(() => ignore(layers_of(zero, 1))),
    "Parse error: lance: a repetition and definition layer of 0",
  )
  let seven = PbMsg::parse(bytes_of([0x08, 0x07]), 0)
  @test.assert_eq(
    page_text(() => ignore(layers_of(seven, 1))),
    "Parse error: lance: a repetition and definition layer of 7",
  )
  @test.assert_eq(
    page_text(() => {
      ignore(levels_of_block(EFlat(8, None), Bytes::make(1, b'\x00'), 1, "x"))
    }),
    "Unsupported: lance: x: a level stream of 8-bit values",
  )
  let bits32 = u32(32)
  let start = u32(16)
  let zero = u32(0)
  let one = u32(1)
  let var_units : Array[Int32] = []
  for i = 0; i < 4; i = i + 1 {
    var_units.push(bits32[i].to_int())
  }
  for i = 0; i < 4; i = i + 1 {
    var_units.push(start[i].to_int())
  }
  for i = 0; i < 4; i = i + 1 {
    var_units.push(zero[i].to_int())
  }
  for i = 0; i < 4; i = i + 1 {
    var_units.push(one[i].to_int())
  }
  var_units.push(97)
  @test.assert_eq(
    page_text(() => {
      ignore(
        levels_of_block(
          EVariable(EFlat(32, None), None),
          bytes_of(var_units),
          1,
          "x",
        ),
      )
    }),
    "Unsupported: lance: x: a level stream of variable width",
  )
  @test.assert_eq(
    page_text(() => {
      ignore(levels_of_block(EFlat(16, None), bytes_of([1, 0]), 1, "x"))
    }),
    "read",
  )
}

///|
test "a fixed-size list of variable-width items has no builder" {
  @test.assert_eq(
    page_text(() => ignore(builder_for(LText, 2))),
    "Unsupported: lance: a fixed-size list of variable-width items",
  )
}

///|
test "a builder refuses fixed-width values out of another shape" {
  let builder = builder_for(LInt(4, true), 0)
  @test.assert_eq(
    page_text(() => ignore(builder.push_fixed(Bytes::make(1, b'\x00'), 0, 1, 4))),
    "Parse error: lance: a page mixing fixed-width and variable-width values",
  )
  let builder = builder_for(LInt(4, true), 0)
  builder.push_span(Bytes::makei(1, _ => b'a'), 0, 1)
  @test.assert_eq(
    page_text(() => ignore(builder.push_fixed(Bytes::make(4, b'\x00'), 0, 1, 4))),
    "Parse error: lance: a page mixing fixed-width and variable-width values",
  )
  let builder = builder_for(LInt(4, true), 0)
  builder.push_span(Bytes::makei(1, _ => b'a'), 0, 1)
  @test.assert_eq(
    page_text(() => ignore(builder.push_nulls(1))),
    "Parse error: lance: a page mixing fixed-width and variable-width values",
  )
  let builder = builder_for(LInt(4, true), 0)
  builder.push_fixed(Bytes::make(4, b'\x00'), 0, 1, 4)
  @test.assert_eq(
    page_text(() => ignore(builder.push_span(Bytes::make(1, b'\x00'), 0, 1))),
    "Parse error: lance: a page mixing variable-width and fixed-width values",
  )
  let builder = builder_for(LText, 0)
  @test.assert_eq(
    page_text(() => ignore(builder.push_span(Bytes::make(1, b'\x00'), 0, 2))),
    "Parse error: lance: a page mixing variable-width and fixed-width values",
  )
  let builder = builder_for(LInt(4, true), 2)
  builder.push_fixed(Bytes::make(4, b'\x00'), 0, 1, 4)
  @test.assert_eq(
    page_text(() => {
      ignore(builder.push_list(Bytes::make(8, b'\x00'), 0, None, 0))
    }),
    "Parse error: lance: a page mixing a fixed-size list and other values",
  )
}

///|
test "a builder's slots must be the page's" {
  let builder = builder_for(LInt(4, true), 0)
  builder.push_fixed(Bytes::make(4, b'\x00'), 0, 1, 4)
  @test.assert_eq(
    page_text(() => ignore(builder.finish(2))),
    "Parse error: lance: a page whose values hold 1 slots for 2 items",
  )
}

///|
test "a fixed-size list page's validity is one bitmap or none, and ends where its items do" {
  let builder = builder_for(LInt(4, true), 2)
  builder.push_list(Bytes::make(8, b'\x00'), 0, Some([true, true]), 0)
  @test.assert_eq(
    page_text(() => {
      ignore(builder.push_list(Bytes::make(8, b'\x00'), 0, None, 0))
    }),
    "Parse error: lance: a fixed-size list page where some lists carry a validity bitmap",
  )
  let builder = builder_for(LInt(4, true), 2)
  @test.assert_eq(
    page_text(() => {
      ignore(builder.push_list(Bytes::make(8, b'\x00'), 0, Some([true]), 0))
    }),
    "Parse error: lance: a fixed-size list whose validity bitmap ends early",
  )
}

///|
test "a value block of another width, or of fewer values, is refused" {
  let builder = builder_for(LBool, 0)
  builder.push_span(Bytes::make(1, b'\x00'), 0, 1)
  @test.assert_eq(
    page_text(() => {
      ignore(builder.push_block(BFixed(1, Bytes::makei(1, _ => b'\x00')), 0, 1))
    }),
    "Parse error: lance: a page mixing fixed-width and variable-width values",
  )
  let builder = builder_for(LInt(4, true), 0)
  @test.assert_eq(
    page_text(() => {
      ignore(builder.push_block(BFixed(8, Bytes::make(4, b'\x00')), 0, 1))
    }),
    "Parse error: lance: a value block of 8 bits where the type spells 32",
  )
  let builder = builder_for(LText, 0)
  @test.assert_eq(
    page_text(() => {
      ignore(builder.push_block(BVar(Bytes::make(0, b'\x00'), [0L]), 0, 1))
    }),
    "Parse error: lance: a value block with fewer values than the page needs",
  )
}

///|
test "a dictionary's values must be the column's shape" {
  let builder = builder_for(LInt(4, true), 2)
  @test.assert_eq(
    page_text(() => {
      ignore(builder.push_fsl(VFixed(32, Bytes::make(8, b'\x00')), 0, 1))
    }),
    "Parse error: lance: a dictionary of a shape other than its column's",
  )
  @test.assert_eq(
    page_text(() => {
      ignore(
        builder.push_fsl(VFsl(3, 32, Bytes::make(12, b'\x00'), None), 0, 1),
      )
    }),
    "Parse error: lance: a dictionary of a shape other than its column's",
  )
}
