// Whitebox tests over the Arrow deletion file: a real file the reference
// wrote, cut and patched to spell each shape the reader refuses.

///|
/// The corpus's one Arrow deletion file.
fn deletion_file() -> Bytes raise @types.DataError {
  let names = @fs.read_dir(".github/fixtures/lance/reference/delete/_deletions") catch {
    _ => raise malformed("cannot list the deletion fixtures")
  }
  for name in names {
    if name.has_suffix(".arrow") {
      let bytes = @fs.read_file_to_bytes(
        ".github/fixtures/lance/reference/delete/_deletions/\{name}",
      ) catch {
        _ => raise malformed("cannot read the deletion fixture \{name}")
      }
      return bytes
    }
  }
  raise malformed("the deletion fixtures hold no Arrow file")
}

///|
/// `bytes` cut to its first `length` bytes.
fn cut(whole : Bytes, length : Int32) -> Bytes {
  Bytes::makei(length, i => whole[i])
}

///|
/// `bytes` with the little-endian value of `width` bytes at `at`.
fn patched(bytes : Bytes, at : Int32, width : Int32, value : Int64) -> Bytes {
  let wide = value.reinterpret_as_uint64()
  Bytes::makei(bytes.length(), i => {
    if i >= at && i < at + width {
      ((wide >> ((i - at) * 8)) & 0xFFUL).to_byte()
    } else {
      bytes[i]
    }
  })
}

///|
/// `bytes` with every unit of `extra` appended.
fn extended(bytes : Bytes, extra : Bytes) -> Bytes {
  Bytes::makei(bytes.length() + extra.length(), i => {
    if i < bytes.length() {
      bytes[i]
    } else {
      extra[i - bytes.length()]
    }
  })
}

///|
/// `bytes` with `piece` replacing the stretch from `from` to `to`.
fn spliced(bytes : Bytes, from : Int32, to : Int32, piece : Bytes) -> Bytes {
  let out : Array[Byte] = []
  for i = 0; i < from; i = i + 1 {
    out.push(bytes[i])
  }
  for i = 0; i < piece.length(); i = i + 1 {
    out.push(piece[i])
  }
  for i = to; i < bytes.length(); i = i + 1 {
    out.push(bytes[i])
  }
  Bytes::from_array(out)
}

///|
/// The first continuation word at or after the head.
fn first_message(bytes : Bytes) -> Int32 raise @types.DataError {
  let end = footer_start(bytes)
  let mut at = IPC_HEAD
  while at + 8 <= end && uint_at(bytes, at, 4) != 0xFFFFFFFFUL {
    at = at + 1
  }
  if at + 8 > end {
    raise malformed("the fixture holds no message")
  }
  at
}

///|
/// The position the footer's length names.
fn footer_start(bytes : Bytes) -> Int32 raise @types.DataError {
  let length = uint_at(bytes, bytes.length() - IPC_TAIL, 4).reinterpret_as_int64()
  let start = bytes.length().to_int64() - IPC_TAIL.to_int64() - length
  if length < 0L || start < IPC_HEAD.to_int64() {
    raise malformed("the fixture's footer does not fit")
  }
  start.to_int()
}

///|
/// The text a patched deletion file is refused with.
fn arrow_text(bytes : Bytes) -> String {
  let outcome : Result[Array[Int64], @types.DataError] = Ok(
    arrow_deletion_rows(bytes, "d", MAX_ROWS),
  ) catch {
    e => Err(e)
  }
  match outcome {
    Ok(_) => "read"
    Err(error) => error.message()
  }
}

///|
test "a deletion file shorter than an Arrow file, or of broken magic, is refused" {
  let base = deletion_file()
  @test.assert_eq(
    arrow_text(cut(base, 10)),
    "Parse error: lance: the deletion file \"d\": 10 bytes, shorter than an Arrow file",
  )
  @test.assert_eq(
    arrow_text(patched(base, 0, 1, 88L)),
    "Parse error: lance: the deletion file \"d\": it does not open with the Arrow magic",
  )
  @test.assert_eq(
    arrow_text(patched(base, 6, 1, 1L)),
    "Parse error: lance: the deletion file \"d\": it does not open with the Arrow magic",
  )
  @test.assert_eq(
    arrow_text(patched(base, base.length() - 1, 1, 88L)),
    "Parse error: lance: the deletion file \"d\": it does not end with the Arrow magic",
  )
}

