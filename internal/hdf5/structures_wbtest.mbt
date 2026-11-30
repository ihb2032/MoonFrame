// The reader's structures on synthetic bytes — object headers of both
// versions with their continuation blocks, superblocks with an extension,
// a dataset from its three messages, its chunk indexes and B-trees, the
// old group storage's B-tree, symbol table nodes and local heap, the link
// messages — and its paths over a corpus file.

// ── object headers ──────────────────────────────────────────────────

///|
test "a version 1 object header is read as its messages, and its continuation blocks followed" {
  assert_eq(header_v1_messages([(0x03, 0, integer_type(8))], 20), "3@24..36")
  assert_eq(
    header_v1_messages([(0x10, 2, Put::new().wide(500).wide(16))], 24),
    "Unsupported: hdf: byte 24: a shared object header continuation message, which this reader does not read",
  )
  assert_eq(
    header_v1_messages([(0x10, 0, Put::new().fill(8, 0xFF).wide(16))], 24),
    "Parse error: hdf: byte 24: an object header continuation names the undefined address",
  )
  assert_eq(
    header_v1_messages([(0x10, 0, Put::new().wide(32).wide(16))], 24),
    "Parse error: hdf: byte 24: an object header continuation block of 16 bytes leaves the file",
  )
  assert_eq(
    header_v1_messages([(0x10, 0, Put::new().wide(0).wide(32))], 24),
    "Parse error: hdf: byte 24: the object header continuation block at byte 0 continues into itself",
  )
  // A block cut short, or a message claiming past its block.
  let short = Put::new().byte(1).fill(7, 0).u32(1000).fill(4, 0).bytes()
  assert_eq(
    refused(() => ignore(header(over(short), 0))),
    "Parse error: hdf: byte 8: an object header block of 1000 bytes at byte 16 leaves the file",
  )
  let claiming = Put::new()
    .byte(1)
    .fill(7, 0)
    .u32(8)
    .fill(4, 0)
    .u16(0x03)
    .u16(100)
    .byte(0)
    .fill(3, 0)
    .bytes()
  assert_eq(
    refused(() => ignore(header(over(claiming), 0))),
    "Parse error: hdf: byte 16: a header message of type 3 claims 100 bytes, past the end of its object header block at byte 24",
  )
  // The header's block holds one continuation message, which leads to a
  // second block holding a datatype message.
  let p = Put::new()
  ignore(p.byte(1))
  ignore(p.fill(7, 0))
  ignore(p.u32(24))
  ignore(p.fill(4, 0))
  ignore(p.u16(0x10))
  ignore(p.u16(16))
  ignore(p.byte(0))
  ignore(p.fill(3, 0))
  ignore(p.wide(40))
  ignore(p.wide(20))
  ignore(p.u16(0x03))
  ignore(p.u16(12))
  ignore(p.byte(0))
  ignore(p.fill(3, 0))
  ignore(p.put(integer_type(8)))
  let followed = header(over(p.bytes()), 0)
  assert_eq(
    followed.messages.map(m => "\{m.kind}@\{m.at}..\{m.end}").join(" "),
    "16@24..40 3@48..60",
  )
}

///|
test "a version 2 object header is read as its messages, with the fields its flags spell" {
  assert_eq(
    header_v2_messages(0, message_v2(0x03, 0, integer_type(8))),
    "3@11..23",
  )
  // The attribute phase change thresholds, and the four times.
  assert_eq(
    header_v2_messages(0x30, message_v2(0x03, 0, integer_type(8))),
    "3@31..43",
  )
  // The creation order a tracked header gives every message.
  assert_eq(
    header_v2_messages(4, message_v2_tracked(0x03, 0, 1, integer_type(8))),
    "3@13..25",
  )
  let version3 = Put::new().text("OHDR").byte(3).byte(0).byte(0).u32(0).bytes()
  assert_eq(
    refused(() => ignore(header(over(version3), 0))),
    "Parse error: hdf: byte 4: an object header with the version 2 signature and version 3",
  )
  let huge = Put::new().text("OHDR").byte(2).byte(0).byte(200).bytes()
  assert_eq(
    refused(() => ignore(header(over(huge), 0))),
    "Parse error: hdf: byte 6: the object header's first chunk of 200 bytes leaves the file",
  )
  let big = Put::new().byte(0x03).u16(100).byte(0)
  assert_eq(
    header_v2_messages(0, big),
    "Parse error: hdf: byte 7: a header message of type 3 claims 100 bytes, past the end of its object header chunk at byte 11",
  )
  // A continuation block: an `OCHK` block of the same packed messages.
  let p = Put::new()
  ignore(p.text("OHDR"))
  ignore(p.byte(2))
  ignore(p.byte(0))
  ignore(p.byte(20))
  ignore(p.put(message_v2(0x10, 0, Put::new().wide(40).wide(24))))
  ignore(p.u32(0))
  ignore(p.fill(9, 0))
  ignore(p.text("OCHK"))
  ignore(p.put(message_v2(0x03, 0, integer_type(8))))
  ignore(p.u32(0))
  let followed = header(over(p.bytes()), 0)
  assert_eq(
    followed.messages.map(m => "\{m.kind}@\{m.at}..\{m.end}").join(" "),
    "16@11..27 3@48..60",
  )
  // A continuation block whose signature is not the format's.
  let broken = Put::new()
  ignore(broken.text("OHDR"))
  ignore(broken.byte(2))
  ignore(broken.byte(0))
  ignore(broken.byte(20))
  ignore(broken.put(message_v2(0x10, 0, Put::new().wide(40).wide(24))))
  ignore(broken.u32(0))
  ignore(broken.fill(9, 0))
  ignore(broken.text("XCHK"))
  ignore(broken.fill(20, 0))
  assert_eq(
    refused(() => ignore(header(over(broken.bytes()), 0))),
    "Parse error: hdf: byte 40: the object header continuation block does not start with the signature OCHK",
  )
}

