// Whitebox tests over the compressive-encoding tree: the oneof's members,
// the refusals by member name, and the bit widths and schemes at their
// edges.

///|
/// A protobuf message whose fields are `(number, payload)` byte fields.
fn message_of(fields : Array[(Int32, Bytes)]) -> PbMsg raise {
  let out : Array[Int32] = []
  for (num, payload) in fields {
    out.push((num << 3) | 2)
    out.push(payload.length())
    for i = 0; i < payload.length(); i = i + 1 {
      out.push(payload[i].to_int())
    }
  }
  PbMsg::parse(bytes_of(out), 0)
}

///|
/// An encoding message naming one member.
fn one_member(num : Int32, body : Bytes) -> PbMsg raise {
  message_of([(num, body)])
}

///|
/// The text of the refusal `read_enc` raises over `raw`.
fn read_enc_text(raw : PbMsg?, depth : Int32) -> String {
  let outcome : Result[Enc, @types.DataError] = Ok(read_enc(raw, depth)) catch {
    e => Err(e)
  }
  match outcome {
    Ok(_) => "read"
    Err(error) => error.message()
  }
}

///|
test "an encoding tree nested past the depth budget is refused" {
  @test.assert_eq(
    read_enc_text(None, 49),
    "Parse error: lance: an encoding tree nested deeper than 48 levels",
  )
}

///|
test "an encoding naming no member is refused" {
  @test.assert_eq(
    read_enc_text(None, 0),
    "Parse error: lance: a compressive encoding naming no member",
  )
  let empty = message_of([])
  @test.assert_eq(
    read_enc_text(Some(empty), 0),
    "Parse error: lance: a compressive encoding naming no member",
  )
}

///|
test "an encoding naming two members is refused" {
  let raw = message_of([(1, bytes_of([0x08, 0x08])), (2, bytes_of([]))])
  @test.assert_eq(
    read_enc_text(Some(raw), 0),
    "Parse error: lance: a compressive encoding naming two members",
  )
}

///|
test "a member outside the oneof's numbers is no member" {
  let raw = message_of([(40, bytes_of([]))])
  @test.assert_eq(
    read_enc_text(Some(raw), 0),
    "Parse error: lance: a compressive encoding naming no member",
  )
}

///|
test "a flat encoding's bit width is one to 256 and no zero" {
  let zero = one_member(1, bytes_of([0x08, 0x00]))
  @test.assert_eq(
    read_enc_text(Some(zero), 0),
    "Parse error: lance: a flat encoding of 0 bits per value",
  )
  let wide = one_member(1, bytes_of([0x08, 0xAC, 0x02]))
  @test.assert_eq(
    read_enc_text(Some(wide), 0),
    "Parse error: lance: a flat encoding of 300 bits per value",
  )
  match read_enc(Some(one_member(1, bytes_of([0x08, 0x08]))), 0) {
    EFlat(bits, scheme) => {
      @test.assert_eq(bits, 8)
      match scheme {
        None => ()
        Some(_) => fail("a flat encoding with no scheme message carries one")
      }
    }
    _ => fail("a flat encoding of 8 bits read as another encoding")
  }
}

///|
test "an out-of-line bitpacking whose values are not flat is refused" {
  // Member 4: bits 8, then member 3 a constant encoding.
  let constant = bytes_of([0x1A, 0x00])
  let body = bytes_of([0x08, 0x08, 0x1A, constant.length()]).add(constant)
  let raw = one_member(4, body)
  @test.assert_eq(
    read_enc_text(Some(raw), 0),
    "Unsupported: lance: an out-of-line bitpacking whose values are not flat",
  )
}

///|
test "an fsst encoding with no symbol table is refused" {
  let raw = one_member(6, bytes_of([]))
  @test.assert_eq(
    read_enc_text(Some(raw), 0),
    "Parse error: lance: an fsst encoding naming no symbol table",
  )
}

///|
test "a dictionary compression and an unknown member are refused by name" {
  match read_enc(Some(one_member(7, bytes_of([]))), 0) {
    ERefused(what) => @test.assert_eq(what, "a dictionary compression")
    _ => fail("member 7 read as another encoding")
  }
  match read_enc(Some(one_member(13, bytes_of([]))), 0) {
    ERefused(what) => @test.assert_eq(what, "variable packed struct")
    _ => fail("member 13 read as another encoding")
  }
}

///|
test "a general compression naming no scheme is refused twice over" {
  let no_scheme = one_member(10, bytes_of([]))
  @test.assert_eq(
    read_enc_text(Some(no_scheme), 0),
    "Parse error: lance: a general compression naming no scheme",
  )
  let scheme_none = one_member(10, bytes_of([0x0A, 0x02, 0x08, 0x00]))
  @test.assert_eq(
    read_enc_text(Some(scheme_none), 0),
    "Unsupported: lance: a general compression naming no scheme",
  )
}

///|
test "a compression scheme outside lz4 and zstd is refused by its number" {
  let raw = PbMsg::parse(bytes_of([0x08, 0x03]), 0)
  let outcome : Result[Scheme?, @types.DataError] = Ok(read_scheme(Some(raw))) catch {
    e => Err(e)
  }
  match outcome {
    Ok(_) => fail("scheme 3 answered")
    Err(error) =>
      @test.assert_eq(
        error.message(),
        "Unsupported: lance: the general compression scheme 3",
      )
  }
}

///|
test "a compression scheme names lz4 by one and zstd by two, none by zero" {
  match read_scheme(None) {
    None => ()
    Some(_) => fail("no message named a scheme")
  }
  match read_scheme(Some(PbMsg::parse(bytes_of([0x08, 0x00]), 0))) {
    None => ()
    Some(_) => fail("scheme zero named a scheme")
  }
  match read_scheme(Some(PbMsg::parse(bytes_of([0x08, 0x01]), 0))) {
    Some(Lz4) => ()
    _ => fail("scheme one is not lz4")
  }
  match read_scheme(Some(PbMsg::parse(bytes_of([0x08, 0x02]), 0))) {
    Some(Zstd) => ()
    _ => fail("scheme two is not zstd")
  }
}

///|
test "an encoding names itself, and a member outside the known ones is its number" {
  let named : Array[(Enc, String)] = [
    (EFlat(8, None), "flat"),
    (EVariable(EConstant(None), None), "variable"),
    (EConstant(None), "constant"),
    (EOutOfLine(8, 4, None), "out-of-line bitpacking"),
    (EInlineBitpack(4, None), "inline bitpacking"),
    (EFsst(Bytes::make(0, b'\x00'), EConstant(None)), "fsst"),
    (ERle(EConstant(None), EConstant(None)), "run-length"),
    (EBss(EConstant(None)), "byte stream split"),
    (EGeneral(Lz4, EConstant(None)), "general"),
    (EFsl(2, false, EConstant(None)), "fixed-size list"),
    (ERefused("a dictionary compression"), "a dictionary compression"),
  ]
  for (enc, name) in named {
    @test.assert_eq(enc.name(), name)
  }
  @test.assert_eq(encoding_name(14), "the encoding of member 14")
  @test.assert_eq(encoding_name(12), "packed struct")
}
