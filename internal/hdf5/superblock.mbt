// The superblock: the format signature at the file's head or after a user
// block, the version, the widths of an address and a length, the
// end-of-file address a truncation is checked against, and the root
// group's header.

///|
/// Whether the format signature — `\211HDF\r\n\032\n` — lies at `at`.
fn is_signature(bytes : Bytes, at : Int32) -> Bool {
  bytes[at] == b'\x89' &&
  bytes[at + 1] == b'H' &&
  bytes[at + 2] == b'D' &&
  bytes[at + 3] == b'F' &&
  bytes[at + 4] == b'\r' &&
  bytes[at + 5] == b'\n' &&
  bytes[at + 6] == b'\x1a' &&
  bytes[at + 7] == b'\n'
}

///|
/// Open the file. The superblock is found by its signature: at byte 0, or
/// at byte 512 and at each doubling after it, where a user block precedes
/// it — and every address the file holds is then counted from the
/// signature's own byte. Answers the file with the widths its superblock
/// gives an address and a length; a width of two, four or eight bytes is
/// read.
///
/// Raises `Unsupported`, naming what it is, for a file that carries no
/// signature, for a superblock version other than 0 to 3, for an address
/// or length width this reader does not read, and for a file whose driver
/// keeps its data in other files. Raises `ParseError`, naming the byte,
/// for a superblock cut short, for a root group outside the file, and for
/// a file that ends before the end-of-file address its superblock names.
fn superblock(bytes : Bytes) -> File raise @types.DataError {
  let total = bytes.length().to_int64()
  let mut base = 0L
  let mut found = false
  while base + 8L <= total {
    if is_signature(bytes, base.to_int()) {
      found = true
      break
    }
    // The next candidate is the double, counted wide enough that the
    // doubling cannot run past the word.
    base = if base == 0L { 512L } else { base * 2L }
  }
  if !found {
    raise nope("byte 0: the file signature is not an HDF5 file's")
  }
  let file = File::{ bytes, base: base.to_int(), off: 8, len: 8, root: 0, }
  let base = base.to_int()
  let r = file.reader(base + 8)
  let version_at = base + 8
  let version = r.u8()
  let (off, len, eof, eof_at, named_base, root, root_at, extension) = if version ==
    0 ||
    version == 1 {
    r.skip(4L)
    let off_at = r.at
    let off = r.u8()
    let len_at = r.at
    let len = r.u8()
    r.skip(1L)
    // The two B-tree degrees, two bytes each, and the four consistency
    // flags.
    r.skip(8L)
    if version == 1 {
      r.skip(4L)
    }
    // The base address the superblock names: the addresses are counted
    // from where the signature was found, as the format defines for a
    // file wrapped after it was written, and the named base says how far
    // the file moved.
    let named_base = r.raw_address(off)
    r.skip(off.to_int64())
    let eof_at = r.at
    let eof = r.raw_address(off)
    r.skip(off.to_int64())
    r.skip(off.to_int64())
    let root_at = r.at
    let root = r.raw_address(off)
    if root < 0L {
      raise bad(
        "byte \{root_at}: the root group's symbol table entry names the undefined address",
      )
    }
    r.skip(24L)
    widths(off_at, off, len_at, len)
    (off, len, eof, eof_at, named_base, root, root_at, -1L)
  } else if version == 2 || version == 3 {
    let off_at = r.at
    let off = r.u8()
    let len_at = r.at
    let len = r.u8()
    r.skip(1L)
    let named_base = r.raw_address(off)
    let extension = r.raw_address(off)
    let eof_at = r.at
    let eof = r.raw_address(off)
    let root_at = r.at
    let root = r.raw_address(off)
    if root < 0L {
      raise bad(
        "byte \{root_at}: the root group's object header address is the undefined address",
      )
    }
    r.skip(4L)
    widths(off_at, off, len_at, len)
    (off, len, eof, eof_at, named_base, root, root_at, extension)
  } else {
    raise nope(
      "byte \{version_at}: superblock version \{version}, which this reader does not read",
    )
  }
  // The end-of-file address is absolute: the superblock's own value moved
  // by however far the file moved after it was written.
  let moved = base.to_int64() - (if named_base < 0L { 0L } else { named_base })
  let end = eof + moved
  if eof >= 0L && end > total {
    raise bad(
      "byte \{eof_at}: the file ends at byte \{total} before the end-of-file address \{eof} it names",
    )
  }
  if root >= total || base.to_int64() + root >= total {
    raise bad(
      "byte \{root_at}: the root group's address \{root} leaves the file, which ends at byte \{total}",
    )
  }
  let open = File::{ bytes, base, off, len, root: base + root.to_int(), }
  if extension >= 0L {
    superblock_extension(open, extension)
  }
  open
}

///|
/// Refuse an address or length width this reader does not read, naming
/// the byte it is spelled at.
fn widths(
  off_at : Int32,
  off : Int32,
  len_at : Int32,
  len : Int32,
) -> Unit raise @types.DataError {
  if off != 2 && off != 4 && off != 8 {
    raise nope(
      "byte \{off_at}: addresses of \{off} bytes, which this reader does not read",
    )
  }
  if len != 2 && len != 4 && len != 8 {
    raise nope(
      "byte \{len_at}: lengths of \{len} bytes, which this reader does not read",
    )
  }
}

///|
/// The superblock extension: an object header. A file whose driver keeps
/// its data in other files — the multi and the family drivers — says so
/// here, and is refused by name; its other messages describe free space
/// and B-tree degrees this reader does not depend on, and are passed
/// over.
fn superblock_extension(
  file : File,
  address : Int64,
) -> Unit raise @types.DataError {
  let at = file.base.to_int64() + address
  if at >= file.bytes.length().to_int64() {
    raise bad(
      "byte \{file.base}: the superblock extension's address \{address} leaves the file",
    )
  }
  let ext = header(file, at.to_int())
  match ext.find(0x14) {
    Some(message) =>
      raise nope(
        "byte \{message.at}: a file whose driver keeps its data in other files (a driver information message), which this reader does not read",
      )
    None => ()
  }
}
