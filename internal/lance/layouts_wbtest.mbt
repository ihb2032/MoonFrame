// Whitebox tests over the page layouts: the mini-block chunk frame, the
// constant page's value and levels, the full-zip control words, and the
// dictionary's indices.

///|
/// The text a layout function refuses with.
fn layout_text(make : () -> Unit raise @types.DataError) -> String {
  let outcome : Result[Unit, @types.DataError] = Ok(make()) catch {
    e => Err(e)
  }
  match outcome {
    Ok(_) => "read"
    Err(error) => error.message()
  }
}

///|
/// The encoding message of a flat encoding of `bits`.
fn flat_enc(bits : Int32) -> Bytes {
  bytes_of([0x0A, 0x02, 0x08, bits])
}

///|
/// A page of `buffers` and `rows` rows, its url unread by the layouts.
fn dl_page(
  buffers : Array[Bytes],
  rows : Int64,
) -> PageDef raise @types.DataError {
  PageDef::{
    rows,
    first_row: 0L,
    buffers,
    encoding: PbMsg::parse(Bytes::make(0, b'\x00'), 0),
    url: "/lance.encodings21.PageLayout",
  }
}

///|
test "a mini-block chunk too short for its count, its buffers' sizes or its buffers is refused" {
  @test.assert_eq(
    layout_text(() => {
      ignore(parse_chunk(Bytes::make(0, b'\x00'), 0, 0, false, false, 0, false))
    }),
    "Parse error: lance: a mini-block chunk of 0 bytes, shorter than its level count",
  )
  @test.assert_eq(
    layout_text(() => {
      ignore(parse_chunk(bytes_of([1, 0]), 0, 2, false, false, 0, false))
    }),
    "Parse error: lance: a mini-block chunk declaring 1 levels and holding no level buffer",
  )
  @test.assert_eq(
    layout_text(() => {
      ignore(parse_chunk(bytes_of([0, 0]), 0, 2, true, false, 0, false))
    }),
    "Parse error: lance: a mini-block chunk that ends before its repetition buffer's size",
  )
  @test.assert_eq(
    layout_text(() => {
      ignore(parse_chunk(bytes_of([0, 0]), 0, 2, false, true, 0, false))
    }),
    "Parse error: lance: a mini-block chunk that ends before its definition buffer's size",
  )
  @test.assert_eq(
    layout_text(() => {
      ignore(
        parse_chunk(
          bytes_of([0, 0, 10, 0, 0, 0, 0, 0]),
          0,
          8,
          true,
          false,
          0,
          false,
        ),
      )
    }),
    "Parse error: lance: a mini-block chunk whose repetition buffer runs past it",
  )
  let parts = parse_chunk(Bytes::make(8, b'\x00'), 0, 8, false, false, 0, false)
  @test.assert_eq(parts.declared, 0)
}

///|
/// A chunk whose header and buffers a level test names.
fn chunk_of(
  declared : Int32,
  rep : Bytes,
  def : Bytes,
  buffers : Array[Bytes],
) -> ChunkParts {
  { declared, rep, def, buffers, }
}

