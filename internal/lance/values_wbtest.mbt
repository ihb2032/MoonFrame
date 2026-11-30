// Whitebox tests over the value slots: the shapes a leaf's block must have
// for its type, and the cells at the edges of a 16-bit float and a
// decimal's two's complement.

///|
/// A fixed block of `width` bytes per value.
fn fixed_vals(width : Int32, values : Array[Int64]) -> Vals {
  let units : Array[Byte] = []
  for value in values {
    for i = 0; i < width; i = i + 1 {
      if i < 8 {
        units.push(((value >> (i * 8)) & 0xFFL).to_byte())
      } else if value < 0L {
        units.push(b'\xFF')
      } else {
        units.push(b'\x00')
      }
    }
  }
  VFixed(width * 8, Bytes::from_array(units))
}

///|
/// The text `cell_of` refuses a cell of `vals` with.
fn cell_text(phys : LType, vals : Vals, slot : Int32) -> String {
  let outcome : Result[@types.Scalar, @types.DataError] = Ok(
    cell_of(phys, vals, slot, "c"),
  ) catch {
    e => Err(e)
  }
  match outcome {
    Ok(_) => "read"
    Err(error) => error.message()
  }
}

///|
test "a boolean block of another shape, or a slot past it, is refused" {
  @test.assert_eq(
    cell_text(LBool, VFixed(1, Bytes::makei(1, _ => b'\x01')), 0),
    "read",
  )
  @test.assert_eq(
    cell_text(LBool, VFixed(1, Bytes::make(0, b'\x00')), 0),
    "Parse error: lance: column \"c\": a boolean slot past its values",
  )
  @test.assert_eq(
    cell_text(LBool, VVar(Bytes::make(0, b'\x00'), [0L]), 0),
    "Parse error: lance: column \"c\": boolean values of another shape",
  )
}

///|
test "a null-typed cell reads as null, and a container's slot is refused" {
  @test.assert_eq(
    cell_of(LNull, fixed_vals(1, [0L]), 0, "c"),
    @types.Scalar::Null,
  )
  @test.assert_eq(
    cell_text(LList(0, LInt(4, true)), fixed_vals(1, [0L]), 0),
    "Parse error: lance: column \"c\": values of a shape the schema does not spell",
  )
  @test.assert_eq(
    cell_text(LStruct, fixed_vals(1, [0L]), 0),
    "Parse error: lance: column \"c\": values of a shape the schema does not spell",
  )
  @test.assert_eq(
    cell_text(LRefused("x"), fixed_vals(1, [0L]), 0),
    "Parse error: lance: column \"c\": values of a shape the schema does not spell",
  )
}

///|
test "a fixed-width slot past its block, or a block of another shape, is refused" {
  @test.assert_eq(
    cell_text(LInt(8, true), fixed_vals(8, [1L]), 1),
    "Parse error: lance: column \"c\": a value slot past its values",
  )
  @test.assert_eq(
    cell_text(LInt(8, true), VVar(Bytes::make(0, b'\x00'), [0L]), 0),
    "Parse error: lance: column \"c\": fixed-width values of another shape",
  )
  @test.assert_eq(
    cell_text(LInt(8, true), VFixed(4, Bytes::make(0, b'\x00')), 0),
    "Parse error: lance: column \"c\": a value slot past its values",
  )
}

///|
test "a variable-width slot past its offsets, or a block of another shape, is refused" {
  @test.assert_eq(
    cell_text(LText, VVar(Bytes::make(0, b'\x00'), [0L]), 0),
    "Parse error: lance: column \"c\": a value slot past its values",
  )
  // A negative first offset is clamped by the view, so it reads empty.
  @test.assert_eq(
    cell_text(LText, VVar(Bytes::make(0, b'\x00'), [-1L, 0L]), 0),
    "read",
  )
  @test.assert_eq(
    cell_text(LText, fixed_vals(1, [0L]), 0),
    "Parse error: lance: column \"c\": variable-width values of another shape",
  )
}

///|
test "a decimal slot past its block, or a block of another shape, is refused" {
  @test.assert_eq(
    cell_text(LDecimal(16, 0), fixed_vals(16, [1L]), 1),
    "Parse error: lance: column \"c\": a decimal slot past its values",
  )
  @test.assert_eq(
    cell_text(LDecimal(16, 0), VVar(Bytes::make(0, b'\x00'), [0L]), 0),
    "Parse error: lance: column \"c\": decimal values of another shape",
  )
  @test.assert_eq(
    cell_text(LDecimal(16, 0), VFixed(8, Bytes::make(0, b'\x00')), 0),
    "Parse error: lance: column \"c\": a decimal slot past its values",
  )
}

