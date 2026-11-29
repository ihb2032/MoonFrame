// Datatypes: the classes of the datatype message this reader carries —
// integers, IEEE floats, booleans (a one-byte bit field, or an enum over a
// one-byte integer), fixed-length and variable-length strings, arrays and
// compounds — with every other class refused by name.

///|
/// A datatype as the datatype message spells it: the classes this reader
/// carries. An integer carries its width in bytes, whether it is signed
/// and whether it is big-endian; a float its width and byte order; an
/// enum its base type; text its width; an array its element count and its
/// base type; a compound its size and its members.
priv enum DType {
  Integer(Int32, Bool, Bool)
  Real(Int32, Bool)
  Flag
  Choice(DType)
  Text(Int32)
  VlenText
  Array(Int64, DType)
  Compound(Int64, Array[Member])
}

///|
/// One member of a compound datatype: its name, the byte of the compound
/// it starts at, its type, and where in the file its offset was spelled.
priv struct Member {
  name : String
  offset : Int64
  dtype : DType
  at : Int32
}

///|
/// The bytes from `at` to `end` decoded as UTF-8, or a refusal naming the
/// byte: `what` names the text.
fn text(
  bytes : BytesView,
  at : Int32,
  end : Int32,
  what : String,
) -> String raise @types.DataError {
  @utf8.decode(bytes[at:end]) catch {
    _ => raise bad("byte \{at}: \{what} is not well-formed UTF-8")
  }
}

///|
/// `n` rounded up to a multiple of eight.
fn up8(n : Int32) -> Int32 {
  (n + 7) / 8 * 8
}

///|
/// The size of one element of the type in bytes, as it lies in the file.
fn DType::size(self : DType, file : File) -> Int64 raise @types.DataError {
  match self {
    Integer(width, _, _) => width.to_int64()
    Real(width, _) => width.to_int64()
    Flag => 1L
    Choice(base) => base.size(file)
    Text(width) => width.to_int64()
    // A variable-length value lies in the global heap, and its place in
    // the data is a four-byte length followed by the identifier — the
    // address of its collection and a four-byte index.
    VlenText => file.off.to_int64() + 8L
    Array(count, base) => {
      let each = base.size(file)
      if each != 0L && count > 9223372036854775807L / each {
        raise bad("a datatype of more bytes than a count can hold")
      }
      count * each
    }
    Compound(size, _) => size
  }
}

