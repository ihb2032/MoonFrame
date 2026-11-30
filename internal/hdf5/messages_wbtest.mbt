// The reader's message parsers on synthetic bytes: datatypes, dataspaces,
// layouts, filter pipelines, fill values, object headers of both versions,
// superblocks with an extension, and the dataset's chunks.

// ── datatypes ────────────────────────────────────────────────────────

///|
test "a datatype message is read as the type it spells" {
  assert_eq(parsed_type(integer_type(8)), "Integer 8 true false")
  assert_eq(
    parsed_type(datatype_message(1, 0, 0, 2, integer_properties(16))),
    "Integer 2 false false",
  )
  assert_eq(parsed_type(double_type()), "Real 8 false")
  assert_eq(parsed_type(datatype_message(1, 3, 0, 5, Put::new())), "Text 5")
  assert_eq(
    parsed_type(datatype_message(1, 4, 0, 1, Put::new().u16(0).u16(1))),
    "Flag",
  )
  // A compound of version 2: the name padded to eight, a four-byte offset.
  let part = Put::new().text("a").fill(7, 0).u32(0).put(integer_type(8))
  assert_eq(
    parsed_type(datatype_message(2, 6, 1, 8, part)),
    "Compound 8 of a@0",
  )
  // A compound of version 3: the name alone, then an offset as wide as
  // the compound's size needs — one byte, two, four or eight.
  assert_eq(
    parsed_type(
      datatype_message(
        3,
        6,
        1,
        44,
        Put::new().text("a").byte(0).byte(0).put(integer_type(8)),
      ),
    ),
    "Compound 44 of a@0",
  )
  let medium = Put::new().text("a").byte(0).le(2, 0).put(integer_type(2))
  assert_eq(
    parsed_type(datatype_message(3, 6, 1, 300, medium)),
    "Compound 300 of a@0",
  )
  let large = Put::new().text("a").byte(0).le(4, 0).put(integer_type(2))
  assert_eq(
    parsed_type(datatype_message(3, 6, 1, 70000, large)),
    "Compound 70000 of a@0",
  )
  // An enum over a one-byte integer: the base type, then the names and the
  // values.
  let enum_body = Put::new()
    .put(integer_type(1))
    .text("FALSE")
    .fill(3, 0)
    .byte(0)
  assert_eq(
    parsed_type(datatype_message(1, 8, 1, 1, enum_body)),
    "Choice(Integer 1 true false)",
  )
  assert_eq(
    parsed_type(datatype_message(1, 9, 1, 16, integer_type(1))),
    "VlenText",
  )
  // Arrays: rank, the dimensions, then the base type.
  let array = Put::new().byte(1).u32(2).put(integer_type(8))
  assert_eq(
    parsed_type(datatype_message(3, 10, 0, 16, array)),
    "Array 2 of (Integer 8 true false)",
  )
  assert_eq(
    parsed_type(datatype_message(4, 10, 0, 16, array)),
    "Array 2 of (Integer 8 true false)",
  )
  let array2 = Put::new().byte(1).fill(3, 0).u32(2).u32(0).put(integer_type(8))
  assert_eq(
    parsed_type(datatype_message(2, 10, 0, 16, array2)),
    "Array 2 of (Integer 8 true false)",
  )
  assert_eq(
    parsed_type(
      datatype_message(3, 10, 0, 8, Put::new().byte(0).put(integer_type(8))),
    ),
    "Array 1 of (Integer 8 true false)",
  )
}

