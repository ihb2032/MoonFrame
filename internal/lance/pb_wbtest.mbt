// Whitebox tests over the protobuf wire reader: the wire types it refuses,
// the field and value budgets, and a varint wider than its 64 bits.

///|
/// The message `bytes` parses to, or its refusal's text.
fn parse_text(bytes : Bytes, depth : Int32) -> String {
  let outcome : Result[PbMsg, @types.DataError] = Ok(PbMsg::parse(bytes, depth)) catch {
    e => Err(e)
  }
  match outcome {
    Ok(_) => "parsed"
    Err(error) => error.message()
  }
}

///|
test "a message nested past the depth budget is refused" {
  @test.assert_eq(
    parse_text(bytes_of([]), 49),
    "Parse error: lance: a protobuf message nested deeper than 48 levels",
  )
  ignore(parse_text(bytes_of([]), 48))
}

///|
test "a protobuf field of more bytes than the budget is refused" {
  // Field 1, wire type 2, length 1048577.
  let bytes = bytes_of([0x0A, 0x81, 0x80, 0x40])
  @test.assert_eq(
    parse_text(bytes, 0),
    "Parse error: lance: a protobuf field of 1048577 bytes",
  )
}

///|
test "a protobuf wire type the format reserves is refused" {
  let bytes = bytes_of([0x0B])
  @test.assert_eq(
    parse_text(bytes, 0),
    "Parse error: lance: a protobuf wire type 3, which the format reserves",
  )
}

///|
test "a field in a wire type that holds no message is refused" {
  let message = PbMsg::parse(bytes_of([0x08, 0x05]), 0)
  let outcome : Result[PbMsg?, @types.DataError] = Ok(message.sub(1, 0)) catch {
    e => Err(e)
  }
  match outcome {
    Ok(_) => fail("a varint field read as a message")
    Err(error) =>
      @test.assert_eq(
        error.message(),
        "Parse error: lance: a protobuf field 1 in a wire type that holds no message",
      )
  }
}

///|
test "a packed field's varints are its values" {
  let message = PbMsg::parse(bytes_of([0x12, 0x02, 0x05, 0x06]), 0)
  @test.assert_eq(message.varints(2), [5UL, 6UL])
  let empty = PbMsg::parse(bytes_of([0x12, 0x00]), 0)
  @test.assert_eq(empty.varints(2).length(), 0)
  let single = PbMsg::parse(bytes_of([0x08, 0x05]), 0)
  @test.assert_eq(single.varints(1), [5UL])
}

///|
test "a field in a wire type that holds no integer is refused" {
  let message = PbMsg::parse(bytes_of([0x09, 1, 2, 3, 4, 5, 6, 7, 8]), 0)
  let outcome : Result[Array[UInt64], @types.DataError] = Ok(message.varints(1)) catch {
    e => Err(e)
  }
  match outcome {
    Ok(_) => fail("a 64-bit field read as integers")
    Err(error) =>
      @test.assert_eq(
        error.message(),
        "Parse error: lance: a protobuf field 1 in a wire type that holds no integer",
      )
  }
}

///|
test "a varint wider than its 64 bits is refused" {
  // Ten continuation bytes never end within 64 bits.
  let bytes = bytes_of([
    0x08, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80,
  ])
  @test.assert_eq(
    parse_text(bytes, 0),
    "Parse error: lance: a protobuf varint wider than 64 bits",
  )
}

///|
test "text spells digits only when it is nonempty and every code unit is one" {
  @test.assert_eq(all_digits(""), false)
  @test.assert_eq(all_digits("12a"), false)
  @test.assert_eq(all_digits("0123"), true)
  @test.assert_eq(all_digits("-1"), false)
}

///|
test "a message of more fields than the budget is refused" {
  // 1,048,577 empty byte fields, two bytes each: past MAX_PB_ENTRIES.
  let bytes = Bytes::makei(1048577 * 2, i => {
    if i % 2 == 0 {
      b'\x0A'
    } else {
      b'\x00'
    }
  })
  @test.assert_eq(
    parse_text(bytes, 0),
    "Parse error: lance: a protobuf message of more than 1048576 fields",
  )
}