///|
test "a 16-bit float widens its infinity, its subnormal and its sign exactly" {
  @test.assert_eq(half_to_double(0x7C00L), 1.0 / 0.0)
  @test.assert_eq(half_to_double(0xFC00L), -1.0 / 0.0)
  @test.assert_eq(half_to_double(0x3C00L), 1.0)
  @test.assert_eq(half_to_double(0xBC00L), -1.0)
  @test.assert_eq(half_to_double(0x0001L), 5.960464477539063e-08)
  @test.assert_eq(half_to_double(0x8001L), -5.960464477539063e-08)
}

///|
/// The text `to_micros` refuses `count` of `unit` with.
fn micros_text(count : Int64, unit : TimeUnit) -> String {
  let outcome : Result[Int64, @types.DataError] = Ok(
    to_micros(count, unit, "c"),
  ) catch {
    e => Err(e)
  }
  match outcome {
    Ok(_) => "read"
    Err(error) => error.message()
  }
}

///|
test "a count scales within the range of the factor its unit adds, and no further" {
  // A second count multiplies by a million: 9223372036854 is the last
  // that fits, 9223372036855 the first that does not.
  @test.assert_eq(to_micros(9223372036854L, Seconds, "c"), 9223372036854000000L)
  @test.assert_eq(
    to_micros(-9223372036854L, Seconds, "c"),
    -9223372036854000000L,
  )
  @test.assert_eq(
    micros_text(9223372036855L, Seconds),
    "Unsupported: lance: column \"c\": a timestamp or a span past the range a microsecond count reaches",
  )
  @test.assert_eq(
    micros_text(-9223372036855L, Seconds),
    "Unsupported: lance: column \"c\": a timestamp or a span past the range a microsecond count reaches",
  )
  // A millisecond count multiplies by a thousand.
  @test.assert_eq(
    to_micros(9223372036854775L, Millis, "c"),
    9223372036854775000L,
  )
  @test.assert_eq(
    micros_text(9223372036854776L, Millis),
    "Unsupported: lance: column \"c\": a timestamp or a span past the range a microsecond count reaches",
  )
  @test.assert_eq(to_micros(-5L, Micros, "c"), -5L)
  @test.assert_eq(
    micros_text(1001L, Nanos),
    "Unsupported: lance: column \"c\": a nanosecond count that is not a whole microsecond",
  )
  @test.assert_eq(to_micros(2000L, Nanos, "c"), 2L)
}

///|
test "a 32-byte decimal carries its sign in every upper byte" {
  // 1, in 32 bytes.
  let positive = fixed_vals(32, [1L])
  match cell_of(LDecimal(32, 0), positive, 0, "c") {
    Decimal(value) => @test.assert_eq(value.to_string(), "1")
    _ => fail("a 32-byte one read as another cell")
  }
  // -1, in 32 bytes: every byte 0xFF.
  let negative = Bytes::make(32, b'\xFF')
  match cell_of(LDecimal(32, 0), VFixed(256, negative), 0, "c") {
    Decimal(value) => @test.assert_eq(value.to_string(), "-1")
    _ => fail("a 32-byte minus one read as another cell")
  }
}

///|
test "a 32-byte decimal's magnitude carries across its two words" {
  // -2^64: the low word is zero, so the borrow reaches the high word.
  let units : Array[Byte] = []
  for i = 0; i < 32; i = i + 1 {
    units.push(if i < 8 { b'\x00' } else { b'\xFF' })
  }
  let vals = VFixed(256, Bytes::from_array(units))
  match cell_of(LDecimal(32, 0), vals, 0, "c") {
    Decimal(value) =>
      @test.assert_eq(value.to_string(), "-18446744073709551616")
    _ => fail("a 32-byte minus 2^64 read as another cell")
  }
  // 2^64 is the same magnitude, positive.
  let units : Array[Byte] = []
  for i = 0; i < 32; i = i + 1 {
    units.push(if i == 8 { b'\x01' } else { b'\x00' })
  }
  let vals = VFixed(256, Bytes::from_array(units))
  match cell_of(LDecimal(32, 0), vals, 0, "c") {
    Decimal(value) => @test.assert_eq(value.to_string(), "18446744073709551616")
    _ => fail("a 32-byte 2^64 read as another cell")
  }
}
