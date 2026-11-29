// The HDF5 container reader — the file's bytes under a reading position,
// the superblock, object headers and their messages, datatypes, dataspaces,
// attributes, the two group storages, the dataset layouts with their filter
// pipelines, and the heaps. On top of it sits the table layout the
// reference's table format writes.

///|
/// One located parse refusal — the reader's error vocabulary for bytes
/// that contradict the layout.
fn bad(what : String) -> @types.DataError {
  @types.DataError::ParseError(@types.ParseErrorDetail::Message("hdf: \{what}"))
}

///|
/// One refusal by name — the reader's error vocabulary for something this
/// reader does not read.
fn nope(what : String) -> @types.DataError {
  @types.DataError::Unsupported("hdf: \{what}")
}

///|
/// One refusal of a request the file cannot serve — a key the file does
/// not hold, a cell a column cannot carry.
fn oops(what : String) -> @types.DataError {
  @types.DataError::InvalidOperation("hdf: \{what}")
}

///|
/// An open HDF5 file: its bytes; the byte where the superblock's signature
/// was found, which every address the file holds is counted from — a user
/// block before it is skipped —; the widths the superblock gives an
/// address and a length; and the byte the root group's header lies at.
priv struct File {
  bytes : Bytes
  base : Int32
  off : Int32
  len : Int32
  root : Int32
}

///|
/// The file's bytes under a reading position — an absolute byte offset —
/// and the byte the reading must stop at. Every read is checked against
/// what remains before it indexes, so no count or address the file carries
/// reaches an index, a slice or an allocation unchecked. The position
/// never passes the stop, which is what keeps the checks exact.
priv struct Reader {
  file : File
  mut at : Int32
  mut end : Int32
}

///|
/// A reader over the whole file, positioned at `at`.
fn File::reader(self : File, at : Int32) -> Reader {
  { file: self, at, end: self.bytes.length(), }
}

///|
/// Refuse unless `count` bytes remain before the stop, naming the
/// position. Every count checked this way is read as unsigned.
fn Reader::need(self : Reader, count : Int64) -> Unit raise @types.DataError {
  if (self.end - self.at).to_int64() < count {
    raise bad(
      "byte \{self.at}: the data ends at byte \{self.end}, \{count} bytes being needed",
    )
  }
}

///|
/// Step over `count` bytes, after the check that they remain.
fn Reader::skip(self : Reader, count : Int64) -> Unit raise @types.DataError {
  self.need(count)
  self.at = self.at + count.to_int()
}

///|
/// The one-byte unsigned integer at the position.
fn Reader::u8(self : Reader) -> Int32 raise @types.DataError {
  self.need(1L)
  let value = self.file.bytes[self.at].to_int()
  self.at = self.at + 1
  value
}

///|
/// The two-byte little-endian unsigned integer at the position.
fn Reader::u16(self : Reader) -> Int32 raise @types.DataError {
  self.need(2L)
  let value = self.file.bytes[self.at].to_int() |
    (self.file.bytes[self.at + 1].to_int() << 8)
  self.at = self.at + 2
  value
}

///|
/// The four-byte little-endian unsigned integer at the position, as a
/// count the machine word holds.
fn Reader::u32(self : Reader) -> Int64 raise @types.DataError {
  self.need(4L)
  let mut value = 0L
  let mut i = 3
  while i >= 0 {
    value = (value << 8) | self.file.bytes[self.at + i].to_int64()
    i = i - 1
  }
  self.at = self.at + 4
  value
}

///|
/// The eight-byte little-endian unsigned integer at the position.
fn Reader::u64(self : Reader) -> UInt64 raise @types.DataError {
  self.need(8L)
  let value = bits64(self.file.bytes, self.at, false)
  self.at = self.at + 8
  value
}

///|
/// `width` little-endian unsigned bytes at the position, as a count; a
/// value past what a 64-bit word holds is held as the word's largest
/// count, which no comparison against the file's bytes can accept.
fn Reader::number(self : Reader, width : Int32) -> Int64 raise @types.DataError {
  self.need(width.to_int64())
  let mut value = 0UL
  let mut i = width - 1
  while i >= 0 {
    value = (value << 8) | self.file.bytes[self.at + i].to_uint64()
    i = i - 1
  }
  self.at = self.at + width
  if value > 9223372036854775807UL {
    9223372036854775807L
  } else {
    value.reinterpret_as_int64()
  }
}

