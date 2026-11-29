// Whitebox tests over the flatbuffer reader and the deletion file's body
// buffers: every bound it checks, and the tables it reads.

///|
/// A flatbuffer table over `values`: each `(field id, value bytes)` placed
/// after the table's header, with a vtable naming its distance. Answers the
/// bytes and the table's position.
fn fb_table(values : Array[(Int32, Bytes)]) -> (Bytes, Int32) {
  let mut slots = 0
  for (id, _) in values {
    if id + 1 > slots {
      slots = id + 1
    }
  }
  let vt_size = 4 + 2 * slots
  let pos = vt_size
  let units : Array[Int32] = []
  // The vtable: its size, the table's size, then each field's distance.
  units.push(vt_size & 0xFF)
  units.push((vt_size >> 8) & 0xFF)
  units.push((pos + 4) & 0xFF)
  units.push(((pos + 4) >> 8) & 0xFF)
  let mut value_at = pos + 4
  let distances : Array[Int32] = []
  for _ in 0..<slots {
    distances.push(0)
  }
  for (id, value) in values {
    distances[id] = value_at - pos
    value_at = value_at + value.length()
  }
  for distance in distances {
    units.push(distance & 0xFF)
    units.push((distance >> 8) & 0xFF)
  }
  // The table's header: its signed distance back to the vtable.
  units.push(pos & 0xFF)
  units.push((pos >> 8) & 0xFF)
  units.push(0)
  units.push(0)
  for (_, value) in values {
    for i = 0; i < value.length(); i = i + 1 {
      units.push(value[i].to_int())
    }
  }
  (bytes_of(units), pos)
}

///|
/// A little-endian 32-bit value.
fn fb_u32(value : Int32) -> Bytes {
  bytes_of([
    value & 0xFF,
    (value >> 8) & 0xFF,
    (value >> 16) & 0xFF,
    (value >> 24) & 0xFF,
  ])
}

///|
/// A little-endian 64-bit value.
fn fb_u64(value : Int64) -> Bytes {
  let wide = value.reinterpret_as_uint64()
  let units : Array[Int32] = []
  for i = 0; i < 8; i = i + 1 {
    units.push(((wide >> (i * 8)) & 0xFFUL).to_int())
  }
  bytes_of(units)
}

///|
/// The text a flatbuffer call refuses with.
fn fb_text(make : () -> Unit raise @types.DataError) -> String {
  let outcome : Result[Unit, @types.DataError] = Ok(make()) catch {
    e => Err(e)
  }
  match outcome {
    Ok(_) => "read"
    Err(error) => error.message()
  }
}

///|
test "a flatbuffer root offset is bounded by its message" {
  @test.assert_eq(
    fb_text(() => ignore(fb_root(Bytes::make(0, b'\x00'), 0))),
    "Parse error: lance: a flatbuffer whose root offset lies outside its message",
  )
  @test.assert_eq(
    fb_text(() => ignore(fb_root(bytes_of([0, 0, 0, 0]), 0))),
    "Parse error: lance: a flatbuffer whose root offset points outside its message",
  )
  let root = fb_root(bytes_of([8, 0, 0, 0, 0, 0, 0, 0, 0]), 0)
  @test.assert_eq(root.pos, 8)
}

///|
test "a table's field is its vtable's distance, when both fit the message" {
  let (bytes, pos) = fb_table([(0, fb_u32(7))])
  let table = Fb::{ bytes, pos, }
  @test.assert_eq(table.field(0), Some(pos + 4))
  let outside = Fb::{ bytes: bytes_of([255, 255, 255, 255]), pos: 0, }
  @test.assert_eq(
    fb_text(() => ignore(outside.field(0))),
    "Parse error: lance: a flatbuffer vtable that lies outside its message",
  )
}

///|
test "a field past its table's vtable, at distance zero, or outside the message reads none or is refused" {
  // A vtable of four bytes names no slot.
  let no_slot = bytes_of([4, 0, 8, 0, 0, 0, 0, 0])
  let fb = Fb::{ bytes: no_slot, pos: 4, }
  @test.assert_eq(fb.u8(0), None)
  // A vtable naming a slot at distance zero.
  let zero = bytes_of([8, 0, 8, 0, 0, 0, 0, 0, 4, 0, 0, 0])
  let fb = Fb::{ bytes: zero, pos: 8, }
  @test.assert_eq(fb.boolean(0), None)
  // A distance past the message, from a vtable that fits it.
  let far = bytes_of([8, 0, 8, 0, 40, 0, 0, 0, 8, 0, 0, 0])
  let fb = Fb::{ bytes: far, pos: 8, }
  @test.assert_eq(
    fb_text(() => ignore(fb.field(0))),
    "Parse error: lance: a flatbuffer field that lies outside its message",
  )
}

