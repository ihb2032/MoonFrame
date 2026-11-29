///|
/// A protobuf message read off its bytes: its fields in wire order, each
/// with its number, its wire type and the value that type carries.
priv struct PbMsg {
  fields : Array[PbField]
}

///|
/// One field of a protobuf message. A varint field keeps its value in
/// `varint`, a length-delimited one its bytes in `bytes`, a 64-bit or a
/// 32-bit one its value in `varint` too.
priv struct PbField {
  num : Int32
  wire : Int32
  mut varint : UInt64
  mut bytes : Bytes
}

///|
/// The four wire types a message may carry; every other is one the format
/// reserves.
const WIRE_VARINT : Int32 = 0

///|
const WIRE_64 : Int32 = 1

///|
const WIRE_BYTES : Int32 = 2

///|
const WIRE_32 : Int32 = 5

///|
/// The message in `bytes`: every field read to the end of them, a tag, a
/// value or a length that runs past them refused, as are a wire type the
/// format reserves, a field number of zero, a nesting past
/// `MAX_PB_DEPTH` and one field repeated past `MAX_PB_ENTRIES` times.
fn PbMsg::parse(bytes : Bytes, depth : Int32) -> PbMsg raise @types.DataError {
  if depth > MAX_PB_DEPTH {
    raise malformed(
      "a protobuf message nested deeper than \{MAX_PB_DEPTH} levels",
    )
  }
  let cur = Cursor::{ bytes, at: 0, }
  let fields : Array[PbField] = []
  while cur.remaining() > 0 {
    let tag = cur.varint("a protobuf tag")
    if tag > 0xFFFFFFFFUL {
      raise malformed("a protobuf tag past 32 bits")
    }
    let num = (tag >> 3).to_int()
    let wire = (tag & 7UL).to_int()
    if num == 0 {
      raise malformed("a protobuf field number of zero")
    }
    let field = PbField::{ num, wire, varint: 0UL, bytes: b"", }
    if wire == WIRE_VARINT {
      field.varint = cur.varint("a protobuf varint")
    } else if wire == WIRE_BYTES {
      let len = cur.varint("a protobuf length")
      if len > MAX_PB_ENTRIES.to_int64().reinterpret_as_uint64() {
        raise malformed("a protobuf field of \{len} bytes")
      }
      field.bytes = cur.take(len.to_int())
    } else if wire == WIRE_64 {
      field.varint = cur.uint(8)
    } else if wire == WIRE_32 {
      field.varint = cur.uint(4)
    } else {
      raise malformed("a protobuf wire type \{wire}, which the format reserves")
    }
    fields.push(field)
    if fields.length() > MAX_PB_ENTRIES {
      raise malformed(
        "a protobuf message of more than \{MAX_PB_ENTRIES} fields",
      )
    }
  }
  { fields, }
}

///|
/// The last value of a varint field — the one a protobuf reader keeps when
/// a field repeats — or `None` when the message does not carry it.
fn PbMsg::varint(self : PbMsg, num : Int32) -> UInt64? {
  let mut found : UInt64? = None
  for field in self.fields {
    if field.num == num && field.wire == WIRE_VARINT {
      found = Some(field.varint)
    }
  }
  found
}

///|
/// The last bytes of a length-delimited field.
fn PbMsg::bytes(self : PbMsg, num : Int32) -> Bytes? {
  let mut found : Bytes? = None
  for field in self.fields {
    if field.num == num && field.wire == WIRE_BYTES {
      found = Some(field.bytes)
    }
  }
  found
}

///|
/// The field's text, empty when the message does not carry it; a text
/// that is not UTF-8 is refused.
fn PbMsg::text(self : PbMsg, num : Int32) -> String raise @types.DataError {
  let raw = self.bytes(num)
  if raw is None {
    return ""
  }
  @utf8.decode(raw.unwrap()) catch {
    _ => raise malformed("a protobuf string that is not UTF-8")
  }
}

///|
/// Every occurrence of a length-delimited field, as the messages they
/// hold.
fn PbMsg::subs(
  self : PbMsg,
  num : Int32,
  depth : Int32,
) -> Array[PbMsg] raise @types.DataError {
  let out : Array[PbMsg] = []
  for field in self.fields {
    if field.num == num && field.wire == WIRE_BYTES {
      out.push(PbMsg::parse(field.bytes, depth + 1))
    }
  }
  out
}

///|
/// Whether the message carries a field under this number.
fn PbMsg::has(self : PbMsg, num : Int32) -> Bool {
  for field in self.fields {
    if field.num == num {
      return true
    }
  }
  false
}