// ── superblocks ──────────────────────────────────────────────────────

///|
/// A superblock of version 2 or 3: the signature, the widths, the base
/// address, the extension address, the end-of-file address, the root's
/// address and a checksum, in a file of `total` bytes.
fn superblock_bytes(
  version : Int32,
  extension : Int64,
  eof : Int64,
  root : Int64,
  total : Int32,
) -> Bytes {
  let p = Put::new()
  ignore(p.text("\u0089HDF\r\n\u001a\n"))
  ignore(p.byte(version))
  ignore(p.byte(8))
  ignore(p.byte(8))
  ignore(p.byte(0))
  ignore(p.wide(0))
  ignore(p.wide(extension))
  ignore(p.wide(eof))
  ignore(p.wide(root))
  ignore(p.u32(0))
  ignore(p.fill(total - p.bytes().length(), 0))
  p.bytes()
}

///|
test "a superblock of version 2 or 3 is read as the file's widths and root, and its extension read or refused" {
  let file = superblock(superblock_bytes(2, -1L, 128L, 48L, 128))
  assert_eq(file.root, 48)
  assert_eq(file.off, 8)
  assert_eq(file.len, 8)
  assert_eq(file.base, 0)
  let v3 = superblock(superblock_bytes(3, -1L, 128L, 48L, 128))
  assert_eq(v3.root, 48)
  assert_eq(
    refused(() => ignore(superblock(superblock_bytes(3, -1L, 128L, -1L, 128)))),
    "Parse error: hdf: byte 36: the root group's object header address is the undefined address",
  )
  assert_eq(
    refused(() => ignore(superblock(superblock_bytes(2, 500L, 128L, 48L, 128)))),
    "Parse error: hdf: byte 0: the superblock extension's address 500 leaves the file",
  )
  assert_eq(
    refused(() => ignore(superblock(superblock_bytes(2, -1L, 1000L, 48L, 128)))),
    "Parse error: hdf: byte 28: the file ends at byte 128 before the end-of-file address 1000 it names",
  )
  // An extension holding a driver information message: the file's data
  // lies in other files.
  let driver = Put::new()
  ignore(driver.put(Put::new().raw(superblock_bytes(2, 64L, 128L, 48L, 64))))
  ignore(driver.byte(1))
  ignore(driver.fill(7, 0))
  ignore(driver.u32(16))
  ignore(driver.fill(4, 0))
  ignore(driver.u16(0x14))
  ignore(driver.u16(8))
  ignore(driver.byte(0))
  ignore(driver.fill(3, 0))
  ignore(driver.wide(0))
  ignore(driver.fill(128 - driver.bytes().length(), 0))
  assert_eq(
    refused(() => ignore(superblock(driver.bytes()))),
    "Unsupported: hdf: byte 88: a file whose driver keeps its data in other files (a driver information message), which this reader does not read",
  )
  let plain = Put::new()
  ignore(plain.raw(superblock_bytes(2, 64L, 128L, 48L, 64)))
  ignore(plain.byte(1))
  ignore(plain.fill(7, 0))
  ignore(plain.u32(20))
  ignore(plain.fill(4, 0))
  ignore(plain.u16(0x03))
  ignore(plain.u16(12))
  ignore(plain.byte(0))
  ignore(plain.fill(3, 0))
  ignore(plain.put(integer_type(8)))
  ignore(plain.fill(128 - plain.bytes().length(), 0))
  let extended = superblock(plain.bytes())
  assert_eq(extended.root, 48)
}

// ── datasets ─────────────────────────────────────────────────────────

///|
/// A dataset whose header carries a dataspace, a layout and a one-byte
/// integer datatype message over a file of their bytes.
fn dataset_over(space : Put, layout : Put) -> (File, Object) {
  dataset_over_type(space, layout, integer_type(1))
}

///|
/// A dataset whose header carries a dataspace, a layout and the datatype
/// message named, in that order over a file of their bytes.
fn dataset_over_type(space : Put, layout : Put, dtype : Put) -> (File, Object) {
  let d = dtype.bytes().length()
  let s = space.bytes().length()
  let l = layout.bytes().length()
  let p = Put::new().put(dtype).put(space).put(layout)
  let file = over(p.bytes())
  let header = Header::{
    messages: [
      { kind: 0x03, flags: 0, at: 0, end: d, },
      { kind: 0x01, flags: 0, at: d, end: d + s, },
      { kind: 0x08, flags: 0, at: d + s, end: d + s + l, },
    ],
  }
  (file, Object::{ addr: 0, header, shape: Shape::Dataset, })
}

///|
/// The object whose header carries the messages named, over the file.
fn object_over(_file : File, messages : Array[Message]) -> Object {
  Object::{ addr: 0, header: Header::{ messages, }, shape: Shape::Dataset, }
}