///|
test "a deletion file's footer that does not fit, or bytes before its first message, is refused" {
  let base = deletion_file()
  let huge = base.length()
  @test.assert_eq(
    arrow_text(patched(base, base.length() - IPC_TAIL, 4, huge.to_int64())),
    "Parse error: lance: the deletion file \"d\": a footer that does not fit its file",
  )
  @test.assert_eq(
    arrow_text(patched(base, IPC_HEAD, 1, 1L)),
    "Parse error: lance: the deletion file \"d\": bytes between its magic and its first message",
  )
  // A footer that starts where the padding does: no message before it.
  @test.assert_eq(
    arrow_text(
      patched(
        base,
        base.length() - IPC_TAIL,
        4,
        (base.length() - IPC_HEAD - IPC_TAIL).to_int64(),
      ),
    ),
    "Parse error: lance: the deletion file \"d\": no message before its footer",
  )
}

///|
test "a message without its continuation, a length past its footer, or bytes between its messages and footer is refused" {
  let base = deletion_file()
  let first = first_message(base)
  let footer = footer_start(base)
  let after = round8(first + 8 + uint_at(base, first + 4, 4).to_int())
  // One message, then bytes without a continuation.
  let extra = Bytes::make(8, b'\x00')
  let tail_length = base.length() - footer
  let rebuilt = extended(
    spliced(base, after, footer, extra),
    cut(base, base.length()),
  )
  // The footer moves with the insertion; its length field still names the
  // old footer, so the file now ends with the old footer at the new place.
  let new_footer_length = (base.length() - footer - IPC_TAIL).to_int64()
  let placed = patched(
    rebuilt,
    rebuilt.length() - IPC_TAIL,
    4,
    new_footer_length,
  )
  ignore(tail_length)
  @test.assert_eq(
    arrow_text(placed),
    "Parse error: lance: the deletion file \"d\": a message without its continuation",
  )
  // A message whose metadata runs past the footer.
  @test.assert_eq(
    arrow_text(patched(base, first + 4, 4, 1000000L)),
    "Parse error: lance: the deletion file \"d\": a message that runs past its footer",
  )
}

///|
test "a deletion file's record schema is read, and each wrong shape is refused" {
  let base = deletion_file()
  let first = first_message(base)
  let message = fb_root(base, first + 8)
  let header = match message.table(2) {
    Some(header) => header
    None => fail("the fixture's schema message names no header table")
  }
  let (fields_at, count) = match header.vector(1) {
    Some(found) => found
    None => fail("the fixture's schema names no column")
  }
  @test.assert_eq(count, 1)
  @test.assert_eq(
    arrow_text(patched(base, fields_at, 4, 2L)),
    "Unsupported: lance: a deletion file of 2 columns, where the format writes one",
  )
  let field = vector_table(header, fields_at, 0)
  let type_at = match field.table(3) {
    Some(ty) => ty
    None => fail("the fixture's column names no type")
  }
  let width_at = match type_at.field(0) {
    Some(at) => at
    None => fail("the fixture's column type names no width")
  }
  @test.assert_eq(
    arrow_text(patched(base, width_at, 4, 16L)),
    "Unsupported: lance: a deletion file whose one column is not a 32-bit integer column",
  )
  let kind_at = match field.field(2) {
    Some(at) => at
    None => fail("the fixture's column names no type code")
  }
  @test.assert_eq(
    arrow_text(patched(base, kind_at, 1, 3L)),
    "Unsupported: lance: a deletion file whose one column is not an integer column",
  )
  let vtable = vtable_of(field)
  // The nullable slot's distance, pointed at a byte set to one.
  @test.assert_eq(
    arrow_text(patched(base, vtable + 4 + 2 * 1, 2, 4L)),
    "Unsupported: lance: a deletion file whose one column is nullable",
  )
}

///|
/// Where a table's vtable sits.
fn vtable_of(table : Fb) -> Int32 {
  let raw = uint_at(table.bytes, table.pos, 4).reinterpret_as_int64()
  let signed = if raw >= 0x80000000L { raw - 0x100000000L } else { raw }
  (table.pos.to_int64() - signed).to_int()
}

