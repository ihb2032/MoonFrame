// The HDF5 interchange: a frame's table read out of an HDF5 file over the
// codec in `internal/hdf5` — the container's superblock, object headers,
// groups, datasets, attributes and filter pipelines, and on top of them
// the table layout a frame is stored under. The format is read only:
// nothing is written.

///|
/// A file's bytes, an unreadable file being the I/O error it is.
fn hdf_bytes(path : String) -> Bytes raise @types.DataError {
  @fs.read_file_to_bytes(path) catch {
    @fs.IOError(msg) => raise @types.DataError::IoError(msg)
  }
}

///|
/// The keys of the tables an HDF5 file holds, in the file's order — the
/// paths of the groups a frame is stored under, `/df` for a frame stored
/// under the key `df`. `read_hdf` takes a key as its `key`, spelled with
/// or without its leading slash. The data of a dataset is not read.
///
/// Raises `IoError` for a file that cannot be read, and for a file that is
/// no HDF5 file, or one of a structure this reader does not carry, the
/// errors `read_hdf` states.
pub fn hdf_keys(path : String) -> Array[String] raise @types.DataError {
  @hdf5.hdf_keys(hdf_bytes(path))
}

///|
/// Read a table an HDF5 file holds into a frame: the frame's columns in
/// their own order, its rows positional — the index columns the file
/// stores beside them are not read. `key` names the table's group, spelled
/// with or without its leading slash; `""`, the default, is the file's
/// first table.
///
/// Each column reads as the dtype the table names it: an integer as `Int`,
/// a float as `Float` — a NaN reading as null — a boolean as `Bool`, text
/// as `String`, a datetime as `Timestamp` and a timedelta as `Duration`, a
/// missing instant as null. A table holding two columns of one name
/// refuses as a frame does (`DuplicateColumn`). The layout read is the
/// appendable table layout
/// a frame is stored under, its chunks inflated where a filter compressed
/// them; the fixed layout — a column as pickled objects — a categorical
/// column, a multi-level index, a time zone and an encoding other than
/// UTF-8 refuse by name, as do the structures of the container this
/// reader does not carry: a filter other than deflate, shuffle and
/// fletcher32, a group or an object storing its links or attributes
/// densely, an external link.
///
/// Raises `IoError` for a file that cannot be read; `InvalidOperation` for
/// a `key` the file does not hold, naming the keys it does, and for a cell
/// a library dtype cannot hold; `Unsupported` for what this reader does not
/// carry; `ParseError` for bytes that contradict the layout.
pub fn read_hdf(
  path : String,
  key~ : String = "",
) -> @frame.DataFrame raise @types.DataError {
  let bytes = hdf_bytes(path)
  let (columns, rows) = match key {
    "" => @hdf5.hdf_read_frame(bytes)
    given => @hdf5.hdf_read_frame(bytes, key=given)
  }
  @frame.DataFrame::from_parts(columns.map(column => column.1), rows)
}
