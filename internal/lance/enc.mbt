///|
/// A general compression scheme, as the format numbers them.
priv enum Scheme {
  Lz4
  Zstd
}

///|
/// A compressive encoding: the tree a page's protobuf spells, read into a
/// shape the decoders walk.
priv enum Enc {
  EFlat(Int32, Scheme?)
  EVariable(Enc, Scheme?)
  EConstant(Bytes?)
  EOutOfLine(Int32, Int32, Scheme?)
  EInlineBitpack(Int32, Scheme?)
  EFsst(Bytes, Enc)
  ERle(Enc, Enc)
  EBss(Enc)
  EGeneral(Scheme, Enc)
  EFsl(Int32, Bool, Enc)
  ERefused(String)
}

///|
/// The names a compressive encoding's oneof gives its members; a member
/// this reader does not decode is refused by its name.
fn encoding_name(num : Int32) -> String {
  match num {
    1 => "flat"
    2 => "variable"
    3 => "constant"
    4 => "out-of-line bitpacking"
    5 => "inline bitpacking"
    6 => "fsst"
    7 => "dictionary"
    8 => "run-length"
    9 => "byte stream split"
    10 => "general"
    11 => "fixed-size list"
    12 => "packed struct"
    13 => "variable packed struct"
    _ => "the encoding of member \{num}"
  }
}

///|
/// The compressive encoding a protobuf message spells, when the message
/// is there: one member of its oneof, and no more.
fn read_enc_opt(raw : PbMsg?, depth : Int32) -> Enc? raise @types.DataError {
  match raw {
    None => None
    Some(raw) => Some(read_enc(Some(raw), depth))
  }
}

///|
/// The compressive encoding a protobuf message spells: one member of its
/// oneof, and no more.
fn read_enc(raw : PbMsg?, depth : Int32) -> Enc raise @types.DataError {
  if depth > MAX_PB_DEPTH {
    raise malformed(
      "an encoding tree nested deeper than \{MAX_PB_DEPTH} levels",
    )
  }
  let raw = match raw {
    Some(raw) => raw
    None => raise malformed("a compressive encoding naming no member")
  }
  let mut chosen : PbMsg? = None
  let mut member_num = 0
  for field in raw.fields {
    if field.num >= 1 && field.num <= 32 && field.wire == WIRE_BYTES {
      if chosen is Some(_) {
        raise malformed("a compressive encoding naming two members")
      }
      chosen = Some(PbMsg::parse(field.bytes, depth + 1))
      member_num = field.num
    }
  }
  let body = match chosen {
    Some(body) => body
    None => raise malformed("a compressive encoding naming no member")
  }
  match member_num {
    1 => {
      let bits = checked_bits(body.varint(1).unwrap_or(0UL), "a flat encoding")
      EFlat(bits, read_scheme(body.sub(2, depth + 1)))
    }
    2 =>
      EVariable(
        read_enc(body.sub(1, depth + 1), depth + 1),
        read_scheme(body.sub(2, depth + 1)),
      )
    3 => EConstant(body.bytes(1))
    4 => {
      let bits = checked_bits(
        body.varint(1).unwrap_or(0UL),
        "a bit-packed encoding",
      )
      let packed = read_enc(body.sub(3, depth + 1), depth + 1)
      let (packed_bits, scheme) = match packed {
        EFlat(packed_bits, scheme) => (packed_bits, scheme)
        _ =>
          raise cannot_carry(
            "an out-of-line bitpacking whose values are not flat",
          )
      }
      EOutOfLine(bits, packed_bits, scheme)
    }
    5 => {
      let bits = checked_bits(
        body.varint(1).unwrap_or(0UL),
        "an inline bitpacking encoding",
      )
      EInlineBitpack(bits, read_scheme(body.sub(2, depth + 1)))
    }
    6 => {
      let table = match body.bytes(1) {
        Some(table) => table
        None => raise malformed("an fsst encoding naming no symbol table")
      }
      EFsst(table, read_enc(body.sub(2, depth + 1), depth + 1))
    }
    7 => ERefused("a dictionary compression")
    8 =>
      ERle(
        read_enc(body.sub(1, depth + 1), depth + 1),
        read_enc(body.sub(2, depth + 1), depth + 1),
      )
    9 => EBss(read_enc(body.sub(1, depth + 1), depth + 1))
    10 => {
      let compression = body.sub(1, depth + 1)
      let scheme = match compression {
        Some(compression) => read_scheme(Some(compression))
        None => raise malformed("a general compression naming no scheme")
      }
      let scheme = match scheme {
        Some(scheme) => scheme
        None => raise cannot_carry("a general compression naming no scheme")
      }
      EGeneral(scheme, read_enc(body.sub(3, depth + 1), depth + 1))
    }
    11 => {
      let items = uint32_of(
        body.varint(1).unwrap_or(0UL),
        "a fixed-size list's size",
      )
      EFsl(
        items,
        body.varint(3).unwrap_or(0UL) == 1UL,
        read_enc(body.sub(2, depth + 1), depth + 1),
      )
    }
    other => ERefused(encoding_name(other))
  }
}

///|
/// A bits-per-value count: one at least, and no more than 256. A count
/// that is not a whole number of bytes — the packed values of a bit-packing
/// — is read only inside one.
fn checked_bits(varint : UInt64, what : String) -> Int32 raise @types.DataError {
  if varint == 0UL || varint > 256UL {
    raise malformed("\{what} of \{varint} bits per value")
  }
  varint.to_int()
}

///|
/// The general compression a buffer is under, from its message; a scheme
/// this reader does not inflate is refused by its number.
fn read_scheme(raw : PbMsg?) -> Scheme? raise @types.DataError {
  let raw = match raw {
    None => return None
    Some(raw) => raw
  }
  match raw.varint(1).unwrap_or(0UL) {
    0UL => None
    1UL => Some(Lz4)
    2UL => Some(Zstd)
    other => raise cannot_carry("the general compression scheme \{other}")
  }
}

///|
/// The name of an encoding, for a refusal to name it.
fn Enc::name(self : Enc) -> String {
  match self {
    EFlat(_, _) => "flat"
    EVariable(_, _) => "variable"
    EConstant(_) => "constant"
    EOutOfLine(_, _, _) => "out-of-line bitpacking"
    EInlineBitpack(_, _) => "inline bitpacking"
    EFsst(_, _) => "fsst"
    ERle(_, _) => "run-length"
    EBss(_) => "byte stream split"
    EGeneral(_, _) => "general"
    EFsl(_, _, _) => "fixed-size list"
    ERefused(what) => what
  }
}