///|
test "a deletion batch names its rows, nodes, buffers and body" {
  let base = deletion_file()
  let first = first_message(base)
  let footer = footer_start(base)
  let at = round8(first + 8 + uint_at(base, first + 4, 4).to_int())
  let batch = fb_root(base, at + 8)
  // The fixture's second message is its one record batch.
  let header = match batch.table(2) {
    Some(header) => header
    None => fail("the fixture's batch names no header table")
  }
  let vtable = vtable_of(header)
  ignore(footer)
  // No row count.
  @test.assert_eq(
    arrow_text(patched(base, vtable + 4, 2, 0L)),
    "Parse error: lance: the deletion file \"d\": a batch naming no length",
  )
  let rows_at = match header.field(0) {
    Some(at) => at
    None => fail("the fixture's batch names no row count")
  }
  @test.assert_eq(
    arrow_text(patched(base, rows_at, 8, 4294967295L)),
    "Parse error: lance: the deletion file \"d\": a batch of 4294967295 rows",
  )
  @test.assert_eq(
    arrow_text(patched(base, vtable + 4 + 2 * 1, 2, 0L)),
    "Parse error: lance: the deletion file \"d\": a batch naming no field node",
  )
  @test.assert_eq(
    arrow_text(patched(base, vtable + 4 + 2 * 2, 2, 0L)),
    "Parse error: lance: the deletion file \"d\": a batch naming no buffer",
  )
  let (buffers_at, count) = match header.vector(2) {
    Some(found) => found
    None => fail("the fixture's batch names no buffer vector")
  }
  @test.assert_eq(count, 2)
  @test.assert_eq(
    arrow_text(patched(base, buffers_at, 4, 1L)),
    "Unsupported: lance: the deletion file \"d\": a batch of 1 buffers, where the format writes two",
  )
  let value_entry = vector_struct(buffers_at, 1, 16)
  let far = patched(
    patched(base, value_entry, 8, 100000L),
    value_entry + 8,
    8,
    0L,
  )
  @test.assert_eq(
    arrow_text(far),
    "Parse error: lance: the deletion file \"d\": a buffer of 0 bytes at byte 100000, outside the batch's body",
  )
  ignore(at)
  ignore(batch)
}

///|
test "a message naming no kind, body or header table, or of another kind, is refused" {
  let base = deletion_file()
  let first = first_message(base)
  let schema = fb_root(base, first + 8)
  let schema_vtable = vtable_of(schema)
  @test.assert_eq(
    arrow_text(patched(base, schema_vtable + 4 + 2 * 1, 2, 0L)),
    "Parse error: lance: the deletion file \"d\": a message naming no header",
  )
  let batch_at = round8(first + 8 + uint_at(base, first + 4, 4).to_int())
  let batch = fb_root(base, batch_at + 8)
  let vtable = vtable_of(batch)
  let body_at = match batch.field(3) {
    Some(at) => at
    None => fail("the fixture's batch names no body length")
  }
  @test.assert_eq(
    arrow_text(patched(base, body_at, 8, 1000000L)),
    "Parse error: lance: the deletion file \"d\": a message body that runs past its footer",
  )
  @test.assert_eq(
    arrow_text(patched(base, vtable + 4 + 2 * 2, 2, 0L)),
    "Parse error: lance: the deletion file \"d\": a message naming no header table",
  )
  let kind_at = match batch.field(1) {
    Some(at) => at
    None => fail("the fixture's batch names no kind")
  }
  @test.assert_eq(
    arrow_text(patched(base, kind_at, 1, 2L)),
    "Unsupported: lance: the deletion file \"d\": a dictionary batch",
  )
  @test.assert_eq(
    arrow_text(patched(base, kind_at, 1, 9L)),
    "Unsupported: lance: the deletion file \"d\": a message header of type 9",
  )
}

