// Whitebox tests over a data file's footer, its pages and its encodings:
// the shapes a page's metadata must have and the regions a footer names.

///|
/// Bytes from a list of protobuf fields: `(number, wire, varint, bytes)`,
/// where a wire of 0 writes the varint and 2 the bytes. Every length and
/// number a test writes fits one byte.
fn mk_bytes(fields : Array[(Int32, Int32, UInt64, Bytes)]) -> Bytes {
  let out : Array[Int32] = []
  for (num, wire, value, payload) in fields {
    let tag = if wire == 0 { num << 3 } else { (num << 3) | 2 }
    out.push(tag)
    if wire == 0 {
      out.push(value.to_int())
    } else {
      out.push(payload.length())
      for i = 0; i < payload.length(); i = i + 1 {
        out.push(payload[i].to_int())
      }
    }
  }
  bytes_of(out)
}

///|
/// A text as protobuf field `num`.
fn text_field(num : Int32, text : String) -> Bytes {
  let units : Array[Int32] = []
  for i = 0; i < text.length(); i = i + 1 {
    units.push(text[i].to_int())
  }
  mk_bytes([(num, 2, 0UL, bytes_of(units))])
}

///|
/// The typed message a page's or a column's encoding carries: its type
/// name and its message's bytes.
fn typed(type_url : String, body : Bytes) -> Bytes {
  let any_units : Array[Int32] = []
  let url_bytes = text_field(1, type_url)
  for i = 0; i < url_bytes.length(); i = i + 1 {
    any_units.push(url_bytes[i].to_int())
  }
  let body_field = mk_bytes([(2, 2, 0UL, body)])
  for i = 0; i < body_field.length(); i = i + 1 {
    any_units.push(body_field[i].to_int())
  }
  let any = bytes_of(any_units)
  mk_bytes([(2, 2, 0UL, mk_bytes([(1, 2, 0UL, any)]))])
}

///|
test "an encoding in a deferred buffer, or one naming no encoding, is refused" {
  let deferred = mk_bytes([(1, 0, 0UL, Bytes::make(0, b'\x00'))])
  let outcome : Result[(String, PbMsg), @types.DataError] = Ok(
    typed_message(PbMsg::parse(deferred, 0), 3, "d", "a page"),
  ) catch {
    e => Err(e)
  }
  match outcome {
    Ok(_) => fail("a deferred encoding answered")
    Err(error) =>
      @test.assert_eq(
        error.message(),
        "Unsupported: lance: the data file \"d\": a page whose encoding sits in a deferred buffer",
      )
  }
  let absent = mk_bytes([])
  let outcome : Result[(String, PbMsg), @types.DataError] = Ok(
    typed_message(PbMsg::parse(absent, 0), 3, "d", "a page"),
  ) catch {
    e => Err(e)
  }
  match outcome {
    Ok(_) => fail("an encoding naming no message answered")
    Err(error) =>
      @test.assert_eq(
        error.message(),
        "Unsupported: lance: the data file \"d\": a page naming no encoding",
      )
  }
}

///|
test "a typed message answers its type name and its message" {
  let raw = typed(
    "/lance.encodings.PageLayout",
    mk_bytes([(1, 0, 8UL, Bytes::make(0, b'\x00'))]),
  )
  let (url, body) = typed_message(PbMsg::parse(raw, 0), 3, "d", "a page")
  @test.assert_eq(url, "/lance.encodings.PageLayout")
  @test.assert_eq(body.varint(1), Some(8UL))
}

///|
test "a page that starts at another row than the one due, or names no encoding, is refused" {
  let page = mk_bytes([
    (3, 0, 1UL, Bytes::make(0, b'\x00')),
    (5, 0, 1UL, Bytes::make(0, b'\x00')),
  ])
  let raw = mk_bytes([(2, 2, 0UL, page)])
  let outcome : Result[ColumnDef, @types.DataError] = Ok(
    read_pages(PbMsg::parse(raw, 0), Bytes::make(64, b'\x00'), 64L, "d"),
  ) catch {
    e => Err(e)
  }
  match outcome {
    Ok(_) => fail("a page at row one answered")
    Err(error) =>
      @test.assert_eq(
        error.message(),
        "Parse error: lance: the data file \"d\": a page starting at row 1 where row 0 was due",
      )
  }
  let page = mk_bytes([(3, 0, 1UL, Bytes::make(0, b'\x00'))])
  let raw = mk_bytes([(2, 2, 0UL, page)])
  let outcome : Result[ColumnDef, @types.DataError] = Ok(
    read_pages(PbMsg::parse(raw, 0), Bytes::make(64, b'\x00'), 64L, "d"),
  ) catch {
    e => Err(e)
  }
  match outcome {
    Ok(_) => fail("a page naming no encoding answered")
    Err(error) =>
      @test.assert_eq(
        error.message(),
        "Parse error: lance: the data file \"d\": a page naming no encoding",
      )
  }
}

///|
test "a page buffer outside the file's data is refused" {
  let encoding = typed(
    "/lance.encodings.PageLayout",
    mk_bytes([(1, 0, 8UL, Bytes::make(0, b'\x00'))]),
  )
  let page = mk_bytes([
    (1, 2, 0UL, bytes_of([0x05])),
    (2, 2, 0UL, bytes_of([0x64])),
    (3, 0, 1UL, Bytes::make(0, b'\x00')),
    (4, 2, 0UL, encoding),
  ])
  let raw = mk_bytes([(2, 2, 0UL, page)])
  let outcome : Result[ColumnDef, @types.DataError] = Ok(
    read_pages(PbMsg::parse(raw, 0), Bytes::make(64, b'\x00'), 10L, "d"),
  ) catch {
    e => Err(e)
  }
  match outcome {
    Ok(_) => fail("a page buffer outside the data answered")
    Err(error) =>
      @test.assert_eq(
        error.message(),
        "Parse error: lance: the data file \"d\": a page buffer of 100 bytes at byte 5, outside the data",
      )
  }
}