///|
test "a dataset is read from its three messages, and refused when one is missing, shared or contradicts another" {
  let contiguous = Put::new().byte(3).byte(1).wide(0).wide(3)
  let (file, owner) = dataset_over(dataspace_message(1, [3L]), contiguous)
  let set = dataset(file, owner)
  assert_eq(set.space.elements, 3L)
  assert_eq(spelled_dtype(set.dtype), "Integer 1 true false")
  assert_eq(set.layout.size, 3L)
  assert_eq(
    refused(() => {
      ignore(
        dataset(
          file,
          object_over(file, [{ kind: 0x01, flags: 0, at: 0, end: 12, }]),
        ),
      )
    }),
    "Parse error: hdf: byte 0: a dataset whose header carries no datatype message",
  )
  assert_eq(
    refused(() => {
      ignore(
        dataset(
          file,
          object_over(file, [{ kind: 0x03, flags: 2, at: 0, end: 12, }]),
        ),
      )
    }),
    "Unsupported: hdf: byte 0: a shared datatype message, which this reader does not read",
  )
  assert_eq(
    refused(() => {
      ignore(
        dataset(
          file,
          object_over(file, [{ kind: 0x03, flags: 0, at: 0, end: 12, }]),
        ),
      )
    }),
    "Parse error: hdf: byte 0: a dataset whose header carries no dataspace message",
  )
  assert_eq(
    refused(() => {
      ignore(
        dataset(
          file,
          object_over(file, [
            { kind: 0x03, flags: 0, at: 0, end: 12, },
            { kind: 0x01, flags: 2, at: 12, end: 24, },
          ]),
        ),
      )
    }),
    "Unsupported: hdf: byte 12: a shared dataspace message, which this reader does not read",
  )
  assert_eq(
    refused(() => {
      ignore(
        dataset(
          file,
          object_over(file, [
            { kind: 0x03, flags: 0, at: 0, end: 12, },
            { kind: 0x01, flags: 0, at: 12, end: 24, },
          ]),
        ),
      )
    }),
    "Parse error: hdf: byte 0: a dataset whose header carries no layout message",
  )
  // A chunked layout of three dimensions under a dataspace of rank one.
  let three = Put::new().byte(3).byte(2).byte(3).wide(10).u32(3).u32(2).u32(44)
  let (f3, o3) = dataset_over(dataspace_message(1, [3L]), three)
  assert_eq(
    refused(() => ignore(dataset(f3, o3))),
    "Parse error: hdf: byte 24: a chunked layout of 3 dimensions under a dataspace of rank 1",
  )
  let empty = Put::new().byte(3).byte(2).byte(2).wide(10).u32(0).u32(8)
  let (f4, o4) = dataset_over(dataspace_message(1, [3L]), empty)
  assert_eq(
    refused(() => ignore(dataset(f4, o4))),
    "Parse error: hdf: byte 24: a chunk of 0 elements in dimension 0",
  )
  let huge = Put::new()
    .byte(3)
    .byte(2)
    .byte(4)
    .wide(10)
    .u32(0x7FFFFFFF)
    .u32(0x7FFFFFFF)
    .u32(0x7FFFFFFF)
    .u32(1)
  let (f5, o5) = dataset_over(dataspace_message(3, [1L, 1L, 1L]), huge)
  assert_eq(
    refused(() => ignore(dataset(f5, o5))),
    "Parse error: hdf: byte 40: a chunk of 2147483647 elements in dimension 2",
  )
  // Elements that fit a count, whose bytes do not: a chunk of two-to-the-
  // sixty-third elements over an eight-byte member.
  let wide = Put::new()
    .byte(3)
    .byte(2)
    .byte(4)
    .wide(10)
    .u32(0x200000)
    .u32(0x100000)
    .u32(0x100000)
    .u32(8)
  let (f9, o9) = dataset_over_type(
    dataspace_message(3, [1L, 1L, 1L]),
    wide,
    integer_type(8),
  )
  assert_eq(
    refused(() => ignore(dataset(f9, o9))),
    "Parse error: hdf: byte 40: a chunk of more bytes than a count can hold",
  )
  let big = Put::new().byte(3).byte(2).byte(2).wide(10).u32(0x8000000).u32(8)
  let (f6, o6) = dataset_over(dataspace_message(1, [0x8000000L]), big)
  assert_eq(
    refused(() => ignore(dataset(f6, o6))),
    "Unsupported: hdf: byte 24: a chunk of 134217728 bytes, past the 67108864 bytes this reader reads",
  )
  let small = Put::new().byte(3).byte(2).byte(2).wide(10).u32(2).u32(8)
  let (f7, o7) = dataset_over(dataspace_message(1, [3L]), small)
  assert_eq(dataset(f7, o7).chunk_bytes, 2L)
  // The rank a layout of version 4 spells is the dataspace's and one more.
  let short_rank = Put::new()
    .byte(4)
    .byte(2)
    .byte(0)
    .byte(1)
    .byte(1)
    .byte(3)
    .byte(2)
    .wide(10)
  let (f8, o8) = dataset_over(dataspace_message(1, [3L]), short_rank)
  assert_eq(
    refused(() => ignore(dataset(f8, o8))),
    "Parse error: hdf: byte 24: a chunked layout of 1 dimensions under a dataspace of rank 1",
  )
}

///|
/// A one-byte dataset of `elements` values whose chunked layout is the
/// one spelled, in a file of `total` zero bytes.
fn one_byte_set(
  layout : Layout,
  dims : Array[Int64],
  elements : Int64,
  total : Int32,
) -> (File, Dataset) {
  let file = over(Bytes::make(total, b'\x00'))
  let set = Dataset::{
    dtype: Integer(1, false, false),
    space: Space::{ dims, elements, },
    layout,
    filters: [],
    chunk_bytes: 8L,
  }
  (file, set)
}

///|
/// A version 4 chunked layout of `index` type at the byte `at`, naming
/// the address `address` and, for one chunk, its `size` in the file.
fn chunked_v4(
  index : Int32,
  at : Int32,
  address : Int32,
  size : Int64,
) -> Layout {
  {
    version: 4,
    kind: 2,
    address,
    dims: [8L, 1L],
    data_at: 0,
    data_end: 0,
    index,
    index_at: at,
    size,
    mask: 0,
  }
}

///|
/// A version 3 chunked layout naming the version 1 B-tree at `address`.
fn chunked_v3(address : Int32) -> Layout {
  {
    version: 3,
    kind: 2,
    address,
    dims: [8L, 1L],
    data_at: 0,
    data_end: 0,
    index: 0,
    index_at: 0,
    size: -1L,
    mask: 0,
  }
}

