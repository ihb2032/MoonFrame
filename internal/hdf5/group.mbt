// Groups: an object's header and what it says the object is; the links of
// a group in the file's order — the old storage's symbol table (a version
// 1 B-tree of symbol table nodes over a local heap) and the new storage's
// compact link messages — with a soft link resolving inside the file, and
// a group storing its links densely, or a link outside the file, refused
// by name.

///|
/// An object of the file: its header, and what the header says it is.
priv struct Object {
  addr : Int32
  header : Header
  shape : Shape
}

///|
/// What an object's header says the object is: an old-style group — its
/// symbol table's B-tree (absent when it holds no link) and its local
/// heap —, a new-style group, a dataset, or a committed datatype.
priv enum Shape {
  OldGroup(Int32?, Int32)
  NewGroup
  Dataset
  Other
}

///|
/// One link of a group: the name it is filed under, and what it points
/// to — an object's header, or the path a soft link names.
priv struct Link {
  name : String
  target : Target
}

///|
/// What a link points to.
priv enum Target {
  Object(Int32)
  Soft(String)
}

///|
/// Whether the object is a group.
fn Object::is_group(self : Object) -> Bool {
  match self.shape {
    OldGroup(_, _) | NewGroup => true
    Dataset | Other => false
  }
}

///|
/// Open the object whose header lies at `addr`: read the header, and
/// take the symbol table message as an old-style group, a link info, link
/// or group info message as a new-style one, a layout message as a
/// dataset, and anything else as a committed datatype.
fn object(file : File, addr : Int32) -> Object raise @types.DataError {
  let head = header(file, addr)
  let shape = match head.find(0x11) {
    Some(message) => {
      if message.shared() {
        raise nope(
          "byte \{message.at}: a shared symbol table message, which this reader does not read",
        )
      }
      let r = message.reader(file)
      let btree = r.address_opt()
      let heap = r.address()
      OldGroup(btree, heap)
    }
    None =>
      if head.has(0x02) || head.has(0x06) || head.has(0x0A) {
        NewGroup
      } else if head.has(0x08) {
        Dataset
      } else {
        Other
      }
  }
  { addr, header: head, shape, }
}

///|
/// The links of the object, in the file's order: the order the symbol
/// table's B-tree holds them, or the order of the link messages. An
/// object that is not a group holds none.
fn Object::links(
  self : Object,
  file : File,
) -> Array[Link] raise @types.DataError {
  match self.shape {
    OldGroup(None, _) => []
    OldGroup(Some(root), heap) => {
      let links : Array[Link] = []
      group_tree(file, root, heap, links, [], 0)
      links
    }
    NewGroup => new_links(file, self.header)
    Dataset | Other => []
  }
}

///|
/// Read the group's version 1 B-tree from the node at `node`, and file
/// its leaves' links: a node at level zero holds symbol table nodes, and
/// one above holds nodes one level below it — a child at another level,
/// or a node already read (a loop), is refused. `under` is the level of
/// the node that led here, and zero at the root.
fn group_tree(
  file : File,
  node : Int32,
  heap : Int32,
  links : Array[Link],
  visited : Array[Int32],
  under : Int32,
) -> Unit raise @types.DataError {
  if seen(visited, node) {
    raise bad(
      "byte \{node}: a version 1 B-tree node that is its own descendant",
    )
  }
  visited.push(node)
  let r = file.reader(node)
  r.signature("TREE", "version 1 B-tree node")
  let kind_at = r.at
  let kind = r.u8()
  if kind != 0 {
    raise bad(
      "byte \{kind_at}: a version 1 B-tree of type \{kind} where a group's is type 0",
    )
  }
  let level_at = r.at
  let level = r.u8()
  if under > 0 && level != under - 1 {
    raise bad(
      "byte \{level_at}: a B-tree node at level \{level} under one at level \{under - 1}",
    )
  }
  let entries = r.u16()
  r.skip(file.off.to_int64() * 2L)
  // Each child is bracketed by two keys — heap offsets of names, an order
  // the nodes already spell — and is read between them.
  for _ in 0..<entries {
    r.skip(file.len.to_int64())
    let child = r.address()
    if level == 0 {
      // A leaf's symbol table node met before is the same loop; a node
      // above is guarded by its own entry.
      if seen(visited, child) {
        raise bad(
          "byte \{node}: a version 1 B-tree node that is its own descendant",
        )
      }
      visited.push(child)
      symbols(file, child, heap, links)
    } else {
      group_tree(file, child, heap, links, visited, level)
    }
  }
  r.skip(file.len.to_int64())
}