///|
test "a chunk's run-length levels are counted by their runs" {
  @test.assert_eq(
    layout_text(() => {
      ignore(
        chunk_levels(
          chunk_of(0, Bytes::make(0, b'\x00'), Bytes::make(0, b'\x00'), []),
          Some(ERle(EFlat(16, None), EFlat(8, None))),
          Bytes::make(0, b'\x00'),
          "x",
        ),
      )
    }),
    "Parse error: lance: x: a run-length buffer of 0 bytes",
  )
  let past : Array[Int32] = [100, 0, 0, 0, 0, 0, 0, 0]
  @test.assert_eq(
    layout_text(() => {
      ignore(
        chunk_levels(
          chunk_of(0, Bytes::make(0, b'\x00'), Bytes::make(0, b'\x00'), []),
          Some(ERle(EFlat(16, None), EFlat(8, None))),
          bytes_of(past),
          "x",
        ),
      )
    }),
    "Parse error: lance: x: a run-length buffer whose values run past it",
  )
  let zero = bytes_of([0, 0, 0, 0, 0, 0, 0, 0, 0])
  @test.assert_eq(
    layout_text(() => {
      ignore(
        chunk_levels(
          chunk_of(0, Bytes::make(0, b'\x00'), Bytes::make(0, b'\x00'), []),
          Some(ERle(EFlat(16, None), EFlat(8, None))),
          zero,
          "x",
        ),
      )
    }),
    "Parse error: lance: x: a run of zero levels",
  )
  let five = bytes_of([0, 0, 0, 0, 0, 0, 0, 0, 2, 3])
  @test.assert_eq(
    layout_text(() => {
      ignore(
        chunk_levels(
          chunk_of(0, Bytes::make(0, b'\x00'), Bytes::make(0, b'\x00'), []),
          Some(ERle(EFlat(16, None), EFlat(8, None))),
          five,
          "x",
        ),
      )
    }),
    "Parse error: lance: x: 5 levels in its runs where the chunk names 0",
  )
  let counted = bytes_of([0, 0, 0, 0, 0, 0, 0, 0, 2, 3])
  @test.assert_eq(
    chunk_levels(
      chunk_of(5, Bytes::make(0, b'\x00'), Bytes::make(0, b'\x00'), []),
      Some(ERle(EFlat(16, None), EFlat(8, None))),
      counted,
      "x",
    ),
    5,
  )
  let units : Array[Int32] = [0, 0, 0, 0, 0, 0, 0, 0]
  for i = 0; i < 4113; i = i + 1 {
    units.push(255)
  }
  @test.assert_eq(
    layout_text(() => {
      ignore(
        chunk_levels(
          chunk_of(0, Bytes::make(0, b'\x00'), Bytes::make(0, b'\x00'), []),
          Some(ERle(EFlat(16, None), EFlat(8, None))),
          bytes_of(units),
          "x",
        ),
      )
    }),
    "Parse error: lance: x: more than 1048576 levels in a chunk",
  )
}

///|
test "a fixed-size list buffer of another shape, or of no validity bitmap, is refused" {
  @test.assert_eq(
    layout_text(() => {
      ignore(
        decode_values(
          EFlat(8, None),
          Bytes::make(0, b'\x00'),
          1,
          LInt(4, true),
          2,
        ),
      )
    }),
    "Unsupported: lance: flat where a fixed-size list was due",
  )
  @test.assert_eq(
    layout_text(() => {
      ignore(
        decode_values(
          EFsl(3, false, EFlat(8, None)),
          Bytes::make(4, b'\x00'),
          1,
          LInt(4, true),
          2,
        ),
      )
    }),
    "Parse error: lance: a fixed-size list buffer of 3 items times 1 values",
  )
}

///|
test "a dictionary's indices are a whole number of bytes, in its table, and in its values" {
  let builder = builder_for(LInt(4, true), 0)
  @test.assert_eq(
    layout_text(() => {
      ignore(
        push_dictionary(
          builder,
          VFixed(32, Bytes::make(4, b'\x00')),
          BVar(Bytes::make(0, b'\x00'), [0L]),
          1,
          1,
        ),
      )
    }),
    "Unsupported: lance: a dictionary's indices of variable width",
  )
  @test.assert_eq(
    layout_text(() => {
      ignore(
        push_dictionary(
          builder,
          VFixed(32, Bytes::make(4, b'\x00')),
          BFixed(4, Bytes::make(1, b'\x00')),
          1,
          1,
        ),
      )
    }),
    "Unsupported: lance: a dictionary's indices of 4 bits",
  )
  @test.assert_eq(
    layout_text(() => {
      ignore(
        push_dictionary(
          builder,
          VFixed(32, Bytes::make(4, b'\x00')),
          BFixed(8, Bytes::make(0, b'\x00')),
          1,
          1,
        ),
      )
    }),
    "Parse error: lance: a dictionary's indices block shorter than its values",
  )
  @test.assert_eq(
    layout_text(() => {
      ignore(
        push_dictionary(
          builder,
          VFixed(32, Bytes::make(4, b'\x00')),
          BFixed(8, Bytes::makei(1, _ => b'\x05')),
          1,
          1,
        ),
      )
    }),
    "Parse error: lance: a dictionary's index 5 past its 1 entries",
  )
  @test.assert_eq(
    layout_text(() => {
      ignore(
        push_dictionary(
          builder,
          VFixed(8, Bytes::make(1, b'\x00')),
          BFixed(8, Bytes::make(1, b'\x00')),
          1,
          1,
        ),
      )
    }),
    "Parse error: lance: a dictionary of 8-bit values where the type spells 32",
  )
  @test.assert_eq(
    layout_text(() => {
      ignore(
        push_dictionary(
          builder,
          VVar(Bytes::make(0, b'\x00'), [0L]),
          BFixed(8, Bytes::make(1, b'\x00')),
          1,
          1,
        ),
      )
    }),
    "Parse error: lance: a dictionary with fewer values than it names",
  )
  let list_builder = builder_for(LInt(4, true), 2)
  push_dictionary(
    list_builder,
    VFsl(2, 32, Bytes::make(8, b'\x00'), None),
    BFixed(8, Bytes::make(1, b'\x00')),
    1,
    1,
  )
}

