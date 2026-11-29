// Object headers and their messages: the version 1 prefix — sixteen bytes
// before messages aligned on eight — and the version 2 one — a signature,
// a chunk of packed messages ending in a checksum — with the continuation
// blocks either spells.

///|
/// One header message: its type number, its flags, and the bytes of its
/// data, which lie in the file from `at` up to `end`.
priv struct Message {
  kind : Int32
  flags : Int32
  at : Int32
  end : Int32
}

///|
/// An object's header: every message it carries, those of its
/// continuation blocks included.
priv struct Header {
  messages : Array[Message]
}

///|
/// Whether the message is stored in another object's header — the flag
/// the format gives a shared message.
fn Message::shared(self : Message) -> Bool {
  (self.flags & 2) != 0
}

///|
/// A reader over the message's data alone.
fn Message::reader(self : Message, file : File) -> Reader {
  let r = file.reader(self.at)
  r.end = self.end
  r
}

///|
/// The first message of the kind, when the header carries one.
fn Header::find(self : Header, kind : Int32) -> Message? {
  for message in self.messages {
    if message.kind == kind {
      return Some(message)
    }
  }
  None
}

///|
/// Whether the header carries a message of the kind.
fn Header::has(self : Header, kind : Int32) -> Bool {
  let mut found = false
  for message in self.messages {
    if message.kind == kind {
      found = true
    }
  }
  found
}

///|
/// Read the object header at `addr`: every message of its first block and
/// of each continuation block. A block that continues into the header or
/// into a block already read is a loop, and is refused.
fn header(file : File, addr : Int32) -> Header raise @types.DataError {
  // A version 2 header opens with its own signature, `OHDR`; a version 1
  // one with its version number.
  let r = file.reader(addr)
  if r.u8() == 0x4F && r.u8() == 0x48 && r.u8() == 0x44 && r.u8() == 0x52 {
    return header_v2(file, addr)
  }
  let version = file.bytes[addr].to_int()
  if version != 1 {
    raise nope(
      "byte \{addr}: object header version \{version}, which this reader does not read",
    )
  }
  r.skip(7L)
  let size_at = r.at
  let size = r.u32()
  r.skip(4L)
  let messages : Array[Message] = []
  block_v1(file, addr + 16, size, size_at, messages)
  continuations(file, messages, addr, false, false)
  { messages, }
}

///|
/// The version 1 messages of the block of `size` bytes at `start`: each
/// an eight-byte prefix — type, size, flags, reserved — then its data. A
/// size past the block's end is refused at the byte it was spelled, and a
/// block that leaves the file at the byte its size was spelled.
fn block_v1(
  file : File,
  start : Int32,
  size : Int64,
  size_at : Int32,
  messages : Array[Message],
) -> Unit raise @types.DataError {
  if !fits(file.bytes, start, size) {
    raise bad(
      "byte \{size_at}: an object header block of \{size} bytes at byte \{start} leaves the file",
    )
  }
  let r = file.reader(start)
  r.end = (start.to_int64() + size).to_int()
  while r.end - r.at >= 8 {
    let at = r.at
    let kind = r.u16()
    let len = r.u16()
    let flags = r.u8()
    r.skip(3L)
    if len > r.end - r.at {
      raise bad(
        "byte \{at}: a header message of type \{kind} claims \{len} bytes, past the end of its object header block at byte \{r.end}",
      )
    }
    messages.push({ kind, flags, at: r.at, end: r.at + len, })
    r.at = r.at + len
  }
}

///|
/// The version 2 messages of the chunk lying in [start, end): each a
/// packed prefix — type, size, flags, and the creation order the header
/// `tracked` — then its data. A gap before the checksum is smaller than a
/// prefix, so the chunk ends there.
fn block_v2(
  file : File,
  start : Int32,
  end : Int32,
  tracked : Bool,
  messages : Array[Message],
) -> Unit raise @types.DataError {
  let r = file.reader(start)
  r.end = end
  while r.end - r.at >= 4 {
    let at = r.at
    let kind = r.u8()
    let len = r.u16()
    let flags = r.u8()
    if tracked {
      r.skip(2L)
    }
    if len > r.end - r.at {
      raise bad(
        "byte \{at}: a header message of type \{kind} claims \{len} bytes, past the end of its object header chunk at byte \{end}",
      )
    }
    messages.push({ kind, flags, at: r.at, end: r.at + len, })
    r.at = r.at + len
  }
}

///|
/// Read the version 2 header at `addr`: the `OHDR` signature, the flags
/// that size its first chunk and name the optional fields, the chunk's
/// messages, and each continuation block — an `OCHK` block holding the
/// same packed messages.
fn header_v2(file : File, addr : Int32) -> Header raise @types.DataError {
  let r = file.reader(addr)
  r.signature("OHDR", "object header")
  let version_at = r.at
  let version = r.u8()
  if version != 2 {
    raise bad(
      "byte \{version_at}: an object header with the version 2 signature and version \{version}",
    )
  }
  let flags = r.u8()
  let tracked = (flags & 4) != 0
  // The thresholds that move the attributes into a dense storage — two
  // sixteen-bit counts — and the four times the header may store.
  if (flags & 16) != 0 {
    r.skip(4L)
  }
  if (flags & 32) != 0 {
    r.skip(16L)
  }
  let size_at = r.at
  // The chunk's size counts its messages alone; the four-byte checksum
  // follows them.
  let size = r.number(1 << (flags & 3))
  if size < 0L || size + 4L > (file.bytes.length() - r.at).to_int64() {
    raise bad(
      "byte \{size_at}: the object header's first chunk of \{size} bytes leaves the file",
    )
  }
  let messages : Array[Message] = []
  block_v2(file, r.at, (r.at.to_int64() + size).to_int(), tracked, messages)
  continuations(file, messages, addr, true, tracked)
  { messages, }
}

///|
/// Follow every continuation message read so far — and every one met on
/// the way — to its block, and read the block's messages: a packed block
/// when `packed`, with the creation order the header `tracked`. `addr` is
/// the header's own address: a block that leads back to the header or to
/// a block already read is a loop.
fn continuations(
  file : File,
  messages : Array[Message],
  addr : Int32,
  packed : Bool,
  tracked : Bool,
) -> Unit raise @types.DataError {
  let blocks : Array[Int32] = [addr]
  let mut i = 0
  while i < messages.length() {
    let message = messages[i]
    if message.kind == 0x10 {
      if message.shared() {
        raise nope(
          "byte \{message.at}: a shared object header continuation message, which this reader does not read",
        )
      }
      let r = message.reader(file)
      let at = message.at
      let offset = r.address_value()
      let length = r.length()
      if offset < 0L {
        raise bad(
          "byte \{at}: an object header continuation names the undefined address",
        )
      }
      let start = offset.to_int()
      if !fits(file.bytes, start, length) {
        raise bad(
          "byte \{at}: an object header continuation block of \{length} bytes leaves the file",
        )
      }
      if seen(blocks, start) {
        raise bad(
          "byte \{at}: the object header continuation block at byte \{start} continues into itself",
        )
      }
      blocks.push(start)
      let end = (start.to_int64() + length).to_int()
      if packed {
        let s = file.reader(start)
        s.end = end
        s.signature("OCHK", "object header continuation block")
        block_v2(file, s.at, end - 4, tracked, messages)
      } else {
        block_v1(file, start, length, at, messages)
      }
    }
    i += 1
  }
}