///|
/// The base file with `copy_from..copy_to` inserted again before its footer.
fn duplicated(
  base : Bytes,
  copy_from : Int32,
  copy_to : Int32,
) -> Bytes raise @types.DataError {
  let footer = footer_start(base)
  let piece = Bytes::makei(copy_to - copy_from, i => base[copy_from + i])
  let spliced_bytes = spliced(base, copy_to, footer, piece)
  let footer_length = (base.length() - footer - IPC_TAIL).to_int64()
  patched(spliced_bytes, spliced_bytes.length() - IPC_TAIL, 4, footer_length)
}

///|
test "a deletion file of too many schema messages, bytes before its footer, or no record batch is refused" {
  let base = deletion_file()
  let first = first_message(base)
  let schema_end = round8(first + 8 + uint_at(base, first + 4, 4).to_int())
  // A second schema message: two schemas, no batch.
  @test.assert_eq(
    arrow_text(duplicated(base, first, schema_end)),
    "Parse error: lance: the deletion file \"d\": 2 schema messages, where the format writes one",
  )
  // A second batch message: two batches.
  @test.assert_eq(
    arrow_text(
      duplicated(
        base,
        schema_end,
        round8(
          round8(schema_end + 8 + uint_at(base, schema_end + 4, 4).to_int()) +
          fb_root(base, schema_end + 8).u64(3).unwrap_or(0L).to_int(),
        ),
      ),
    ),
    "Unsupported: lance: the deletion file \"d\": more than one record batch, where the format writes one",
  )
  // A zero-length continuation and a stray byte before the footer.
  let stray : Array[Int32] = [255, 255, 255, 255, 0, 0, 0, 0, 0]
  @test.assert_eq(
    arrow_text(with_tail(base, bytes_of(stray))),
    "Parse error: lance: the deletion file \"d\": bytes between its messages and its footer",
  )
  @test.assert_eq(
    arrow_text(without_batch(base)),
    "Unsupported: lance: the deletion file \"d\": no record batch, where the format writes one",
  )
}

///|
test "a flatbuffer vector of more entries than the budget is refused" {
  let bytes = bytes_of([
    8, 0, 8, 0, 4, 0, 0, 0, 8, 0, 0, 0, 4, 0, 0, 0, 1, 0, 16, 0, 0, 0, 0, 0,
  ])
  let table = Fb::{ bytes, pos: 8, }
  @test.assert_eq(
    fb_text(() => ignore(table.vector(0))),
    "Parse error: lance: a flatbuffer vector of 1048577 entries",
  )
}

///|
test "a body buffer that does not decompress, or of another length, is refused" {
  let junk : Array[Int32] = []
  for unit in fb_u64(4L) {
    junk.push(unit.to_int())
  }
  junk.push(9)
  junk.push(9)
  @test.assert_eq(
    fb_text(() => {
      ignore(
        body_buffer(
          bytes_of(junk),
          0L,
          junk.length().to_int64(),
          CODEC_LZ4,
          "d",
        ),
      )
    }),
    "Parse error: lance: the deletion file \"d\": a buffer that does not decompress",
  )
  @test.assert_eq(
    fb_text(() => {
      ignore(
        body_buffer(
          bytes_of(junk),
          0L,
          junk.length().to_int64(),
          CODEC_ZSTD,
          "d",
        ),
      )
    }),
    "Parse error: lance: the deletion file \"d\": a buffer that does not decompress",
  )
  let plain = bytes_of([1, 2, 3, 4])
  let compressed = @lz4.compress(plain.exact_view())
  let frame : Array[Int32] = []
  for unit in fb_u64(5L) {
    frame.push(unit.to_int())
  }
  for i = 0; i < compressed.length(); i = i + 1 {
    frame.push(compressed[i].to_int())
  }
  @test.assert_eq(
    fb_text(() => {
      ignore(
        body_buffer(
          bytes_of(frame),
          0L,
          frame.length().to_int64(),
          CODEC_LZ4,
          "d",
        ),
      )
    }),
    "Parse error: lance: the deletion file \"d\": a buffer inflating to 4 bytes for 5",
  )
}