///|
/// The last occurrence of a length-delimited field, as the message it
/// holds; a field carried in any other wire type is refused.
fn PbMsg::sub(
  self : PbMsg,
  num : Int32,
  depth : Int32,
) -> PbMsg? raise @types.DataError {
  let mut found : Bytes? = None
  for field in self.fields {
    if field.num == num {
      if field.wire != WIRE_BYTES {
        raise malformed(
          "a protobuf field \{num} in a wire type that holds no message",
        )
      }
      found = Some(field.bytes)
    }
  }
  match found {
    None => None
    Some(raw) => Some(PbMsg::parse(raw, depth + 1))
  }
}

///|
/// A repeated integer field's values, in order: each single-varint
/// occurrence one value, each packed occurrence as many as its bytes hold.
fn PbMsg::varints(
  self : PbMsg,
  num : Int32,
) -> Array[UInt64] raise @types.DataError {
  let out : Array[UInt64] = []
  for field in self.fields {
    if field.num == num && field.wire == WIRE_VARINT {
      out.push(field.varint)
    } else if field.num == num && field.wire == WIRE_BYTES {
      let cur = Cursor::{ bytes: field.bytes, at: 0, }
      while cur.remaining() > 0 {
        out.push(cur.varint("a packed protobuf varint"))
      }
    } else if field.num == num {
      raise malformed(
        "a protobuf field \{num} in a wire type that holds no integer",
      )
    }
    if out.length() > MAX_PB_ENTRIES {
      raise malformed(
        "a protobuf field \{num} with more than \{MAX_PB_ENTRIES} values",
      )
    }
  }
  out
}

///|
/// A cursor over bytes: every read bounded by what remains.
priv struct Cursor {
  bytes : Bytes
  mut at : Int32
}

///|
/// How many bytes the cursor has not read.
fn Cursor::remaining(self : Cursor) -> Int32 {
  self.bytes.length() - self.at
}

///|
/// `need` bytes at the cursor, the cursor moved past them.
fn Cursor::take(self : Cursor, need : Int32) -> Bytes raise @types.DataError {
  if need < 0 || need > self.remaining() {
    raise malformed(
      "\{need} bytes at byte \{self.at}, past what the file holds",
    )
  }
  let out = view(self.bytes, self.at, self.at + need)
  self.at = self.at + need
  out
}

///|
/// The unsigned little-endian integer of `width` bytes (one to eight) at
/// the cursor, the cursor moved past it.
fn Cursor::uint(self : Cursor, width : Int32) -> UInt64 raise @types.DataError {
  if width <= 0 || width > 8 || width > self.remaining() {
    raise malformed(
      "\{width} bytes at byte \{self.at}, past what the file holds",
    )
  }
  let value = uint_at(self.bytes, self.at, width)
  self.at = self.at + width
  value
}

///|
/// The varint at the cursor: at most ten bytes, the last of them carrying
/// no continuation, the whole at most 64 bits.
fn Cursor::varint(
  self : Cursor,
  what : String,
) -> UInt64 raise @types.DataError {
  let mut value = 0UL
  for shift = 0; shift < 70; shift = shift + 7 {
    if self.remaining() == 0 {
      raise malformed("\{what} that ends before its last byte")
    }
    let byte = self.bytes[self.at].to_uint64()
    self.at = self.at + 1
    if shift == 63 && byte > 1UL {
      raise malformed("\{what} wider than 64 bits")
    }
    value = value | ((byte & 0x7FUL) << shift)
    if (byte & 0x80UL) == 0UL {
      return value
    }
  }
  // The loop's ten shifts end at 63, where a byte past one is refused
  // above, so a varint that reaches here never ends within 64 bits.
  0UL
}

///|
/// The unsigned little-endian integer of `width` bytes (one to eight) at
/// `at`; the caller has bounded `at` and `width`.
fn uint_at(bytes : Bytes, at : Int32, width : Int32) -> UInt64 {
  let mut value = 0UL
  for i = width - 1; i >= 0; i = i - 1 {
    value = (value << 8) | bytes[at + i].to_uint64()
  }
  value
}

///|
/// The bit at `index` of a bitmap, counting from the least significant
/// bit of each byte; the caller has bounded `index`.
fn bit_at(bytes : Bytes, index : Int32) -> Bool {
  ((bytes[index / 8].to_uint() >> (index % 8)) & 1U) == 1U
}

///|
/// The bytes from `from` up to `to`, as bytes of their own — a buffer
/// handed to a decoder is detached from the file it was cut out of. A
/// range that runs past the end gives what there is; the callers bound
/// their ranges before they ask.
fn view(bytes : Bytes, from : Int32, to : Int32) -> Bytes {
  bytes.clamped_view(start=from, end=to).to_owned()
}

///|
/// Whether the text spells ASCII digits only, at least one of them.
fn all_digits(text : String) -> Bool {
  if text.is_empty() {
    return false
  }
  for i = 0; i < text.length(); i = i + 1 {
    let c = text[i]
    if c < '0' || c > '9' {
      return false
    }
  }
  true
}