///|
test "the chunks of a dataset are listed from its index, and refused when the index contradicts the file" {
  let (file, unallocated) = one_byte_set(
    chunked_v4(1, 10, -1, 8L),
    [24L],
    24L,
    100,
  )
  assert_eq(chunks(file, unallocated).length(), 0)
  let (file, single) = one_byte_set(chunked_v4(1, 10, 10, 8L), [24L], 24L, 100)
  assert_eq(chunks(file, single).length(), 1)
  let (file, swelling) = one_byte_set(
    chunked_v4(1, 10, 10, 1000L),
    [24L],
    24L,
    100,
  )
  assert_eq(
    refused(() => ignore(chunks(file, swelling))),
    "Parse error: hdf: byte 10: a chunk of 1000 bytes that leaves the file",
  )
  let (small, many) = one_byte_set(
    chunked_v4(2, 10, 10, -1L),
    [0x100_0000_0000L],
    0x100_0000_0000L,
    100,
  )
  assert_eq(
    refused(() => ignore(chunks(small, many))),
    "Parse error: hdf: byte 10: an implicit chunk index of 137438953472 chunks, more than the file can spell",
  )
  let (file, none) = one_byte_set(
    { ..chunked_v4(2, 10, 10, -1L), dims: [0L, 1L], },
    [24L],
    24L,
    100,
  )
  assert_eq(
    refused(() => ignore(chunks(file, none))),
    "Parse error: hdf: byte 10: a chunk of 0 elements",
  )
  let (file, endless) = one_byte_set(
    chunked_v4(2, 10, 10, -1L),
    [9223372036854775807L],
    9223372036854775807L,
    100,
  )
  assert_eq(
    refused(() => ignore(chunks(file, endless))),
    "Parse error: hdf: byte 10: more chunks than a count can hold",
  )
  let (file, long) = one_byte_set(chunked_v4(2, 10, 10, -1L), [100L], 100L, 100)
  assert_eq(
    refused(() => ignore(chunks(file, long))),
    "Parse error: hdf: byte 10: an implicit chunk of 8 bytes at byte 98 that leaves the file",
  )
  let (file, square) = one_byte_set(
    chunked_v4(2, 10, 10, -1L),
    [2L, 3L],
    6L,
    100,
  )
  assert_eq(
    refused(() => ignore(chunks(file, square))),
    "Unsupported: hdf: byte 10: an implicit chunk index over 2 dimensions, which this reader does not read",
  )
  let (file, row) = one_byte_set(chunked_v4(2, 10, 10, -1L), [16L], 16L, 100)
  assert_eq(chunks(file, row).length(), 2)
  // A version 2 B-tree index, a fixed array and an extensible array are
  // refused by name.
  let (file, btree) = one_byte_set(chunked_v4(5, 10, 10, -1L), [24L], 24L, 100)
  assert_eq(
    refused(() => ignore(chunks(file, btree))),
    "Unsupported: hdf: byte 10: a dataset indexed by a version 2 B-tree, which this reader does not read",
  )
  let (file, fixed) = one_byte_set(chunked_v4(3, 10, 10, -1L), [24L], 24L, 100)
  assert_eq(
    refused(() => ignore(chunks(file, fixed))),
    "Unsupported: hdf: byte 10: a dataset indexed by a fixed array, which this reader does not read",
  )
  let (file, extended) = one_byte_set(
    chunked_v4(4, 10, 10, -1L),
    [24L],
    24L,
    100,
  )
  assert_eq(
    refused(() => ignore(chunks(file, extended))),
    "Unsupported: hdf: byte 10: a dataset indexed by an extensible array, which this reader does not read",
  )
}

///|
/// A key of a chunk B-tree: the chunk's size, its filter mask and its
/// offsets — the first, then the element's own.
fn chunk_key(size : Int32, offset : Int64) -> Put {
  Put::new().u32(size).u32(0).wide(offset).wide(0)
}

///|
/// A version 1 B-tree node of chunks: `kind`, `level`, and each child's
/// key and address, then the last key.
fn chunk_node(
  kind : Int32,
  level : Int32,
  children : Array[(Put, Int64)],
) -> Put {
  let p = Put::new()
  ignore(p.text("TREE"))
  ignore(p.byte(kind))
  ignore(p.byte(level))
  ignore(p.u16(children.length()))
  ignore(p.fill(16, 0xFF))
  for (key, address) in children {
    ignore(p.put(key))
    ignore(p.wide(address))
  }
  ignore(p.put(chunk_key(0, 0L)))
  p
}

///|
/// The chunks a version 1 B-tree at `node` holds, or the refusal.
fn chunks_of(bytes : Bytes, node : Int32, visited : Array[Int32]) -> String {
  let found : Array[Chunk] = []
  let outcome : Result[Unit, @types.DataError] = Ok(
    chunk_tree(over(bytes), node, 1, found, visited, 0),
  ) catch {
    e => Err(e)
  }
  match outcome {
    Ok(_) => found.map(c => "\{c.offset}:\{c.size}:\{c.mask}:\{c.at}").join(" ")
    Err(error) => error.message()
  }
}

///|
test "a version 1 B-tree of chunks is read down its levels, and refused when it loops or lies" {
  // A node with one child is eighty bytes: twenty-four of header, sixteen
  // of siblings, thirty-two of key and address, eight of the last key.
  let two_levels = Put::new()
    .put(chunk_node(1, 1, [(chunk_key(8, 0L), 80L)]))
    .put(chunk_node(1, 0, [(chunk_key(8, 0L), 160L)]))
    .fill(8, 0x61)
    .bytes()
  assert_eq(chunks_of(two_levels, 0, []), "0:8:0:160")
  assert_eq(
    chunks_of(two_levels, 80, [80]),
    "Parse error: hdf: byte 80: a version 1 B-tree node that is its own descendant",
  )
  let typed = chunk_node(0, 0, [(chunk_key(8, 0L), 80L)]).bytes()
  assert_eq(
    chunks_of(typed, 0, []),
    "Parse error: hdf: byte 4: a version 1 B-tree of type 0 where a chunk index's is type 1",
  )
  let level = Put::new()
    .put(chunk_node(1, 1, [(chunk_key(8, 0L), 80L)]))
    .put(chunk_node(1, 1, []))
    .bytes()
  assert_eq(
    chunks_of(level, 0, []),
    "Parse error: hdf: byte 85: a B-tree node at level 1 under one at level 0",
  )
  let past = Put::new()
    .put(chunk_node(1, 0, [(chunk_key(8, -9223372036854775808L), 80L)]))
    .fill(8, 0)
    .bytes()
  assert_eq(chunks_of(past, 0, []), "9223372036854775807:8:0:80")
  let missing = chunk_node(1, 0, [(chunk_key(8, 0L), -1L)]).bytes()
  assert_eq(chunks_of(missing, 0, []), "0:8:0:-1")
  let orphan = chunk_node(1, 1, [(chunk_key(8, 0L), -1L)]).bytes()
  assert_eq(
    chunks_of(orphan, 0, []),
    "Parse error: hdf: byte 24: a B-tree node's child named by the undefined address",
  )
  let looped = chunk_node(1, 0, [(chunk_key(8, 0L), 0L)]).bytes()
  assert_eq(
    chunks_of(looped, 0, []),
    "Parse error: hdf: byte 0: a version 1 B-tree node that is its own descendant",
  )
  let leaving = chunk_node(1, 0, [(chunk_key(8, 0L), 1000L)]).bytes()
  assert_eq(
    chunks_of(leaving, 0, []),
    "Parse error: hdf: byte 48: the address 1000 leaves the file, which ends at byte 80",
  )
}

