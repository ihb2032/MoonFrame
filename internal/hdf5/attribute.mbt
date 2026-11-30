// The dataspace message — the rank, the dimensions, and how many elements
// they name — and the attribute message: an attribute's name, its
// datatype, its dataspace and its values, and the values this reader
// reads off one.

///|
/// A dataspace: its dimensions and the count of elements they name.
priv struct Space {
  dims : Array[Int64]
  elements : Int64
}

///|
/// Parse the dataspace message the reader is positioned at, through its
/// stop: version 1 — eight header bytes, optional maximum dimensions and
/// permutation indices — or version 2 — four header bytes and a type. A
/// scalar dataspace names one element and a null one none.
fn dataspace(r : Reader) -> Space raise @types.DataError {
  let at = r.at
  let version = r.u8()
  let rank_at = r.at
  let rank = r.u8()
  let flags = r.u8()
  if version != 1 && version != 2 {
    raise bad(
      "byte \{at}: dataspace message version \{version}, which this reader does not read",
    )
  }
  let kind = if version == 2 { r.u8() } else { 1 }
  if version == 1 {
    r.skip(5L)
  }
  if rank > 32 {
    raise bad(
      "byte \{rank_at}: a dataspace of rank \{rank}, past the format's 32",
    )
  }
  let dims : Array[Int64] = []
  for _ in 0..<rank {
    dims.push(r.length())
  }
  // The maximum dimensions, when stored, and — in version 1 — the
  // permutation indices, are passed over.
  if (flags & 1) != 0 {
    r.skip(rank.to_int64() * r.file.len.to_int64())
  }
  if version == 1 && (flags & 2) != 0 {
    r.skip(rank.to_int64() * r.file.len.to_int64())
  }
  if kind == 0 && rank != 0 {
    raise bad("byte \{at}: a scalar dataspace with a rank of \{rank}")
  }
  let mut elements = 1L
  if kind == 2 {
    elements = 0L
  } else {
    for dim in dims {
      // A zero dimension leaves the count zero whatever the dimensions
      // after it are, so only a nonzero running count is divided by.
      if elements != 0L && dim != 0L && dim > 9223372036854775807L / elements {
        raise bad(
          "byte \{at}: a dataspace naming more elements than a count can hold",
        )
      }
      elements = elements * dim
    }
  }
  { dims, elements, }
}

///|
/// One attribute: its datatype, how many values it holds, and the byte
/// its values start at.
priv struct Attr {
  dtype : DType
  elements : Int64
  at : Int32
}

///|
/// Whether the bytes spell the text `wanted` — an ASCII name.
fn spells(bytes : BytesView, wanted : String) -> Bool {
  if bytes.length() != wanted.length() {
    return false
  }
  let mut same = true
  for i in 0..<bytes.length() {
    if bytes[i].to_int() != wanted[i].to_int() {
      same = false
    }
  }
  same
}

///|
/// Step over an attribute message's field of `size` bytes — padded to
/// eight in a version 1 message — and answer the byte it starts at. A
/// field that leaves the message is refused.
fn attribute_field(
  r : Reader,
  size : Int32,
  pad : Bool,
) -> Int32 raise @types.DataError {
  let start = r.at
  let padded = if pad { up8(size) } else { size }
  if padded.to_int64() > (r.end - r.at).to_int64() {
    raise bad(
      "byte \{start}: an attribute's field of \{size} bytes leaves its message, which ends at byte \{r.end}",
    )
  }
  r.at = start + padded
  start
}

///|
/// The attribute named `wanted`, when the header carries it: the
/// attribute messages are read in order, and the first of the name is
/// answered; an attribute of another name is stepped over without its
/// datatype being read.
fn Header::attribute(
  self : Header,
  file : File,
  wanted : String,
) -> Attr? raise @types.DataError {
  // The attribute info message names a fractal heap once an object
  // stores its attributes densely.
  match self.find(0x15) {
    Some(message) => {
      if message.shared() {
        raise nope(
          "byte \{message.at}: a shared attribute info message, which this reader does not read",
        )
      }
      let r = message.reader(file)
      r.skip(1L)
      let flags = r.u8()
      if (flags & 1) != 0 {
        r.skip(8L)
      }
      match r.address_opt() {
        Some(_) =>
          raise nope(
            "byte \{message.at}: an object storing its attributes densely (a fractal heap with a version 2 B-tree), which this reader does not read",
          )
        None => ()
      }
      r.skip(file.off.to_int64())
      if (flags & 2) != 0 {
        r.skip(file.off.to_int64())
      }
    }
    None => ()
  }
  for message in self.messages {
    if message.kind != 0x0C {
      continue
    }
    if message.shared() {
      raise nope(
        "byte \{message.at}: a shared attribute message, which this reader does not read",
      )
    }
    let r = message.reader(file)
    let at = message.at
    let version = r.u8()
    let second = r.u8()
    let name_size = r.u16()
    let dtype_size = r.u16()
    let space_size = r.u16()
    if version != 1 && version != 2 && version != 3 {
      raise bad(
        "byte \{at}: attribute message version \{version}, which this reader does not read",
      )
    }
    if version == 3 {
      r.skip(1L)
    }
    if version != 1 && (second & 3) != 0 {
      raise nope(
        "byte \{at}: an attribute whose datatype or dataspace is shared, which this reader does not read",
      )
    }
    let pad = version == 1
    let name_at = attribute_field(r, name_size, pad)
    let mut stop = name_at
    while stop < name_at + name_size && file.bytes[stop] != b'\x00' {
      stop = stop + 1
    }
    if !spells(file.bytes[name_at:stop], wanted) {
      continue
    }
    let dtype_at = attribute_field(r, dtype_size, pad)
    let dtype_reader = file.reader(dtype_at)
    dtype_reader.end = dtype_at + dtype_size
    let dtype = datatype(dtype_reader, 0)
    let space_at = attribute_field(r, space_size, pad)
    let space_reader = file.reader(space_at)
    space_reader.end = space_at + space_size
    let space = dataspace(space_reader)
    let width = dtype.size(file)
    if space.elements != 0L &&
      width != 0L &&
      space.elements > 9223372036854775807L / width {
      raise bad("byte \{at}: an attribute of more bytes than a count can hold")
    }
    let values = space.elements * width
    if values > (r.end - r.at).to_int64() {
      raise bad(
        "byte \{at}: the attribute's values of \{values} bytes leave its message, which ends at byte \{r.end}",
      )
    }
    return Some({ dtype, elements: space.elements, at: r.at, })
  }
  None
}