///|
test "a mini-block page of too many items, buffers or dictionary entries is refused" {
  let page = dl_page([], 0L)
  let many = pb_message([(9, 0, 0x80000000UL, Bytes::make(0, b'\x00'))])
  @test.assert_eq(
    layout_text(() => ignore(decode_miniblock(page, many, LInt(4, true), 0, 0))),
    "Parse error: lance: a mini-block page of 2147483648 items",
  )
  let over = pb_message([(9, 0, 8388609UL, Bytes::make(0, b'\x00'))])
  @test.assert_eq(
    layout_text(() => ignore(decode_miniblock(page, over, LInt(4, true), 0, 0))),
    "Parse error: lance: a mini-block page of 8388609 items, past the reader's budget of 8388608",
  )
  let value = flat_enc(8)
  let layout = pb_message([(3, 2, 0UL, value)])
  @test.assert_eq(
    layout_text(() => {
      ignore(decode_miniblock(page, layout, LInt(4, true), 0, 0))
    }),
    "Parse error: lance: a mini-block page with 0 buffers",
  )
  let dict = pb_message([
    (3, 2, 0UL, value),
    (4, 2, 0UL, Bytes::make(0, b'\x00')),
  ])
  let two = dl_page([Bytes::make(0, b'\x00'), Bytes::make(0, b'\x00')], 0L)
  @test.assert_eq(
    layout_text(() => ignore(decode_miniblock(two, dict, LInt(4, true), 0, 0))),
    "Parse error: lance: a mini-block page naming a dictionary with 2 buffers",
  )
  let huge_dict = pb_message([
    (3, 2, 0UL, value),
    (4, 2, 0UL, Bytes::make(0, b'\x00')),
    (5, 0, 8388609UL, Bytes::make(0, b'\x00')),
  ])
  let three = dl_page(
    [Bytes::make(0, b'\x00'), Bytes::make(0, b'\x00'), Bytes::make(0, b'\x00')],
    0L,
  )
  @test.assert_eq(
    layout_text(() => {
      ignore(decode_miniblock(three, huge_dict, LInt(4, true), 0, 0))
    }),
    "Parse error: lance: a dictionary of 8388609 entries, past the reader's budget of 8388608",
  )
  let odd = dl_page([Bytes::make(1, b'\x00'), Bytes::make(0, b'\x00')], 0L)
  @test.assert_eq(
    layout_text(() => ignore(decode_miniblock(odd, layout, LInt(4, true), 0, 0))),
    "Parse error: lance: a mini-block chunk table of 1 bytes",
  )
  let items = pb_message([
    (3, 2, 0UL, value),
    (9, 0, 1UL, Bytes::make(0, b'\x00')),
  ])
  let empty = dl_page([Bytes::make(0, b'\x00'), Bytes::make(0, b'\x00')], 0L)
  @test.assert_eq(
    layout_text(() => {
      ignore(decode_miniblock(empty, items, LInt(4, true), 0, 0))
    }),
    "Parse error: lance: a mini-block page of 1 items and no chunk",
  )
}