///|
/// Read the symbol table node at `node` and file its entries: each names
/// a link — by an offset into the group's local heap — and the object
/// header it points to, or, for a symbolic link, the heap offset of the
/// path it names.
fn symbols(
  file : File,
  node : Int32,
  heap : Int32,
  links : Array[Link],
) -> Unit raise @types.DataError {
  let r = file.reader(node)
  r.signature("SNOD", "symbol table node")
  let version_at = r.at
  let version = r.u8()
  if version != 1 {
    raise bad("byte \{version_at}: symbol table node version \{version}")
  }
  r.skip(1L)
  let count = r.u16()
  for _ in 0..<count {
    let at = r.at
    let name_offset = r.length()
    let addr = r.address_opt()
    let cache = r.u32()
    r.skip(4L)
    let scratch = r.at
    r.skip(16L)
    let name = heap_name(file, heap, name_offset)
    let target = match cache {
      0 | 1 =>
        match addr {
          Some(found) => Target::Object(found)
          None =>
            raise bad(
              "byte \{at}: the link \"\{name}\" names the undefined address",
            )
        }
      2 => {
        // The path of a symbolic link lies in the heap at the offset the
        // scratch pad's first four bytes spell; a value that starts with
        // a NUL byte is an external link's — another file's name and the
        // object's path in it.
        let value = file.bytes[scratch].to_int64() |
          (file.bytes[scratch + 1].to_int64() << 8) |
          (file.bytes[scratch + 2].to_int64() << 16) |
          (file.bytes[scratch + 3].to_int64() << 24)
        let (from, end) = heap_entry(file, heap, value)
        if file.bytes[from] == b'\x00' {
          raise nope(
            "byte \{at}: the external link \"\{name}\", which this reader does not follow",
          )
        }
        Target::Soft(text(file.bytes, from, end, "a soft link's value"))
      }
      other =>
        raise nope(
          "byte \{at}: the link \"\{name}\" is a symbolic link of cache type \{other}, which this reader does not read",
        )
    }
    links.push({ name, target, })
  }
}

///|
/// The NUL-terminated name the local heap at `heap` holds at `offset`.
/// The heap's data must lie inside the file, and the offset inside the
/// heap.
fn heap_name(
  file : File,
  heap : Int32,
  offset : Int64,
) -> String raise @types.DataError {
  let (from, end) = heap_entry(file, heap, offset)
  text(file.bytes, from, end, "a name in the local heap")
}

///|
/// The NUL-terminated entry the local heap at `heap` holds at `offset`:
/// the byte it starts at and the byte before its NUL. The heap's data
/// must lie inside the file, and the offset inside the heap.
fn heap_entry(
  file : File,
  heap : Int32,
  offset : Int64,
) -> (Int32, Int32) raise @types.DataError {
  let r = file.reader(heap)
  r.signature("HEAP", "local heap")
  let version_at = r.at
  let version = r.u8()
  if version != 0 {
    raise bad("byte \{version_at}: local heap version \{version}")
  }
  // The reserved byte, then two of padding: the sizes that follow start
  // at the header's eighth byte.
  r.skip(3L)
  let size = r.length()
  r.skip(file.len.to_int64())
  let data = r.address()
  if offset >= size {
    raise bad(
      "byte \{heap}: an offset \{offset} into a local heap of \{size} bytes",
    )
  }
  let start = data.to_int64() + offset
  if start > file.bytes.length().to_int64() ||
    size - offset > file.bytes.length().to_int64() - start {
    raise bad(
      "byte \{heap}: the local heap's data of \{size} bytes leaves the file",
    )
  }
  let from = start.to_int()
  let stop = from + (size - offset).to_int()
  let mut end = from
  while end < stop && file.bytes[end] != b'\x00' {
    end = end + 1
  }
  if end == stop {
    raise bad("byte \{from}: a name in the local heap that does not end")
  }
  (from, end)
}

///|
/// The links of a new-style group storing them compactly: its link
/// messages, in the header's order. A group storing them densely names a
/// fractal heap in its link info message, and is refused by name.
fn new_links(
  file : File,
  header : Header,
) -> Array[Link] raise @types.DataError {
  match header.find(0x02) {
    Some(message) => {
      if message.shared() {
        raise nope(
          "byte \{message.at}: a shared link info message, which this reader does not read",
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
            "byte \{message.at}: a group storing its links densely (a fractal heap with a version 2 B-tree), which this reader does not read",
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
  let links : Array[Link] = []
  for message in header.messages {
    if message.kind == 0x06 {
      links.push(link(file, message))
    }
  }
  links
}

///|
/// One link message: the name, and the object header it points to — or
/// the path a soft link names. An external link, a link of a type the
/// format does not define, and a shared link message are refused by name.
fn link(file : File, message : Message) -> Link raise @types.DataError {
  if message.shared() {
    raise nope(
      "byte \{message.at}: a shared link message, which this reader does not read",
    )
  }
  let r = message.reader(file)
  let at = message.at
  let version_at = r.at
  let version = r.u8()
  if version != 1 {
    raise bad("byte \{version_at}: link message version \{version}")
  }
  let flags = r.u8()
  // A hard link spells its type in a flag alone; the other kinds carry it.
  let kind = if (flags & 8) != 0 { r.u8() } else { 0 }
  if (flags & 4) != 0 {
    r.skip(8L)
  }
  if (flags & 16) != 0 {
    r.skip(1L)
  }
  let length = r.number(1 << (flags & 3))
  if length > (r.end - r.at).to_int64() {
    raise bad("byte \{at}: a link name of \{length} bytes leaves its message")
  }
  let name = text(file.bytes, r.at, r.at + length.to_int(), "a link name")
  r.skip(length)
  let target = match kind {
    0 => Target::Object(r.address())
    1 => {
      let size = r.u16()
      if size > r.end - r.at {
        raise bad(
          "byte \{at}: a soft link's value of \{size} bytes leaves its message",
        )
      }
      Target::Soft(text(file.bytes, r.at, r.at + size, "a soft link's value"))
    }
    64 =>
      raise nope(
        "byte \{at}: the external link \"\{name}\", which this reader does not follow",
      )
    other =>
      raise nope(
        "byte \{at}: the link \"\{name}\" of type \{other}, which this reader does not read",
      )
  }
  { name, target, }
}