///|
test "a dataset's data is assembled from its layout, and a layout that contradicts the data is refused" {
  let compact = Layout::{
    version: 3,
    kind: 0,
    address: -1,
    dims: [],
    data_at: 0,
    data_end: 4,
    index: 0,
    index_at: 0,
    size: -1L,
    mask: 0,
  }
  let (_, one) = one_byte_set(compact, [4L], 4L, 0)
  assert_eq(one.bytes(over(b"abcd")) == b"abcd", true)
  let two = Dataset::{
    ..one,
    dtype: Integer(4, false, false),
    space: Space::{ dims: [2L], elements: 2L, },
  }
  assert_eq(
    refused(() => ignore(two.bytes(over(b"abcdefgh")))),
    "Parse error: hdf: byte 0: compact data of 4 bytes where the dataset's 2 values of 4 bytes need 8",
  )
  let contiguous = Layout::{
    version: 3,
    kind: 1,
    address: 0,
    dims: [],
    data_at: 0,
    data_end: 0,
    index: 0,
    index_at: 0,
    size: 4L,
    mask: 0,
  }
  let beside = Dataset::{
    ..one,
    dtype: Integer(4, false, false),
    layout: contiguous,
    space: Space::{ dims: [1L], elements: 1L, },
  }
  assert_eq(beside.bytes(over(b"wxyz")) == b"wxyz", true)
  let short = Dataset::{ ..beside, layout: { ..contiguous, size: 2L, }, }
  assert_eq(
    refused(() => ignore(short.bytes(over(b"wxyz")))),
    "Parse error: hdf: byte 0: contiguous data of 2 bytes where the dataset's 1 values of 4 bytes need 4",
  )
  let cut = Dataset::{ ..beside, layout: { ..contiguous, address: 2, }, }
  assert_eq(
    refused(() => ignore(cut.bytes(over(b"wxyz")))),
    "Parse error: hdf: byte 2: contiguous data of 4 bytes where the dataset's 1 values of 4 bytes need 4",
  )
  let free = Dataset::{ ..beside, layout: { ..contiguous, address: -1, }, }
  assert_eq(free.bytes(over(b"wxyz")) == Bytes::make(4, b'\x00'), true)
  let vast = Dataset::{
    ..one,
    dtype: Integer(8, true, false),
    space: Space::{ dims: [0x1000000L], elements: 0x1000000L, },
  }
  assert_eq(
    refused(() => ignore(vast.bytes(over(b"")))),
    "Unsupported: hdf: a dataset of 16777216 values of 8 bytes, past the 67108864 bytes this reader reads at once",
  )
  let square = Dataset::{
    ..one,
    layout: chunked_v4(1, 0, 0, 8L),
    space: Space::{ dims: [2L, 2L], elements: 4L, },
  }
  assert_eq(
    refused(() => ignore(square.bytes(over(b"")))),
    "Unsupported: hdf: a chunked dataset of rank 2, which this reader does not read",
  )
  // Chunks past the extent, and chunks never allocated, read as zero.
  let tree = Put::new()
    .put(chunk_node(1, 0, [(chunk_key(8, 100L), 80L), (chunk_key(8, 1L), -1L)]))
    .bytes()
  let past_extent = Dataset::{
    ..one,
    layout: chunked_v3(0),
    space: Space::{ dims: [3L], elements: 3L, },
  }
  assert_eq(past_extent.bytes(over(tree)) == Bytes::make(3, b'\x00'), true)
}

///|
test "a version 1 or 2 contiguous dataset reads the size its layout does not store" {
  // The layout: the version, the rank, the class, five reserved bytes, the
  // address and one dimension — twenty bytes, no size.
  for version in [1, 2] {
    let dtype = integer_type(4)
    let space = dataspace_message(1, [1L])
    let d = dtype.bytes().length()
    let s = space.bytes().length()
    let l = 20
    let address = d + s + l
    let layout = Put::new()
      .byte(version)
      .byte(1)
      .byte(1)
      .fill(5, 0)
      .wide(address.to_int64())
      .u32(1)
    assert_eq(layout.bytes().length(), l)
    let file = over(
      Put::new().put(dtype).put(space).put(layout).text("wxyz").bytes(),
    )
    let header = Header::{
      messages: [
        { kind: 0x03, flags: 0, at: 0, end: d, },
        { kind: 0x01, flags: 0, at: d, end: d + s, },
        { kind: 0x08, flags: 0, at: d + s, end: d + s + l, },
      ],
    }
    let set = dataset(file, Object::{ addr: 0, header, shape: Shape::Dataset, })
    assert_eq(set.layout.version, version)
    assert_eq(set.layout.size, -1L)
    assert_eq(set.bytes(file) == b"wxyz", true)
    // The file holds three bytes where the dataspace's one four-byte
    // element needs four.
    let short = over(
      Put::new().put(dtype).put(space).put(layout).text("xyz").bytes(),
    )
    assert_eq(
      refused(() => ignore(set.bytes(short))),
      "Parse error: hdf: byte 44: contiguous data of 4 bytes where the dataset's 1 values of 4 bytes need 4",
    )
  }
}

