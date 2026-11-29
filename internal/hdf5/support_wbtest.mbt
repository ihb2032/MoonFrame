// The whitebox tests' support: a byte builder for the synthetic structures
// the tests read, a file over bytes of their own making, the text of a
// refusal, and the spellings a datatype and a dataspace are compared by.

///|
/// Bytes under construction: appended one field at a time, then taken as
/// a `Bytes`.
struct Put {
  bytes : Array[Byte]
}

///|
/// An empty builder.
fn Put::new() -> Put {
  { bytes: [], }
}

///|
/// One byte.
fn Put::byte(self : Put, value : Int32) -> Put {
  self.bytes.push((value & 0xFF).to_uint64().to_byte())
  self
}

///|
/// The low `width` bytes of `value`, little-endian.
fn Put::le(self : Put, width : Int32, value : Int64) -> Put {
  for i in 0..<width {
    let shift = i * 8
    ignore(self.byte(((value >> shift.to_int()) & 0xFFL).to_int()))
  }
  self
}

///|
/// A length of the file's own width: eight bytes.
fn Put::wide(self : Put, value : Int64) -> Put {
  self.le(8, value)
}

///|
/// Four bytes.
fn Put::u32(self : Put, value : Int32) -> Put {
  self.le(4, value.to_int64())
}

///|
/// Two bytes.
fn Put::u16(self : Put, value : Int32) -> Put {
  self.le(2, value.to_int64())
}

///|
/// `count` bytes of `value`.
fn Put::fill(self : Put, count : Int32, value : Int32) -> Put {
  for _ in 0..<count {
    ignore(self.byte(value))
  }
  self
}

///|
/// A text, as its ASCII bytes.
fn Put::text(self : Put, value : String) -> Put {
  for unit in value.code_units() {
    ignore(self.byte(unit.to_int()))
  }
  self
}

///|
/// Another builder's bytes.
fn Put::put(self : Put, other : Put) -> Put {
  for b in other.bytes {
    self.bytes.push(b)
  }
  self
}

///|
/// The bytes of a view.
fn Put::raw(self : Put, other : BytesView) -> Put {
  for i in 0..<other.length() {
    self.bytes.push(other[i])
  }
  self
}

///|
/// The bytes built.
fn Put::bytes(self : Put) -> Bytes {
  Bytes::from_array(self.bytes)
}

///|
/// A file over `bytes`: addresses and lengths eight bytes wide, counted
/// from byte zero, the root at byte zero.
fn over(bytes : Bytes) -> File {
  { bytes, base: 0, off: 8, len: 8, root: 0, }
}

///|
/// The text of the refusal a call answers, or `answered` when it does not
/// refuse.
fn refused(call : () -> Unit raise @types.DataError) -> String {
  let outcome : Result[Unit, @types.DataError] = Ok(call()) catch {
    e => Err(e)
  }
  match outcome {
    Ok(_) => "answered"
    Err(error) => error.message()
  }
}

///|
/// A fixture of the corpus, which must be there.
fn corpus(name : String) -> Bytes raise @types.DataError {
  let path = ".github/fixtures/hdf5/reference/\{name}"
  @fs.read_file_to_bytes(path) catch {
    _ => raise bad("cannot read the fixture \{path}")
  }
}

///|
/// A datatype as text, for a comparison.
fn spelled_dtype(dtype : DType) -> String {
  match dtype {
    Integer(width, signed, big) => "Integer \{width} \{signed} \{big}"
    Real(width, big) => "Real \{width} \{big}"
    Flag => "Flag"
    Choice(base) => "Choice(\{spelled_dtype(base)})"
    Text(width) => "Text \{width}"
    VlenText => "VlenText"
    Array(count, base) => "Array \{count} of (\{spelled_dtype(base)})"
    Compound(size, members) =>
      "Compound \{size} of \{members.map(part => part.name + "@" + part.offset.to_string()).join(", ")}"
  }
}

///|
/// A dataspace as text, for a comparison.
fn spelled_space(space : Space) -> String {
  "\{space.dims.map(dim => dim.to_string()).join("x")}: \{space.elements}"
}