///|
/// A mini-block page whose chunk table is `words` and whose data is `data`.
fn mini(words : Array[Int32], data : Bytes) -> PageDef raise @types.DataError {
  let meta_units : Array[Int32] = []
  for word in words {
    meta_units.push(word & 0xFF)
    meta_units.push((word >> 8) & 0xFF)
  }
  dl_page([bytes_of(meta_units), data], 0L)
}

///|
test "a mini-block chunk table of a zero count, of too many items, or of a wrong last count is refused" {
  let value = pb_message([(3, 2, 0UL, flat_enc(8))])
  let page = mini([0, 0], Bytes::make(16, b'\x00'))
  @test.assert_eq(
    layout_text(() => ignore(decode_miniblock(page, value, LInt(4, true), 0, 0))),
    "Parse error: lance: a mini-block chunk before the last holding a count of zero",
  )
  let page = mini([1, 0], Bytes::make(16, b'\x00'))
  @test.assert_eq(
    layout_text(() => ignore(decode_miniblock(page, value, LInt(4, true), 0, 0))),
    "Parse error: lance: mini-block chunks holding 2 items where the page names 0",
  )
  let page = mini([1], Bytes::make(8, b'\x00'))
  let named = pb_message([
    (3, 2, 0UL, flat_enc(8)),
    (9, 0, 3UL, Bytes::make(0, b'\x00')),
  ])
  @test.assert_eq(
    layout_text(() => ignore(decode_miniblock(page, named, LInt(4, true), 0, 0))),
    "Parse error: lance: a mini-block page whose last chunk holds 3 items where its word spells 1",
  )
}

///|
test "a constant value buffer's count, sizes and bytes are checked" {
  @test.assert_eq(
    layout_text(() => ignore(constant_buffers(Bytes::make(3, b'\x00')))),
    "Parse error: lance: a constant value buffer of 3 bytes",
  )
  @test.assert_eq(
    layout_text(() => ignore(constant_buffers(bytes_of([5, 0, 0, 0])))),
    "Parse error: lance: a constant value buffer naming 5 buffers",
  )
  @test.assert_eq(
    layout_text(() => {
      ignore(constant_buffers(bytes_of([1, 0, 0, 0, 4, 0, 0, 0, 1])))
    }),
    "Parse error: lance: a constant value buffer whose buffers run past it",
  )
  @test.assert_eq(
    layout_text(() => {
      ignore(constant_buffers(bytes_of([1, 0, 0, 0, 1, 0, 0, 0, 1, 9])))
    }),
    "Parse error: lance: a constant value buffer with bytes past its last buffer",
  )
}

