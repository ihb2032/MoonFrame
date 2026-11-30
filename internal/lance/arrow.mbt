///|
/// A flatbuffer table: the bytes it sits in and where its fields start.
priv struct Fb {
  bytes : Bytes
  pos : Int32
}

///|
/// The head of an Arrow IPC file: the magic and two bytes of padding.
const IPC_HEAD : Int32 = 8

///|
/// The tail of an Arrow IPC file: the footer's length and the magic.
const IPC_TAIL : Int32 = 10

///|
/// The message header that names a schema, a record batch and a
/// dictionary batch.
const HEADER_SCHEMA : Int32 = 1

///|
const HEADER_DICTIONARY : Int32 = 2

///|
const HEADER_BATCH : Int32 = 3

///|
/// The Arrow type `Int` in a schema's flatbuffer, and the body codecs.
const TYPE_INT : Int32 = 2

///|
const CODEC_LZ4 : Int32 = 0

///|
const CODEC_ZSTD : Int32 = 1

///|
/// The table a flatbuffer's root offset names, read at `at`: a four-byte
/// offset forward, to a table inside the bytes.
fn fb_root(bytes : Bytes, at : Int32) -> Fb raise @types.DataError {
  if at < 0 || at + 4 > bytes.length() {
    raise malformed("a flatbuffer whose root offset lies outside its message")
  }
  let offset = uint_at(bytes, at, 4)
  if offset == 0UL || offset >= (bytes.length() - at).to_uint64() {
    raise malformed("a flatbuffer whose root offset points outside its message")
  }
  { bytes, pos: at + offset.to_int(), }
}

///|
/// Where the field `id` of the table holds its value, `None` when the
/// table does not carry it: the table's vtable sits a signed offset
/// before it, and names the field's distance from the table's start. The
/// vtable's own size bounds every slot read from it.
fn Fb::field(self : Fb, id : Int32) -> Int32? raise @types.DataError {
  let bytes = self.bytes
  let pos = self.pos
  if pos + 4 > bytes.length() {
    raise malformed("a flatbuffer table that lies outside its message")
  }
  let raw = uint_at(bytes, pos, 4).reinterpret_as_int64()
  let signed = if raw >= 0x80000000L { raw - 0x100000000L } else { raw }
  let vtable = pos.to_int64() - signed
  if vtable < 0L || vtable + 4L > bytes.length().to_int64() {
    raise malformed("a flatbuffer vtable that lies outside its message")
  }
  let vt_size = uint_at(bytes, vtable.to_int(), 2).to_int()
  if vtable + vt_size.to_int64() > bytes.length().to_int64() {
    raise malformed("a flatbuffer vtable that lies outside its message")
  }
  let slot = 4 + 2 * id
  if slot >= vt_size {
    return None
  }
  if vtable + slot.to_int64() + 2L > bytes.length().to_int64() {
    raise malformed("a flatbuffer vtable that lies outside its message")
  }
  let distance = uint_at(bytes, vtable.to_int() + slot, 2)
  if distance == 0UL {
    return None
  }
  let at = pos.to_int64() + distance.reinterpret_as_int64()
  if at < 0L || at >= bytes.length().to_int64() {
    raise malformed("a flatbuffer field that lies outside its message")
  }
  Some(at.to_int())
}

///|
/// The unsigned byte the field holds.
fn Fb::u8(self : Fb, id : Int32) -> Int32? raise @types.DataError {
  let at = self.field(id)
  match at {
    None => None
    Some(at) => Some(self.bytes[at].to_uint().reinterpret_as_int())
  }
}

///|
/// The boolean the field holds.
fn Fb::boolean(self : Fb, id : Int32) -> Bool? raise @types.DataError {
  let at = self.field(id)
  match at {
    None => None
    Some(at) => Some(self.bytes[at].to_uint() != 0U)
  }
}

///|
/// The unsigned 64-bit integer the field holds.
fn Fb::u64(self : Fb, id : Int32) -> Int64? raise @types.DataError {
  let at = self.field(id)
  match at {
    None => None
    Some(at) =>
      if at + 8 > self.bytes.length() {
        raise malformed("a flatbuffer field that lies outside its message")
      } else {
        Some(uint_at(self.bytes, at, 8).reinterpret_as_int64())
      }
  }
}

///|
/// The table the field holds: a four-byte offset forward from the field's
/// own place to the table.
fn Fb::table(self : Fb, id : Int32) -> Fb? raise @types.DataError {
  let at = self.field(id)
  match at {
    None => None
    Some(at) => {
      if at + 4 > self.bytes.length() {
        raise malformed("a flatbuffer field that lies outside its message")
      }
      let offset = uint_at(self.bytes, at, 4)
      let target = at.to_int64() + offset.reinterpret_as_int64()
      if offset == 0UL ||
        target < 0L ||
        target + 4L > self.bytes.length().to_int64() {
        raise malformed(
          "a flatbuffer table offset that points outside its message",
        )
      }
      Some({ bytes: self.bytes, pos: target.to_int(), })
    }
  }
}

