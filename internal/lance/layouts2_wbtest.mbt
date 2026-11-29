// Whitebox tests over the layout shapes the first suite leaves: a
// fixed-size list's values, a constant page's list and level shapes, and
// the full-zip variable and null entries.

///|
test "a fixed-size list's values carry their validity bitmap or not" {
  let with_bitmap = decode_values(
    EFsl(2, true, EFlat(8, None)),
    bytes_of([0x01, 1, 2]),
    1,
    LInt(1, true),
    2,
  )
  match with_bitmap {
    VFsl(2, 8, _, Some(validity)) => {
      @test.assert_eq(validity.length(), 2)
      @test.assert_eq(validity[0], true)
    }
    _ => fail("a fixed-size list with a bitmap read as another shape")
  }
  let without = decode_values(
    EFsl(2, false, EFlat(8, None)),
    bytes_of([1, 2]),
    1,
    LInt(1, true),
    2,
  )
  match without {
    VFsl(2, 8, _, None) => ()
    _ => fail("a fixed-size list without a bitmap read as another shape")
  }
}

///|
test "a constant page with three buffers carries its value first, then its levels" {
  let layout = pb_message([])
  let value = bytes_of([1, 0, 0, 0, 4, 0, 0, 0, 0, 0, 0, 0])
  let page = dl_page([value, bytes_of([0, 0]), bytes_of([0, 0])], 1L)
  let decoded = decode_constant(page, layout, LInt(4, true), 0)
  @test.assert_eq(decoded.def.length(), 1)
}

///|
test "a constant page's repetition and definition levels may differ in length only as a refusal" {
  let inline = pb_message([
    (6, 2, 0UL, Bytes::make(4, b'\x00')),
    (9, 0, 1UL, Bytes::make(0, b'\x00')),
    (10, 0, 2UL, Bytes::make(0, b'\x00')),
  ])
  let levels = dl_page([bytes_of([0, 0]), bytes_of([0, 0, 0, 0])], 1L)
  @test.assert_eq(
    layout_text(() => ignore(decode_constant(levels, inline, LInt(4, true), 0))),
    "Parse error: lance: a constant page with 1 repetition levels beside 2 definition levels",
  )
}

///|
test "a constant page with repetition levels only fills the definition levels with zeros" {
  let layout = pb_message([(6, 2, 0UL, Bytes::make(4, b'\x00'))])
  let page = dl_page([bytes_of([0, 0]), Bytes::make(0, b'\x00')], 1L)
  let decoded = decode_constant(page, layout, LInt(4, true), 0)
  @test.assert_eq(decoded.rep.length(), 1)
  @test.assert_eq(decoded.def.length(), 1)
}

///|
test "a constant page's inline list value is its items" {
  let layout = pb_message([(6, 2, 0UL, Bytes::make(8, b'\x00'))])
  let decoded = decode_constant(dl_page([], 1L), layout, LInt(4, true), 2)
  match decoded.vals {
    VFsl(2, 32, bytes, None) => @test.assert_eq(bytes.length(), 8)
    _ => fail("an inline constant list read as another shape")
  }
}

///|
test "a constant page's list with a null slot pushes an empty list" {
  let layout = pb_message([
    (5, 2, 0UL, bytes_of([3])),
    (6, 2, 0UL, Bytes::make(8, b'\x00')),
  ])
  // Two raw level buffers: an empty repetition level and two definition levels.
  let page = dl_page([Bytes::make(0, b'\x00'), bytes_of([0, 0, 1, 0])], 2L)
  let decoded = decode_constant(page, layout, LInt(4, true), 2)
  @test.assert_eq(decoded.def.length(), 2)
  match decoded.vals {
    VFsl(2, 32, _, None) => ()
    _ => fail("a constant list with a null slot read as another shape")
  }
}

///|
test "a full-zip value under a general compression or an fsst table is pushed" {
  let plain = Bytes::makei(1, _ => b'\x2A')
  let frame = @zstd.compress(plain.exact_view())
  let builder = builder_for(LInt(1, true), 0)
  push_one_value(
    builder,
    EGeneral(Zstd, EFlat(8, None)),
    frame,
    0,
    LInt(1, true),
  )
  let table = fsst_table(b'A', 1, true)
  let fsst_builder = builder_for(LInt(1, true), 0)
  push_one_value(
    fsst_builder,
    EFsst(table, EVariable(EFlat(32, None), None)),
    Bytes::makei(1, _ => b'\x00'),
    0,
    LText,
  )
}

///|
test "a full-zip page of sixteen-bit control words reads its values" {
  let layout = pb_message([
    (5, 2, 0UL, bytes_of([3])),
    (2, 0, 16UL, Bytes::make(0, b'\x00')),
    (3, 0, 8UL, Bytes::make(0, b'\x00')),
    (5, 0, 1UL, Bytes::make(0, b'\x00')),
    (6, 0, 1UL, Bytes::make(0, b'\x00')),
    (7, 2, 0UL, flat_enc(8)),
  ])
  let data = bytes_of([0, 0, 42])
  let decoded = decode_fullzip(dl_page([data], 1L), layout, LInt(1, true), 0)
  match decoded.vals {
    VFixed(8, bytes) => @test.assert_eq(bytes[0].to_int(), 42)
    _ => fail("a sixteen-bit control page read as another shape")
  }
}