///|
test "a constant value is its bytes inline or its buffers, in the type's shape" {
  @test.assert_eq(
    layout_text(() => {
      ignore(constant_value(Bytes::make(1, b'\x00'), true, LInt(4, true), 2))
    }),
    "Parse error: lance: an inline constant of 1 bytes for a list of 2 values of 4",
  )
  @test.assert_eq(
    layout_text(() => {
      ignore(constant_value(Bytes::make(1, b'\x00'), true, LInt(4, true), 0))
    }),
    "Parse error: lance: an inline constant of 1 bytes for a value of 4",
  )
  let three = bytes_of([3, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0])
  @test.assert_eq(
    layout_text(() => ignore(constant_value(three, false, LInt(4, true), 2))),
    "Parse error: lance: a constant list naming 3 buffers",
  )
  let short_list = bytes_of([1, 0, 0, 0, 1, 0, 0, 0, 9])
  @test.assert_eq(
    layout_text(() => {
      ignore(constant_value(short_list, false, LInt(4, true), 2))
    }),
    "Parse error: lance: a constant list shorter than its items",
  )
  let short_bitmap = bytes_of([
    2, 0, 0, 0, 0, 0, 0, 0, 8, 0, 0, 0, 1, 2, 3, 4, 5, 6, 7, 8,
  ])
  @test.assert_eq(
    layout_text(() => {
      ignore(constant_value(short_bitmap, false, LInt(1, true), 8))
    }),
    "Parse error: lance: a constant list whose validity bitmap ends early",
  )
  let bitmap = bytes_of([
    2, 0, 0, 0, 1, 0, 0, 0, 8, 0, 0, 0, 0, 1, 2, 3, 4, 5, 6, 7, 8,
  ])
  match constant_value(bitmap, false, LInt(1, true), 8) {
    VFsl(8, 8, _, Some(validity)) => @test.assert_eq(validity.length(), 8)
    _ => fail("a constant list of bytes read as another shape")
  }
  let fixed_bad = bytes_of([
    2, 0, 0, 0, 1, 0, 0, 0, 8, 0, 0, 0, 9, 1, 2, 3, 4, 5, 6, 7, 8,
  ])
  @test.assert_eq(
    layout_text(() => ignore(constant_value(fixed_bad, false, LInt(4, true), 0))),
    "Parse error: lance: a constant of 2 buffers for a fixed-width type",
  )
  let variable_bad = bytes_of([1, 0, 0, 0, 1, 0, 0, 0, 9])
  @test.assert_eq(
    layout_text(() => ignore(constant_value(variable_bad, false, LText, 0))),
    "Parse error: lance: a constant of 1 buffers for a variable-width type",
  )
  let variable_out = bytes_of([
    2, 0, 0, 0, 8, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 5, 0, 0, 0, 9,
  ])
  @test.assert_eq(
    layout_text(() => ignore(constant_value(variable_out, false, LText, 0))),
    "Parse error: lance: a constant value whose offsets run outside its bytes",
  )
}

///|
test "a constant page's levels are raw 16-bit counts or the count the page names" {
  @test.assert_eq(
    layout_text(() => {
      ignore(constant_levels(None, Bytes::make(1, b'\x00'), 0L, "x"))
    }),
    "Parse error: lance: x: 1 bytes, not a whole number of 16-bit levels",
  )
  @test.assert_eq(
    layout_text(() => ignore(constant_levels(None, bytes_of([0, 0]), 2L, "x"))),
    "Parse error: lance: x: 2 bytes where the page names 2 levels",
  )
  @test.assert_eq(
    layout_text(() => {
      ignore(
        constant_levels(Some(EFlat(16, None)), Bytes::make(0, b'\x00'), 0L, "x"),
      )
    }),
    "Parse error: lance: x: a compressed buffer whose count the page does not name",
  )
  @test.assert_eq(
    constant_levels(Some(EFlat(16, None)), bytes_of([1, 0]), 1L, "x"),
    [1],
  )
}

///|
test "a constant page names a value and its levels in one of four buffer shapes" {
  let layout = pb_message([(6, 2, 0UL, Bytes::make(4, b'\x00'))])
  let page = dl_page([], 1L)
  @test.assert_eq(
    layout_text(() => ignore(decode_constant(page, layout, LInt(4, true), 0))),
    "read",
  )
  // An inline page with one buffer is no shape the format names.
  let odd = dl_page([Bytes::make(0, b'\x00')], 1L)
  @test.assert_eq(
    layout_text(() => ignore(decode_constant(odd, layout, LInt(4, true), 0))),
    "Parse error: lance: a constant page naming an inline value with 1 buffers",
  )
  // A value-less page needs its one nullable item layer.
  let no_layers = pb_message([])
  @test.assert_eq(
    layout_text(() => {
      ignore(decode_constant(dl_page([], 1L), no_layers, LInt(4, true), 0))
    }),
    "Parse error: lance: a constant page with no value and no level for 0 layers",
  )
  // A page with repetition levels and no definition level, and no value.
  let rep_only = pb_message([])
  let two = dl_page([bytes_of([0, 0]), Bytes::make(0, b'\x00')], 1L)
  @test.assert_eq(
    layout_text(() => ignore(decode_constant(two, rep_only, LInt(4, true), 0))),
    "Parse error: lance: a constant page with no value and no definition level",
  )
  // An inline flag with no inline value.
  let no_inline = pb_message([(6, 0, 1UL, Bytes::make(0, b'\x00'))])
  @test.assert_eq(
    layout_text(() => {
      ignore(decode_constant(dl_page([], 1L), no_inline, LInt(4, true), 0))
    }),
    "Parse error: lance: a constant page naming no inline value",
  )
}