///|
test "a deletion batch of fewer value bytes than its rows is refused" {
  let (head, pos) = fb_table([(0, fb_u64(1L)), (1, fb_u32(0)), (2, fb_u32(0))])
  // The field values sit after the table's four-byte header, in id order.
  let node_at = head.length()
  let node : Array[Int32] = [1, 0, 0, 0]
  for _ in 0..<16 {
    node.push(0)
  }
  let buffers_at = node_at + node.length()
  let buffers : Array[Int32] = [2, 0, 0, 0]
  for _ in 0..<32 {
    buffers.push(0)
  }
  let whole : Array[Int32] = []
  for i = 0; i < head.length(); i = i + 1 {
    whole.push(head[i].to_int())
  }
  let node_field = pos + 4 + 8
  let buffer_field = node_field + 4
  for i = 0; i < node.length(); i = i + 1 {
    whole.push(node[i])
  }
  for i = 0; i < buffers.length(); i = i + 1 {
    whole.push(buffers[i])
  }
  let bytes = bytes_of(whole)
  let bytes = patched(bytes, node_field, 4, (node_at - node_field).to_int64())
  let bytes = patched(
    bytes,
    buffer_field,
    4,
    (buffers_at - buffer_field).to_int64(),
  )
  let header = PbMsg::parse(Bytes::make(0, b'\x00'), 0)
  ignore(header)
  let outcome : Result[Array[Int64], @types.DataError] = Ok(
    deletion_batch(
      fb_table_header(bytes, pos),
      Bytes::make(0, b'\x00'),
      "d",
      MAX_ROWS,
    ),
  ) catch {
    e => Err(e)
  }
  match outcome {
    Ok(_) => fail("a batch of no value bytes answered")
    Err(error) =>
      @test.assert_eq(
        error.message(),
        "Parse error: lance: the deletion file \"d\": 0 bytes of values for 1 rows",
      )
  }
}

///|
test "a deletion batch's value past its fragment is refused" {
  let (head, pos) = fb_table([(0, fb_u64(1L)), (1, fb_u32(0)), (2, fb_u32(0))])
  let node_at = head.length()
  let node : Array[Int32] = [1, 0, 0, 0]
  for _ in 0..<16 {
    node.push(0)
  }
  let buffers_at = node_at + node.length()
  let buffers : Array[Int32] = [2, 0, 0, 0]
  for _ in 0..<32 {
    buffers.push(0)
  }
  // The second buffer is the values: one four-byte row; the body spells 5.
  buffers[28] = 4
  let whole : Array[Int32] = []
  for i = 0; i < head.length(); i = i + 1 {
    whole.push(head[i].to_int())
  }
  let node_field = pos + 4 + 8
  let buffer_field = node_field + 4
  for i = 0; i < node.length(); i = i + 1 {
    whole.push(node[i])
  }
  for i = 0; i < buffers.length(); i = i + 1 {
    whole.push(buffers[i])
  }
  let bytes = bytes_of(whole)
  let bytes = patched(bytes, node_field, 4, (node_at - node_field).to_int64())
  let bytes = patched(
    bytes,
    buffer_field,
    4,
    (buffers_at - buffer_field).to_int64(),
  )
  let outcome : Result[Array[Int64], @types.DataError] = Ok(
    deletion_batch(fb_table_header(bytes, pos), b"\x05\x00\x00\x00", "d", 2L),
  ) catch {
    e => Err(e)
  }
  match outcome {
    Ok(_) => fail("a deletion value past its fragment answered")
    Err(error) =>
      @test.assert_eq(
        error.message(),
        "Parse error: lance: the deletion file \"d\": row 5 of a fragment of 2 rows",
      )
  }
}