///|
test "a datatype of a class, a version or a layout this reader does not carry is refused by name or by the byte" {
  assert_eq(
    parsed_type(datatype_message(1, 0, 8, 4, integer_properties(31))),
    "Unsupported: hdf: byte 0: an integer of 31 bits in 4 bytes, which this reader does not read",
  )
  assert_eq(
    parsed_type(datatype_message(1, 0, 8, 3, integer_properties(24))),
    "Unsupported: hdf: byte 0: an integer of 3 bytes, which this reader does not read",
  )
  assert_eq(
    parsed_type(datatype_message(1, 0, 8, 4, Put::new().u16(1).u16(32))),
    "Unsupported: hdf: byte 0: an integer of 32 bits in 4 bytes, which this reader does not read",
  )
  assert_eq(
    parsed_type(datatype_message(1, 1, 0x40, 8, double_properties())),
    "Unsupported: hdf: byte 0: a VAX-endian float, which this reader does not read",
  )
  assert_eq(
    parsed_type(datatype_message(1, 1, 0, 2, double_properties())),
    "Unsupported: hdf: byte 0: a float of 2 bytes, which this reader does not read",
  )
  let odd = Put::new()
    .u16(0)
    .u16(63)
    .byte(52)
    .byte(11)
    .byte(0)
    .byte(52)
    .le(4, 1023L)
  assert_eq(
    parsed_type(datatype_message(1, 1, 0, 8, odd)),
    "Unsupported: hdf: byte 0: a float of 8 bytes laid out unlike IEEE 754, which this reader does not decode",
  )
  assert_eq(
    parsed_type(datatype_message(1, 3, 0, 0, Put::new())),
    "Parse error: hdf: byte 0: a string datatype of 0 bytes",
  )
  assert_eq(
    parsed_type(datatype_message(1, 4, 0, 2, Put::new().u16(0).u16(16))),
    "Unsupported: hdf: byte 0: a bit field of 2 bytes, which this reader does not read",
  )
  assert_eq(
    parsed_type(datatype_message(1, 4, 0, 1, Put::new().u16(0).u16(9))),
    "Unsupported: hdf: byte 0: a bit field of 1 bytes, which this reader does not read",
  )
  assert_eq(
    parsed_type(datatype_message(1, 6, 1, 8, Put::new())),
    "Unsupported: hdf: byte 0: a version 1 compound datatype, which this reader does not read",
  )
  assert_eq(
    parsed_type(datatype_message(2, 6, 1, 8, Put::new().text("abcdefgh"))),
    "Parse error: hdf: byte 8: a compound member's name that does not end",
  )
  assert_eq(
    parsed_type(
      datatype_message(1, 8, 1, 1, Put::new().put(integer_type(1)).text("abc")),
    ),
    "Parse error: hdf: byte 20: an enum member's name that does not end",
  )
  let two_names = Put::new()
    .put(integer_type(1))
    .text("FALSE")
    .fill(3, 0)
    .text("TRUE")
    .fill(4, 0)
  assert_eq(
    parsed_type(datatype_message(1, 8, 2, 1, two_names)),
    "Parse error: hdf: byte 0: the values of an enum datatype leave its message",
  )
  assert_eq(
    parsed_type(datatype_message(1, 8, 0xFFFF, 1, integer_type(1))),
    "Parse error: hdf: byte 0: an enum datatype of 65535 members, more than its 0 bytes can spell",
  )
  assert_eq(
    parsed_type(datatype_message(1, 9, 0, 16, integer_type(1))),
    "Unsupported: hdf: byte 0: a variable-length sequence, which this reader does not read",
  )
  assert_eq(
    parsed_type(
      datatype_message(
        3,
        10,
        0,
        8,
        Put::new().byte(1).u32(0).put(integer_type(8)),
      ),
    ),
    "Parse error: hdf: byte 8: an array datatype with a dimension of 0",
  )
  let too_many = Put::new()
    .byte(4)
    .u32(0x7FFFFFFF)
    .u32(0x7FFFFFFF)
    .u32(0x7FFFFFFF)
    .u32(0x7FFFFFFF)
    .put(integer_type(8))
    .fill(8, 0)
  assert_eq(
    parsed_type(datatype_message(3, 10, 0, 8, too_many)),
    "Parse error: hdf: byte 8: an array datatype of more elements than a count holds",
  )
  assert_eq(
    parsed_type(datatype_message(3, 10, 0, 8, Put::new().byte(40))),
    "Parse error: hdf: byte 8: an array datatype of rank 40 that its message cannot hold",
  )
  assert_eq(
    parsed_type(datatype_message(1, 2, 0, 8, Put::new())),
    "Unsupported: hdf: byte 0: a time datatype, which this reader does not read",
  )
  assert_eq(
    parsed_type(datatype_message(1, 5, 0, 8, Put::new())),
    "Unsupported: hdf: byte 0: an opaque datatype, which this reader does not read",
  )
  assert_eq(
    parsed_type(datatype_message(1, 7, 0, 8, Put::new())),
    "Unsupported: hdf: byte 0: a reference datatype, which this reader does not read",
  )
  assert_eq(
    parsed_type(datatype_message(1, 11, 0, 8, Put::new())),
    "Unsupported: hdf: byte 0: a complex datatype, which this reader does not read",
  )
  assert_eq(
    parsed_type(datatype_message(1, 12, 0, 8, Put::new())),
    "Unsupported: hdf: byte 0: a datatype of class 12, which this reader does not read",
  )
  assert_eq(
    parsed_type(datatype_message(0, 0, 8, 8, integer_properties(64))),
    "Parse error: hdf: byte 0: datatype version 0, which the format never assigns",
  )
  // Seventeen arrays in one another, each thirteen bytes before the next:
  // deeper than the reader follows.
  let mut nested = integer_type(8)
  for _ in 0..<17 {
    let outer = Put::new().byte(1).u32(2).put(nested)
    nested = datatype_message(3, 10, 0, 16, outer)
  }
  assert_eq(
    parsed_type(nested),
    "Parse error: hdf: byte \{17 * 13}: a datatype nested more than 16 deep",
  )
  let file = over(b"0123456789abcdef")
  assert_eq(
    refused(() => {
      ignore(Array(4611686018427387904L, Integer(8, true, false)).size(file))
    }),
    "Parse error: hdf: a datatype of more bytes than a count can hold",
  )
  assert_eq(Array(3L, Integer(2, false, false)).size(file), 6L)
  assert_eq(Choice(Integer(4, true, false)).size(file), 4L)
  assert_eq(Compound(44L, []).size(file), 44L)
}