///|
test "a constant page whose value is not present at its level, or is a variable value, is refused or read" {
  // A definition level of zero with no value to place there.
  let no_value = pb_message([])
  let def_zero = dl_page([bytes_of([0, 0]), bytes_of([0, 0])], 1L)
  @test.assert_eq(
    layout_text(() => {
      ignore(decode_constant(def_zero, no_value, LInt(4, true), 0))
    }),
    "Parse error: lance: a constant page with no value for an item that is present",
  )
  // A variable value in the page's first buffer.
  let variable = pb_message([])
  let value = bytes_of([
    2, 0, 0, 0, 8, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 97,
  ])
  let page = dl_page([value], 1L)
  let decoded = decode_constant(page, variable, LText, 0)
  @test.assert_eq(decoded.def, [0])
  match decoded.vals {
    VVar(data, offsets) => {
      @test.assert_eq(data.length(), 1)
      @test.assert_eq(offsets[1], 1L)
    }
    _ => fail("a constant variable value read as another shape")
  }
}

///|
test "a full-zip page's control width, shape and buffers are checked" {
  let empty = dl_page([], 0L)
  @test.assert_eq(
    layout_text(() => {
      ignore(decode_fullzip(empty, pb_message([]), LInt(4, true), 0))
    }),
    "Parse error: lance: a full-zip page with no buffer",
  )
  let page = dl_page([Bytes::make(0, b'\x00')], 0L)
  let wide = pb_message([(1, 0, 65UL, Bytes::make(0, b'\x00'))])
  @test.assert_eq(
    layout_text(() => ignore(decode_fullzip(page, wide, LInt(4, true), 0))),
    "Unsupported: lance: a full-zip page of control words 65 bits wide",
  )
  let too_wide = pb_message([(1, 0, 40UL, Bytes::make(0, b'\x00'))])
  @test.assert_eq(
    layout_text(() => ignore(decode_fullzip(page, too_wide, LInt(4, true), 0))),
    "Unsupported: lance: a full-zip page of control words 40 bits wide",
  )
  @test.assert_eq(
    layout_text(() => {
      ignore(decode_fullzip(page, pb_message([]), LInt(4, true), 0))
    }),
    "Parse error: lance: a full-zip page naming neither a value width and an offset width",
  )
  let bad_fixed = pb_message([
    (3, 0, 0UL, Bytes::make(0, b'\x00')),
    (7, 2, 0UL, flat_enc(8)),
  ])
  @test.assert_eq(
    layout_text(() => ignore(decode_fullzip(page, bad_fixed, LInt(4, true), 0))),
    "Unsupported: lance: a full-zip page of values 0 bits wide",
  )
  let bad_offset = pb_message([
    (4, 0, 7UL, Bytes::make(0, b'\x00')),
    (7, 2, 0UL, flat_enc(8)),
  ])
  @test.assert_eq(
    layout_text(() => ignore(decode_fullzip(page, bad_offset, LInt(4, true), 0))),
    "Unsupported: lance: a full-zip page of offsets 7 bits wide",
  )
}