///|
test "a full-zip variable page reads a value's length and its bytes, and a null takes none" {
  let layout = pb_message([
    (5, 2, 0UL, bytes_of([3])),
    (2, 0, 1UL, Bytes::make(0, b'\x00')),
    (4, 0, 8UL, Bytes::make(0, b'\x00')),
    (5, 0, 2UL, Bytes::make(0, b'\x00')),
    (6, 0, 1UL, Bytes::make(0, b'\x00')),
    (7, 2, 0UL, bytes_of([0x12, 0x06, 0x0A, 0x04, 0x0A, 0x02, 0x08, 0x20])),
  ])
  let data = bytes_of([0, 1, 97, 1])
  let decoded = decode_fullzip(dl_page([data], 2L), layout, LText, 0)
  match decoded.vals {
    VVar(bytes, offsets) => {
      @test.assert_eq(bytes.length(), 1)
      @test.assert_eq(bytes[0].to_int(), 97)
      @test.assert_eq(offsets[1], 1L)
    }
    _ => fail("a full-zip variable page read as another shape")
  }
  @test.assert_eq(
    dfz_text(dl_page([bytes_of([0, 9, 97])], 1L), layout, LText),
    "Parse error: lance: a full-zip value of 9 bytes, past its page",
  )
}

///|
/// The text a full-zip page refuses with.
fn dfz_text(page : PageDef, layout : PbMsg, phys : LType) -> String {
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
test "a fixed-size list's values carry a bitmap, a boolean bit or a fixed word" {
  @test.assert_eq(
    layout_text(() => {
      ignore(
        decode_values(
          EFsl(2, true, EFlat(8, None)),
          Bytes::make(0, b'\x00'),
          1,
          LInt(1, true),
          2,
        ),
      )
    }),
    "Parse error: lance: a fixed-size list buffer shorter than its validity bitmap",
  )
  match
    decode_values(EFsl(2, false, EFlat(1, None)), bytes_of([1]), 1, LBool, 2) {
    VFsl(2, 1, _, None) => ()
    _ => fail("a boolean fixed-size list read as another shape")
  }
  match
    decode_values(
      EFsl(2, false, EFlat(8, None)),
      bytes_of([1, 2]),
      1,
      LInt(1, true),
      2,
    ) {
    VFsl(2, 8, bytes, None) => @test.assert_eq(bytes.length(), 2)
    _ => fail("a fixed-size list of bytes read as another shape")
  }
}

///|
test "a constant list of booleans, or of one buffer, is its items" {
  match constant_value(Bytes::makei(2, i => i.to_byte()), true, LBool, 2) {
    VFsl(2, 1, bytes, None) => @test.assert_eq(bytes.length(), 2)
    _ => fail("an inline boolean list read as another shape")
  }
  let one = bytes_of([1, 0, 0, 0, 2, 0, 0, 0, 1, 2])
  match constant_value(one, false, LInt(1, true), 2) {
    VFsl(2, 8, bytes, None) => @test.assert_eq(bytes.length(), 2)
    _ => fail("a one-buffer list read as another shape")
  }
  match constant_value(one, false, LBool, 2) {
    VFsl(2, 1, _, None) => ()
    _ => fail("a one-buffer boolean list read as another shape")
  }
}

///|
test "a full-zip variable value of a length past its page, and an invisible one, are refused or empty" {
  let layout = pb_message([
    (2, 0, 1UL, Bytes::make(0, b'\x00')),
    (4, 0, 8UL, Bytes::make(0, b'\x00')),
    (5, 0, 1UL, Bytes::make(0, b'\x00')),
    (7, 2, 0UL, bytes_of([0x12, 0x06, 0x0A, 0x04, 0x0A, 0x02, 0x08, 0x20])),
    (8, 2, 0UL, bytes_of([3])),
  ])
  @test.assert_eq(
    dfz_text(dl_page([bytes_of([0, 9])], 1L), layout, LText),
    "Parse error: lance: a full-zip value of 9 bytes, past its page",
  )
  let invisible = decode_fullzip(dl_page([bytes_of([1])], 1L), layout, LText, 0)
  match invisible.vals {
    VVar(bytes, _) => @test.assert_eq(bytes.length(), 0)
    _ => fail("an invisible variable entry read as another shape")
  }
}

///|
test "a full-zip fixed page's visible null item of a list is pushed" {
  let layout = pb_message([
    (2, 0, 1UL, Bytes::make(0, b'\x00')),
    (3, 0, 8UL, Bytes::make(0, b'\x00')),
    (5, 0, 1UL, Bytes::make(0, b'\x00')),
    (7, 2, 0UL, flat_enc(8)),
    (8, 2, 0UL, bytes_of([3])),
  ])
  let decoded = decode_fullzip(
    dl_page([bytes_of([1, 0])], 1L),
    layout,
    LInt(1, true),
    2,
  )
  @test.assert_eq(decoded.def, [1])
  match decoded.vals {
    VFsl(2, _, _, None) => ()
    _ => fail("a full-zip list's null item read as another shape")
  }
}

///|
test "a chunk with repetition levels only reads more of them than definitions" {
  let layout = pb_message([
    (1, 2, 0UL, flat_enc(16)),
    (3, 2, 0UL, flat_enc(8)),
    (9, 0, 1UL, Bytes::make(0, b'\x00')),
  ])
  let data = bytes_of([1, 0, 2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0])
  @test.assert_eq(
    layout_text(() => {
      ignore(
        decode_miniblock(
          dl_page([bytes_of([0x10, 0]), data], 0L),
          layout,
          LInt(4, true),
          0,
          0,
        ),
      )
    }),
    "Parse error: lance: a flat chunk with 0 buffers",
  )
}
