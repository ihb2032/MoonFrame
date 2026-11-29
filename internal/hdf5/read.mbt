// The reader's two entries: the keys of the tables a file holds, and one
// table's columns — the first table's by default.

///|
/// The keys of the tables the file holds: the paths, in the file's order,
/// of the groups whose attributes name a frame in the reference's table
/// format — `/df` for a frame stored under the key `df`.
///
/// The order is a walk from the root group, each group's children in the
/// order the file stores its links — the order of the old storage's
/// B-tree, which the reference's writer keeps alphabetical, or the order
/// of the link messages. An object two links name is listed once, and a
/// soft link is no key, though a key spelled through one reads. The header
/// of every object the walk meets is read, so a file that cuts any of
/// them short is refused; the data of a dataset is not read.
///
/// Raises `Unsupported`, naming what it is, for a file that is not an
/// HDF5 file, and for a superblock version, an address width, a link
/// kind or a group storage this reader does not read — an external link,
/// a group storing its links densely. Raises `ParseError`, naming the
/// byte, for a structure that the file cuts short or that points outside
/// it.
pub fn hdf_keys(bytes : Bytes) -> Array[String] raise @types.DataError {
  let file = superblock(bytes)
  keys_of(file, groups(file))
}

///|
/// One table's columns under the key `key` — the first table's when no
/// key is given — in the frame's own column order, and the frame's row
/// count. A key may be spelled with or without its leading slash. The
/// frame's index columns are not read: the library's rows are positional.
///
/// Each block of the table reads as its dtype names it:
///
/// - an integer of one to eight bytes, signed or not: `Int`;
/// - a float of four or eight bytes: `Float`, a NaN reading as null;
/// - a boolean: `Bool`;
/// - text — fixed-length or variable-length bytes decoded as UTF-8: `String`,
///   the sentinel text a missing value is stored as reading as null, and
///   only the trailing NUL bytes cut;
/// - a datetime: `Timestamp`, microseconds since 1970-01-01, from the
///   unit the dtype names; a timedelta: `Duration`, likewise; the least
///   64-bit integer, a missing instant, reading as null.
///
/// Raises `InvalidOperation`, naming the keys the file does hold, for a
/// key the file does not hold, and naming the column for a cell a
/// library dtype cannot hold. Raises `Unsupported`, by name, for the
/// fixed format — whose values are pickled Python object arrays — for
/// any other object a key names, for a kind of column this reader does
/// not carry, and for everything `hdf_keys` refuses. Raises `ParseError`,
/// naming the byte, for bytes that contradict the layout.
pub fn hdf_read_frame(
  bytes : Bytes,
  key? : String,
) -> (Array[(String, @series.Series)], Int32) raise @types.DataError {
  let file = superblock(bytes)
  match key {
    Some(given) => {
      let wanted = if given.has_prefix("/") { given } else { "/\{given}" }
      let root = object(file, file.root)
      match resolve(file, root, wanted) {
        Some(found) => read_group(file, object(file, found), wanted)
        None => raise missing(file, wanted)
      }
    }
    None => {
      let all = groups(file)
      for (path, group) in all {
        if is_frame_table(file, group) {
          return read_group(file, group, path)
        }
      }
      // No frame table: what the file does hold is refused by its name.
      for (path, group) in all {
        match group.header.attribute(file, "pandas_type") {
          Some(_) => return read_group(file, group, path)
          None => ()
        }
      }
      raise nope("the file holds no frame in the table format")
    }
  }
}

///|
/// The paths of the groups whose `pandas_type` attribute names a frame
/// table, in the order the groups are walked.
fn keys_of(
  file : File,
  walked : Array[(String, Object)],
) -> Array[String] raise @types.DataError {
  let keys : Array[String] = []
  for (path, group) in walked {
    if is_frame_table(file, group) {
      keys.push(path)
    }
  }
  keys
}

///|
/// Whether the group's `pandas_type` attribute names a frame table.
fn is_frame_table(file : File, group : Object) -> Bool raise @types.DataError {
  match group.header.attribute(file, "pandas_type") {
    Some(attr) =>
      attr.string(file, "the attribute \"pandas_type\"") == "frame_table"
    None => false
  }
}

///|
/// Read, or refuse by name, the object the key names: a frame table of
/// the appendable frame kind reads; a frame table of another kind, a
/// frame or a series in the fixed format, and an object of another
/// `pandas_type` are refused.
fn read_group(
  file : File,
  target : Object,
  key : String,
) -> (Array[(String, @series.Series)], Int32) raise @types.DataError {
  if !target.is_group() {
    raise missing(file, key)
  }
  let what = "the attribute \"pandas_type\" of \"\{key}\""
  let kind = match target.header.attribute(file, "pandas_type") {
    Some(attr) => attr.string(file, what)
    None => raise missing(file, key)
  }
  if kind == "frame_table" {
    let table_type = target.header
      .require(file, "table_type", "the group \"\{key}\"")
      .string(file, "the attribute \"table_type\" of \"\{key}\"")
    if table_type == "appendable_multiframe" {
      raise nope(
        "\"\{key}\" is a frame table with a multi-level index (table_type appendable_multiframe), whose index levels this reader does not carry",
      )
    }
    if table_type != "appendable_frame" {
      raise nope(
        "\"\{key}\" is a frame table of table_type \"\{table_type}\", which this reader does not read",
      )
    }
    read_table(file, target, key)
  } else if kind == "frame" || kind == "series" {
    raise nope(
      "\"\{key}\" holds a \{kind} in the fixed format, whose values are pickled Python object arrays this reader does not decode",
    )
  } else {
    raise nope(
      "\"\{key}\" holds an object of pandas_type \"\{kind}\", which this reader does not read",
    )
  }
}

///|
/// The refusal of a key the file holds no table under, naming the keys
/// it does hold.
fn missing(
  file : File,
  key : String,
) -> @types.DataError raise @types.DataError {
  let keys = keys_of(file, groups(file))
  let held = if keys.is_empty() { "none" } else { keys.join(", ") }
  oops("the file holds no table under \"\{key}\"; its keys: \{held}")
}