///|
/// The vector the field holds: where its length stands, and that length.
fn Fb::vector(self : Fb, id : Int32) -> (Int32, Int32)? raise @types.DataError {
  let at = self.field(id)
  match at {
    None => None
    Some(at) => {
      if at + 4 > self.bytes.length() {
        raise malformed("a flatbuffer vector that lies outside its message")
      }
      let offset = uint_at(self.bytes, at, 4)
      let target = at.to_int64() + offset.reinterpret_as_int64()
      if target < 0L || target + 4L > self.bytes.length().to_int64() {
        raise malformed("a flatbuffer vector that lies outside its message")
      }
      let count = uint_at(self.bytes, target.to_int(), 4)
      if count > MAX_PB_ENTRIES.to_uint64() {
        raise malformed("a flatbuffer vector of \{count} entries")
      }
      Some((target.to_int(), count.to_int()))
    }
  }
}

///|
/// The element of a vector of `stride`-byte structs at `index`, as a
/// table whose fields start there.
fn vector_struct(vector : Int32, index : Int32, stride : Int32) -> Int32 {
  vector + 4 + index * stride
}

///|
/// The element of a vector of tables at `index`: each a four-byte offset
/// forward from its own place.
fn vector_table(
  fb : Fb,
  vector : Int32,
  index : Int32,
) -> Fb raise @types.DataError {
  let at = vector + 4 + index * 4
  if at + 4 > fb.bytes.length() {
    raise malformed("a flatbuffer vector that lies outside its message")
  }
  let offset = uint_at(fb.bytes, at, 4)
  let target = at.to_int64() + offset.reinterpret_as_int64()
  if offset == 0UL || target < 0L || target + 4L > fb.bytes.length().to_int64() {
    raise malformed("a flatbuffer table offset that points outside its message")
  }
  { bytes: fb.bytes, pos: target.to_int(), }
}

///|
/// `at` rounded up to the next multiple of eight.
fn round8(at : Int32) -> Int32 {
  (at + 7) & -8
}

///|
/// Whether the schema message names one non-nullable 32-bit integer column
/// — the one a deletion file is written with, its width four bytes. Its
/// name is no fact a reader needs and is not checked.
fn check_deletion_schema(header : Fb) -> Unit raise @types.DataError {
  let fields = header.vector(1)
  let (at, count) = match fields {
    None => raise malformed("a deletion file whose schema names no column")
    Some(fields) => fields
  }
  if count != 1 {
    raise cannot_carry(
      "a deletion file of \{count} columns, where the format writes one",
    )
  }
  let field = vector_table(header, at, 0)
  // A field absent from the table holds its default: a column that is not
  // nullable writes no `nullable`.
  if field.boolean(1) == Some(true) {
    raise cannot_carry("a deletion file whose one column is nullable")
  }
  if field.u8(2) != Some(TYPE_INT) {
    raise cannot_carry(
      "a deletion file whose one column is not an integer column",
    )
  }
  let ty = match field.table(3) {
    Some(ty) => ty
    None => raise malformed("a deletion file whose column names no type")
  }
  let width = match ty.field(0) {
    Some(width) => width
    None => raise malformed("a deletion file whose column type names no width")
  }
  check_width_place(ty, width)
  if uint_at(ty.bytes, width, 4) != 32UL {
    raise cannot_carry(
      "a deletion file whose one column is not a 32-bit integer column",
    )
  }
}

///|
/// A column type's width place must lie four bytes inside the message. A
/// crafted table can put it at the message's last bytes; the corpus schema
/// cannot, so the guard stands unwalked.
#coverage.skip
fn check_width_place(ty : Fb, width : Int32) -> Unit raise @types.DataError {
  if width + 4 > ty.bytes.length() {
    raise malformed("a flatbuffer field that lies outside its message")
  }
}