///|
test "a deletion batch whose second buffer lies outside its message is refused" {
  let (head, pos) = fb_table([(0, fb_u64(1L)), (1, fb_u32(0)), (2, fb_u32(0))])
  // The field values sit after the table's four-byte header, in id order.
  let node_at = head.length()
  let node : Array[Int32] = [1, 0, 0, 0]
  for _ in 0..<16 {
    node.push(0)
  }
  let buffers_at = node_at + node.length()
  // A buffers vector of two entries with no entry after its count.
  let buffers : Array[Int32] = [2, 0, 0, 0]
  let whole : Array[Int32] = []
  for i = 0; i < head.length(); i = i + 1 {
    whole.push(head[i].to_int())
  }
  let node_field = pos + 4 + 8
  let buffer_field = node_field + 4
  for i = 0; i < node.length(); i = i + 1 {
    whole.push(node[i])
  }
  for i = 0; i < buffers.length(); i = i + 1 {
    whole.push(buffers[i])
  }
  let bytes = bytes_of(whole)
  let bytes = patched(bytes, node_field, 4, (node_at - node_field).to_int64())
  let bytes = patched(
    bytes,
    buffer_field,
    4,
    (buffers_at - buffer_field).to_int64(),
  )
  let outcome : Result[Array[Int64], @types.DataError] = Ok(
    deletion_batch(
      fb_table_header(bytes, pos),
      Bytes::make(0, b'\x00'),
      "d",
      MAX_ROWS,
    ),
  ) catch {
    e => Err(e)
  }
  match outcome {
    Ok(_) => fail("a batch with no second buffer answered")
    Err(error) =>
      @test.assert_eq(
        error.message(),
        "Parse error: lance: a flatbuffer vector that lies outside its message",
      )
  }
}

///|
test "a deletion batch of more rows than its fragment holds is refused" {
  let (bytes, pos) = fb_table([(0, fb_u64(2L))])
  let outcome : Result[Array[Int64], @types.DataError] = Ok(
    deletion_batch(
      fb_table_header(bytes, pos),
      Bytes::make(0, b'\x00'),
      "d",
      1L,
    ),
  ) catch {
    e => Err(e)
  }
  match outcome {
    Ok(_) => fail("a batch of two rows in a fragment of one answered")
    Err(error) =>
      @test.assert_eq(
        error.message(),
        "Parse error: lance: the deletion file \"d\": a batch of 2 rows where its fragment holds 1",
      )
  }
}

///|
/// A table read from `bytes` at `pos`.
fn fb_table_header(bytes : Bytes, pos : Int32) -> Fb {
  { bytes, pos, }
}

///|
/// The base file with `inserted` put between its first message and its
/// footer, the footer's length left as it was.
fn with_tail(base : Bytes, inserted : Bytes) -> Bytes raise @types.DataError {
  let first = first_message(base)
  let after = round8(first + 8 + uint_at(base, first + 4, 4).to_int())
  let footer = footer_start(base)
  let spliced_bytes = spliced(base, after, footer, inserted)
  let footer_length = (base.length() - footer - IPC_TAIL).to_int64()
  patched(spliced_bytes, spliced_bytes.length() - IPC_TAIL, 4, footer_length)
}

///|
/// The base file with its record batch message left out.
fn without_batch(base : Bytes) -> Bytes raise @types.DataError {
  let first = first_message(base)
  let after = round8(first + 8 + uint_at(base, first + 4, 4).to_int())
  let footer = footer_start(base)
  let spliced_bytes = spliced(base, after, footer, Bytes::make(0, b'\x00'))
  let footer_length = (base.length() - footer - IPC_TAIL).to_int64()
  patched(spliced_bytes, spliced_bytes.length() - IPC_TAIL, 4, footer_length)
}

///|
test "a deletion file's field type may be absent, or name no width" {
  let base = deletion_file()
  let first = first_message(base)
  let message = fb_root(base, first + 8)
  let header = match message.table(2) {
    Some(header) => header
    None => fail("the fixture's schema names no header table")
  }
  let (fields_at, _) = match header.vector(1) {
    Some(found) => found
    None => fail("the fixture's schema names no column")
  }
  let field = vector_table(header, fields_at, 0)
  let vtable = vtable_of(field)
  @test.assert_eq(
    arrow_text(patched(base, vtable + 4 + 2 * 3, 2, 0L)),
    "Parse error: lance: a deletion file whose column names no type",
  )
  let type_at = match field.table(3) {
    Some(ty) => ty
    None => fail("the fixture's column names no type")
  }
  let type_vtable = vtable_of(type_at)
  @test.assert_eq(
    arrow_text(patched(base, type_vtable + 4, 2, 0L)),
    "Parse error: lance: a deletion file whose column type names no width",
  )
}