///|
/// Parse the datatype message the reader is positioned at, through the
/// reader's stop. `depth` bounds the nesting of a compound's, an array's
/// or an enum's member types. Answers the type.
///
/// Raises `Unsupported`, naming the class, for a class or a layout this
/// reader does not carry; `ParseError`, naming the byte, for a message
/// cut short, a member count its bytes cannot spell, and a compound
/// member that leaves its compound or overlaps another.
fn datatype(r : Reader, depth : Int32) -> DType raise @types.DataError {
  let at = r.at
  if depth > 16 {
    raise bad("byte \{at}: a datatype nested more than 16 deep")
  }
  let head = r.u8()
  let version = head >> 4
  let class = head & 15
  let bits = r.u8() | (r.u8() << 8) | (r.u8() << 16)
  let size = r.u32()
  if version == 0 {
    raise bad("byte \{at}: datatype version 0, which the format never assigns")
  }
  match class {
    0 => {
      let big = (bits & 1) != 0
      let signed = (bits & 8) != 0
      // The bit offset and the bit precision are two bytes each, as the
      // library spells them.
      let offset = r.u16()
      let precision = r.u16()
      let whole = size == 1L || size == 2L || size == 4L || size == 8L
      if whole && offset == 0 && precision.to_int64() == size * 8L {
        Integer(size.to_int(), signed, big)
      } else if whole {
        raise nope(
          "byte \{at}: an integer of \{precision} bits in \{size} bytes, which this reader does not read",
        )
      } else {
        raise nope(
          "byte \{at}: an integer of \{size} bytes, which this reader does not read",
        )
      }
    }
    1 => {
      // The byte order is two bits apart: the first and the seventh.
      let order = (bits & 1) | ((bits >> 5) & 2)
      if order > 1 {
        raise nope(
          "byte \{at}: a VAX-endian float, which this reader does not read",
        )
      }
      // The bit offset and the bit precision are two bytes each, as the
      // library spells them; the four places and sizes one byte each, and
      // the bias four.
      let offset = r.u16()
      let precision = r.u16()
      let exponent_at = r.u8()
      let exponent_size = r.u8()
      let mantissa_at = r.u8()
      let mantissa_size = r.u8()
      r.skip(4L)
      let single = size == 4L &&
        offset == 0 &&
        precision == 32 &&
        exponent_at == 23 &&
        exponent_size == 8 &&
        mantissa_at == 0 &&
        mantissa_size == 23
      let double = size == 8L &&
        offset == 0 &&
        precision == 64 &&
        exponent_at == 52 &&
        exponent_size == 11 &&
        mantissa_at == 0 &&
        mantissa_size == 52
      if single || double {
        Real(size.to_int(), order == 1)
      } else if size == 2L || size == 16L {
        raise nope(
          "byte \{at}: a float of \{size} bytes, which this reader does not read",
        )
      } else {
        raise nope(
          "byte \{at}: a float of \{size} bytes laid out unlike IEEE 754, which this reader does not decode",
        )
      }
    }
    3 => {
      if size < 1L {
        raise bad("byte \{at}: a string datatype of \{size} bytes")
      }
      Text(size.to_int())
    }
    4 => {
      r.skip(2L)
      let precision = r.u16()
      if size == 1L && precision <= 8 {
        Flag
      } else {
        raise nope(
          "byte \{at}: a bit field of \{size} bytes, which this reader does not read",
        )
      }
    }
    6 => {
      if version == 1 {
        raise nope(
          "byte \{at}: a version 1 compound datatype, which this reader does not read",
        )
      }
      let count = bits & 0xFFFF
      let room = (r.end - r.at) / 8
      if count > room {
        raise bad(
          "byte \{at}: a compound datatype of \{count} members, more than its \{r.end - r.at} bytes can spell",
        )
      }
      // The member offset is four bytes in version 2, and as wide as the
      // compound's size needs in version 3 — one, two or four bytes, the
      // size being a field of four.
      let offset_width = if version == 2 {
        4
      } else if size < 256L {
        1
      } else if size < 65536L {
        2
      } else {
        4
      }
      let members : Array[Member] = []
      for _ in 0..<count {
        let name_at = r.at
        let mut stop = r.at
        while stop < r.end && r.file.bytes[stop] != b'\x00' {
          stop = stop + 1
        }
        if stop == r.end {
          raise bad(
            "byte \{name_at}: a compound member's name that does not end",
          )
        }
        let name = text(r.file.bytes, name_at, stop, "a compound member's name")
        let named = stop - name_at + 1
        r.at = name_at + (if version == 2 { up8(named) } else { named })
        let offset_at = r.at
        let offset = r.number(offset_width)
        let dtype = datatype(r, depth + 1)
        members.push({ name, offset, dtype, at: offset_at, })
      }
      check_members(r.file, size, members)
      Compound(size, members)
    }
    8 => {
      let count = bits & 0xFFFF
      let base = datatype(r, depth + 1)
      let width = base.size(r.file)
      if count > r.end - r.at {
        raise bad(
          "byte \{at}: an enum datatype of \{count} members, more than its \{r.end - r.at} bytes can spell",
        )
      }
      for _ in 0..<count {
        // A name is NUL-terminated; versions 1 and 2 pad it to eight.
        let name_at = r.at
        let mut stop = r.at
        while stop < r.end && r.file.bytes[stop] != b'\x00' {
          stop = stop + 1
        }
        if stop == r.end {
          raise bad("byte \{name_at}: an enum member's name that does not end")
        }
        let named = stop - name_at + 1
        r.at = name_at + (if version == 3 { named } else { up8(named) })
      }
      let values = count.to_int64() * width
      if values > (r.end - r.at).to_int64() {
        raise bad(
          "byte \{at}: the values of an enum datatype leave its message",
        )
      }
      r.at = r.at + values.to_int()
      Choice(base)
    }
    9 => {
      if (bits & 15) != 1 {
        raise nope(
          "byte \{at}: a variable-length sequence, which this reader does not read",
        )
      }
      // The parent type follows and says nothing a string needs.
      let _ = datatype(r, depth + 1)
      VlenText
    }
    10 => {
      let rank_at = r.at
      let rank = r.u8()
      // Version 2 spells three reserved bytes before the dimensions and a
      // permutation index after each; the later versions spell neither.
      if version == 2 {
        r.skip(3L)
      } else if version != 3 && version != 4 {
        raise bad("byte \{at}: array datatype version \{version}")
      }
      if rank > 32 || rank.to_int64() * 8L > (r.end - r.at).to_int64() {
        raise bad(
          "byte \{rank_at}: an array datatype of rank \{rank} that its message cannot hold",
        )
      }
      let dims : Array[Int64] = []
      for _ in 0..<rank {
        dims.push(r.u32())
      }
      if version == 2 {
        r.skip(rank.to_int64() * 4L)
      }
      let base = datatype(r, depth + 1)
      let mut count = 1L
      for dim in dims {
        if dim <= 0L {
          raise bad(
            "byte \{rank_at}: an array datatype with a dimension of \{dim}",
          )
        }
        if dim > 9223372036854775807L / count {
          raise bad(
            "byte \{rank_at}: an array datatype of more elements than a count holds",
          )
        }
        count = count * dim
      }
      Array(count, base)
    }
    2 =>
      raise nope("byte \{at}: a time datatype, which this reader does not read")
    5 =>
      raise nope(
        "byte \{at}: an opaque datatype, which this reader does not read",
      )
    7 =>
      raise nope(
        "byte \{at}: a reference datatype, which this reader does not read",
      )
    11 =>
      raise nope(
        "byte \{at}: a complex datatype, which this reader does not read",
      )
    other =>
      raise nope(
        "byte \{at}: a datatype of class \{other}, which this reader does not read",
      )
  }
}

///|
/// Whether every compound member lies inside its compound, and no two
/// overlap: each is checked against the compound's size, then against
/// every member read before it.
fn check_members(
  file : File,
  size : Int64,
  members : Array[Member],
) -> Unit raise @types.DataError {
  let widths : Array[Int64] = []
  for part in members {
    let width = part.dtype.size(file)
    widths.push(width)
    if part.offset < 0L || part.offset > size || width > size - part.offset {
      raise bad(
        "byte \{part.at}: the compound member \"\{part.name}\" ends at byte \{part.offset + width} of a compound of \{size} bytes",
      )
    }
  }
  for i in 0..<members.length() {
    for j in (i + 1)..<members.length() {
      let first = members[i]
      let second = members[j]
      let overlap = widths[i] > 0L &&
        widths[j] > 0L &&
        first.offset < second.offset + widths[j] &&
        second.offset < first.offset + widths[i]
      if overlap {
        raise bad(
          "byte \{second.at}: the compound member \"\{second.name}\" overlaps the member \"\{first.name}\"",
        )
      }
    }
  }
}
