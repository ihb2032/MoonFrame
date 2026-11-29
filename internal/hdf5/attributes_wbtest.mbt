// The attribute message and the superblock of versions 0 and 1 on
// synthetic bytes: the attributes an object holds compactly, the messages
// this reader refuses by name, and the fields the older superblocks spell.

///|
/// The attribute `wanted` a message of the kind and flags spells, as text,
/// or the refusal; `none` when the object holds no attribute of the name.
fn attribute_of(
  wanted : String,
  kind : Int32,
  flags : Int32,
  message : Put,
) -> String {
  let bytes = message.bytes()
  let header = Header::{
    messages: [{ kind, flags, at: 0, end: bytes.length(), }],
  }
  let outcome : Result[Attr?, @types.DataError] = Ok(
    header.attribute(over(bytes), wanted),
  ) catch {
    e => Err(e)
  }
  match outcome {
    Ok(None) => "none"
    Ok(Some(attr)) =>
      "\{spelled_dtype(attr.dtype)} \{attr.elements} at \{attr.at}"
    Err(error) => error.message()
  }
}

///|
/// A version 1 attribute message naming `name`, of a one-byte integer
/// whose dataspace `space` spells the elements, and the values `values`.
fn attribute_v1(name : String, dtype : Put, space : Put, values : Put) -> Put {
  let p = Put::new()
  ignore(p.byte(1))
  ignore(p.byte(0))
  ignore(p.u16(name.length() + 1))
  ignore(p.u16(dtype.bytes().length()))
  ignore(p.u16(space.bytes().length()))
  ignore(p.text(name))
  ignore(p.byte(0))
  ignore(p.fill(7 - name.length(), 0))
  ignore(p.put(dtype))
  ignore(p.fill((8 - dtype.bytes().length() % 8) % 8, 0))
  ignore(p.put(space))
  ignore(p.fill((8 - space.bytes().length() % 8) % 8, 0))
  ignore(p.put(values))
  p
}

///|
test "an attribute of the compact storage is read as its datatype, its element count and the byte its values start at" {
  let one_byte = datatype_message(1, 0, 8, 1, integer_properties(8))
  let scalar = Put::new().byte(1).byte(0).byte(0).fill(5, 0)
  let five = attribute_v1("a", one_byte, scalar, Put::new().byte(5))
  assert_eq(attribute_of("a", 0x0C, 0, five), "Integer 1 true false 1 at 40")
  assert_eq(attribute_of("b", 0x0C, 0, five), "none")
  // Version 2 pads nothing.
  let v2 = Put::new()
    .byte(2)
    .byte(0)
    .u16(2)
    .u16(12)
    .u16(4)
    .text("a")
    .byte(0)
    .put(one_byte)
    .put(Put::new().byte(2).byte(0).byte(0).byte(0))
    .byte(5)
  assert_eq(attribute_of("a", 0x0C, 0, v2), "Integer 1 true false 1 at 26")
  // Version 3 spells the name's character set.
  let v3 = Put::new()
    .byte(3)
    .byte(0)
    .u16(2)
    .u16(12)
    .u16(4)
    .byte(0)
    .text("a")
    .byte(0)
    .put(one_byte)
    .put(Put::new().byte(2).byte(0).byte(0).byte(0))
    .byte(5)
  assert_eq(attribute_of("a", 0x0C, 0, v3), "Integer 1 true false 1 at 27")
  // A dataspace of two elements: the attribute holds two values.
  let pair = Put::new().byte(2).byte(1).byte(0).byte(1).wide(2)
  let two = attribute_v1("a", one_byte, pair, Put::new().byte(5).byte(6))
  assert_eq(attribute_of("a", 0x0C, 0, two), "Integer 1 true false 2 at 48")
  // A zero first dimension leaves no element whatever follows it.
  let empty = Put::new().byte(2).byte(2).byte(0).byte(1).wide(0).wide(3)
  let none = attribute_v1("a", one_byte, empty, Put::new())
  assert_eq(attribute_of("a", 0x0C, 0, none), "Integer 1 true false 0 at 56")
}