///|
/// The attribute `name` of the object whose header this is, or a refusal
/// when the object does not carry it. `place` names the object.
fn Header::require(
  self : Header,
  file : File,
  name : String,
  place : String,
) -> Attr raise @types.DataError {
  match self.attribute(file, name) {
    Some(found) => found
    None => raise bad("\{place} carries no attribute \"\{name}\"")
  }
}

///|
/// Refuse unless the attribute holds exactly one value.
fn Attr::single(self : Attr, what : String) -> Unit raise @types.DataError {
  if self.elements != 1L {
    raise bad("\{what} holds \{self.elements} values, not one")
  }
}

///|
/// The integer of `width` bytes at `at` — one, two, four or eight, in the
/// byte order `big` — as a signed 64-bit integer; `None` when an unsigned
/// value runs past what 64 bits hold.
fn integer_at(
  bytes : BytesView,
  at : Int32,
  width : Int32,
  signed : Bool,
  big : Bool,
) -> Int64? {
  let value = uint_at(bytes, at, width, big)
  if signed && width < 8 {
    let top = 1UL << (width * 8 - 1)
    if (value & top) != 0UL {
      return Some(
        (value | (0xFFFF_FFFF_FFFF_FFFFUL << (width * 8))).reinterpret_as_int64(),
      )
    }
    return Some(value.reinterpret_as_int64())
  }
  if !signed && width == 8 && value > 9223372036854775807UL {
    return None
  }
  Some(value.reinterpret_as_int64())
}

///|
/// The IEEE floating-point number of `width` bytes — four or eight — at
/// `at`, in the byte order `big`; a four-byte one is widened to exactly
/// what it holds.
fn real_at(bytes : BytesView, at : Int32, width : Int32, big : Bool) -> Double {
  if width == 8 {
    return bits64(bytes, at, big).reinterpret_as_double()
  }
  let value = uint_at(bytes, at, 4, big)
  let sign = (value & 0x8000_0000UL) << 32
  let exponent = (value >> 23) & 0xFFUL
  let mantissa = value & 0x7F_FFFFUL
  let bits = if exponent == 255UL {
    sign |
    (if mantissa == 0UL {
      0x7FF0_0000_0000_0000UL
    } else {
      0x7FF8_0000_0000_0000UL
    })
  } else if exponent == 0UL {
    // A subnormal single: its magnitude is a whole multiple of the
    // least double, so the widening is exact.
    sign |
    (mantissa.to_double() * 1.401298464324817e-45).reinterpret_as_uint64()
  } else {
    sign | (((exponent + 896UL) << 52) | (mantissa << 29))
  }
  bits.reinterpret_as_double()
}

///|
/// The attribute's one value as a boolean — a one-byte bit field, a
/// one-byte enum, or a one-byte integer; any non-zero byte is true. `what`
/// names the attribute in a refusal.
fn Attr::flag(
  self : Attr,
  file : File,
  what : String,
) -> Bool raise @types.DataError {
  let one_byte = match self.dtype {
    Flag => true
    Integer(1, _, _) => true
    Choice(Integer(1, _, _)) => true
    _ => false
  }
  if !one_byte {
    raise bad("\{what} is not a boolean")
  }
  self.single(what)
  file.bytes[self.at] != b'\x00'
}

///|
/// The attribute's one value as the bytes it lies in — a fixed-length
/// string's, its trailing NUL bytes cut. `what` names the attribute in a
/// refusal. A variable-length string attribute is refused by name.
fn Attr::raw(
  self : Attr,
  file : File,
  what : String,
) -> BytesView raise @types.DataError {
  let width = match self.dtype {
    Text(width) => width
    VlenText =>
      raise nope(
        "\{what} is a variable-length string, which this reader does not read",
      )
    _ => raise bad("\{what} is not a string")
  }
  self.single(what)
  file.bytes[self.at:cut_nul(file.bytes, self.at, width)]
}

///|
/// The attribute's one value as text: a fixed-length string, its trailing
/// NUL bytes cut, decoded as UTF-8. `what` names the attribute in a
/// refusal. A variable-length string attribute is refused by name.
fn Attr::string(
  self : Attr,
  file : File,
  what : String,
) -> String raise @types.DataError {
  let width = match self.dtype {
    Text(width) => width
    VlenText =>
      raise nope(
        "\{what} is a variable-length string, which this reader does not read",
      )
    _ => raise bad("\{what} is not a string")
  }
  self.single(what)
  text(file.bytes, self.at, cut_nul(file.bytes, self.at, width), what)
}

///|
/// The end of the text in the `width` bytes at `at`: the trailing NUL
/// bytes are cut.
fn cut_nul(bytes : BytesView, at : Int32, width : Int32) -> Int32 {
  let mut end = at + width
  while end > at && bytes[end - 1] == b'\x00' {
    end = end - 1
  }
  end
}