// ── the old group storage ───────────────────────────────────────────

///|
/// A local heap of `size` bytes whose data lies at `data`: the signature,
/// the version, three bytes of padding, the size, the free list, the data
/// address.
fn local_heap(version : Int32, size : Int32, data : Int32) -> Put {
  let p = Put::new()
  ignore(p.text("HEAP"))
  ignore(p.byte(version))
  ignore(p.fill(3, 0))
  ignore(p.wide(size.to_int64()))
  ignore(p.fill(8, 0xFF))
  ignore(p.wide(data.to_int64()))
  p
}

///|
/// A symbol table node of `version` with one entry: the name's offset in
/// the heap, the object's address, the cache type and the scratch pad.
fn symbol_node(
  version : Int32,
  name_offset : Int32,
  address : Int64,
  cache : Int32,
  scratch : Put,
) -> Put {
  let p = Put::new()
  ignore(p.text("SNOD"))
  ignore(p.byte(version))
  ignore(p.byte(0))
  ignore(p.u16(1))
  ignore(p.wide(name_offset.to_int64()))
  ignore(p.wide(address))
  ignore(p.u32(cache))
  ignore(p.u32(0))
  ignore(p.put(scratch))
  p
}

///|
/// A group's version 1 B-tree node of `kind` and `level` with the
/// children named, each behind an eight-byte key.
fn group_node(kind : Int32, level : Int32, children : Array[Int64]) -> Put {
  let p = Put::new()
  ignore(p.text("TREE"))
  ignore(p.byte(kind))
  ignore(p.byte(level))
  ignore(p.u16(children.length()))
  ignore(p.fill(16, 0xFF))
  for child in children {
    ignore(p.wide(0))
    ignore(p.wide(child))
  }
  ignore(p.wide(0))
  p
}

///|
/// The names of a one-link group: `df` and padding to sixteen bytes.
fn names() -> Put {
  Put::new().text("df").fill(14, 0)
}

///|
/// The links a group's B-tree at `node` over the heap at `heap` holds, or
/// the refusal.
fn links_of(bytes : Bytes, node : Int32, heap : Int32) -> String {
  let links : Array[Link] = []
  let outcome : Result[Unit, @types.DataError] = Ok(
    group_tree(over(bytes), node, heap, links, [], 0),
  ) catch {
    e => Err(e)
  }
  match outcome {
    Ok(_) =>
      links
      .map(link => "\{link.name}@\{link.target is Target::Object(_)}")
      .join(" ")
    Err(error) => error.message()
  }
}

///|
test "a group of the old storage is read through its B-tree, its symbol table node and its heap" {
  // The heap at byte 0, the symbol table node at 32, the names at 80, the
  // B-tree at 96: a node with one child is forty-eight bytes.
  let one = Put::new()
    .put(local_heap(0, 32, 80))
    .put(symbol_node(1, 0, 200, 1, Put::new().fill(16, 0xFF)))
    .put(names())
    .put(group_node(0, 0, [32]))
    .fill(64, 0)
    .bytes()
  assert_eq(links_of(one, 96, 0), "df@true")
  // Two levels: the root's child is the node holding the symbol table
  // node; the heap header follows, the names last.
  let two = Put::new()
    .put(group_node(0, 1, [48]))
    .put(group_node(0, 0, [96]))
    .put(symbol_node(1, 0, 200, 1, Put::new().fill(16, 0xFF)))
    .put(local_heap(0, 16, 176))
    .put(names())
    .fill(64, 0)
    .bytes()
  assert_eq(links_of(two, 0, 144), "df@true")
  // A root whose child is the root itself: the loop guard at the entry.
  let seen = Put::new()
    .put(local_heap(0, 32, 80))
    .put(symbol_node(1, 0, 200, 1, Put::new().fill(16, 0xFF)))
    .put(names())
    .put(group_node(0, 1, [96]))
    .put(group_node(0, 0, [32]))
    .fill(64, 0)
    .bytes()
  assert_eq(
    links_of(seen, 96, 0),
    "Parse error: hdf: byte 96: a version 1 B-tree node that is its own descendant",
  )
  // The root named again by the leaf it led to.
  let twice = Put::new()
    .put(local_heap(0, 32, 80))
    .put(symbol_node(1, 0, 200, 1, Put::new().fill(16, 0xFF)))
    .put(names())
    .put(group_node(0, 0, [32, 96]))
    .fill(64, 0)
    .bytes()
  assert_eq(
    links_of(twice, 96, 0),
    "Parse error: hdf: byte 96: a version 1 B-tree node that is its own descendant",
  )
}

