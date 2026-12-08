// The public surface: the commit a caller hands over, the plan the log
// spells, the files the plan names and the deletion vector a file may carry.
// Every type is opaque — its fields are private and every value leaves
// through an accessor that answers a copy — so a plan cannot be changed
// under a reader that holds it.

///|
/// One commit file of the log: its version and its bytes. The bytes are
/// copied, so a later change to the caller's `Bytes` cannot change the
/// commit.
pub struct DeltaCommit {
  priv version : Int64
  priv bytes : Bytes
}

///|
/// One commit file of the log. `version` is the commit's version — the
/// number the log directory spells in the file's name — and `bytes` the
/// whole commit file: its actions as JSON Lines, exactly as stored.
pub fn DeltaCommit::DeltaCommit(version : Int64, bytes : Bytes) -> DeltaCommit {
  let copy : Array[Byte] = bytes.to_array().copy()
  { version, bytes: Bytes::from_array(copy), }
}

///|
/// The snapshot the commits spell: the last commit's version, the table's
/// columns, the partition columns, the name mapping and the files present.
pub struct DeltaPlan {
  priv version : Int64
  priv fields : Array[@types.Field]
  priv field_ids : Array[Int64]
  priv partition_columns : Array[String]
  priv physical_names : Map[String, String]
  priv mapped : Bool
  priv files : Array[DeltaFile]
}

///|
/// The version of the snapshot: the last commit's version.
pub fn DeltaPlan::version(self : DeltaPlan) -> Int64 {
  self.version
}

///|
/// The table's columns in table order — partition columns among them —
/// under their logical names and dtypes, each with the nullable flag the
/// schema declares. A fresh array, so the plan cannot be changed through it.
///
/// A whole-number column of any width reads as `Int`, a floating-point one
/// as `Float`; a decimal reads as `Decimal`; a list as `List` of its element
/// dtype; a struct as `Struct` of its fields.
pub fn DeltaPlan::fields(self : DeltaPlan) -> Array[@types.Field] {
  self.fields.copy()
}

///|
/// The table's columns' field ids, parallel to `fields`: the id the name
/// mapping gives each column, which the data files name it by, and `-1`
/// where the schema spells none. A fresh array.
pub fn DeltaPlan::field_ids(self : DeltaPlan) -> Array[Int64] {
  self.field_ids.copy()
}

///|
/// The partition columns' names, in the table's own order — the same names
/// `fields` spells them under. A partition column's value for a file is
/// the pair of `DeltaFile::partition_values` keyed by that name.
pub fn DeltaPlan::partition_columns(self : DeltaPlan) -> Array[String] {
  self.partition_columns.copy()
}

///|
/// The name the data files spell `column` under. With no name mapping
/// active every name is its own physical name. Under the name mapping
/// (`delta.columnMapping.mode` = `name`) a top-level column answers the
/// physical name its metadata declares, and a name the table does not hold
/// answers the empty string.
pub fn DeltaPlan::physical_name(self : DeltaPlan, column : String) -> String {
  if self.mapped {
    match self.physical_names.get(column) {
      Some(physical) => physical
      None => ""
    }
  } else {
    column
  }
}

///|
/// The snapshot's data files: added, not removed, in the order the log
/// added them. A file added again while present keeps its place with its
/// latest information; a file removed and added again takes the place of
/// its latest addition. A fresh array, so the plan cannot be changed
/// through it.
pub fn DeltaPlan::files(self : DeltaPlan) -> Array[DeltaFile] {
  self.files.copy()
}

///|
/// One data file of the snapshot.
pub struct DeltaFile {
  priv path : String
  priv partition_values : Array[(String, String)]
  priv size_bytes : Int64
  priv modification_time_ms : Int64
  priv deletion_vector : DeltaDeletionVector?
}

///|
/// The file's path, relative to the table root, percent-decoded. It never
/// climbs out of the table: a path with a `..` segment, and an absolute
/// path, are refused when the log is read.
pub fn DeltaFile::path(self : DeltaFile) -> String {
  self.path
}

///|
/// The file's partition values, each a column name and the value as the
/// log spells it — a string, whatever the column's dtype. The pairs come
/// in the table's partition-column order; a key the table's partition
/// columns do not name follows them in the log's own order, as written.
/// Under the name mapping the log keys a partition value by the column's
/// physical name: the pair is answered under the column's own name, the
/// way the plan spells it. A value the log spells `null` answers as
/// `__HIVE_DEFAULT_PARTITION__`, the name the format gives a null
/// partition's directory.
pub fn DeltaFile::partition_values(self : DeltaFile) -> Array[(String, String)] {
  self.partition_values.copy()
}

///|
/// The file's size in bytes, as the log's `add` action declares it.
pub fn DeltaFile::size_bytes(self : DeltaFile) -> Int64 {
  self.size_bytes
}