///|
test "a format's name is its stamp or its numbers" {
  @test.assert_eq(format_of(0, 0), "the legacy format (0.0)")
  @test.assert_eq(format_of(0, 2), "the legacy format (0.2)")
  @test.assert_eq(format_of(0, 3), "2.0")
  @test.assert_eq(format_of(2, 0), "2.0")
  @test.assert_eq(format_of(2, 1), "2.1")
  @test.assert_eq(format_of(2, 3), "2.3")
  @test.assert_eq(format_of(3, 7), "3.7")
}

///|
/// A 64-bit little-endian word as code units.
fn le_word(value : Int32) -> Array[Int32] {
  let out : Array[Int32] = []
  let wide = value.to_int64().reinterpret_as_uint64()
  for i = 0; i < 8; i = i + 1 {
    out.push(((wide >> (i * 8)) & 0xFFUL).to_int())
  }
  out
}

///|
/// A data file's bytes: `body` bytes, a 16-byte table region, and the
/// footer naming where the regions sit.
fn data_file_bytes(
  body : Bytes,
  meta_start : Int32,
  gbo_start : Int32,
  global_count : Int32,
  column_count : Int32,
) -> Bytes {
  data_file_regions(
    body, meta_start, meta_start, gbo_start, global_count, column_count,
  )
}

///|
/// A data file's bytes with each of the footer's three region starts
/// where the arguments put it.
fn data_file_regions(
  body : Bytes,
  meta_start : Int32,
  cmo_start : Int32,
  gbo_start : Int32,
  global_count : Int32,
  column_count : Int32,
) -> Bytes {
  let units : Array[Int32] = []
  for i = 0; i < body.length(); i = i + 1 {
    units.push(body[i].to_int())
  }
  for i = 0; i < 16; i = i + 1 {
    units.push(0)
  }
  for unit in le_word(meta_start) {
    units.push(unit)
  }
  for unit in le_word(cmo_start) {
    units.push(unit)
  }
  for unit in le_word(gbo_start) {
    units.push(unit)
  }
  for
    word_unit in [
      global_count & 0xFF,
      (global_count >> 8) & 0xFF,
      (global_count >> 16) & 0xFF,
      (global_count >> 24) & 0xFF,
    ] {
    units.push(word_unit)
  }
  for
    word_unit in [
      column_count & 0xFF,
      (column_count >> 8) & 0xFF,
      (column_count >> 16) & 0xFF,
      (column_count >> 24) & 0xFF,
    ] {
    units.push(word_unit)
  }
  for unit in [2, 0, 2, 0, 76, 65, 78, 67] {
    units.push(unit)
  }
  bytes_of(units)
}

///|
test "a data file with no global buffer is refused" {
  let bytes = data_file_bytes(Bytes::make(0, b'\x00'), 0, 16, 0, 0)
  let def = DataFileDef::{
    path: "f",
    field_ids: [],
    columns: [],
    major: 2,
    minor: 2,
    base_id: None,
  }
  let outcome : Result[DataFile, @types.DataError] = Ok(
    read_data_file(bytes, "d", def, []),
  ) catch {
    e => Err(e)
  }
  match outcome {
    Ok(_) => fail("a file with no global buffer answered")
    Err(error) =>
      @test.assert_eq(
        error.message(),
        "Parse error: lance: the data file \"d\": no global buffer holds its schema",
      )
  }
}

///|
test "a column-metadata table that does not fit before the global table is refused" {
  // Three region starts 68, 72 and 88 bytes into a 128-byte file: the
  // column table says four columns (64 bytes at byte 68) where only the
  // four bytes up to the global table hold it, and the table runs past the
  // file's end. The distance from the metadata start to the column table's
  // is 68 bytes, enough for the four descriptions, so only the gap to the
  // global table tells the layout does not hold.
  let bytes = data_file_regions(Bytes::make(72, b'\x00'), 0, 68, 72, 1, 4)
  @test.assert_eq(bytes.length(), 128)
  let def = DataFileDef::{
    path: "f",
    field_ids: [],
    columns: [],
    major: 2,
    minor: 2,
    base_id: None,
  }
  let outcome : Result[DataFile, @types.DataError] = Ok(
    read_data_file(bytes, "d", def, []),
  ) catch {
    e => Err(e)
  }
  match outcome {
    Ok(_) => fail("a column table past its global table answered")
    Err(error) =>
      @test.assert_eq(
        error.message(),
        "Parse error: lance: the data file \"d\": a footer naming regions that do not fit its bytes in order",
      )
  }
}

///|
test "a data file whose descriptor names no row count holds zero rows" {
  // The descriptor is empty, at byte 0; the global table at byte 0 names
  // it, and the 16 bytes after the (empty) data hold that table.
  let bytes = data_file_bytes(Bytes::make(0, b'\x00'), 0, 0, 1, 0)
  let def = DataFileDef::{
    path: "f",
    field_ids: [],
    columns: [],
    major: 2,
    minor: 2,
    base_id: None,
  }
  let file = read_data_file(bytes, "d", def, [])
  @test.assert_eq(file.rows, 0L)
  @test.assert_eq(file.columns.length(), 0)
}