///|
test "a full-zip page's control words and values are read" {
  let value_enc = pb_message([(7, 2, 0UL, flat_enc(8))])
  let fixed_layout = pb_message([
    (1, 0, 0UL, Bytes::make(0, b'\x00')),
    (2, 0, 1UL, Bytes::make(0, b'\x00')),
    (3, 0, 8UL, Bytes::make(0, b'\x00')),
    (5, 0, 1UL, Bytes::make(0, b'\x00')),
    (6, 0, 1UL, Bytes::make(0, b'\x00')),
    (7, 2, 0UL, flat_enc(8)),
  ])
  let data = bytes_of([0, 42])
  let decoded = decode_fullzip(
    dl_page([data], 1L),
    fixed_layout,
    LInt(1, true),
    0,
  )
  @test.assert_eq(decoded.def, [0])
  match decoded.vals {
    VFixed(8, bytes) => @test.assert_eq(bytes[0].to_int(), 42)
    _ => fail("a full-zip fixed page read as another shape")
  }
  // A page of no control bits at all.
  let no_bits = pb_message([
    (3, 0, 8UL, Bytes::make(0, b'\x00')),
    (7, 2, 0UL, flat_enc(8)),
  ])
  @test.assert_eq(
    decode_fullzip_error(
      dl_page([Bytes::make(1, b'\x00')], 0L),
      no_bits,
      LInt(1, true),
    ),
    "Parse error: lance: a full-zip page of values it names no item for",
  )
  // Two control bytes a page does not hold.
  let two_byte_word = pb_message([
    (2, 0, 9UL, Bytes::make(0, b'\x00')),
    (3, 0, 8UL, Bytes::make(0, b'\x00')),
    (5, 0, 1UL, Bytes::make(0, b'\x00')),
    (7, 2, 0UL, flat_enc(8)),
  ])
  @test.assert_eq(
    decode_fullzip_error(
      dl_page([Bytes::make(1, b'\x00')], 0L),
      two_byte_word,
      LInt(1, true),
    ),
    "Parse error: lance: a full-zip page that ends inside a control word",
  )
  // A control word whose value has no bytes.
  let one_word = pb_message([
    (2, 0, 1UL, Bytes::make(0, b'\x00')),
    (3, 0, 8UL, Bytes::make(0, b'\x00')),
    (5, 0, 1UL, Bytes::make(0, b'\x00')),
    (7, 2, 0UL, flat_enc(8)),
  ])
  @test.assert_eq(
    decode_fullzip_error(dl_page([bytes_of([0])], 1L), one_word, LInt(1, true)),
    "Parse error: lance: a full-zip page that ends inside a value",
  )
  let more_items = pb_message([
    (2, 0, 1UL, Bytes::make(0, b'\x00')),
    (3, 0, 8UL, Bytes::make(0, b'\x00')),
    (5, 0, 2UL, Bytes::make(0, b'\x00')),
    (7, 2, 0UL, flat_enc(8)),
  ])
  @test.assert_eq(
    decode_fullzip_error(dl_page([data], 0L), more_items, LInt(1, true)),
    "Parse error: lance: a full-zip page of 1 items where its layout names 2",
  )
  let visible = pb_message([
    (2, 0, 1UL, Bytes::make(0, b'\x00')),
    (3, 0, 8UL, Bytes::make(0, b'\x00')),
    (5, 0, 1UL, Bytes::make(0, b'\x00')),
    (6, 0, 5UL, Bytes::make(0, b'\x00')),
    (7, 2, 0UL, flat_enc(8)),
  ])
  @test.assert_eq(
    decode_fullzip_error(dl_page([data], 1L), visible, LInt(1, true)),
    "Parse error: lance: a full-zip page of 1 visible items where its layout names 5",
  )
  ignore(value_enc)
}

///|
/// The text a full-zip page refuses with.
fn decode_fullzip_error(page : PageDef, layout : PbMsg, phys : LType) -> String {
  let outcome : Result[LeafPage, @types.DataError] = Ok(
    decode_fullzip(page, layout, phys, 0),
  ) catch {
    e => Err(e)
  }
  match outcome {
    Ok(_) => "read"
    Err(error) => error.message()
  }
}

///|
test "a full-zip control word wider than a 16-bit level is refused" {
  let layout = pb_message([
    (1, 0, 32UL, Bytes::make(0, b'\x00')),
    (3, 0, 8UL, Bytes::make(0, b'\x00')),
    (7, 2, 0UL, flat_enc(8)),
  ])
  let data = bytes_of([0, 0, 1, 0, 0])
  @test.assert_eq(
    decode_fullzip_error(dl_page([data], 0L), layout, LInt(1, true)),
    "Parse error: lance: a full-zip control word (65536, 0) outside the levels a page holds",
  )
}
