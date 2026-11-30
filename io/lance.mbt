// The Lance interchange: a dataset directory's current snapshot read into a
// frame over the codec in `internal/lance` — the manifest that names the
// schema, the data files and their deletion files, and the encodings those
// files hold. The format is read only: nothing is written, and no catalog
// is involved — the path names the dataset's directory.

///|
/// Every file under a dataset directory, its path relative to the directory
/// and `/`-separated, and its bytes. The filesystem's errors are left as
/// they are; the entry maps them to the library's once.
fn lance_collect(
  root : String,
  relative : String,
  files : Array[(String, Bytes)],
) -> Unit raise @fs.IOError {
  let dir = if relative.is_empty() { root } else { "\{root}/\{relative}" }
  for name in @fs.read_dir(dir) {
    let child = if relative.is_empty() { name } else { "\{relative}/\{name}" }
    let full = "\{root}/\{child}"
    if @fs.is_dir(full) {
      lance_collect(root, child, files)
    } else {
      files.push((child, @fs.read_file_to_bytes(full)))
    }
  }
}

///|
/// Read a Lance dataset directory's current snapshot into a frame — every
/// column the snapshot's manifest names, in the manifest's order, and the
/// snapshot's rows. `projection` keeps only the fields it names, in the
/// manifest's order whatever order the projection spells; a name the
/// manifest does not carry is dropped, and a projection naming no field of
/// the manifest raises `InvalidOperation`.
///
/// The current version is the greatest one under `_versions/`, under
/// either of the format's two manifest naming schemes; the hint and the
/// `_transactions/` files are not needed and are read past. Every live data
/// file the manifest names reads in its fragment's order, its format 2.1
/// or 2.2 pages decoded under the encodings the default writer spells; a
/// column an older data file still carries but the manifest dropped is
/// read past, and the rows a deletion file marks — an Arrow IPC file or a
/// Roaring bitmap — are dropped.
///
/// Each column reads as the dtype the manifest's logical type names:
/// a boolean as `Bool`, an integer of any width as `Int` (a `UInt64` past
/// `Int64` refuses), a float as `Float` (a NaN or an infinity kept), text
/// and binary as `String` when the bytes are UTF-8, a date as `Date`, a
/// date with a time as `Timestamp`, a timestamp as `Timestamp` and a
/// duration as `Duration` in microseconds — a nanosecond count that is not
/// a whole microsecond refuses — a decimal as `Decimal`, and a list, a
/// fixed-size list, a struct or a map as the `List` / `Struct` dtypes.
///
/// Raises `IoError` for a directory that cannot be listed or a file that
/// cannot be read; `Unsupported`, naming what it is, for a format 2.0 or
/// 2.3 data file, a time of day, an interval, a union, a packed struct, a
/// blob, an encoding or deletion-file kind this reader does not carry, a
/// data file whose column pages do not line up on the read's row ranges,
/// and a dataset feature flag that changes what the manifest means; and
/// `ParseError`, naming the byte, for bytes that contradict the layout.
pub fn read_lance(
  path : String,
  projection? : Array[String],
) -> @frame.DataFrame raise @types.DataError {
  let files : Array[(String, Bytes)] = []
  // A directory that cannot be listed, or a file that cannot be read, is
  // the I/O error it is.
  lance_collect(path, "", files) catch {
    @fs.IOError(msg) => raise @types.DataError::IoError(msg)
  }
  let (columns, rows) = match projection {
    Some(names) => @lance.lance_read_frame(files, projection=names)
    None => @lance.lance_read_frame(files)
  }
  @frame.DataFrame::from_parts(columns.map(pair => pair.1), rows)
}