///|
test "a deletion batch's compression table names its codec" {
  let (head, pos) = fb_table([
    (0, fb_u64(1L)),
    (1, fb_u32(0)),
    (2, fb_u32(0)),
    (3, fb_u32(0)),
  ])
  let node_at = head.length()
  let node : Array[Int32] = [1, 0, 0, 0]
  for _ in 0..<16 {
    node.push(0)
  }
  let buffers_at = node_at + node.length()
  let buffers : Array[Int32] = [2, 0, 0, 0]
  for _ in 0..<32 {
    buffers.push(0)
  }
  let compression_at = buffers_at + buffers.length()
  let (compression, compression_pos) = fb_table([(0, bytes_of([0]))])
  let whole : Array[Int32] = []
  for i = 0; i < head.length(); i = i + 1 {
    whole.push(head[i].to_int())
  }
  for i = 0; i < node.length(); i = i + 1 {
    whole.push(node[i])
  }
  for i = 0; i < buffers.length(); i = i + 1 {
    whole.push(buffers[i])
  }
  for i = 0; i < compression.length(); i = i + 1 {
    whole.push(compression[i].to_int())
  }
  let node_field = pos + 4 + 8
  let buffer_field = node_field + 4
  let compression_field = buffer_field + 4
  let bytes = bytes_of(whole)
  let bytes = patched(bytes, node_field, 4, (node_at - node_field).to_int64())
  let bytes = patched(
    bytes,
    buffer_field,
    4,
    (buffers_at - buffer_field).to_int64(),
  )
  let bytes = patched(
    bytes,
    compression_field,
    4,
    (compression_at + compression_pos - compression_field).to_int64(),
  )
  let outcome : Result[Array[Int64], @types.DataError] = Ok(
    deletion_batch(
      fb_table_header(bytes, pos),
      Bytes::make(0, b'\x00'),
      "d",
      MAX_ROWS,
    ),
  ) catch {
    e => Err(e)
  }
  match outcome {
    Ok(_) => fail("a compressed batch of no body answered")
    Err(error) =>
      @test.assert_eq(
        error.message(),
        "Parse error: lance: the deletion file \"d\": a compressed buffer shorter than its length",
      )
  }
}

///|
test "a deletion batch's compression table naming no codec is no compression" {
  let (head, pos) = fb_table([
    (0, fb_u64(1L)),
    (1, fb_u32(0)),
    (2, fb_u32(0)),
    (3, fb_u32(0)),
  ])
  let node_at = head.length()
  let node : Array[Int32] = [1, 0, 0, 0]
  for _ in 0..<16 {
    node.push(0)
  }
  let buffers_at = node_at + node.length()
  let buffers : Array[Int32] = [2, 0, 0, 0]
  for _ in 0..<32 {
    buffers.push(0)
  }
  let compression_at = buffers_at + buffers.length()
  let (compression, compression_pos) = fb_table([])
  let whole : Array[Int32] = []
  for i = 0; i < head.length(); i = i + 1 {
    whole.push(head[i].to_int())
  }
  for i = 0; i < node.length(); i = i + 1 {
    whole.push(node[i])
  }
  for i = 0; i < buffers.length(); i = i + 1 {
    whole.push(buffers[i])
  }
  for i = 0; i < compression.length(); i = i + 1 {
    whole.push(compression[i].to_int())
  }
  let node_field = pos + 4 + 8
  let buffer_field = node_field + 4
  let compression_field = buffer_field + 4
  let bytes = bytes_of(whole)
  let bytes = patched(bytes, node_field, 4, (node_at - node_field).to_int64())
  let bytes = patched(
    bytes,
    buffer_field,
    4,
    (buffers_at - buffer_field).to_int64(),
  )
  let bytes = patched(
    bytes,
    compression_field,
    4,
    (compression_at + compression_pos - compression_field).to_int64(),
  )
  let outcome : Result[Array[Int64], @types.DataError] = Ok(
    deletion_batch(
      fb_table_header(bytes, pos),
      Bytes::make(0, b'\x00'),
      "d",
      MAX_ROWS,
    ),
  ) catch {
    e => Err(e)
  }
  match outcome {
    Ok(_) => fail("a batch of no codec answered")
    Err(error) =>
      @test.assert_eq(
        error.message(),
        "Parse error: lance: the deletion file \"d\": 0 bytes of values for 1 rows",
      )
  }
}