///|
/// A datatype message: the class, the class bit field and the size, then
/// the class's own properties. The version is the high nibble of the
/// first byte; the class the low one and the second byte.
fn datatype_message(
  version : Int32,
  class : Int32,
  bits : Int32,
  size : Int32,
  properties : Put,
) -> Put {
  datatype_message_wide(version, class, bits, size.to_int64(), properties)
}

///|
/// A datatype message whose size is spelled as a 64-bit count: the version
/// and the class in one byte, the class bit field in three, the size in
/// four, then the properties.
fn datatype_message_wide(
  version : Int32,
  class : Int32,
  bits : Int32,
  size : Int64,
  properties : Put,
) -> Put {
  let head = Put::new()
  ignore(head.byte((version << 4) | class))
  ignore(head.le(3, bits.to_int64()))
  ignore(head.le(4, size))
  head.put(properties)
}

///|
/// The properties of a signed little-endian integer of `width` bytes, as
/// the library spells them in a version 1 message.
fn integer_properties(precision : Int32) -> Put {
  let p = Put::new()
  ignore(p.u16(0))
  ignore(p.u16(precision))
  p
}

///|
/// A signed little-endian integer of `width` bytes as a whole message.
fn integer_type(width : Int32) -> Put {
  datatype_message(1, 0, 8, width, integer_properties(width * 8))
}

///|
/// The properties of a little-endian IEEE 754 double, as the library
/// spells them: the bit offset and the precision two bytes each, the four
/// places and sizes one byte each, and a four-byte bias.
fn double_properties() -> Put {
  let p = Put::new()
  ignore(p.u16(0))
  ignore(p.u16(64))
  ignore(p.byte(52))
  ignore(p.byte(11))
  ignore(p.byte(0))
  ignore(p.byte(52))
  ignore(p.le(4, 1023L))
  p
}

///|
/// A double as a whole message.
fn double_type() -> Put {
  datatype_message(1, 1, 0, 8, double_properties())
}

///|
/// A version 2 dataspace message of `rank` dimensions of the sizes named.
fn dataspace_message(rank : Int32, dims : Array[Int64]) -> Put {
  let p = Put::new()
  ignore(p.byte(2))
  ignore(p.byte(rank))
  ignore(p.byte(0))
  ignore(p.byte(1))
  for dim in dims {
    ignore(p.wide(dim))
  }
  p
}

///|
/// The dataspace a message spells, as text; or its refusal.
fn parsed_space(message : Put) -> String {
  let file = over(message.bytes())
  let r = file.reader(0)
  let outcome : Result[Space, @types.DataError] = Ok(dataspace(r)) catch {
    e => Err(e)
  }
  match outcome {
    Ok(space) => spelled_space(space)
    Err(error) => error.message()
  }
}

///|
/// The datatype a message spells, as text; or its refusal.
fn parsed_type(message : Put) -> String {
  let file = over(message.bytes())
  let r = file.reader(0)
  let outcome : Result[DType, @types.DataError] = Ok(datatype(r, 0)) catch {
    e => Err(e)
  }
  match outcome {
    Ok(dtype) => spelled_dtype(dtype)
    Err(error) => error.message()
  }
}

///|
/// The layout a message of the kind spells, as text; or its refusal.
fn parsed_layout(message : Put, kind : Int32, flags : Int32) -> String {
  let bytes = message.bytes()
  // The file reaches past every address a message of the tests names.
  let file = over(Put::new().put(message).fill(2048, 0).bytes())
  let message = Message::{ kind, flags, at: 0, end: bytes.length(), }
  let outcome : Result[Layout, @types.DataError] = Ok(
    read_layout(file, message),
  ) catch {
    e => Err(e)
  }
  match outcome {
    Ok(store) =>
      "v\{store.version} class \{store.kind} address \{store.address} dims \{store.dims.map(dim => dim.to_string()).join("x")} index \{store.index} at \{store.index_at} size \{store.size} mask \{store.mask} data \{store.data_at}..\{store.data_end}"
    Err(error) => error.message()
  }
}