///|
test "a vtable whose size, or whose field slot, runs past its message is refused" {
  // A vtable naming forty bytes of itself in a twelve-byte message.
  let wide = bytes_of([40, 0, 8, 0, 0, 0, 0, 0, 8, 0, 0, 0])
  let fb = Fb::{ bytes: wide, pos: 8, }
  @test.assert_eq(
    fb_text(() => ignore(fb.field(0))),
    "Parse error: lance: a flatbuffer vtable that lies outside its message",
  )
  // A five-byte vtable ending at the message's last byte: its one slot
  // would be read one byte past it.
  let odd = bytes_of([248, 255, 255, 255, 0, 0, 0, 0, 5, 0, 0, 0, 0])
  let fb = Fb::{ bytes: odd, pos: 0, }
  @test.assert_eq(
    fb_text(() => ignore(fb.field(0))),
    "Parse error: lance: a flatbuffer vtable that lies outside its message",
  )
}

///|
test "a table's own header outside its message is refused" {
  let fb = Fb::{ bytes: Bytes::make(2, b'\x00'), pos: 0, }
  @test.assert_eq(
    fb_text(() => ignore(fb.field(0))),
    "Parse error: lance: a flatbuffer table that lies outside its message",
  )
}

///|
test "a field narrower than its value is refused, and a byte, a boolean and a word read" {
  let (bytes, pos) = fb_table([
    (0, fb_u64(5L)),
    (1, Bytes::makei(1, _ => b'\x01')),
  ])
  let table = Fb::{ bytes, pos, }
  @test.assert_eq(table.u64(0), Some(5L))
  @test.assert_eq(table.u8(1), Some(1))
  @test.assert_eq(table.boolean(1), Some(true))
  // A value of 64 bits whose last bytes fall outside the message.
  let (short, short_pos) = fb_table([(0, bytes_of([1, 2, 3]))])
  let table = Fb::{ bytes: short, pos: short_pos, }
  @test.assert_eq(
    fb_text(() => ignore(table.u64(0))),
    "Parse error: lance: a flatbuffer field that lies outside its message",
  )
}

///|
test "a table field's offset forward is bounded by its message" {
  // A zero offset names no table.
  let (bytes, pos) = fb_table([(0, fb_u32(0))])
  let table = Fb::{ bytes, pos, }
  @test.assert_eq(
    fb_text(() => ignore(table.table(0))),
    "Parse error: lance: a flatbuffer table offset that points outside its message",
  )
  // A target past the message.
  let (bytes, pos) = fb_table([(0, fb_u32(100))])
  let table = Fb::{ bytes, pos, }
  @test.assert_eq(
    fb_text(() => ignore(table.table(0))),
    "Parse error: lance: a flatbuffer table offset that points outside its message",
  )
}

///|
test "a vector's offset, count and elements are bounded" {
  let (bytes, pos) = fb_table([(0, fb_u32(4))])
  let table = Fb::{ bytes, pos, }
  @test.assert_eq(table.vector(1), None)
  // A vector target that ends before its count.
  let (bytes, pos) = fb_table([(0, fb_u32(100))])
  let table = Fb::{ bytes, pos, }
  @test.assert_eq(
    fb_text(() => ignore(table.vector(0))),
    "Parse error: lance: a flatbuffer vector that lies outside its message",
  )
  // An offset whose sign bit is set points before the message.
  let (bytes, pos) = fb_table([(0, fb_u32(-2147483648))])
  let table = Fb::{ bytes, pos, }
  @test.assert_eq(
    fb_text(() => ignore(table.vector(0))),
    "Parse error: lance: a flatbuffer vector that lies outside its message",
  )
}