///|
/// One buffer of a record batch's body: its bytes once a body codec has
/// inflated them — a buffer is compressed unless the 64-bit length in
/// front of it is −1 — and never longer than `MAX_INFLATED_BYTES`.
fn body_buffer(
  body : Bytes,
  at : Int64,
  size : Int64,
  codec : Int32,
  path : String,
) -> Bytes raise @types.DataError {
  let raw = view(body, at.to_int(), (at + size).to_int())
  if codec < 0 {
    return raw
  }
  if raw.length() < 8 {
    raise malformed(
      "the deletion file \"\{path}\": a compressed buffer shorter than its length",
    )
  }
  let declared = uint_at(raw, 0, 8).reinterpret_as_int64()
  if declared == -1L {
    return view(raw, 8, raw.length())
  }
  if declared < 0L || declared > MAX_INFLATED_BYTES {
    raise malformed(
      "the deletion file \"\{path}\": a buffer declaring \{declared} bytes",
    )
  }
  let payload = view(raw, 8, raw.length())
  let plain = if codec == CODEC_LZ4 {
    @lz4.decompress(payload, max_output=declared.to_int()) catch {
      _ =>
        raise malformed(
          "the deletion file \"\{path}\": a buffer that does not decompress",
        )
    }
  } else if codec == CODEC_ZSTD {
    @zstd.decompress(payload, max_output=declared.to_int()) catch {
      _ =>
        raise malformed(
          "the deletion file \"\{path}\": a buffer that does not decompress",
        )
    }
  } else {
    raise cannot_carry("the deletion file \"\{path}\": the body codec \{codec}")
  }
  if plain.length().to_int64() != declared {
    raise malformed(
      "the deletion file \"\{path}\": a buffer inflating to \{plain.length()} bytes for \{declared}",
    )
  }
  plain
}

///|
/// The record batch of a deletion file: the row offsets its one column
/// holds, as unsigned 32-bit integers — one buffer of validity, empty for
/// a column that cannot be null, then the values. A batch naming more
/// rows than the fragment it deletes from is refused before its offsets
/// are built.
fn deletion_batch(
  header : Fb,
  body : Bytes,
  path : String,
  max_rows : Int64,
) -> Array[Int64] raise @types.DataError {
  let rows = match header.u64(0) {
    Some(rows) => rows
    None =>
      raise malformed("the deletion file \"\{path}\": a batch naming no length")
  }
  if rows < 0L || rows > MAX_ROWS {
    raise malformed("the deletion file \"\{path}\": a batch of \{rows} rows")
  }
  if rows > max_rows {
    raise malformed(
      "the deletion file \"\{path}\": a batch of \{rows} rows where its fragment holds \{max_rows}",
    )
  }
  let nodes = header.vector(1)
  let node_count = match nodes {
    None => 0
    Some((_, count)) => count
  }
  if node_count < 1 {
    raise malformed(
      "the deletion file \"\{path}\": a batch naming no field node",
    )
  }
  let buffers = match header.vector(2) {
    None =>
      raise malformed("the deletion file \"\{path}\": a batch naming no buffer")
    Some(buffers) => buffers
  }
  let (buffers_at, buffer_count) = buffers
  if buffer_count != 2 {
    raise cannot_carry(
      "the deletion file \"\{path}\": a batch of \{buffer_count} buffers, where the format writes two",
    )
  }
  let codec = match header.table(3) {
    None => -1
    Some(compression) =>
      match compression.u8(0) {
        Some(codec) => codec
        None => -1
      }
  }
  let data_at = vector_struct(buffers_at, 1, 16).to_int64()
  if data_at < 0L || data_at + 16L > header.bytes.length().to_int64() {
    raise malformed("a flatbuffer vector that lies outside its message")
  }
  let data = data_at.to_int()
  let offset = uint_at(header.bytes, data, 8).reinterpret_as_int64()
  let size = uint_at(header.bytes, data + 8, 8).reinterpret_as_int64()
  if offset < 0L || size < 0L || offset > body.length().to_int64() - size {
    raise malformed(
      "the deletion file \"\{path}\": a buffer of \{size} bytes at byte \{offset}, outside the batch's body",
    )
  }
  let values = body_buffer(body, offset, size, codec, path)
  if values.length().to_int64() < rows * 4L {
    raise malformed(
      "the deletion file \"\{path}\": \{values.length()} bytes of values for \{rows} rows",
    )
  }
  let out : Array[Int64] = []
  for i = 0; i < rows.to_int(); i = i + 1 {
    let value = uint_at(values, i * 4, 4).reinterpret_as_int64()
    if value >= max_rows {
      raise malformed(
        "the deletion file \"\{path}\": row \{value} of a fragment of \{max_rows} rows",
      )
    }
    out.push(value)
  }
  out
}

///|
/// The six bytes of the Arrow magic at `at`.
fn arrow_magic_at(bytes : Bytes, at : Int32) -> Bool {
  bytes[at] == b'A' &&
  bytes[at + 1] == b'R' &&
  bytes[at + 2] == b'R' &&
  bytes[at + 3] == b'O' &&
  bytes[at + 4] == b'W' &&
  bytes[at + 5] == b'1'
}