///|
test "an attribute message is refused by name when shared, by the byte when it contradicts itself" {
  let one_byte = datatype_message(1, 0, 8, 1, integer_properties(8))
  let scalar = Put::new().byte(1).byte(0).byte(0).fill(5, 0)
  let five = attribute_v1("a", one_byte, scalar, Put::new().byte(5))
  assert_eq(
    attribute_of("a", 0x0C, 2, five),
    "Unsupported: hdf: byte 0: a shared attribute message, which this reader does not read",
  )
  let shared = Put::new()
    .byte(2)
    .byte(1)
    .u16(2)
    .u16(12)
    .u16(4)
    .text("a")
    .byte(0)
  assert_eq(
    attribute_of("a", 0x0C, 0, shared),
    "Unsupported: hdf: byte 0: an attribute whose datatype or dataspace is shared, which this reader does not read",
  )
  assert_eq(
    attribute_of(
      "a",
      0x0C,
      0,
      Put::new().byte(4).byte(0).u16(2).u16(12).u16(4).text("a").byte(0),
    ),
    "Parse error: hdf: byte 0: attribute message version 4, which this reader does not read",
  )
  // A name that leaves its message.
  assert_eq(
    attribute_of(
      "a",
      0x0C,
      0,
      Put::new().byte(1).byte(0).u16(100).u16(12).u16(4),
    ),
    "Parse error: hdf: byte 8: an attribute's field of 100 bytes leaves its message, which ends at byte 8",
  )
  // Values that leave its message.
  let cut = Put::new()
    .byte(1)
    .byte(0)
    .u16(2)
    .u16(12)
    .u16(12)
    .text("a")
    .byte(0)
    .fill(6, 0)
    .put(one_byte)
    .fill(4, 0)
    .put(Put::new().byte(2).byte(1).byte(0).byte(1).wide(3))
    .fill(4, 0)
  assert_eq(
    attribute_of("a", 0x0C, 0, cut),
    "Parse error: hdf: byte 0: the attribute's values of 3 bytes leave its message, which ends at byte 48",
  )
  // Elements that fit a count whose bytes do not.
  let text_type = datatype_message(1, 3, 0, 8, Put::new())
  let vast = Put::new()
    .byte(1)
    .byte(1)
    .byte(1)
    .fill(5, 0)
    .wide(0x2000_0000_0000_0000L)
    .wide(0x2000_0000_0000_0000L)
  let heavy = attribute_v1("a", text_type, vast, Put::new())
  assert_eq(
    attribute_of("a", 0x0C, 0, heavy),
    "Parse error: hdf: byte 0: an attribute of more bytes than a count can hold",
  )
}

///|
test "an attribute info message is stepped over, and refused when shared or when it names a dense storage" {
  // The flags spell a maximum creation index and a creation order index.
  let tracked = Put::new()
    .byte(0)
    .byte(1)
    .wide(0)
    .fill(8, 0xFF)
    .fill(8, 0xFF)
    .fill(8, 0xFF)
  assert_eq(attribute_of("a", 0x15, 0, tracked), "none")
  let ordered = Put::new()
    .byte(0)
    .byte(2)
    .fill(8, 0xFF)
    .fill(8, 0xFF)
    .fill(8, 0xFF)
  assert_eq(attribute_of("a", 0x15, 0, ordered), "none")
  let both = Put::new()
    .byte(0)
    .byte(3)
    .wide(0)
    .fill(8, 0xFF)
    .fill(8, 0xFF)
    .fill(8, 0xFF)
  assert_eq(attribute_of("a", 0x15, 0, both), "none")
  assert_eq(
    attribute_of("a", 0x15, 2, tracked),
    "Unsupported: hdf: byte 0: a shared attribute info message, which this reader does not read",
  )
}

///|
/// A superblock of version 0 or 1: the signature, the versions, the
/// widths, the B-tree degrees, the base address, the free space, the
/// end-of-file address, the driver's address and the root's entry — its
/// link name offset, the header's address, and the rest of it.
fn superblock_v01(
  version : Int32,
  eof : Int64,
  root : Int64,
  total : Int32,
) -> Bytes {
  let p = Put::new()
  ignore(p.text("\u0089HDF\r\n\u001a\n"))
  ignore(p.byte(version))
  ignore(p.byte(0))
  ignore(p.byte(0))
  ignore(p.byte(0))
  ignore(p.byte(0))
  ignore(p.byte(8))
  ignore(p.byte(8))
  ignore(p.byte(0))
  ignore(p.fill(8, 0))
  if version == 1 {
    ignore(p.fill(4, 0))
  }
  ignore(p.wide(0))
  ignore(p.wide(-1))
  ignore(p.wide(eof))
  ignore(p.wide(-1))
  ignore(p.wide(0))
  ignore(p.wide(root))
  ignore(p.fill(24, 0))
  ignore(p.fill(total - p.bytes().length(), 0))
  p.bytes()
}

///|
test "a superblock of version 0 or 1 is read as the file's widths and root" {
  let v0 = superblock(superblock_v01(0, 128L, 96L, 128))
  assert_eq(v0.root, 96)
  assert_eq(v0.off, 8)
  assert_eq(v0.len, 8)
  let v1 = superblock(superblock_v01(1, 128L, 96L, 128))
  assert_eq(v1.root, 96)
  assert_eq(
    refused(() => ignore(superblock(superblock_v01(1, 1000L, 96L, 128)))),
    "Parse error: hdf: byte 44: the file ends at byte 128 before the end-of-file address 1000 it names",
  )
  assert_eq(
    refused(() => ignore(superblock(superblock_v01(1, 128L, 500L, 128)))),
    "Parse error: hdf: byte 68: the root group's address 500 leaves the file, which ends at byte 128",
  )
}