///|
test "a vector of tables reads each element's offset" {
  let (bytes, pos) = fb_table([(0, fb_u32(4))])
  let table = Fb::{ bytes, pos, }
  @test.assert_eq(
    fb_text(() => ignore(vector_table(table, table.bytes.length(), 0))),
    "Parse error: lance: a flatbuffer vector that lies outside its message",
  )
  // An element whose offset is zero names no table.
  let zero = bytes_of([0, 0, 0, 0, 0, 0, 0, 0])
  let table = Fb::{ bytes: zero, pos: 0, }
  @test.assert_eq(
    fb_text(() => ignore(vector_table(table, 0, 0))),
    "Parse error: lance: a flatbuffer table offset that points outside its message",
  )
}

///|
test "a position rounds up to the next multiple of eight" {
  @test.assert_eq(round8(0), 0)
  @test.assert_eq(round8(1), 8)
  @test.assert_eq(round8(8), 8)
  @test.assert_eq(round8(9), 16)
}

///|
test "a deletion file's column schema is one non-nullable 32-bit integer" {
  // No field vector.
  let (bytes, pos) = fb_table([])
  let header = Fb::{ bytes, pos, }
  @test.assert_eq(
    fb_text(() => ignore(check_deletion_schema(header))),
    "Parse error: lance: a deletion file whose schema names no column",
  )
}

///|
test "a body buffer is its bytes under its codec, or its declared payload" {
  let plain = bytes_of([1, 2, 3, 4])
  let compressed = @lz4.compress(plain.exact_view())
  let framed : Array[Int32] = []
  for unit in fb_u64(4L) {
    framed.push(unit.to_int())
  }
  for i = 0; i < compressed.length(); i = i + 1 {
    framed.push(compressed[i].to_int())
  }
  let frame = bytes_of(framed)
  @test.assert_eq(
    body_buffer(frame, 0L, frame.length().to_int64(), -1, "d"),
    frame,
  )
  @test.assert_eq(
    body_buffer(frame, 0L, frame.length().to_int64(), CODEC_LZ4, "d"),
    plain,
  )
  @test.assert_eq(
    fb_text(() => {
      ignore(body_buffer(Bytes::make(7, b'\x00'), 0L, 7L, CODEC_LZ4, "d"))
    }),
    "Parse error: lance: the deletion file \"d\": a compressed buffer shorter than its length",
  )
  let negative : Array[Int32] = []
  for unit in fb_u64(-1L) {
    negative.push(unit.to_int())
  }
  for i = 0; i < plain.length(); i = i + 1 {
    negative.push(plain[i].to_int())
  }
  @test.assert_eq(
    body_buffer(
      bytes_of(negative),
      0L,
      negative.length().to_int64(),
      CODEC_LZ4,
      "d",
    ),
    plain,
  )
  @test.assert_eq(
    fb_text(() => {
      ignore(
        body_buffer(
          bytes_of([254, 255, 255, 255, 255, 255, 255, 255]),
          0L,
          8L,
          CODEC_LZ4,
          "d",
        ),
      )
    }),
    "Parse error: lance: the deletion file \"d\": a buffer declaring -2 bytes",
  )
  @test.assert_eq(
    fb_text(() => {
      ignore(body_buffer(frame, 0L, frame.length().to_int64(), 9, "d"))
    }),
    "Unsupported: lance: the deletion file \"d\": the body codec 9",
  )
}

///|
test "a field or a vector place at the message's last bytes is refused" {
  let bytes = bytes_of([8, 0, 8, 0, 6, 0, 0, 0, 8, 0, 0, 0, 0, 0, 0, 0])
  let table = Fb::{ bytes, pos: 8, }
  @test.assert_eq(
    fb_text(() => ignore(table.table(0))),
    "Parse error: lance: a flatbuffer field that lies outside its message",
  )
  @test.assert_eq(
    fb_text(() => ignore(table.vector(0))),
    "Parse error: lance: a flatbuffer vector that lies outside its message",
  )
}

///|
test "a column type's width place at the message's last bytes is refused" {
  let bytes = bytes_of([8, 0, 8, 0, 9, 0, 0, 0, 8, 0, 0, 0, 0, 0, 0, 0, 0, 0])
  let ty = Fb::{ bytes, pos: 8, }
  let width = match ty.field(0) {
    Some(at) => at
    None => fail("the table names no width")
  }
  @test.assert_eq(
    fb_text(() => ignore(check_width_place(ty, width))),
    "Parse error: lance: a flatbuffer field that lies outside its message",
  )
}