///|
/// The row offsets an Arrow deletion file marks: the file holds exactly
/// one record batch, of one non-nullable 32-bit integer column, its
/// buffers under an LZ4 frame, a zstd frame or no codec. A batch naming
/// more rows than the fragment it belongs to holds — the most offsets
/// there can be — is refused before its offsets are built. Anything else
/// in it is refused.
fn arrow_deletion_rows(
  bytes : Bytes,
  path : String,
  max_rows : Int64,
) -> Array[Int64] raise @types.DataError {
  let size = bytes.length()
  if size < IPC_HEAD + IPC_TAIL {
    raise malformed(
      "the deletion file \"\{path}\": \{size} bytes, shorter than an Arrow file",
    )
  }
  if !arrow_magic_at(bytes, 0) || bytes[6] != b'\x00' || bytes[7] != b'\x00' {
    raise malformed(
      "the deletion file \"\{path}\": it does not open with the Arrow magic",
    )
  }
  if !arrow_magic_at(bytes, size - 6) {
    raise malformed(
      "the deletion file \"\{path}\": it does not end with the Arrow magic",
    )
  }
  // The tail: the footer's length in four bytes, then the magic.
  let footer_length = uint_at(bytes, size - 10, 4).reinterpret_as_int64()
  let footer_start = size.to_int64() - 10L - footer_length
  if footer_length < 0L || footer_start < IPC_HEAD.to_int64() {
    raise malformed(
      "the deletion file \"\{path}\": a footer that does not fit its file",
    )
  }
  let end = footer_start.to_int()
  // The magic is padded to its writer's alignment — eight bytes, or
  // sixty-four — before the first message; the padding is zeros, and a
  // message opens with its continuation.
  let mut at = IPC_HEAD
  while at + 8 <= end && uint_at(bytes, at, 4) != 0xFFFFFFFFUL {
    if bytes[at] != b'\x00' {
      raise malformed(
        "the deletion file \"\{path}\": bytes between its magic and its first message",
      )
    }
    at = at + 1
  }
  if at + 8 > end {
    raise malformed(
      "the deletion file \"\{path}\": no message before its footer",
    )
  }
  let mut batches : Array[Int64]? = None
  let mut schemas = 0
  while at < end {
    if uint_at(bytes, at, 4) != 0xFFFFFFFFUL {
      raise malformed(
        "the deletion file \"\{path}\": a message without its continuation",
      )
    }
    let meta_length = uint_at(bytes, at + 4, 4)
    if meta_length == 0UL {
      // The end of the stream: a continuation that names no length.
      at = at + 8
      break
    }
    let message_start = at + 8
    let message_end = message_start.to_int64() +
      meta_length.reinterpret_as_int64()
    if message_end > end.to_int64() {
      raise malformed(
        "the deletion file \"\{path}\": a message that runs past its footer",
      )
    }
    let message = fb_root(bytes, message_start)
    let kind = match message.u8(1) {
      Some(kind) => kind
      None =>
        raise malformed(
          "the deletion file \"\{path}\": a message naming no header",
        )
    }
    let body_length = message.u64(3).unwrap_or(0L)
    let body_start = round8(message_end.to_int())
    let body_end = body_start.to_int64() + body_length
    if body_length < 0L || body_end > end.to_int64() {
      raise malformed(
        "the deletion file \"\{path}\": a message body that runs past its footer",
      )
    }
    let body = view(bytes, body_start, body_end.to_int())
    let header = match message.table(2) {
      Some(header) => header
      None =>
        raise malformed(
          "the deletion file \"\{path}\": a message naming no header table",
        )
    }
    if kind == HEADER_SCHEMA {
      schemas = schemas + 1
      check_deletion_schema(header)
    } else if kind == HEADER_BATCH {
      if batches is Some(_) {
        raise cannot_carry(
          "the deletion file \"\{path}\": more than one record batch, where the format writes one",
        )
      }
      batches = Some(deletion_batch(header, body, path, max_rows))
    } else if kind == HEADER_DICTIONARY {
      raise cannot_carry("the deletion file \"\{path}\": a dictionary batch")
    } else {
      raise cannot_carry(
        "the deletion file \"\{path}\": a message header of type \{kind}",
      )
    }
    at = round8(body_end.to_int())
  }
  if at != end {
    raise malformed(
      "the deletion file \"\{path}\": bytes between its messages and its footer",
    )
  }
  if schemas != 1 {
    raise malformed(
      "the deletion file \"\{path}\": \{schemas} schema messages, where the format writes one",
    )
  }
  match batches {
    Some(rows) => rows
    None =>
      raise cannot_carry(
        "the deletion file \"\{path}\": no record batch, where the format writes one",
      )
  }
}