///|
/// When the file was created, in milliseconds since the Unix epoch, as the
/// log's `add` action declares it.
pub fn DeltaFile::modification_time_ms(self : DeltaFile) -> Int64 {
  self.modification_time_ms
}

///|
/// Where the file's deletion vector lies and what it holds, when it has
/// one. The rows the vector marks are still in the data file and are not
/// part of the table: the caller reads them with `decode_deletion_vector`.
pub fn DeltaFile::deletion_vector(self : DeltaFile) -> DeltaDeletionVector? {
  self.deletion_vector
}

///|
/// A file's deletion vector: where its bytes lie and what they hold.
pub struct DeltaDeletionVector {
  priv storage_type : String
  priv path : String
  priv inline : Bytes
  priv offset : Int64
  priv size_in_bytes : Int64
  priv cardinality : Int64
}

///|
/// How the vector is stored, as the log spells it: `"u"` — a file whose
/// table-relative path `path` names — or `"i"` — inline, its bytes in
/// `inline_data`.
pub fn DeltaDeletionVector::storage_type(self : DeltaDeletionVector) -> String {
  self.storage_type
}

///|
/// The vector file's path, relative to the table root, for storage `"u"`;
/// the empty string for an inline vector, which has no file.
pub fn DeltaDeletionVector::path(self : DeltaDeletionVector) -> String {
  self.path
}

///|
/// The inline vector's decoded bytes, for storage `"i"`: the vector's
/// magic number followed by its bitmap. Empty for storage `"u"`. Bytes are
/// immutable, so the vector's own are handed over.
pub fn DeltaDeletionVector::inline_data(self : DeltaDeletionVector) -> Bytes {
  self.inline
}

///|
/// Where the vector starts in its bytes: the log's `offset` for storage
/// `"u"` — 1 when the log names none, the byte after the file's version —
/// and 0 for an inline vector.
pub fn DeltaDeletionVector::offset(self : DeltaDeletionVector) -> Int64 {
  self.offset
}

///|
/// The vector's size in bytes, as the log's `sizeInBytes` declares it.
pub fn DeltaDeletionVector::size_in_bytes(self : DeltaDeletionVector) -> Int64 {
  self.size_in_bytes
}

///|
/// How many rows the vector removes, as the log's `cardinality` declares
/// it.
pub fn DeltaDeletionVector::cardinality(self : DeltaDeletionVector) -> Int64 {
  self.cardinality
}

///|
/// The row positions a deletion vector's bitmap marks, ascending: a Roaring
/// bitmap in the portable serialization, 32-bit or 64-bit, starting at
/// `offset` of `bytes`, where `bytes` is the file the path names (storage
/// `"u"`) or the inline data. For inline data the vector spans `[offset,
/// offset + size)`; for a storage `"u"` file record, a 4-byte length prefix
/// precedes the `size`-byte vector and a 4-byte CRC-32 checksum follows it
/// (`[offset, offset + size + 8)`). The caller passes `DeltaDeletionVector::offset` and
/// `DeltaDeletionVector::size_in_bytes` as `offset` and `size`.
///
/// What lies at `offset` decides the reading. The inline data — the magic
/// number 1681511377 and, after it, the 64-bit portable bitmap — is read
/// as it lies. A file holds the same vector inside a record — the vector's
/// size as a big-endian 32-bit number, the vector, then its CRC-32 — so
/// when the big-endian number at `offset` equals `size` the record is
/// read: the checksum must agree with the vector's bytes, and the bitmap
/// is read between the record's size and its checksum. A 32-bit Roaring
/// bitmap alone, its first four bytes a Roaring cookie, is read as well.
/// Bytes after the bitmap, up to the end of its range (`offset + size`
/// inline, or `offset + 4 + size` before the checksum in a file record), are
/// not read: a writer pads a vector.
///
/// Raises `DataError`:
/// - `ParseError` when the bytes do not hold together: the range lies
///   outside `bytes`, fewer than four bytes are asked for, the magic
///   number or cookie is not one, a bucket count, a container count, a
///   cardinality or a run count reaches past the bytes that remain, a
///   bucket's key or a container's keys do not ascend, an array container's
///   values do not ascend, a bitmap container's set bits disagree with its
///   cardinality, a run container holds no run, a run leaves its container
///   or touches the one before, and a record's size field, magic number or
///   checksum disagrees — each naming the byte;
/// - `Unsupported` when the bitmap marks a row position past 2^31 − 1,
///   which a 32-bit position cannot hold — a bucket past the first, or a
///   position past the count inside it — or claims more rows than this
///   reader materializes at once; refused before a row is pushed, so the
///   bytes cannot ask for an array larger than that.
pub fn decode_deletion_vector(
  bytes : Bytes,
  offset : Int64,
  size : Int64,
) -> Array[Int32] raise @types.DataError {
  decode_vector(bytes, offset, size)
}