// ── dataspaces ───────────────────────────────────────────────────────

///|
test "a dataspace message is read as its dimensions, and refused when it contradicts itself" {
  assert_eq(parsed_space(dataspace_message(2, [3L, 4L])), "3x4: 12")
  assert_eq(parsed_space(dataspace_message(1, [0L])), "0: 0")
  // A zero dimension leaves the count zero whatever follows it, and the
  // dimensions after a zero are never divided by.
  assert_eq(parsed_space(dataspace_message(2, [0L, 3L])), "0x3: 0")
  assert_eq(parsed_space(dataspace_message(2, [3L, 0L])), "3x0: 0")
  assert_eq(parsed_space(dataspace_message(3, [0L, 3L, 5L])), "0x3x5: 0")
  assert_eq(parsed_space(Put::new().byte(2).byte(0).byte(0).byte(0)), ": 1")
  assert_eq(parsed_space(Put::new().byte(2).byte(0).byte(0).byte(2)), ": 0")
  // Version 1: five reserved bytes, the dimensions, then — when the flags
  // say so — the maximum dimensions and the permutation indices.
  let old = Put::new()
    .byte(1)
    .byte(2)
    .byte(3)
    .fill(5, 0)
    .wide(3)
    .wide(4)
    .wide(3)
    .wide(4)
    .wide(0)
    .wide(1)
  assert_eq(parsed_space(old), "3x4: 12")
  assert_eq(
    parsed_space(Put::new().byte(2).byte(1).byte(0).byte(0).wide(4)),
    "Parse error: hdf: byte 0: a scalar dataspace with a rank of 1",
  )
  let huge = Put::new()
    .byte(1)
    .byte(2)
    .byte(0)
    .fill(5, 0)
    .wide(0x1_0000_0000L)
    .wide(0x1_0000_0000L)
  assert_eq(
    parsed_space(huge),
    "Parse error: hdf: byte 0: a dataspace naming more elements than a count can hold",
  )
  assert_eq(
    parsed_space(Put::new().byte(3).byte(0).byte(0).byte(0)),
    "Parse error: hdf: byte 0: dataspace message version 3, which this reader does not read",
  )
  assert_eq(
    parsed_space(Put::new().byte(1).byte(33).byte(0).fill(5, 0)),
    "Parse error: hdf: byte 1: a dataspace of rank 33, past the format's 32",
  )
}

