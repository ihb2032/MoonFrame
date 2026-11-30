// Paths through the file's groups: the child of a group under a name, a
// path resolved from a group — a soft link followed inside the file — and
// every group of the file in its order.

///|
/// The path of the link `name` under the group at `parent`.
fn child_path(parent : String, name : String) -> String {
  if parent == "/" {
    "/\{name}"
  } else {
    "\{parent}/\{name}"
  }
}

///|
/// What the group's link `name` points to, when the group holds the link.
fn find_link(
  file : File,
  group : Object,
  name : String,
) -> Target? raise @types.DataError {
  for link in group.links(file) {
    if link.name == name {
      return Some(link.target)
    }
  }
  None
}

///|
/// Stack the path's components on `work`, last first, so the first is
/// taken first. Empty components and a lone dot are passed over; a
/// parent reference is refused by name.
fn push_path(
  work : Array[String],
  value : String,
) -> Unit raise @types.DataError {
  let parts = value.split("/").collect()
  let mut i = parts.length() - 1
  while i >= 0 {
    let part = parts[i]
    if part == ".." {
      raise nope(
        "the path \"\{value}\", which names a parent and which this reader does not follow",
      )
    }
    if part != "" && part != "." {
      work.push(part.to_owned())
    }
    i = i - 1
  }
}

///|
/// The header of the object the path `value` leads to from the group
/// `from` — or from the root group when the path is absolute: each
/// component names a link of the group reached so far, and a soft link's
/// value is resolved in its turn, from the group holding it, within
/// sixty-four hops. Answers `None` when a component names no link, or
/// when the path passes through an object that is not a group.
fn resolve(
  file : File,
  from : Object,
  value : String,
) -> Int32? raise @types.DataError {
  let work : Array[String] = []
  push_path(work, value)
  let mut current = if value.has_prefix("/") { file.root } else { from.addr }
  let mut hops = 64
  while work.length() > 0 {
    let last = work.length() - 1
    let name = work[last]
    work.truncate(last)
    let group = object(file, current)
    if !group.is_group() {
      return None
    }
    let next = match find_link(file, group, name) {
      None => return None
      Some(Target::Object(found)) => found
      Some(Target::Soft(path)) => {
        hops = hops - 1
        if hops < 0 {
          raise bad("byte \{group.addr}: soft links nested more than 64 deep")
        }
        push_path(work, path)
        if path.has_prefix("/") {
          file.root
        } else {
          group.addr
        }
      }
    }
    current = next
  }
  Some(current)
}

///|
/// Every group of the file in its order — the root first, then each
/// group's children in the order the file stores its links — each object
/// walked once, so a group two links name is listed under the first path
/// that reaches it, and no link can loop. A soft link names a path, not an
/// object of its own, so the walk does not go through one and it is no
/// key; a key spelled through one still reads. The header of every object
/// the walk meets is read, a dataset's included, so a file that cuts any
/// of them short is refused.
fn groups(file : File) -> Array[(String, Object)] raise @types.DataError {
  let out : Array[(String, Object)] = []
  let visited : Array[Int32] = []
  let pending : Array[(String, Int32)] = [("/", file.root)]
  let mut i = 0
  while i >= 0 {
    let (path, addr) = pending[i]
    if seen(visited, addr) {
      // An ancestor met again once its last child's walk is done.
      i = i - 1
      continue
    }
    visited.push(addr)
    let current = object(file, addr)
    let children : Array[(String, Int32)] = []
    for link in current.links(file) {
      // A soft link names a path, not an object of its own: the walk does
      // not go through it, so it is no key — though a key spelled through
      // one reads.
      match link.target {
        Target::Object(found) =>
          children.push((child_path(path, link.name), found))
        Target::Soft(_) => ()
      }
    }
    if current.is_group() {
      out.push((path, current))
    }
    // The children are stacked last first, so the first is walked next
    // and the order of the links is kept; a group without children hands
    // the walk back to the entry below it.
    let mut j = children.length() - 1
    while j >= 0 {
      pending.push(children[j])
      j = j - 1
    }
    i = if children.length() > 0 { pending.length() - 1 } else { i - 1 }
  }
  out
}