///|
/// The filter pipeline a message spells, as text; or its refusal.
fn parsed_pipeline(message : Put, flags : Int32) -> String {
  let bytes = message.bytes()
  let file = over(bytes)
  let message = Message::{ kind: 0x0B, flags, at: 0, end: bytes.length(), }
  let outcome : Result[Array[Filter], @types.DataError] = Ok(
    pipeline(file, message),
  ) catch {
    e => Err(e)
  }
  match outcome {
    Ok(filters) =>
      filters
      .map(f => {
        "\{f.id} \{f.optional} \{f.data.map(v => v.to_string()).join(",")}"
      })
      .join("; ")
    Err(error) => error.message()
  }
}

///|
/// The refusal the fill value message of the kind and flags spells, over
/// bytes; `answered` when the fill value reads as zero.
fn parsed_fill(message : Put, kind : Int32, flags : Int32) -> String {
  let bytes = message.bytes()
  let file = over(bytes)
  let header = Header::{
    messages: [{ kind, flags, at: 0, end: bytes.length(), }],
  }
  refused(() => ignore(fill(file, header)))
}

///|
/// The messages a version 1 object header spells, as text; or its
/// refusal. Each message is (type, flags, data).
fn header_v1_messages(
  messages : Array[(Int32, Int32, Put)],
  block_size : Int32,
) -> String {
  let file = over(header_v1_bytes(messages, block_size))
  let outcome : Result[Header, @types.DataError] = Ok(header(file, 0)) catch {
    e => Err(e)
  }
  match outcome {
    Ok(found) =>
      found.messages.map(m => "\{m.kind}@\{m.at}..\{m.end}").join(" ")
    Err(error) => error.message()
  }
}

///|
/// The bytes of a version 1 object header at byte zero: the prefix, then
/// each message's eight-byte prefix and its data.
fn header_v1_bytes(
  messages : Array[(Int32, Int32, Put)],
  block_size : Int32,
) -> Bytes {
  let p = Put::new()
  ignore(p.byte(1))
  ignore(p.fill(7, 0))
  ignore(p.u32(block_size))
  ignore(p.fill(4, 0))
  for (kind, flags, data) in messages {
    ignore(p.u16(kind))
    ignore(p.u16(data.bytes().length()))
    ignore(p.byte(flags))
    ignore(p.fill(3, 0))
    ignore(p.put(data))
  }
  p.bytes()
}

///|
/// The header a version 2 object header spells over `flags`, with the
/// messages built by `messages` after the chunk's size field; the chunk's
/// size is the messages' length. Answers the messages as text, or the
/// refusal.
fn header_v2_messages(flags : Int32, messages : Put) -> String {
  let body = messages.bytes()
  let p = Put::new()
  ignore(p.text("OHDR"))
  ignore(p.byte(2))
  ignore(p.byte(flags))
  if (flags & 16) != 0 {
    ignore(p.u16(8))
    ignore(p.u16(6))
  }
  if (flags & 32) != 0 {
    ignore(p.fill(16, 0))
  }
  ignore(p.byte(body.length()))
  ignore(p.put(messages))
  ignore(p.u32(0))
  let file = over(p.bytes())
  let outcome : Result[Header, @types.DataError] = Ok(header_v2(file, 0)) catch {
    e => Err(e)
  }
  match outcome {
    Ok(found) =>
      found.messages.map(m => "\{m.kind}@\{m.at}..\{m.end}").join(" ")
    Err(error) => error.message()
  }
}

///|
/// One version 2 header message: type, size, flags, and its data.
fn message_v2(kind : Int32, flags : Int32, data : Put) -> Put {
  let p = Put::new()
  ignore(p.byte(kind))
  ignore(p.u16(data.bytes().length()))
  ignore(p.byte(flags))
  ignore(p.put(data))
  p
}

///|
/// One version 2 header message of a header that tracks the creation
/// order: the creation order follows the prefix.
fn message_v2_tracked(
  kind : Int32,
  flags : Int32,
  order : Int32,
  data : Put,
) -> Put {
  let p = Put::new()
  ignore(p.byte(kind))
  ignore(p.u16(data.bytes().length()))
  ignore(p.byte(flags))
  ignore(p.u16(order))
  ignore(p.put(data))
  p
}

///|
/// The root group of a corpus file, read through the codec's own entries.
fn corpus_root(name : String) -> (File, Object) raise @types.DataError {
  let file = superblock(corpus(name))
  (file, object(file, file.root))
}