// ── layouts ──────────────────────────────────────────────────────────

///|
test "a layout message of every version is read as the storage it spells" {
  // Version 1, compact: the rank, the class, five reserved bytes, then
  // the size and the data.
  let compact1 = Put::new()
    .byte(1)
    .byte(0)
    .byte(0)
    .fill(5, 0)
    .u32(4)
    .text("abcd")
  assert_eq(
    parsed_layout(compact1, 0x08, 0),
    "v1 class 0 address -1 dims  index 0 at 0 size -1 mask 0 data 12..16",
  )
  let contiguous1 = Put::new()
    .byte(1)
    .byte(1)
    .byte(1)
    .fill(5, 0)
    .wide(100)
    .u32(8)
  assert_eq(
    parsed_layout(contiguous1, 0x08, 0),
    "v1 class 1 address 100 dims 8 index 0 at 0 size -1 mask 0 data 0..0",
  )
  let chunked1 = Put::new()
    .byte(1)
    .byte(1)
    .byte(2)
    .fill(5, 0)
    .wide(200)
    .u32(3)
    .u32(44)
  assert_eq(
    parsed_layout(chunked1, 0x08, 0),
    "v1 class 2 address 200 dims 3 index 0 at 0 size -1 mask 0 data 0..0",
  )
  let chunked2 = Put::new()
    .byte(2)
    .byte(1)
    .byte(2)
    .fill(5, 0)
    .wide(200)
    .u32(3)
    .u32(44)
  assert_eq(
    parsed_layout(chunked2, 0x08, 0),
    "v2 class 2 address 200 dims 3 index 0 at 0 size -1 mask 0 data 0..0",
  )
  let unallocated = Put::new()
    .byte(2)
    .byte(1)
    .byte(2)
    .fill(5, 0)
    .fill(8, 0xFF)
    .u32(3)
    .u32(44)
  assert_eq(
    parsed_layout(unallocated, 0x08, 0),
    "v2 class 2 address -1 dims 3 index 0 at 0 size -1 mask 0 data 0..0",
  )
  // Version 3: the class, then the address and a two-byte size, or the
  // rank, the address and the dimensions.
  let contiguous3 = Put::new().byte(3).byte(1).fill(8, 0xFF).wide(5)
  assert_eq(
    parsed_layout(contiguous3, 0x08, 0),
    "v3 class 1 address -1 dims  index 0 at 0 size 5 mask 0 data 0..0",
  )
  let compact3 = Put::new().byte(3).byte(0).u16(4).text("abcd")
  assert_eq(
    parsed_layout(compact3, 0x08, 0),
    "v3 class 0 address -1 dims  index 0 at 0 size -1 mask 0 data 4..8",
  )
  // Version 4: the class; a chunked one the flags, the rank, the width of
  // a dimension, the dimensions, the index type and its own fields.
  let compact4 = Put::new().byte(4).byte(0).u16(4).text("abcd")
  assert_eq(
    parsed_layout(compact4, 0x08, 0),
    "v4 class 0 address -1 dims  index 0 at 0 size -1 mask 0 data 4..8",
  )
  let contiguous4 = Put::new().byte(4).byte(1).wide(100).wide(16)
  assert_eq(
    parsed_layout(contiguous4, 0x08, 0),
    "v4 class 1 address 100 dims  index 0 at 0 size 16 mask 0 data 0..0",
  )
  let unallocated4 = Put::new().byte(4).byte(1).fill(8, 0xFF).wide(16)
  assert_eq(
    parsed_layout(unallocated4, 0x08, 0),
    "v4 class 1 address -1 dims  index 0 at 0 size 16 mask 0 data 0..0",
  )
  let implicit = Put::new()
    .byte(4)
    .byte(2)
    .byte(0)
    .byte(2)
    .byte(1)
    .byte(2)
    .byte(44)
    .byte(2)
    .wide(300)
  assert_eq(
    parsed_layout(implicit, 0x08, 0),
    "v4 class 2 address 300 dims 2x44 index 2 at 7 size -1 mask 0 data 0..0",
  )
  let filtered = Put::new()
    .byte(4)
    .byte(2)
    .byte(2)
    .byte(2)
    .byte(1)
    .byte(3)
    .byte(44)
    .byte(1)
    .wide(68)
    .u32(5)
    .wide(300)
  assert_eq(
    parsed_layout(filtered, 0x08, 0),
    "v4 class 2 address 300 dims 3x44 index 1 at 7 size 68 mask 5 data 0..0",
  )
  // A version 2 B-tree index always carries its node size, split percent
  // and merge percent, whatever the flags say.
  let btree = Put::new()
    .byte(4)
    .byte(2)
    .byte(1)
    .byte(2)
    .byte(1)
    .byte(2)
    .byte(44)
    .byte(5)
    .u32(4096)
    .byte(100)
    .byte(40)
    .wide(300)
  assert_eq(
    parsed_layout(btree, 0x08, 0),
    "v4 class 2 address 300 dims 2x44 index 5 at 7 size -1 mask 0 data 0..0",
  )
  let btree_unflagged = Put::new()
    .byte(4)
    .byte(2)
    .byte(0)
    .byte(2)
    .byte(1)
    .byte(2)
    .byte(44)
    .byte(5)
    .u32(4096)
    .byte(100)
    .byte(40)
    .wide(300)
  assert_eq(
    parsed_layout(btree_unflagged, 0x08, 0),
    "v4 class 2 address 300 dims 2x44 index 5 at 7 size -1 mask 0 data 0..0",
  )
  // Without the six bytes, the address is not where the message's own
  // spelling puts it: the message ends before the address does.
  let no_index = Put::new()
    .byte(4)
    .byte(2)
    .byte(0)
    .byte(2)
    .byte(1)
    .byte(2)
    .byte(44)
    .byte(5)
    .fill(8, 0xFF)
  assert_eq(
    parsed_layout(no_index, 0x08, 0),
    "Parse error: hdf: byte 14: the data ends at byte 16, 8 bytes being needed",
  )
}