///|
test "a symbol table node or a local heap that contradicts the format is refused by the byte, and a link of another kind by name" {
  let versioned = Put::new()
    .put(local_heap(0, 32, 80))
    .put(symbol_node(2, 0, 200, 1, Put::new().fill(16, 0xFF)))
    .put(names())
    .put(group_node(0, 0, [32]))
    .fill(64, 0)
    .bytes()
  assert_eq(
    links_of(versioned, 96, 0),
    "Parse error: hdf: byte 36: symbol table node version 2",
  )
  let typed = Put::new()
    .put(local_heap(0, 32, 80))
    .put(symbol_node(1, 0, 200, 1, Put::new().fill(16, 0xFF)))
    .put(names())
    .put(group_node(1, 0, [32]))
    .fill(64, 0)
    .bytes()
  assert_eq(
    links_of(typed, 96, 0),
    "Parse error: hdf: byte 100: a version 1 B-tree of type 1 where a group's is type 0",
  )
  let level = Put::new()
    .put(local_heap(0, 32, 80))
    .put(symbol_node(1, 0, 200, 1, Put::new().fill(16, 0xFF)))
    .put(names())
    .put(group_node(0, 1, [144]))
    .put(group_node(0, 1, [32]))
    .fill(64, 0)
    .bytes()
  assert_eq(
    links_of(level, 96, 0),
    "Parse error: hdf: byte 149: a B-tree node at level 1 under one at level 0",
  )
  let undefined = Put::new()
    .put(local_heap(0, 32, 80))
    .put(symbol_node(1, 0, -1, 0, Put::new().fill(16, 0xFF)))
    .put(names())
    .put(group_node(0, 0, [32]))
    .fill(64, 0)
    .bytes()
  assert_eq(
    links_of(undefined, 96, 0),
    "Parse error: hdf: byte 40: the link \"df\" names the undefined address",
  )
  // A symbolic link whose heap value starts with a NUL byte: an external
  // link, to another file.
  let external = Put::new()
    .put(local_heap(0, 32, 80))
    .put(symbol_node(1, 0, 0, 2, Put::new().wide(8).fill(8, 0)))
    .put(names())
    .put(group_node(0, 0, [32]))
    .fill(64, 0)
    .bytes()
  assert_eq(
    links_of(external, 96, 0),
    "Unsupported: hdf: byte 40: the external link \"df\", which this reader does not follow",
  )
  let other = Put::new()
    .put(local_heap(0, 32, 80))
    .put(symbol_node(1, 0, 200, 3, Put::new().fill(16, 0xFF)))
    .put(names())
    .put(group_node(0, 0, [32]))
    .fill(64, 0)
    .bytes()
  assert_eq(
    links_of(other, 96, 0),
    "Unsupported: hdf: byte 40: the link \"df\" is a symbolic link of cache type 3, which this reader does not read",
  )
  // A soft link: the scratch pad names the offset of its value in the heap.
  let soft = Put::new()
    .put(local_heap(0, 32, 80))
    .put(symbol_node(1, 8, 0, 2, Put::new().wide(11).fill(8, 0)))
    .put(Put::new().fill(8, 0).text("df").byte(0).text("/x").byte(0).fill(2, 0))
    .put(group_node(0, 0, [32]))
    .bytes()
  let soft_links : Array[Link] = []
  group_tree(over(soft), 96, 0, soft_links, [], 0)
  assert_eq(soft_links[0].target is Target::Soft("/x"), true)
  // The heap itself.
  assert_eq(
    refused(() => ignore(heap_entry(over(local_heap(1, 32, 80).bytes()), 0, 0L))),
    "Parse error: hdf: byte 4: local heap version 1",
  )
  assert_eq(
    refused(() => {
      ignore(heap_entry(over(local_heap(0, 1000, 24).bytes()), 0, 0L))
    }),
    "Parse error: hdf: byte 0: the local heap's data of 1000 bytes leaves the file",
  )
  assert_eq(
    refused(() => {
      ignore(heap_entry(over(local_heap(0, 32, 16).bytes()), 0, 40L))
    }),
    "Parse error: hdf: byte 0: an offset 40 into a local heap of 32 bytes",
  )
  let endless = Put::new().put(local_heap(0, 4, 32)).fill(32, 0x61).bytes()
  assert_eq(
    refused(() => ignore(heap_entry(over(endless), 0, 0L))),
    "Parse error: hdf: byte 32: a name in the local heap that does not end",
  )
}

// ── link messages ────────────────────────────────────────────────────

///|
/// A version 1 link message: the flags, the fields they spell, the name
/// and the target.
fn link_message(
  flags : Int32,
  before : Put,
  name : String,
  target : Put,
) -> Put {
  let p = Put::new()
  ignore(p.byte(1))
  ignore(p.byte(flags))
  ignore(p.put(before))
  ignore(p.byte(name.length()))
  ignore(p.text(name))
  ignore(p.put(target))
  p
}

///|
/// The link a link message spells over the bytes, or the refusal.
fn link_of(message : Put, flags : Int32) -> String {
  let bytes = message.bytes()
  let file = over(Put::new().put(message).fill(256, 0).bytes())
  let outcome : Result[Link, @types.DataError] = Ok(
    link(file, Message::{ kind: 0x06, flags, at: 0, end: bytes.length(), }),
  ) catch {
    e => Err(e)
  }
  match outcome {
    Ok(found) => "\{found.name} soft=\{found.target is Target::Soft(_)}"
    Err(error) => error.message()
  }
}

///|
test "a link message is read as the link it spells, and one of another kind refused by name" {
  assert_eq(
    link_of(link_message(0, Put::new(), "df", Put::new().wide(200)), 0),
    "df soft=false",
  )
  assert_eq(
    link_of(
      link_message(
        8,
        Put::new().byte(1),
        "df",
        Put::new().u16(3).text("/x").byte(0),
      ),
      0,
    ),
    "df soft=true",
  )
  assert_eq(
    link_of(
      link_message(
        20,
        Put::new().fill(8, 0).byte(0),
        "df",
        Put::new().wide(200),
      ),
      0,
    ),
    "df soft=false",
  )
  assert_eq(
    link_of(link_message(0, Put::new(), "df", Put::new().wide(200)), 2),
    "Unsupported: hdf: byte 0: a shared link message, which this reader does not read",
  )
  let texts = [
    (
      Put::new().byte(2).byte(0).byte(0),
      "Parse error: hdf: byte 0: link message version 2",
    ),
    (
      Put::new().byte(1).byte(0).byte(100),
      "Parse error: hdf: byte 0: a link name of 100 bytes leaves its message",
    ),
    (
      Put::new().byte(1).byte(8).byte(1).byte(2).text("df").u16(100),
      "Parse error: hdf: byte 0: a soft link's value of 100 bytes leaves its message",
    ),
    (
      Put::new().byte(1).byte(8).byte(5).byte(2).text("df").wide(200),
      "Unsupported: hdf: byte 0: the link \"df\" of type 5, which this reader does not read",
    ),
  ]
  for (bytes, expected) in texts {
    assert_eq(link_of(bytes, 0), expected)
  }
}