///|
/// The address at the position — `width` bytes — as the file's own
/// unsigned count: -1 for the undefined address, whose every byte is set.
fn Reader::raw_address(
  self : Reader,
  width : Int32,
) -> Int64 raise @types.DataError {
  self.need(width.to_int64())
  let mut value = 0UL
  let mut all_set = true
  for i in 0..<width {
    let byte = self.file.bytes[self.at + i]
    if byte != b'\xFF' {
      all_set = false
    }
    value = value | (byte.to_uint64() << (i * 8))
  }
  self.at = self.at + width
  if all_set {
    -1L
  } else if value > 9223372036854775807UL {
    9223372036854775807L
  } else {
    value.reinterpret_as_int64()
  }
}

///|
/// The address the superblock's width spells at the position, as an
/// absolute byte of the file: -1 when it is the undefined address, and a
/// refusal when it leaves the file.
fn Reader::address_value(self : Reader) -> Int64 raise @types.DataError {
  let at = self.at
  let value = self.raw_address(self.file.off)
  let end = self.file.bytes.length()
  if value >= 0L && self.file.base.to_int64() + value > end.to_int64() {
    raise bad(
      "byte \{at}: the address \{value} leaves the file, which ends at byte \{end}",
    )
  }
  if value < 0L {
    -1L
  } else {
    self.file.base.to_int64() + value
  }
}

///|
/// The address at the position as an absolute byte, or `None` for the
/// undefined address.
fn Reader::address_opt(self : Reader) -> Int32? raise @types.DataError {
  let value = self.address_value()
  if value < 0L {
    None
  } else {
    Some(value.to_int())
  }
}

///|
/// The address at the position as an absolute byte; the undefined address
/// is refused, since an object is needed here.
fn Reader::address(self : Reader) -> Int32 raise @types.DataError {
  let at = self.at
  match self.address_opt() {
    Some(value) => value
    None =>
      raise bad(
        "byte \{at}: the undefined address is named where an object is needed",
      )
  }
}

///|
/// The length the superblock's width spells at the position.
fn Reader::length(self : Reader) -> Int64 raise @types.DataError {
  self.number(self.file.len)
}

///|
/// The four-byte signature `sig` at the position, or a refusal naming the
/// structure — `what` — it should have started.
fn Reader::signature(
  self : Reader,
  sig : String,
  what : String,
) -> Unit raise @types.DataError {
  let at = self.at
  self.need(4L)
  for i in 0..<4 {
    if self.file.bytes[self.at + i].to_int() != sig[i].to_int() {
      raise bad(
        "byte \{at}: the \{what} does not start with the signature \{sig}",
      )
    }
  }
  self.at = self.at + 4
}

///|
/// The eight bytes at `at`, in the byte order `big`.
fn bits64(bytes : BytesView, at : Int32, big : Bool) -> UInt64 {
  let mut value = 0UL
  if big {
    for i in 0..<8 {
      value = (value << 8) | bytes[at + i].to_uint64()
    }
  } else {
    let mut i = 7
    while i >= 0 {
      value = (value << 8) | bytes[at + i].to_uint64()
      i = i - 1
    }
  }
  value
}

///|
/// The `width` unsigned bytes at `at` — one, two, four or eight — in the
/// byte order `big`.
fn uint_at(bytes : BytesView, at : Int32, width : Int32, big : Bool) -> UInt64 {
  let mut value = 0UL
  if big {
    for i in 0..<width {
      value = (value << 8) | bytes[at + i].to_uint64()
    }
  } else {
    let mut i = width - 1
    while i >= 0 {
      value = (value << 8) | bytes[at + i].to_uint64()
      i = i - 1
    }
  }
  value
}

///|
/// Whether `size` bytes at `at` lie inside `bytes`, before they are used
/// to index it: spelled as a subtraction, so an address near the ceiling
/// of the machine word cannot wrap the sum back inside.
fn fits(bytes : BytesView, at : Int32, size : Int64) -> Bool {
  at >= 0 && size >= 0L && size <= (bytes.length() - at).to_int64()
}

///|
/// Whether the name `at` is among the addresses already `visited`.
fn seen(visited : Array[Int32], at : Int32) -> Bool {
  let mut found = false
  for name in visited {
    if name == at {
      found = true
    }
  }
  found
}

///|
/// Eight lowercase hexadecimal digits.
fn hex32(value : UInt64) -> String {
  let digits = "0123456789abcdef"
  let out = StringBuilder()
  for shift in [28, 24, 20, 16, 12, 8, 4, 0] {
    let digit = ((value >> shift.to_int()) & 0xFUL).to_int()
    // A hexadecimal digit of the constant above: a character by its
    // code unit.
    out.write_char(digits[digit].to_int().unsafe_to_char())
  }
  out.to_string()
}