///|
test "a layout message that contradicts the format is refused by the byte" {
  assert_eq(
    parsed_layout(Put::new().byte(3).byte(0), 0x08, 2),
    "Unsupported: hdf: byte 0: a shared layout message, which this reader does not read",
  )
  assert_eq(
    parsed_layout(Put::new().byte(1).byte(33).byte(0).fill(5, 0), 0x08, 0),
    "Parse error: hdf: byte 1: a layout of rank 33, past the format's 32",
  )
  assert_eq(
    parsed_layout(Put::new().byte(1).byte(0).byte(3).fill(5, 0), 0x08, 0),
    "Parse error: hdf: byte 2: a layout of class 3",
  )
  assert_eq(
    parsed_layout(Put::new().byte(3).byte(3), 0x08, 0),
    "Parse error: hdf: byte 1: a layout of class 3",
  )
  assert_eq(
    parsed_layout(Put::new().byte(4).byte(2).byte(0).byte(33).byte(1), 0x08, 0),
    "Parse error: hdf: byte 3: a layout of rank 33 that its message cannot hold",
  )
  assert_eq(
    parsed_layout(Put::new().byte(4).byte(3), 0x08, 0),
    "Unsupported: hdf: byte 1: a virtual dataset, which this reader does not read",
  )
  assert_eq(
    parsed_layout(Put::new().byte(4).byte(4), 0x08, 0),
    "Parse error: hdf: byte 1: a layout of class 4",
  )
  assert_eq(
    parsed_layout(Put::new().byte(5).byte(0), 0x08, 0),
    "Parse error: hdf: byte 0: layout message version 5",
  )
  assert_eq(
    parsed_layout(Put::new().byte(3).byte(0).u16(100), 0x08, 0),
    "Parse error: hdf: byte 2: compact data of 100 bytes leaves its message",
  )
  assert_eq(
    parsed_layout(
      Put::new()
      .byte(4)
      .byte(2)
      .byte(0)
      .byte(2)
      .byte(1)
      .byte(2)
      .byte(44)
      .byte(0)
      .wide(0),
      0x08,
      0,
    ),
    "Parse error: hdf: byte 7: a chunk index of type 0",
  )
  assert_eq(
    parsed_layout(Put::new().byte(4).byte(0).u16(4).text("ab"), 0x08, 0),
    "Parse error: hdf: byte 2: compact data of 4 bytes leaves its message",
  )
  assert_eq(
    parsed_layout(
      Put::new().byte(1).byte(0).byte(0).fill(5, 0).u32(100),
      0x08,
      0,
    ),
    "Parse error: hdf: byte 8: compact data of 100 bytes leaves its message",
  )
}