///|
test "a new-style group's compact links are its link messages, and its link info message is stepped over" {
  let file = over(b"0123456789abcdef")
  // A link info message with a maximum creation index and a creation
  // order index, and nothing dense behind it.
  let info = Put::new()
    .byte(0)
    .byte(3)
    .wide(0)
    .fill(8, 0xFF)
    .fill(8, 0xFF)
    .fill(8, 0xFF)
  let hard = link_message(0, Put::new(), "df", Put::new().wide(200))
  let bytes = Put::new().put(info).put(hard).bytes()
  let header = Header::{
    messages: [
      { kind: 0x02, flags: 0, at: 0, end: 34, },
      { kind: 0x06, flags: 0, at: 34, end: bytes.length(), },
    ],
  }
  let links = new_links(
    over(Put::new().raw(bytes).fill(256, 0).bytes()),
    header,
  )
  assert_eq(links.length(), 1)
  assert_eq(links[0].name, "df")
  let bare = Header::{
    messages: [{ kind: 0x06, flags: 0, at: 0, end: hard.bytes().length(), }],
  }
  assert_eq(
    new_links(over(Put::new().put(hard).fill(256, 0).bytes()), bare).length(),
    1,
  )
  let shared = Header::{
    messages: [{ kind: 0x02, flags: 2, at: 0, end: 16, }],
  }
  assert_eq(
    refused(() => ignore(new_links(file, shared))),
    "Unsupported: hdf: byte 0: a shared link info message, which this reader does not read",
  )
}

///|
test "an object is a group, a dataset or another object by the messages it carries" {
  let table = (0x11, 0, Put::new().fill(8, 0xFF).wide(96))
  assert_eq(header_v1_messages([table], 24), "17@24..40")
  let old = object(
    over(Put::new().raw(header_v1_bytes([table], 24)).fill(64, 0).bytes()),
    0,
  )
  assert_eq(old.is_group(), true)
  assert_eq(old.shape is Shape::OldGroup(None, 96), true)
  assert_eq(old.links(over(Bytes::make(96, b'\x00'))).length(), 0)
  assert_eq(
    refused(() => {
      ignore(object(over(header_v1_bytes([(0x11, 2, table.2)], 24)), 0))
    }),
    "Unsupported: hdf: byte 24: a shared symbol table message, which this reader does not read",
  )
  let nothing = object(over(header_v1_bytes([], 0)), 0)
  assert_eq(nothing.shape is Shape::Other, true)
  assert_eq(nothing.is_group(), false)
  assert_eq(nothing.links(over(Bytes::make(0, b'\x00'))).length(), 0)
  let layout = Put::new().byte(3).byte(1).fill(8, 0xFF).wide(8)
  assert_eq(
    object(over(header_v1_bytes([(0x08, 0, layout)], 26)), 0).shape
    is Shape::Dataset,
    true,
  )
  let group_info = Put::new().byte(0).byte(0)
  assert_eq(
    object(over(header_v1_bytes([(0x0A, 0, group_info)], 10)), 0).shape
    is Shape::NewGroup,
    true,
  )
}

// ── paths over a corpus file ─────────────────────────────────────────

///|
test "a path is resolved through the groups, a soft link followed, and refused when it names a parent" {
  let (file, root) = corpus_root("h5_soft.h5")
  assert_eq(
    refused(() => ignore(resolve(file, root, "/df/.."))),
    "Unsupported: hdf: the path \"/df/..\", which names a parent and which this reader does not follow",
  )
  assert_eq(resolve(file, root, "/nope"), None)
  assert_eq(resolve(file, root, "/df/table/x"), None)
  assert_eq(resolve(file, root, "/numbers"), None)
  let direct = match resolve(file, root, "/df") {
    Some(found) => found
    None => -1
  }
  assert_eq(resolve(file, root, "/rel"), Some(direct))
  assert_eq(resolve(file, root, "/alias"), Some(direct))
  assert_eq(
    resolve(file, root, "//df/./table"),
    resolve(file, root, "/df/table"),
  )
  let walked = groups(file)
  assert_eq(walked.map(pair => pair.0).join(","), "/,/df")
  assert_eq(
    missing(file, "/nope").message(),
    "Invalid operation: hdf: the file holds no table under \"/nope\"; its keys: /df",
  )
}

// ── inflating a chunk ────────────────────────────────────────────────

///|
test "a chunk's zlib stream inflates to its layout's size, and one that does not is refused by the byte" {
  let (file, root) = corpus_root("h5_deflate.h5")
  let table = match resolve(file, root, "/df/table") {
    Some(found) => object(file, found)
    None => raise bad("the corpus file holds no table")
  }
  let set = dataset(file, table)
  let found = chunks(file, set)
  let first = found[0]
  let stream = file.bytes[first.at:first.at + first.size.to_int()].to_owned()
  let plain = inflate(stream, set.chunk_bytes + 64L, first.at)
  assert_eq(plain.length().to_int64(), set.chunk_bytes)
  let followed = Put::new().raw(stream).text("junk").bytes()
  assert_eq(
    refused(() => ignore(inflate(followed, 1000000L, 0))),
    "Parse error: hdf: byte 0: 4 bytes follow the zlib stream a chunk holds",
  )
  assert_eq(
    refused(() => ignore(inflate(stream, 10L, 0))),
    "Parse error: hdf: byte 0: a zlib stream that inflates past the 10 bytes its chunk's layout allows",
  )
  assert_eq(
    refused(() => ignore(inflate(b"garbage!", 100L, 0))),
    "Parse error: hdf: byte 0: a zlib stream that is not a zlib stream",
  )
  assert_eq(
    refused(() => ignore(inflate(b"", 100L, 0))),
    "Parse error: hdf: byte 0: a zlib stream that ends before its trailer",
  )
}
