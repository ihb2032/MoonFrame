// The global heap: the bytes of the object an identifier names, where the
// bytes of a variable-length string lie.

///|
/// The bytes of the global heap object a variable-length value names.
/// `id` is the value's place in the data: a four-byte length, the address
/// of its collection, and a four-byte index. The collection is walked
/// object by object — each an index, a reference count, four reserved
/// bytes and its size, then its bytes padded to a multiple of eight —
/// until the index is met, and the object must hold exactly the bytes the
/// length spells. An identifier that names no collection (the undefined
/// address) names no bytes. `what` names the value in a refusal.
fn heap_object(
  file : File,
  id : BytesView,
  what : String,
) -> BytesView raise @types.DataError {
  let width = file.off
  let length = uint_at(id, 0, 4, false)
  let found = raw_at(id, 4, width)
  let index = uint_at(id, 4 + width, 4, false)
  if found < 0L {
    if length != 0UL {
      raise bad(
        "\{what}: a variable-length value of \{length} bytes whose collection is the undefined address",
      )
    }
    return file.bytes[:0]
  }
  let collection = file.base.to_int64() + found
  if collection >= file.bytes.length().to_int64() {
    raise bad(
      "\{what}: a global heap identifier whose collection's address \{found} leaves the file",
    )
  }
  let first = collection.to_int()
  let r = file.reader(first)
  r.signature("GCOL", "global heap collection")
  let version_at = r.at
  let version = r.u8()
  if version != 1 {
    raise bad("byte \{version_at}: global heap collection version \{version}")
  }
  // The reserved byte, then two of padding: the collection's size starts
  // at the header's eighth byte, and the first object at its sixteenth.
  r.skip(3L)
  let size_at = r.at
  let size = r.length()
  if !fits(file.bytes, first, size) {
    raise bad(
      "byte \{size_at}: a global heap collection of \{size} bytes that leaves the file",
    )
  }
  let end = first + size.to_int()
  // The header is eight bytes and the size, padded so that the objects
  // start on a multiple of eight.
  let mut p = first + up8(8 + width)
  while end - p >= 8 + width {
    let number = file.bytes[p].to_int64() | (file.bytes[p + 1].to_int64() << 8)
    if number == 0L {
      break
    }
    let held = number_at(file.bytes, p + 8, width)
    let data = p + 8 + width
    if held < 0L || held > (end - data).to_int64() {
      raise bad(
        "byte \{p}: a global heap object of \{held} bytes that leaves its collection",
      )
    }
    if number.reinterpret_as_uint64() == index {
      if held.reinterpret_as_uint64() != length {
        raise bad(
          "\{what}: a variable-length value of \{length} bytes whose object in the global heap holds \{held}",
        )
      }
      return file.bytes[data:data + held.to_int()]
    }
    p = data + ((held + 7L) / 8L * 8L).to_int()
  }
  raise bad(
    "\{what}: a global heap identifier whose index \{index} its collection does not hold",
  )
}

///|
/// The `width` unsigned little-endian bytes at `at`, as a signed count;
/// -1 when every byte is set.
fn raw_at(bytes : BytesView, at : Int32, width : Int32) -> Int64 {
  let value = uint_at(bytes, at, width, false)
  if value == 0xFFFF_FFFF_FFFF_FFFFUL >> ((8 - width) * 8) {
    -1L
  } else if value > 9223372036854775807UL {
    9223372036854775807L
  } else {
    value.reinterpret_as_int64()
  }
}

///|
/// The `width` unsigned little-endian bytes at `at`, as a count no larger
/// than what a 64-bit word holds.
fn number_at(bytes : BytesView, at : Int32, width : Int32) -> Int64 {
  let value = uint_at(bytes, at, width, false)
  if value > 9223372036854775807UL {
    9223372036854775807L
  } else {
    value.reinterpret_as_int64()
  }
}