// ── filter pipelines and fill values ─────────────────────────────────

///|
test "a filter pipeline message is read as its filters" {
  // Version 1: six reserved bytes; a filter's name length is always
  // spelled, and an odd number of values is padded.
  let v1 = Put::new()
    .byte(1)
    .byte(2)
    .fill(6, 0)
    .u16(2)
    .u16(0)
    .u16(0)
    .u16(1)
    .u32(8)
    .u32(0)
    .u16(1)
    .u16(0)
    .u16(1)
    .u16(1)
    .u32(5)
    .u32(0)
  assert_eq(parsed_pipeline(v1, 0), "2 false 8; 1 true 5")
  // Version 2: a name only for a filter the format does not register.
  let v2 = Put::new().byte(2).byte(1).u16(1).u16(1).u16(1).u32(5)
  assert_eq(parsed_pipeline(v2, 0), "1 true 5")
  let named = Put::new()
    .byte(2)
    .byte(1)
    .u16(300)
    .u16(3)
    .u16(0)
    .u16(0)
    .text("abc")
  assert_eq(
    parsed_pipeline(named, 0),
    "Unsupported: hdf: byte 2: the filter unnamed (identification 300), which this reader does not read",
  )
  assert_eq(
    parsed_pipeline(Put::new().byte(3).byte(0), 0),
    "Parse error: hdf: byte 0: filter pipeline message version 3",
  )
  assert_eq(
    parsed_pipeline(Put::new().byte(1).byte(0), 2),
    "Unsupported: hdf: byte 0: a shared filter pipeline message, which this reader does not read",
  )
  let long_name = Put::new()
    .byte(1)
    .byte(1)
    .fill(6, 0)
    .u16(300)
    .u16(100)
    .u16(0)
    .u16(0)
  assert_eq(
    parsed_pipeline(long_name, 0),
    "Parse error: hdf: byte 8: a filter name of 100 bytes leaves its message",
  )
}

///|
test "a fill value reads as zero, or is refused by name; a message of another version by the byte" {
  assert_eq(parsed_fill(Put::new().byte(3).byte(0).u32(0), 0x05, 0), "answered")
  assert_eq(
    parsed_fill(Put::new().byte(3).byte(32).u32(4).u32(0), 0x05, 0),
    "answered",
  )
  assert_eq(
    parsed_fill(Put::new().byte(3).byte(32).u32(1).byte(5), 0x05, 0),
    "Unsupported: hdf: byte 0: a dataset with a fill value other than zero, which this reader does not read",
  )
  assert_eq(parsed_fill(Put::new().u32(2).byte(0).byte(0), 0x04, 0), "answered")
  assert_eq(
    parsed_fill(Put::new().u32(2).byte(0).byte(1), 0x04, 0),
    "Unsupported: hdf: byte 0: a dataset with a fill value other than zero, which this reader does not read",
  )
  assert_eq(
    parsed_fill(Put::new().byte(4), 0x05, 0),
    "Parse error: hdf: byte 0: fill value message version 4",
  )
  assert_eq(
    parsed_fill(
      Put::new().byte(2).byte(0).byte(0).byte(1).u32(4).u32(0),
      0x05,
      0,
    ),
    "answered",
  )
  assert_eq(
    parsed_fill(Put::new().byte(3).byte(32).u32(100), 0x05, 0),
    "Parse error: hdf: byte 2: a fill value of 100 bytes leaves its message",
  )
  assert_eq(
    parsed_fill(Put::new().byte(3).byte(32).u32(1).byte(0), 0x05, 2),
    "Unsupported: hdf: byte 0: a shared fill value message, which this reader does not read",
  )
}
